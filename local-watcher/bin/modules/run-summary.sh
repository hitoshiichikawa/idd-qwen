#!/usr/bin/env bash
# shellcheck shell=bash
# run-summary.sh — watcher の Per-Run Evidence Summary モジュール
# （idd-claude modules/run-summary.sh の参照移植 / Issue #46 / M2-5）
#
# 用途:
#   1 サイクル（impl / impl-resume / design）で実際にどの stage / gate が走り、どう判定
#   されたかを機械可読な 1 行 run サマリとして既存ログに追記する observability を提供する。
#   現状は成果物（impl-notes.md / review-notes.md / PR）の有無からしか実行実態を事後推定
#   できず、独立 Reviewer ゲートが degraded して効いていなかった実行や stage-a-verify が
#   SKIP された実行、scaffolding（.qwen/agents / .qwen/rules）欠落を外形検出できない。
#   本モジュールはサイクル横断で実行実態を per-slot 蓄積する状態コレクタ（rs_* 記録関数）と、
#   サイクル終端で 1 行を整形出力する emitter（rs_emit）を集約する。
#   - rs_init                    : 状態変数群を既定値に初期化（サイクル冒頭で 1 回）
#   - rs_set_mode                : mode を記録（impl / impl-resume / design）
#   - rs_set_issue               : 対象 Issue 番号を記録
#   - rs_record_stage            : 実行された stage（A / A' / B / B' / C）を重複排除して蓄積
#   - rs_set_scaffolding         : scaffolding 有無を記録（ok / missing）
#   - rs_record_reviewer         : Reviewer の独立起動・verdict・round を記録
#   - rs_record_sav              : stage-a-verify の結果・round を記録
#   - rs_record_error            : degraded 兆候の検出を記録（errors=yes へ）
#   - rs_scan_degraded_log       : LOG から degraded 兆候を grep し errors を更新（fail-open）
#   - rs_set_result               : 最終遷移を記録（ready / iteration / failed / hold）
#   - rs_emit                    : 蓄積状態を `run-summary:` 1 行に整形出力（EXIT trap から呼ぶ）
#
# 設計方針（idd-claude design.md「状態蓄積方式の決定」節を踏襲）:
#   状態は _slot_run_issue サブシェル内のグローバル scalar 変数群（RUN_SUMMARY_* prefix）に
#   持つ。サブシェル `( ) &` 単位で自動隔離されるため並列 slot で状態が混ざらない。連想配列や
#   一時ファイルは使わない。変数は export しない（qwen 子プロセスへの汚染防止 / Qwen 適応:
#   idd-claude の `claude --print` 子プロセス汚染防止コメントを `qwen -p`（qwen_run_stage の
#   実行契約）に置換）。value は ASCII 固定・空白を含めない（grep / awk 抽出の robustness）。
#
# Qwen 適応（docs/porting/strategy.md §2 / §4）:
#   - rs_set_result / rs_record_stage / rs_record_reviewer / rs_record_sav はいずれも呼び出し側
#     が渡す文字列をそのまま記録する自由形式の setter であり、モジュール内部にラベル値の
#     validation ロジックを持たない。呼び出し側（slot-worker.sh / impl-pipeline.sh /
#     impl-pipeline-review.sh、いずれも先行 Issue で移植済み）が `rs_set_result qwen-failed`
#     のように Qwen 命名（`qwen-failed` 等）を渡す契約になっており、本モジュール自体に
#     claude→qwen の文字列置換は不要（既に呼び出し側で完了済み）。
#   - RUN_SUMMARY_DEGRADED_PATTERNS: idd-claude 版は 3 パターン
#     （'No such file or directory' / 'Agent type .* not found' / 'subagent .* not found'）を
#     持つが、後者 2 つは Claude Code 純正のサブエージェント委譲（Task tool 経由の `--agent`
#     起動）が失敗した際のログ文言を検出するものであり、idd-qwen の実行契約
#     （`qwen_run_stage` はサブエージェント委譲を行わず、`.qwen/agents/*.md` の内容を
#     プロンプト本文に注入して 1 プロセスとして起動する / core_utils.sh ヘッダ・
#     docs/porting/analysis.md「プロンプト駆動エージェント」節）には存在しない検出対象
#     である。到達不能な grep パターンを残置すると死んだコードが将来の保守者に誤った
#     前提（Qwen にもサブエージェント委譲がある）を与えかねないため、**意図的に除外**する
#     （docs/porting/strategy.md §6 の Issue 起票フォーマット「単純コピーで済まない箇所」に
#     従い、意図的省略として本ヘッダに明記）。汎用的な `'No such file or directory'` のみ
#     温存し、Qwen 固有の degraded シグナルが判明した際は本配列に追加する（Single Source of
#     Truth はそのまま維持）。
#
# 配置先:
#   $HOME/bin/modules/run-summary.sh（install.sh が local-watcher/bin/modules/ から配置する）
#
# 依存:
#   - 本モジュールは qwen-issue-watcher.sh 本体から `source` される前提（単体起動しない）。
#   - `set -euo pipefail` は本体側で宣言済みのため、本モジュールでは宣言せず関数定義のみを持つ。
#   - グローバル変数 $REPO（prefix 整形用）/ $LOG（degraded スキャン対象）は本体側で定義される
#     前提。bash の遅延束縛により呼び出し時に解決される。未定義でも ${VAR:-default} で防御する。
#   - 環境変数 RUN_SUMMARY_ENABLED（既定 true / `=false` で無効化＝出力なし）は rs_emit 時に
#     評価する（rs_init でスナップショットしない。ログノイズ off スイッチ）。
#   - 外部 CLI: date / grep（POSIX。ripgrep は使わない）。新規外部サービス呼び出しなし。
#
# セットアップ参照先:
#   docs/porting/strategy.md（§2 命名置換表） / README.md

# ─── degraded 兆候パターン（Single Source of Truth） ───
#
# rs_scan_degraded_log が $LOG を grep する際に errors=yes へ上げる固定パターン集合。
# grep -E で評価するため ERE。拡張時は本配列のみを更新する（SSoT）。
# Qwen 適応: idd-claude 版の Claude Code サブエージェント委譲失敗検出パターン
# （'Agent type .* not found' / 'subagent .* not found'）は意図的に除外（本ファイル
# ヘッダ「Qwen 適応」節を参照）。
RUN_SUMMARY_DEGRADED_PATTERNS=(
  'No such file or directory'
)

# ─── rs_init ───
#
# run 状態変数群（RUN_SUMMARY_* prefix）を既定値に初期化する。サイクル冒頭で 1 回呼ぶ
# 前提だが、未呼び出しでも rs_emit は ${VAR:-default} で既定値を吐ける（フェイルセーフ）。
# RUN_SUMMARY_ENABLED は env を尊重するためここではスナップショットしない（rs_emit 時に評価）。
rs_init() {
  RUN_SUMMARY_ISSUE='#?'          # issue=  既定（未確定）
  RUN_SUMMARY_MODE='unknown'      # mode=   既定（未確定）
  RUN_SUMMARY_STAGES=''           # stages= 内部蓄積（空=none として emit）
  RUN_SUMMARY_REVIEWER='n/a'      # reviewer= 既定（非該当 / 未起動）
  RUN_SUMMARY_SAV='n/a'           # stage-a-verify= 既定（非該当 / 未実行）
  RUN_SUMMARY_SCAFFOLDING='unknown' # scaffolding= 既定（未判定）
  RUN_SUMMARY_ERRORS='no'         # errors= 既定（兆候なし）
  RUN_SUMMARY_RESULT='unknown'    # result= 既定（最終遷移未確定）
  return 0
}

# ─── rs_set_mode ───
#
# 実行モードを記録する。副作用は変数代入のみ（戻り値常に 0）。
# Args: $1 = "impl" | "impl-resume" | "design"
rs_set_mode() {
  RUN_SUMMARY_MODE="${1:-unknown}"
  return 0
}

# ─── rs_set_issue ───
#
# 対象 Issue 番号を記録する。`#<N>` 形式に正規化（既に `#` 始まりならそのまま）。
# 副作用は変数代入のみ（戻り値常に 0）。
# Args: $1 = Issue 番号（"239" または "#239"）
rs_set_issue() {
  local num="${1:-}"
  if [ -z "$num" ]; then
    RUN_SUMMARY_ISSUE='#?'
  elif [ "${num#\#}" != "$num" ]; then
    # 既に `#` 始まり
    RUN_SUMMARY_ISSUE="$num"
  else
    RUN_SUMMARY_ISSUE="#${num}"
  fi
  return 0
}

# ─── rs_record_stage ───
#
# 実行された stage を重複排除して実行順に蓄積する。`A'`（Stage A redo）は `Ap`、
# `B'`（round 2）は `Bp` と表記して prime 記号・カンマ衝突を避ける
# （impl-pipeline.sh の `rs_record_stage "A'"` / `rs_record_stage "B'"` 呼び出しと対応）。
# 同じ stage を 2 回記録しても 1 回だけ列挙する。副作用は変数代入のみ（戻り値常に 0）。
# Args: $1 = "A" | "A'" | "Ap" | "B" | "B'" | "Bp" | "C"
rs_record_stage() {
  local stage="${1:-}"
  [ -z "$stage" ] && return 0
  # prime 記号を Ap / Bp 表記へ正規化
  case "$stage" in
    "A'") stage='Ap' ;;
    "B'") stage='Bp' ;;
  esac
  # 重複排除（カンマ区切りの既存集合に同一値があれば追加しない）
  case ",${RUN_SUMMARY_STAGES}," in
    *",${stage},"*) return 0 ;;
  esac
  if [ -z "$RUN_SUMMARY_STAGES" ]; then
    RUN_SUMMARY_STAGES="$stage"
  else
    RUN_SUMMARY_STAGES="${RUN_SUMMARY_STAGES},${stage}"
  fi
  return 0
}

# ─── rs_set_scaffolding ───
#
# scaffolding 有無を記録する。副作用は変数代入のみ（戻り値常に 0）。
# Args: $1 = "ok" | "missing"
rs_set_scaffolding() {
  RUN_SUMMARY_SCAFFOLDING="${1:-unknown}"
  return 0
}

# ─── rs_record_reviewer ───
#
# Reviewer の独立起動・verdict・round を記録する。
#   independent + approve + round → reviewer=independent:approve:r<n>
#   independent + reject  + round → reviewer=independent:reject:r<n>
#   independent + quota   + round → reviewer=independent:quota:r<n>
#   degraded            + round → reviewer=degraded:r<n>（verdict なし）
# round 未指定時は r? とする。副作用は変数代入のみ（戻り値常に 0）。
# Args: $1 = "independent" | "degraded"
#       $2 = verdict（"approve" | "reject" | "quota"） / degraded では無視
#       $3 = round（整数）
rs_record_reviewer() {
  local state="${1:-}"
  local verdict="${2:-}"
  local round="${3:-}"
  local rtag="r${round:-?}"
  case "$state" in
    independent)
      if [ -n "$verdict" ]; then
        RUN_SUMMARY_REVIEWER="independent:${verdict}:${rtag}"
      else
        RUN_SUMMARY_REVIEWER="independent:${rtag}"
      fi
      ;;
    degraded)
      RUN_SUMMARY_REVIEWER="degraded:${rtag}"
      ;;
    *)
      # 非該当 / 未知 state は既定 n/a を維持
      :
      ;;
  esac
  return 0
}

# ─── rs_record_sav ───
#
# stage-a-verify ゲートの結果・round を記録する。副作用は変数代入のみ（戻り値常に 0）。
# Args: $1 = "success" | "round1" | "round2" | "skip" | "disabled"
rs_record_sav() {
  local state="${1:-}"
  [ -z "$state" ] && return 0
  RUN_SUMMARY_SAV="$state"
  return 0
}

# ─── rs_record_error ───
#
# degraded 兆候の検出を記録する（errors=yes へ上げる）。reason は記録のみで run サマリ行へ
# 転記しない（機密漏洩面の最小化）。副作用は変数代入のみ（戻り値常に 0）。
# Args: $1 = reason（ログ転記しないラベル）
rs_record_error() {
  RUN_SUMMARY_ERRORS='yes'
  return 0
}

# ─── rs_scan_degraded_log ───
#
# $LOG（または引数の logfile）を grep し、degraded 兆候パターン
# （RUN_SUMMARY_DEGRADED_PATTERNS）のいずれかが出現したら errors=yes に上げる。
# LOG 不在 / 読めない場合は errors を変更せず warn も出さない（fail-open / 既定 no を維持）。
# 各 stage 完了直後に累積実行する想定。grep -q がマッチ無しで return 1 を返しても set -e で
# 落ちないよう if で吸収する。副作用は変数代入のみ（戻り値常に 0）。
# Args: $1 = logfile（省略時は $LOG）
rs_scan_degraded_log() {
  local logfile="${1:-${LOG:-}}"
  # LOG 不在 / 空 / 読めない → fail-open（errors 変更なし）
  [ -z "$logfile" ] && return 0
  [ -r "$logfile" ] || return 0
  local pattern
  for pattern in "${RUN_SUMMARY_DEGRADED_PATTERNS[@]}"; do
    if grep -qE "$pattern" "$logfile" 2>/dev/null; then
      RUN_SUMMARY_ERRORS='yes'
      return 0
    fi
  done
  return 0
}

# ─── rs_set_result ───
#
# サイクルの最終遷移を記録する。副作用は変数代入のみ（戻り値常に 0）。
# Args: $1 = "ready-for-review" | "needs-iteration" | "qwen-failed" | "hold"
rs_set_result() {
  RUN_SUMMARY_RESULT="${1:-unknown}"
  return 0
}

# ─── rs_emit ───
#
# 蓄積した状態を `run-summary:` 1 行に整形して stdout 出力する（EXIT trap から呼ぶ）。
# 固定 prefix `[YYYY-MM-DD HH:MM:SS] [$REPO] run-summary:`（既存 logger 慣習）に
# key=value を固定順（issue mode stages reviewer stage-a-verify scaffolding errors result）で
# 1 行に連結する。
#   - RUN_SUMMARY_ENABLED=false 時は即 return 0（無効化＝出力なし）。env を rs_emit
#     時に評価する（rs_init でスナップショットしない）。
#   - 全ての参照を ${VAR:-default} で防御し、未初期化でも既定値 1 行を吐く（フェイルセーフ）。
#   - 内部処理を fail-open とし echo 失敗・変数未定義で exit code を変えない。
#     呼び出し側は `trap 'rs_emit || true' EXIT` で更に二重に吸収する。
rs_emit() {
  # 無効化（env を尊重）: 出力せず即 return 0
  case "${RUN_SUMMARY_ENABLED:-true}" in
    false|0|no|off) return 0 ;;
  esac

  local ts repo issue mode stages reviewer sav scaffolding errors result
  ts="$(date '+%F %T' 2>/dev/null)" || ts='?'
  repo="${REPO:-?}"
  issue="${RUN_SUMMARY_ISSUE:-#?}"
  mode="${RUN_SUMMARY_MODE:-unknown}"
  # stages 内部蓄積が空なら none として emit
  stages="${RUN_SUMMARY_STAGES:-}"
  [ -z "$stages" ] && stages='none'
  reviewer="${RUN_SUMMARY_REVIEWER:-n/a}"
  sav="${RUN_SUMMARY_SAV:-n/a}"
  scaffolding="${RUN_SUMMARY_SCAFFOLDING:-unknown}"
  errors="${RUN_SUMMARY_ERRORS:-no}"
  result="${RUN_SUMMARY_RESULT:-unknown}"

  echo "[${ts}] [${repo}] run-summary: issue=${issue} mode=${mode} stages=${stages} reviewer=${reviewer} stage-a-verify=${sav} scaffolding=${scaffolding} errors=${errors} result=${result}" || true
  return 0
}
