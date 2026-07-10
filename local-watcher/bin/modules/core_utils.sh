#!/usr/bin/env bash
# core_utils.sh — watcher の低レベル共通ユーティリティモジュール
#
# 用途:
#   qwen-issue-watcher.sh から切り出した低レベル共通ユーティリティを集約する。
#   - processor 系の低レベルロガー（qa_log / mq_log / ar_log / pp_log / pi_log / drr_log 系）
#   - 日付フォーマット取得（qa_format_iso8601）
#   - Qwen CLI 実行ラッパー（qwen_run_stage / qwen_classify_exit_code /
#     qwen_stream_last_result_json / qwen_stream_result_text / qwen_stream_is_error）
#   - per-slot git worktree 管理（_worktree_path / _worktree_is_registered /
#     _worktree_ensure / _worktree_reset / _worktree_inject_qwen）
#   - per-slot 非ブロッキング flock 管理（_slot_lock_path / _slot_acquire / _slot_release）
#   - SLOT_INIT_HOOK 起動 wrapper（_hook_invoke）
#
# Qwen 実行ラッパー（移植戦略 §3 の中核）:
#   全モジュールは qwen CLI を直接叩かず `qwen_run_stage` 経由で起動する。ラッパーは
#     qwen -p "<prompt>" --approval-mode yolo --model "$STAGE_MODEL" \
#       --max-session-turns "$STAGE_MAX_TURNS" --max-wall-time "${STAGE_WALL_TIME:-15m}" \
#       --output-format stream-json
#   を `QWEN_CODE_UNATTENDED_RETRY=1`（429/529 リトライは CLI に委譲）で実行し、
#   exit code を `qwen_classify_exit_code` で分類する:
#     0=success / 53=max-turns / 55=budget-exceeded / 130=interrupted / *=error。
#   idd-claude 側の Claude API 529 検出（claude_log_detect_529）は、Qwen Code の
#   unattended retry へ委譲したため本モジュールでは移植していない（意図的省略 /
#   docs/porting/strategy.md §3・§4）。
#
# 配置先:
#   $HOME/bin/modules/core_utils.sh（install.sh が local-watcher/bin/modules/ から配置する）
#
# 依存:
#   - 本モジュールは qwen-issue-watcher.sh 本体から `source` される前提（単体起動しない）。
#   - `set -euo pipefail` は本体側で宣言済みのため、本モジュールでは宣言せず関数定義のみを持つ。
#   - グローバル変数（$REPO / $REPO_DIR / $BASE_BRANCH / $WORKTREE_BASE_DIR / $REPO_SLUG /
#     $SLOT_LOCK_DIR / $PARALLEL_SLOTS / $SLOT_INIT_HOOK / $LOG / $STAGE_MODEL /
#     $STAGE_MAX_TURNS / $STAGE_WALL_TIME）は本体冒頭 / watcher-config.sh で定義済み。
#   - worktree / slot ユーティリティ内の dispatcher_log / dispatcher_warn / slot_log /
#     slot_warn / rs_set_scaffolding は本体・他モジュールに残る関数への前方参照
#     （bash の遅延評価により呼び出し時＝source 完了後に解決される）。
#   - 外部 CLI: date / git / flock / mktemp / tail / tee / jq / qwen。
#
# セットアップ参照先:
#   README.md（ディレクトリ構成・modules 化 migration note） / install.sh（配置ロジック）
#   移植参照: docs/porting/strategy.md（§2 命名置換表 / §3 実行ラッパー契約）

# quota-aware 専用ロガー（既存 mq_log / pi_log と同形式 / NFR 1.1, 1.2）
# 時刻 prefix と processor prefix の間に `[$REPO]` を 1 つだけ挿入し、複数リポ運用時に
# `grep "\[owner/name\]"` で該当 repo のサイクル全行を抽出できるようにする。
qa_log() {
  echo "[$(date '+%F %T')] [$REPO] quota-aware: $*"
}
qa_warn() {
  echo "[$(date '+%F %T')] [$REPO] quota-aware: WARN: $*" >&2
}
qa_error() {
  echo "[$(date '+%F %T')] [$REPO] quota-aware: ERROR: $*" >&2
}

# epoch 秒 → ISO 8601 (タイムゾーン付き) 文字列。GNU date / BSD date 両対応。
# 失敗時は epoch をそのまま返す（escalation コメントの整合性維持）。
# Args: $1 = epoch seconds (integer)
# Stdout: ISO 8601 string with TZ offset (e.g. "2026-04-29T15:00:00+09:00")
qa_format_iso8601() {
  local epoch="$1"
  local out=""
  # GNU date (Linux): -d @epoch -Iseconds
  if out=$(date -d "@${epoch}" -Iseconds 2>/dev/null) && [ -n "$out" ]; then
    printf '%s' "$out"
    return 0
  fi
  # BSD date (macOS): -r epoch +format
  if out=$(date -r "${epoch}" "+%Y-%m-%dT%H:%M:%S%z" 2>/dev/null) && [ -n "$out" ]; then
    printf '%s' "$out"
    return 0
  fi
  # フォールバック: epoch をそのまま返す
  printf '%s' "$epoch"
}

# merge-queue 専用ロガー（識別用 prefix と timestamp 形式を Issue Watcher と揃える）
# 時刻 prefix と processor prefix の間に `[$REPO]` を挿入。
mq_log() {
  echo "[$(date '+%F %T')] [$REPO] merge-queue: $*"
}
mq_warn() {
  echo "[$(date '+%F %T')] [$REPO] merge-queue: WARN: $*" >&2
}
mq_error() {
  echo "[$(date '+%F %T')] [$REPO] merge-queue: ERROR: $*" >&2
}

# auto-rebase 専用ロガー（Phase A `mq_log` と同一の `[$REPO]` 3 段 prefix）。
ar_log() {
  echo "[$(date '+%F %T')] [$REPO] auto-rebase: $*"
}
ar_warn() {
  echo "[$(date '+%F %T')] [$REPO] auto-rebase: WARN: $*" >&2
}
ar_error() {
  echo "[$(date '+%F %T')] [$REPO] auto-rebase: ERROR: $*" >&2
}

# promote-pipeline 専用ロガー（Phase A `mq_log` と同一の書式：
# `[YYYY-MM-DD HH:MM:SS] [$REPO] promote-pipeline:` prefix）。
pp_log() {
  echo "[$(date '+%F %T')] [$REPO] promote-pipeline: $*"
}
pp_warn() {
  echo "[$(date '+%F %T')] [$REPO] promote-pipeline: WARN: $*" >&2
}
pp_error() {
  echo "[$(date '+%F %T')] [$REPO] promote-pipeline: ERROR: $*" >&2
}

# pr-iteration 専用ロガー（識別用 prefix と timestamp 形式を Issue Watcher と揃える）
# 時刻 prefix と processor prefix の間に `[$REPO]` を挿入。
pi_log() {
  echo "[$(date '+%F %T')] [$REPO] pr-iteration: $*"
}
pi_warn() {
  echo "[$(date '+%F %T')] [$REPO] pr-iteration: WARN: $*" >&2
}
pi_error() {
  echo "[$(date '+%F %T')] [$REPO] pr-iteration: ERROR: $*" >&2
}

# design-review-release 専用ロガー。時刻 prefix と processor prefix の間に `[$REPO]` を挿入。
drr_log() {
  echo "[$(date '+%F %T')] [$REPO] design-review-release: $*"
}
drr_warn() {
  echo "[$(date '+%F %T')] [$REPO] design-review-release: WARN: $*" >&2
}
drr_error() {
  echo "[$(date '+%F %T')] [$REPO] design-review-release: ERROR: $*" >&2
}

# pr-reviewer 専用ロガー（識別用 prefix と timestamp 形式を Issue Watcher と揃える）
pr_log() {
  echo "[$(date '+%F %T')] [$REPO] pr-reviewer: $*"
}
pr_warn() {
  echo "[$(date '+%F %T')] [$REPO] pr-reviewer: WARN: $*" >&2
}
pr_error() {
  echo "[$(date '+%F %T')] [$REPO] pr-reviewer: ERROR: $*" >&2
}

# security-review 専用ロガー（識別用 prefix と timestamp 形式を Issue Watcher と揃える）
# 既存 `pr_log` / `mq_log` と同形式の `[YYYY-MM-DD HH:MM:SS] [$REPO] security-review:`
# prefix を用いる。`sec_warn` / `sec_error` は `>&2` に出力。
sec_log() {
  echo "[$(date '+%F %T')] [$REPO] security-review: $*"
}
sec_warn() {
  echo "[$(date '+%F %T')] [$REPO] security-review: WARN: $*" >&2
}
sec_error() {
  echo "[$(date '+%F %T')] [$REPO] security-review: ERROR: $*" >&2
}

# failed-recovery 専用ロガー（識別用 prefix と timestamp 形式を Issue Watcher と揃える）
# 既存 `pi_log` / `pr_log` と同形式の `[YYYY-MM-DD HH:MM:SS] [$REPO] failed-recovery:`
# prefix を用いる。`fr_warn` / `fr_error` は `>&2` に出力。
fr_log() {
  echo "[$(date '+%F %T')] [$REPO] failed-recovery: $*"
}
fr_warn() {
  echo "[$(date '+%F %T')] [$REPO] failed-recovery: WARN: $*" >&2
}
fr_error() {
  echo "[$(date '+%F %T')] [$REPO] failed-recovery: ERROR: $*" >&2
}

# stale-pickup-reaper 専用ロガー（識別用 prefix と timestamp 形式を Issue Watcher と揃える）
# 既存 `fr_log` / `pi_log` と同形式の
# `[YYYY-MM-DD HH:MM:SS] [$REPO] stale-pickup:` prefix を用いる。`sr_warn` / `sr_error`
# は `>&2` に出力（NFR 4.1 / 4.2 の 1 行ログ可観測性）。
sr_log() {
  echo "[$(date '+%F %T')] [$REPO] stale-pickup: $*"
}
sr_warn() {
  echo "[$(date '+%F %T')] [$REPO] stale-pickup: WARN: $*" >&2
}
sr_error() {
  echo "[$(date '+%F %T')] [$REPO] stale-pickup: ERROR: $*" >&2
}

# adjudicator 専用ロガー（識別用 prefix と timestamp 形式を Issue Watcher と揃える）
# 既存 `pr_log` / `pi_log` と同形式の
# `[YYYY-MM-DD HH:MM:SS] [$REPO] adjudicator:` prefix を用いる。`adj_warn` / `adj_error`
# は `>&2` に出力（NFR 1.1 観測ログ規約と整合 / 既存ログ stderr/stdout 分離契約を変更しない）。
adj_log() {
  echo "[$(date '+%F %T')] [$REPO] adjudicator: $*"
}
adj_warn() {
  echo "[$(date '+%F %T')] [$REPO] adjudicator: WARN: $*" >&2
}
adj_error() {
  echo "[$(date '+%F %T')] [$REPO] adjudicator: ERROR: $*" >&2
}

# pr-design-reviewer 専用ロガー（識別用 prefix と timestamp 形式を Issue Watcher と揃える）
# 既存 `pr_log` / `adj_log` と同形式の
# `[YYYY-MM-DD HH:MM:SS] [$REPO] pr-design-reviewer:` prefix を用いる。`pdr_warn` /
# `pdr_error` は `>&2` に出力（NFR 1.1 観測ログ規約と整合 / 既存ログ stderr/stdout 分離
# 契約を変更しない）。
pdr_log() {
  echo "[$(date '+%F %T')] [$REPO] pr-design-reviewer: $*"
}
pdr_warn() {
  echo "[$(date '+%F %T')] [$REPO] pr-design-reviewer: WARN: $*" >&2
}
pdr_error() {
  echo "[$(date '+%F %T')] [$REPO] pr-design-reviewer: ERROR: $*" >&2
}

# Reviewer / Pipeline 専用ロガー（既存 mq_log / pi_log と同形式）
# 他の processor ロガーと異なり `[$REPO]` prefix を持たない点は、idd-claude 本体定義を
# 温存したもの（ログ文言を 1 文字も変えない共通規約）。消費側は impl-pipeline.sh /
# per-task-loop.sh / debugger-gate.sh / stage-checkpoint.sh（いずれも本体より後に source される
# ため遅延束縛で解決 / 本モジュールが先頭 source のため定義は全 caller より前）。
rv_log() {
  echo "[$(date '+%F %T')] reviewer: $*"
}
rv_dev_log() {
  echo "[$(date '+%F %T')] developer: $*"
}

# core-utils 専用ロガー（Qwen 実行ラッパーが使う汎用ロガー）。
# env-loader の `el_` と同様、REPO 未設定の unit test 文脈でも安全に動くよう
# `${REPO:-?}` の防御形を用いる。
cu_log() {
  echo "[$(date '+%F %T')] [${REPO:-?}] core-utils: $*"
}
cu_warn() {
  echo "[$(date '+%F %T')] [${REPO:-?}] core-utils: WARN: $*" >&2
}
cu_error() {
  echo "[$(date '+%F %T')] [${REPO:-?}] core-utils: ERROR: $*" >&2
}

# ─── Qwen CLI Execution Wrapper（移植戦略 §3 の中核）───
#
# 全ステージ（Triage / Developer / Reviewer / Architect ...）はここを経由して qwen CLI を
# 起動する。CLI 呼び出し・出力形式・リトライ・exit code 分類を基盤層に閉じ込め、上位
# モジュールは `qwen_run_stage` を呼ぶだけにする（idd-claude が qa_run_claude_stage で
# 担っていた「Stage 実行 wrapper」責務の Qwen 版 / strategy.md §1-3, §3）。
#
# Qwen 適応の判断点:
#   - Claude CLI は max-turns 到達を stream-json の result イベント `.subtype ==
#     "error_max_turns"` で通知していたが、Qwen Code は exit code で通知する
#     （53=--max-session-turns 到達 / 55=budget 上限（--max-tool-calls / --max-wall-time）
#     到達 / 130=中断）。従って一次分類は
#     exit code で行う（strategy.md §4「exit code 53/55 によるエラー分類」）。
#   - 429/529 のレート制限リトライは `QWEN_CODE_UNATTENDED_RETRY=1` を環境にセットして
#     CLI 側に委譲する。idd-claude の in-stream 529 検出 / warn 付与
#     （claude_log_detect_529）は本ラッパーには持ち込まない（strategy.md §3）。
#   - stream-json（NDJSON）の意味解釈は `qwen_stream_*` 系ヘルパに分離し、result テキスト
#     抽出・エラー判定を担わせる（下記）。

# Qwen Code CLI の exit code を分類済みステータス文字列に写像する純粋関数。
#   0   → success        （正常終了）
#   53  → max-turns      （--max-session-turns 到達 / ターン上限）
#   55  → budget-exceeded（budget 上限到達。Qwen Code 公式の FatalBudgetExceededError は
#          --max-tool-calls / --max-wall-time 共用の exit code）
#   130 → interrupted    （SIGINT / Ctrl-C 相当の中断）
#   *   → error          （上記以外の異常終了）
# 引数: $1 = exit code（integer 相当。空 / 非数値は `error` 扱い）
# Stdout: 分類済みステータス文字列（上記のいずれか）
# Return: 0 always（純粋関数）
qwen_classify_exit_code() {
  local code="${1:-}"
  case "$code" in
    0)   printf 'success' ;;
    53)  printf 'max-turns' ;;
    55)  printf 'budget-exceeded' ;;
    130) printf 'interrupted' ;;
    *)   printf 'error' ;;
  esac
  return 0
}

# 1 ステージ分の qwen CLI 実行を行う中核ラッパー（strategy.md §3 契約）。
#
# 引数:
#   $1  = stage_label（ログ識別用の空白なし文字列。例: `Triage` / `PerTask-Impl-1.2`）
#   $2  = prompt（qwen -p に渡すプロンプト全文）
#   $3+ = 追加の qwen 引数（任意。--json-schema 等をステージ側から差し込む）
#
# 使用するグローバル / 環境変数（未設定時は既定にフォールバック）:
#   STAGE_MODEL      = 使用モデル（既定 qwen3-coder-plus）
#   STAGE_MAX_TURNS  = --max-session-turns（既定 50）
#   STAGE_WALL_TIME  = --max-wall-time（既定 15m）
#   QWEN_BIN         = 実行するバイナリ名（既定 qwen / テスト時に PATH 上の fake へ差し替え可）
#   LOG              = 設定時のみ stream-json 出力を tee で追記する（未設定なら素通し実行）
#
# 副作用:
#   - `QWEN_CODE_UNATTENDED_RETRY=1` を子プロセス env にセット（429/529 は CLI 側でリトライ）。
#   - LOG 設定時、qwen の stdout+stderr を `tee -a "$LOG"` で追記する（観測ログ）。
#   - cu_log で stage 開始 / 終了（rc + 分類 status）を 1 行ずつ記録する。
#
# 戻り値:
#   qwen CLI の raw exit code をそのまま返す（0 / 53 / 55 / 130 / その他）。呼び出し側は
#   戻り値または `qwen_classify_exit_code "$?"` で分類済みステータスを得て分岐する。
qwen_run_stage() {
  local stage_label="$1"
  local prompt="$2"
  shift 2

  local model="${STAGE_MODEL:-qwen3-coder-plus}"
  local max_turns="${STAGE_MAX_TURNS:-50}"
  local wall_time="${STAGE_WALL_TIME:-15m}"
  local qwen_bin="${QWEN_BIN:-qwen}"

  # 契約どおりの引数列を配列で組み立てる（シェル再展開を避けるため配列で保持 / NFR 2.3）。
  # ステージ固有の追加引数（$@）は末尾に連結する。
  local -a cmd=(
    "$qwen_bin"
    -p "$prompt"
    --approval-mode yolo
    --model "$model"
    --max-session-turns "$max_turns"
    --max-wall-time "$wall_time"
    --output-format stream-json
  )
  if [ "$#" -gt 0 ]; then
    cmd+=("$@")
  fi

  cu_log "qwen stage start label=$stage_label model=$model max-session-turns=$max_turns max-wall-time=$wall_time"

  # exit code を確実に取り出すため set +e/-e で囲う（idd-claude の qa_run_claude_stage と
  # 同一イディオム）。LOG 設定時は tee を挟むため PIPESTATUS[0] から qwen 本体の rc を取る。
  local rc=0
  if [ -n "${LOG:-}" ]; then
    set +e
    QWEN_CODE_UNATTENDED_RETRY=1 "${cmd[@]}" 2>&1 | tee -a "$LOG"
    local ps=("${PIPESTATUS[@]}")
    set -e
    rc="${ps[0]:-0}"
  else
    set +e
    QWEN_CODE_UNATTENDED_RETRY=1 "${cmd[@]}"
    rc=$?
    set -e
  fi

  local status
  status="$(qwen_classify_exit_code "$rc")"
  cu_log "qwen stage end label=$stage_label rc=$rc status=$status"
  return "$rc"
}

# ─── Quota-Aware Stage Routing（idd-claude #66 参照移植 / M6-2 再配線）───
#
# qwen_run_stage を quota-aware wrapper（quota-aware.sh の qa_run_qwen_stage）経由で起動する
# 薄いルーティングヘルパー。全ステージ（Triage / Developer / Reviewer / Debugger / PjM ...）は
# 直接 qwen_run_stage を呼ぶ代わりに本関数を経由することで、quota 枯渇（持続的 429）検出時に
# exit 99 sentinel を上位へ伝播できる。idd-claude が各 call site で qa_run_claude_stage を直呼び
# していた配線を、idd-qwen では「qwen_run_stage という抽象層 + テストドライバ非ロード互換」の
# 2 制約に合わせて本ヘルパーへ一本化した（配線パリティは維持 / 挙動同値）。
#
# ルーティング方針:
#   - quota-aware.sh が source 済み（qa_run_qwen_stage 定義あり）かつ QUOTA_AWARE_ENABLED=true:
#     qa_run_qwen_stage でラップし、quota 検出時に 99 を返す。内側 qwen_run_stage は
#     _qwen_run_stage_notee（`local LOG=""`）で tee を無効化し、stream を qa_run_qwen_stage 側の
#     tee + qa_detect_rate_limit へ一本化する（同一 $LOG への二重追記を防ぐ）。
#   - 未 source（一部テストドライバ）/ opt-out（QUOTA_AWARE_ENABLED=false）:
#     qwen_run_stage を直接呼び、本機能導入前と完全等価に振る舞う（NFR 2.1 / 既存挙動互換）。
#     この分岐が「既存 fake qwen 前提テストが通り続ける」ことの構造保証（gate）である。
#
# 引数:
#   $1  = stage_label（ログ識別用の空白なし文字列。qa 側 reset 永続化ログにも使う）
#   $2  = reset_file（quota 検出時に reset epoch を 1 行書き込む先。呼び出し側が cat して
#         qa_handle_quota_exceeded に渡す。opt-out / 非検出時は空のまま）
#   $3  = prompt（qwen -p に渡すプロンプト全文）
#   $4+ = 追加の qwen 引数（--json-schema 等）
# 使用する環境変数: qwen_run_stage と同一（STAGE_MODEL / STAGE_MAX_TURNS / STAGE_WALL_TIME /
#   QWEN_BIN / LOG）。呼び出し側の env prefix はそのまま内側 qwen_run_stage へ伝播する。
# 戻り値: qwen raw exit code（0 / 53 / 55 / 130 / ...）/ 99 = quota 検出（quota-aware 有効時のみ）
qwen_run_stage_quota_aware() {
  local _qrs_label="$1" _qrs_reset="$2" _qrs_prompt="$3"
  shift 3
  if [ "${QUOTA_AWARE_ENABLED:-true}" = "true" ] && declare -F qa_run_qwen_stage >/dev/null 2>&1; then
    qa_run_qwen_stage "$_qrs_label" "$_qrs_reset" -- \
      _qwen_run_stage_notee "$_qrs_label" "$_qrs_prompt" "$@"
  else
    qwen_run_stage "$_qrs_label" "$_qrs_prompt" "$@"
  fi
}

# qa_run_qwen_stage の内側で使う tee 抑止版 qwen_run_stage。`local LOG=""` で core の tee 経路を
# 無効化し、stream-json を stdout に流して qa_run_qwen_stage 側の `tee -a "$LOG"` +
# qa_detect_rate_limit へ渡す（同一 $LOG への二重追記を防ぐ）。bash の dynamic scope により
# 内側 qwen_run_stage は本 local LOG を参照する。opt-out 経路では本関数を経由しないため、
# qwen_run_stage の従来 tee がそのまま効く（既存挙動互換）。
_qwen_run_stage_notee() {
  local LOG=""
  qwen_run_stage "$@"
}

# ─── Qwen stream-json（NDJSON）パーサ ───
#
# Qwen Code（gemini-cli fork）が `--output-format stream-json` で出力する NDJSON を解釈する
# 純粋ヘルパ群。Claude CLI の stream-json パースロジック（idd-claude の
# tu_extract_last_result_json / reviewer_is_error_max_turns）を Qwen Code のイベント形式に
# 適応したもの。
#
# 想定する合成スキーマ（synthetic — 実 CLI 出力での再検証が必要 / strategy.md リスク表）:
#   {"type":"system","subtype":"init","model":"qwen3-coder-plus", ...}
#   {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"..."}]}}
#   {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use", ...}]}}
#   {"type":"user","message":{"role":"user","content":[{"type":"tool_result", ...}]}}
#   {"type":"result","subtype":"success","is_error":false,"result":"<最終応答>","num_turns":5, ...}
# エラー / 中断時の result イベント例:
#   {"type":"result","subtype":"error_max_turns","is_error":true,"result":"","num_turns":53}
#
# 全関数は解析失敗行を握り潰して継続する（`try fromjson catch empty`）。非 JSON 行・
# スキーマ違い行が混在しても stream 全体を停止させない（idd-claude と同じ resilience 設計）。

# NDJSON ログから最後の `type == "result"` イベント JSON（compact 1 行）を抽出する。
# 引数: $1 = NDJSON ファイルパス, $2 = 開始オフセット行数（省略時 0）
# Stdout: 最後の result イベント JSON（compact） / 該当なしは空
# Return: 0 always（ファイル不在 / 抽出失敗も空出力で継続）
qwen_stream_last_result_json() {
  local logfile="${1:-}"
  local offset="${2:-0}"
  [ -n "$logfile" ] && [ -f "$logfile" ] || return 0
  case "$offset" in
    ''|*[!0-9]*) offset=0 ;;
  esac
  {
    tail -n "+$((offset + 1))" "$logfile" 2>/dev/null \
      | jq -c -R 'try fromjson catch empty | select(type == "object" and .type? == "result")' 2>/dev/null \
      | tail -1
  } || true
  return 0
}

# NDJSON ログから最終応答テキストを抽出する。
#   1. 最後の result イベントの `.result`（無ければ `.response`）を優先採用。
#   2. result イベントが無い / テキスト空（例: 中断で result 未到達）の場合は、
#      全 `type == "assistant"` イベントの content 内 text パートを連結して fallback。
# 引数: $1 = NDJSON ファイルパス, $2 = 開始オフセット行数（省略時 0）
# Stdout: 最終応答テキスト / 該当なしは空
# Return: 0 always
qwen_stream_result_text() {
  local logfile="${1:-}"
  local offset="${2:-0}"
  [ -n "$logfile" ] && [ -f "$logfile" ] || return 0
  case "$offset" in
    ''|*[!0-9]*) offset=0 ;;
  esac

  local result_json text
  result_json="$(qwen_stream_last_result_json "$logfile" "$offset")"
  if [ -n "$result_json" ]; then
    text="$(printf '%s' "$result_json" | jq -r '.result // .response // empty' 2>/dev/null || true)"
    if [ -n "$text" ]; then
      printf '%s' "$text"
      return 0
    fi
  fi

  # fallback: assistant イベントの text パートを到着順に連結する。
  # `-R`（raw input）で 1 行ずつ文字列として受け取り、`try fromjson catch empty` で個別
  # parse する（非 JSON 行・スキーマ違い行を握り潰す）。`-j` で改行なし連結出力。
  {
    tail -n "+$((offset + 1))" "$logfile" 2>/dev/null \
      | jq -R -j '
          try fromjson catch empty
          | select(type == "object" and .type? == "assistant")
          | (.message.content // [])
          | if type == "array" then (map(select(.type? == "text") | .text) | add // "") else "" end
        ' 2>/dev/null
  } || true
  return 0
}

# NDJSON ログの最後の result イベントがエラー終了かを判定する。
#   - `.is_error == true`、または `.subtype` が `error` / `error_*`（例: error_max_turns）
#     のとき error とみなす。
# 引数: $1 = NDJSON ファイルパス, $2 = 開始オフセット行数（省略時 0）
# Return: 0 = エラー検出 / 1 = 非エラー（result 不在 / 抽出失敗も 1）
qwen_stream_is_error() {
  local logfile="${1:-}"
  local offset="${2:-0}"
  [ -n "$logfile" ] && [ -f "$logfile" ] || return 1
  local result_json is_err subtype
  result_json="$(qwen_stream_last_result_json "$logfile" "$offset")"
  [ -n "$result_json" ] || return 1
  is_err="$(printf '%s' "$result_json" | jq -r '.is_error // false' 2>/dev/null || echo false)"
  if [ "$is_err" = "true" ]; then
    return 0
  fi
  subtype="$(printf '%s' "$result_json" | jq -r '.subtype // empty' 2>/dev/null || true)"
  case "$subtype" in
    error|error_*) return 0 ;;
  esac
  return 1
}

# ─── Phase C: Worktree Manager ───
#
# Per-slot 永続 worktree を $WORKTREE_BASE_DIR/<repo-slug>/slot-N/ に配置し、
# slot 同士の作業ツリー干渉を物理隔離する（Req 3.5）。
#
# 設計判断:
#   - slot worktree は `git worktree add --detach` で detached HEAD として作成する
#     （Slot Runner が `git checkout -B <branch> $BASE_BRANCH` で新規 branch に
#     切り替える際、他 slot の worktree が同じ local branch を保持していても
#     ブロックされないため）
#   - `git worktree list --porcelain` で冪等性を担保
#   - 破損検出時は <slot-N>.broken-<ts> に退避してから再作成
#   - PARALLEL_SLOTS=1 のときは slot-2 以降の worktree を作らない（呼び出し元で gate）

# slot 番号から worktree ディレクトリの絶対パスを返す。
# 引数: $1 = slot 番号
# Req 3.1, 3.7
_worktree_path() {
  local n="$1"
  echo "$WORKTREE_BASE_DIR/$REPO_SLUG/slot-$n"
}

# 指定 path が現在の repo の git worktree として登録済みかを判定。
# 0 = 登録済み / 非ゼロ = 未登録
_worktree_is_registered() {
  local wt_path="$1"
  # `git worktree list --porcelain` は `worktree <abs_path>` 形式で各 worktree を返す
  git -C "$REPO_DIR" worktree list --porcelain 2>/dev/null \
    | grep -Fx "worktree $wt_path" >/dev/null 2>&1
}

# Per-slot worktree を冪等に確保する。
# 引数: $1 = slot 番号
# 戻り値: 0 = ok（worktree が存在し利用可能） / 1 = 失敗（呼び出し元で qwen-failed 化）
# 副作用: $WORKTREE_BASE_DIR/<slug>/slot-N/ を作成または再利用
#
# Req 3.1, 3.2, 3.3, 3.6, 3.7
_worktree_ensure() {
  local n="$1"
  local wt_path
  wt_path="$(_worktree_path "$n")"
  local parent_dir
  parent_dir="$(dirname "$wt_path")"

  if ! mkdir -p "$parent_dir" 2>/dev/null; then
    dispatcher_warn "slot-${n}: worktree 親ディレクトリ作成に失敗: $parent_dir"
    return 1
  fi

  # ケース A: 既に worktree として登録済み → 再利用（Req 3.3）
  if _worktree_is_registered "$wt_path"; then
    if [ -d "$wt_path/.git" ] || [ -f "$wt_path/.git" ]; then
      return 0
    fi
    # 登録は残っているが実体が壊れている → prune してから再作成
    dispatcher_warn "slot-${n}: worktree 登録あり実体欠損、prune して再作成: $wt_path"
    git -C "$REPO_DIR" worktree prune >/dev/null 2>&1 || true
  fi

  # ケース B: dir は存在するが worktree として登録されていない（未初期化 or 破損）
  if [ -e "$wt_path" ]; then
    local ts
    ts=$(date +%Y%m%d-%H%M%S)
    local broken="${wt_path}.broken-${ts}"
    dispatcher_warn "slot-${n}: 既存ディレクトリを退避して worktree を再作成: $wt_path -> $broken"
    if ! mv "$wt_path" "$broken" 2>/dev/null; then
      dispatcher_warn "slot-${n}: 既存ディレクトリの退避に失敗: $wt_path"
      return 1
    fi
    git -C "$REPO_DIR" worktree prune >/dev/null 2>&1 || true
  fi

  # ケース C: 新規作成（origin/$BASE_BRANCH から detached HEAD として）
  # detached にする理由: 各 slot が `git checkout -B <branch> $BASE_BRANCH` で新規
  # branch に切り替える際、別 slot worktree が同じ local branch を持っていても
  # 弾かれないため。
  if ! git -C "$REPO_DIR" worktree add --detach "$wt_path" "origin/${BASE_BRANCH}" >/dev/null 2>&1; then
    dispatcher_warn "slot-${n}: git worktree add に失敗: $wt_path"
    return 1
  fi
  dispatcher_log "slot-${n}: worktree 作成: $wt_path (detached @ origin/${BASE_BRANCH})"
  return 0
}

# Per-slot worktree を origin/$BASE_BRANCH の最新状態に強制リセットする
# （Issue 投入時に毎回呼ぶ）。
# 引数: $1 = worktree 絶対パス
# 戻り値: 0 = ok / 1 = 失敗
# 副作用: 当該 worktree が origin/$BASE_BRANCH の最新コミットに head=detached、
#   tracked / untracked / ignored すべて消去される
#
# root 所有 docker bind-mount 生成物（`frontend/node_modules/` / `frontend/.next/` 等）が
# 残った場合、`git clean -fdx` が EACCES で非 0 終了する。失敗理由が SLOT_LOG に残らず
# 無関係な次 Issue に `qwen-failed` が付く偽陽性を避けるため:
#   - 失敗時 stderr を SLOT_LOG（呼び出し元サブシェルが stderr→tee で SLOT_LOG に
#     合流させているため、stderr を素通しすれば自動的に SLOT_LOG に追記される）に残す
#   - `WORKTREE_DOCKER_CLEANUP_ENABLED=true` opt-in 時のみ docker 経路で root 所有
#     artifact を削除する escalation を追加
#   - docker 経路が使えない／失敗した場合は `git worktree remove --force` →
#     `git worktree add --detach` の fallback で worktree を作り直す
#   - 通常ケース（root 所有 artifact なし）は追加処理を起動しない
#
# Req 1.1, 1.2, 1.3, 1.4, 3.4, 5.1, 5.2, 5.3, 5.4
_worktree_reset() {
  local wt="$1"
  if [ ! -d "$wt" ]; then
    return 1
  fi
  # NOTE: ここで以前行っていた per-slot の
  #   `git -C "$wt" fetch origin --prune`
  # は削除した。複数 slot worktree は同一 $REPO_DIR の .git オブジェクト DB / refs を
  # 共有するため、PARALLEL_SLOTS>1 で複数 slot がほぼ同時に fetch すると
  # refs/remotes/origin/<branch>.lock / packed-refs.lock の取得競争が起き、
  # 競合に負けた側の fetch が非 0 終了する。set -euo pipefail 下では本関数が失敗扱いと
  # なり、無実の Issue に偽陽性の qwen-failed ラベルとエラーコメントが付いていた。
  # origin 参照の最新化は親プロセスがサイクル冒頭（本体の
  # `cd "$REPO_DIR"; git fetch origin --prune`）で 1 回だけ実行済みであり、slot worktree は
  # その origin/$BASE_BRANCH 参照を共有して読むため、per-slot fetch なしでも reset 起点は
  # 確保できる（親 fetch から slot 起動までの遅延による ref stale は許容範囲）。
  #
  # 1. detached HEAD を origin/$BASE_BRANCH に強制移動。
  #    stderr は SLOT_LOG に残すため `2>/dev/null` を外す（Req 1.1, 1.3）。
  #    成功時 git reset --hard は stderr に書かないため標準出力量は増えない（Req 1.4）。
  if ! git -C "$wt" reset --hard "origin/${BASE_BRANCH}" >/dev/null; then
    echo "[$(date '+%F %T')] worktree-reset: git reset --hard failed (wt=$wt)" >&2
    return 1
  fi
  # 2. untracked + ignored を消去（前回 Issue の build artifact / node_modules を残さない）。
  #    EACCES 起因の失敗を検出して escalated cleanup に分岐するため、stderr を tmp file に
  #    キャプチャしてから内容を SLOT_LOG（>&2 経由）にも転写する。
  local clean_stderr=""
  clean_stderr="$(mktemp -t worktree-reset-clean-XXXXXX.err 2>/dev/null || echo "")"
  local clean_rc=0
  if [ -n "$clean_stderr" ]; then
    git -C "$wt" clean -fdx >/dev/null 2>"$clean_stderr" || clean_rc=$?
  else
    # mktemp 失敗（極端な disk full 等）の保険: 直接 stderr 素通しに fallback。
    # この経路では EACCES 判定ができず、従来同様の挙動（失敗時 return 1）となる。
    git -C "$wt" clean -fdx >/dev/null || clean_rc=$?
  fi

  if [ "$clean_rc" -eq 0 ]; then
    # 成功パス: tmp file が空である前提（git clean は成功時 stderr に書かない）。
    # ただし fail-safe で tmp file が非空の場合は SLOT_LOG に転写しておく。
    if [ -n "$clean_stderr" ] && [ -s "$clean_stderr" ]; then
      cat "$clean_stderr" >&2 || true
    fi
    if [ -n "$clean_stderr" ]; then
      rm -f "$clean_stderr" 2>/dev/null || true
    fi
    return 0
  fi

  # 失敗パス: stderr を SLOT_LOG（>&2）に転写（Req 1.2, 1.3）。
  if [ -n "$clean_stderr" ] && [ -s "$clean_stderr" ]; then
    echo "[$(date '+%F %T')] worktree-reset: git clean -fdx failed (wt=$wt, rc=$clean_rc):" >&2
    cat "$clean_stderr" >&2 || true
  else
    echo "[$(date '+%F %T')] worktree-reset: git clean -fdx failed (wt=$wt, rc=$clean_rc, no stderr captured)" >&2
  fi

  # EACCES / permission 起因か判定（Req 3.1, 3.5）。
  # tmp file が無い／読めない場合は permission 失敗とは判定できないため従来どおり return 1。
  local is_perm_fail=0
  if [ -n "$clean_stderr" ] && [ -s "$clean_stderr" ]; then
    if grep -qE 'EACCES|[Pp]ermission denied|Operation not permitted' "$clean_stderr" 2>/dev/null; then
      is_perm_fail=1
    fi
  fi
  if [ -n "$clean_stderr" ]; then
    rm -f "$clean_stderr" 2>/dev/null || true
  fi

  if [ "$is_perm_fail" -ne 1 ]; then
    # permission 起因でなければ従来どおり非 0 終了（Req 3.5）。
    return 1
  fi

  echo "[$(date '+%F %T')] worktree-reset: permission-denied detected, starting escalated cleanup (wt=$wt)" >&2

  # 3. Docker 経路（opt-in / Req 2 / Req 3.2）。
  #    `WORKTREE_DOCKER_CLEANUP_ENABLED=true`（lowercase 完全一致のみ有効 / NFR 4.1）
  #    かつ docker コマンドが利用可能なときのみ起動。
  #    成功時は再度 reset を試みて、なお失敗なら worktree 再作成 fallback に進む。
  if [ "${WORKTREE_DOCKER_CLEANUP_ENABLED:-false}" = "true" ]; then
    if command -v docker >/dev/null 2>&1; then
      if _worktree_reset_docker_cleanup "$wt"; then
        # docker cleanup 成功 → 通常パスで再度 reset + clean を試行。
        # ここでの stderr も SLOT_LOG に流す（>/dev/null だけで stderr は素通し）。
        if git -C "$wt" reset --hard "origin/${BASE_BRANCH}" >/dev/null \
          && git -C "$wt" clean -fdx >/dev/null; then
          echo "[$(date '+%F %T')] worktree-reset: docker cleanup + retry reset 成功 (wt=$wt)" >&2
          return 0
        fi
        echo "[$(date '+%F %T')] worktree-reset: docker cleanup 後の reset/clean が再度失敗 (wt=$wt)" >&2
      else
        echo "[$(date '+%F %T')] worktree-reset: docker cleanup 試行が失敗 (wt=$wt)" >&2
      fi
    else
      echo "[$(date '+%F %T')] worktree-reset: WORKTREE_DOCKER_CLEANUP_ENABLED=true だが docker コマンド未検出、fallback へ (wt=$wt)" >&2
    fi
  else
    echo "[$(date '+%F %T')] worktree-reset: WORKTREE_DOCKER_CLEANUP_ENABLED=true 未宣言、docker 経路 skip して fallback へ (wt=$wt)" >&2
  fi

  # 4. worktree 再作成 fallback（Req 4）。
  if _worktree_reset_recreate "$wt"; then
    echo "[$(date '+%F %T')] worktree-reset: worktree 再作成 fallback で復旧 (wt=$wt)" >&2
    return 0
  fi
  echo "[$(date '+%F %T')] worktree-reset: ERROR: escalated cleanup 全経路が失敗 (wt=$wt) — _worktree_reset を非 0 終了" >&2
  return 1
}

# `WORKTREE_DOCKER_CLEANUP_ENABLED=true` の opt-in 時に呼ばれる docker 経路。
# 一時的な busybox / alpine コンテナを `--rm` で起動し、worktree 配下の root 所有
# artifact を削除する。
#
# 引数: $1 = worktree 絶対パス
# 戻り値: 0 = cleanup 成功 / 1 = 失敗（docker 起動失敗 / コンテナ rm 失敗）
# 副作用: docker pull が発生し得る（ローカルキャッシュに無い場合）。
#
# 設計判断:
#   - イメージは `busybox` をデフォルトとし、`WORKTREE_DOCKER_CLEANUP_IMAGE` で差し替え可
#     （airgap 環境 / 社内 registry 利用向け）。
#   - bind-mount で worktree の `.` を `/wt` に mount し、worktree の `.git` を巻き込まない
#     よう `.git` 自体は除外して `find /wt -mindepth 1 -maxdepth 1` 列挙で削る。
#   - host の uid/gid は与えない（コンテナは root として動かして root 所有 artifact を消す
#     ことが目的）。
#   - コンテナのネットワークは不要なので `--network=none` を付ける。
#
# Req 2.4, 3.2, 3.3
_worktree_reset_docker_cleanup() {
  local wt="$1"
  local image="${WORKTREE_DOCKER_CLEANUP_IMAGE:-busybox}"
  # `.git` ディレクトリ／ファイル（worktree の場合は file pointer）は **絶対に消さない**。
  # それ以外の最上位エントリを列挙してすべて rm -rf する。
  # `sh -c` のスクリプトは固定文字列で組み立て、worktree パスは bind-mount に閉じ込めて
  # シェル展開させない（NFR 2.3 / 安全性）。
  # stdout/stderr とも素通しして SLOT_LOG（呼び出し元サブシェルが tee）に流す。
  if ! docker run --rm --network=none \
    -v "$wt":/wt \
    "$image" \
    sh -c 'set -e; cd /wt && find . -mindepth 1 -maxdepth 1 ! -name ".git" -exec rm -rf {} +'; then
    return 1
  fi
  return 0
}

# Docker cleanup が利用不可／失敗したときの最終 fallback として、worktree を作り直す
# （Req 4）。
#
# 引数: $1 = worktree 絶対パス
# 戻り値: 0 = 再作成成功 / 1 = 失敗
# 副作用: `git worktree remove --force` で git 側登録解除 → 既存 dir を rm（root 所有
#   artifact が残っていれば rm も EACCES で失敗し得るが、その場合は明示的に return 1）
#   → `git worktree add --detach <wt> origin/$BASE_BRANCH` で再登録。
#
# Req 4.1, 4.2, 4.3, 4.4, 4.5
_worktree_reset_recreate() {
  local wt="$1"
  echo "[$(date '+%F %T')] worktree-reset: 再作成 fallback 開始 (wt=$wt)" >&2

  # git worktree remove --force（git 側の登録解除）。
  # 既存登録が無くても `git worktree prune` で吸収できるよう、失敗は warn 扱い。
  if ! git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1; then
    echo "[$(date '+%F %T')] worktree-reset: git worktree remove --force が失敗（既存未登録の可能性、prune で継続） (wt=$wt)" >&2
    git -C "$REPO_DIR" worktree prune >/dev/null 2>&1 || true
  fi

  # 残存 dir を rm -rf。root 所有 artifact が残っているとここも EACCES で失敗するため、
  # 失敗時は明示エラーで return 1（Req 4.4）。stderr は呼び出し元サブシェルが SLOT_LOG に
  # tee しているため素通しで OK。
  if [ -e "$wt" ]; then
    if ! rm -rf "$wt"; then
      echo "[$(date '+%F %T')] worktree-reset: ERROR: 既存 worktree dir の rm に失敗（root 所有残存の可能性） (wt=$wt)" >&2
      return 1
    fi
  fi

  # worktree を再登録（origin/$BASE_BRANCH から detached HEAD）。
  if ! git -C "$REPO_DIR" worktree add --detach "$wt" "origin/${BASE_BRANCH}" >/dev/null; then
    echo "[$(date '+%F %T')] worktree-reset: ERROR: git worktree add 再作成に失敗 (wt=$wt)" >&2
    return 1
  fi
  echo "[$(date '+%F %T')] worktree-reset: 再作成 fallback 完了 (wt=$wt, base=origin/${BASE_BRANCH})" >&2
  return 0
}

# worktree の最終 scaffolding 状態を run サマリへ記録する薄いヘルパ。
#
# `_worktree_inject_qwen` の各 return パス直前で呼び、worktree に
# `.qwen/agents` `.qwen/rules` の両 dir が実体として揃っているかを判定して
# `rs_set_scaffolding ok|missing` を記録する。注入元 `.qwen/` 不在 / cp 失敗の
# rm 後はどちらも両 dir 不在 → missing、tracked 運用 / cp 成功は実体を見て判定する。
#
# 引数:
#   $1 = 判定対象 worktree 絶対パス
# 戻り値: 常に 0（fail-open。記録失敗で _worktree_inject_qwen / _slot_run_issue を
#         倒さない / NFR 4.1）
# 副作用: rs_set_scaffolding による run サマリ用状態変数代入のみ（標準出力に何も足さない）
#
# Req 5.1, 5.2, 5.3, NFR 1.2, NFR 4.1
_worktree_record_scaffolding() {
  local wt="$1"
  # run-summary.sh 未 source の文脈でも注入処理を倒さない fail-open ガード（NFR 4.1）。
  command -v rs_set_scaffolding >/dev/null 2>&1 || return 0
  if [ -d "$wt/.qwen/agents" ] && [ -d "$wt/.qwen/rules" ]; then
    rs_set_scaffolding ok || true
  else
    rs_set_scaffolding missing || true
  fi
  return 0
}

# gitignore 運用 repo 向けに、worktree reset 直後の slot worktree へ
# REPO_DIR のローカル `.qwen/` を注入する。
#
# 背景:
#   `.qwen/` を gitignore して足場を public repo に出さない運用 repo では、
#   `.qwen/` が commit されないため _worktree_reset の `git reset --hard` +
#   `git clean -fdx` 後の worktree に `.qwen/agents` `.qwen/rules` が現れず、
#   agent がルール・定義を読めない degraded 状態になる。本関数は reset 完了後・
#   agent 起動前のタイミングで REPO_DIR（install.sh が `.qwen/` を最新化した
#   ローカルクローン）から worktree へ `.qwen/` をコピーして健全化する。
#
# 採用方式: auto-detect（worktree に `.qwen/` が無い場合のみ注入）。
#   - tracked 運用 repo は `.qwen/` が commit 済み → reset 後 worktree に必ず
#     存在 → 注入は走らず NO-OP（Req 2.1 / 2.3）。env gate を持たないが、
#     auto-detect により tracked 運用 repo の挙動は外形的に不変（Req 2.4）。
#   - これはローカルファイルコピーであり外部サービス呼び出しではないため、
#     opt-in gate は不要（QWEN.md「opt-in gate なしで新しい外部サービス
#     呼び出しを有効化」禁止事項の対象外）。
#
# 引数:
#   $1 = 注入元 REPO_DIR（_slot_run_issue で REPO_DIR が worktree へ上書きされる
#        前に捕捉した元の REPO_DIR）
#   $2 = 注入先 worktree 絶対パス
# 戻り値: 常に 0（fail-open。注入失敗で _slot_run_issue を倒さない / Req 3.2, 3.3）
# 副作用: 条件成立時に $2/.qwen を $1/.qwen の内容で作成する（commit はしない）
#
# Req 1.1, 1.2, 1.3, 1.4, 2.1, 2.2, 2.3, 2.4, 3.1, 3.2, 3.3, 4.1, 4.2, 4.3, 4.4, NFR 3.1
_worktree_inject_qwen() {
  local src_repo_dir="$1"
  local wt="$2"

  # NO-OP 条件 1（Req 2.1）: worktree に既に `.qwen/` がある = tracked 運用 repo。
  # 上書きせず即 return（auto-detect による既存挙動非変更 / 冪等性 Req 4.1 も担保）。
  if [ -e "$wt/.qwen" ]; then
    _worktree_record_scaffolding "$wt"
    return 0
  fi
  # NO-OP 条件 2（Req 2.2）: 注入元 REPO_DIR に `.qwen/` が無い → 何もしない。
  if [ ! -d "$src_repo_dir/.qwen" ]; then
    _worktree_record_scaffolding "$wt"
    return 0
  fi

  # `.qwen/` のみをコピーする（Req 4.2 / 4.4: 他 tracked / untracked ファイルや
  # `.github/scripts/idd-qwen-labels.sh` を巻き込まない）。
  # `cp -a` で mode / timestamps / symlink を保持（Req 4 / rsync は依存 CLI 保証外）。
  if cp -a "$src_repo_dir/.qwen" "$wt/" 2>/dev/null; then
    slot_log ".qwen を REPO_DIR から worktree へ注入 (src=$src_repo_dir/.qwen)"
    _worktree_record_scaffolding "$wt"
    return 0
  fi

  # fail-open（Req 3.1, 3.2, 3.3）: コピー失敗時は warn のみ出して継続する。
  # 中途半端にコピーされた `.qwen/` が残ると次回 auto-detect が NO-OP 化して
  # 不完全状態を温存しうるため、ベストエフォートで除去してから継続する。
  rm -rf "$wt/.qwen" 2>/dev/null || true
  slot_warn ".qwen の注入に失敗しました（継続します / src=$src_repo_dir/.qwen）"
  _worktree_record_scaffolding "$wt"
  return 0
}

# ─── Phase C: Slot Lock Manager ───
#
# Per-slot 非ブロッキング flock を提供する。slot 間のロックは別ファイルとし、
# ある slot の処理が他 slot の処理開始をブロックしない（Req 4.4）。
#
# fd 番号: 既存 LOCK_FILE が fd 200 を使うため、衝突回避で 210 + slot_number を使う。
# 従って bash の per-fd 上限以下になるよう、PARALLEL_SLOTS は事実上 ~ 数十程度を想定
# （QWEN.md には bash 4+ と記載済、bash の fd 上限は通常数百〜数千）。
#
# slot Worker はサブシェル `( ... ) &` で動くため、サブシェル終了で fd は自動解放され、
# 明示的な _slot_release 呼び出しは不要だが命名対称性のため定義する。

# slot 番号から lock file path を返す。
# 引数: $1 = slot 番号
# Req 4.1
_slot_lock_path() {
  local n="$1"
  echo "$SLOT_LOCK_DIR/${REPO_SLUG}-slot-${n}.lock"
}

# 指定 slot の per-slot 非ブロッキング flock を取得する（成功時 fd 210+N が open のまま残る）。
# 引数: $1 = slot 番号
# 戻り値: 0 = acquired / 1 = 既に他プロセスがロック中、または fd open 失敗
# 副作用: 成功時 fd (210+N) が open 状態（呼び出し側スコープで保持される）
#
# Req 4.2, 4.3, 4.4
_slot_acquire() {
  local n="$1"
  local lock_file
  lock_file="$(_slot_lock_path "$n")"
  # parent dir を冪等作成（SLOT_LOCK_DIR は通常 $HOME/.qwen-issue-watcher で既存）
  mkdir -p "$(dirname "$lock_file")" 2>/dev/null || return 1
  local fd=$((210 + n))
  # eval を使うのは bash 4.0 互換のため。入力 n は _parallel_validate_slots 通過済の
  # 正整数のみで、外部入力は流入しない（NFR 2.3 のシェル展開リスクなし）。
  # shellcheck disable=SC1083
  if ! eval "exec ${fd}>\"\$lock_file\"" 2>/dev/null; then
    return 1
  fi
  if ! flock -n "$fd" 2>/dev/null; then
    # 既に他プロセスがロック中。fd を閉じて return 1
    eval "exec ${fd}>&-" 2>/dev/null || true
    return 1
  fi
  return 0
}

# 指定 slot の per-slot lock を解放する。
# 引数: $1 = slot 番号
# 戻り値: 常に 0
# サブシェル終了で fd は自動解放されるため通常は呼ぶ必要なし。Dispatcher 側で
# claim 失敗時のロールバックに使う（Req 2.3: ラベル付与失敗で slot lock 解放）。
_slot_release() {
  local n="$1"
  local fd=$((210 + n))
  # shellcheck disable=SC1083
  eval "exec ${fd}>&-" 2>/dev/null || true
  return 0
}

# ─── Phase C: Hook Layer ───
#
# SLOT_INIT_HOOK 起動を担う薄い wrapper。
#
# 安全性（NFR 2.3 / Req 5.5）:
#   - SLOT_INIT_HOOK の値はシェル展開させない（eval / `bash -c` 不使用）
#   - 絶対パスをそのまま起動するのみ。引数文字列の空白分割を許容しない
#   - "/path/to/script.sh --flag" のような引数渡しはサポート外（README に明記、
#     ユーザーは wrapper script を書く）

# SLOT_INIT_HOOK を起動する。未設定なら no-op。
# 引数: $1 = slot 番号, $2 = worktree 絶対パス
# 戻り値: 0 = 起動成功 / 1 = 起動失敗（path 不在 / 非実行可能 / 非ゼロ exit）
# 副作用: hook 子プロセスの stdout / stderr は呼び出し元の標準出力 / エラー出力に流れる
#
# Req 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, NFR 2.3
_hook_invoke() {
  local n="$1"
  local wt="$2"
  if [ -z "${SLOT_INIT_HOOK:-}" ]; then
    return 0
  fi
  if [ ! -x "$SLOT_INIT_HOOK" ]; then
    echo "[$(date '+%F %T')] slot-${n}: ERROR: SLOT_INIT_HOOK が存在しないか実行可能ではありません: $SLOT_INIT_HOOK" >&2
    return 1
  fi

  # stderr を一時ファイルに捕捉して非ゼロ exit 時にログ転記する（Req 5.7）
  local stderr_tmp
  stderr_tmp="$(mktemp -t slot-init-hook-XXXXXX.err 2>/dev/null || echo "")"
  local rc=0

  # IDD_SLOT_NUMBER / IDD_SLOT_WORKTREE / PARALLEL_SLOTS / REPO / REPO_DIR を export
  # して子プロセスに引き継ぐ。直接 exec のみ（Req 5.5: shell 展開なし）。
  #
  # stderr 捕捉は同期リダイレクト `2>"$stderr_tmp"` で行う。非同期プロセス置換
  # `2> >(tee -a "$stderr_tmp" >&2)` は、フック終了直後の `tail -c 2000` 読み出しと
  # tee の flush の間にレースを生じ、失敗ログ末尾が欠落しうる。同期リダイレクトで
  # フック終了時に一時ファイルが確定したのち、Req 1.4 を満たすため
  # `cat "$stderr_tmp" >&2` で stderr を従来どおり運用者へ流す。
  if [ -n "$stderr_tmp" ]; then
    IDD_SLOT_NUMBER="$n" \
      IDD_SLOT_WORKTREE="$wt" \
      PARALLEL_SLOTS="$PARALLEL_SLOTS" \
      REPO="$REPO" \
      REPO_DIR="$REPO_DIR" \
      "$SLOT_INIT_HOOK" 2>"$stderr_tmp" || rc=$?
    # フック終了後（一時ファイル確定後）に同期で stderr へ転記する。
    # `set -euo pipefail` 下で cat 失敗が誤って _hook_invoke を致命化しないよう
    # `|| true` でガードする（Req 1.4: stderr 観測性維持 / NFR 3.1）。
    if [ -s "$stderr_tmp" ]; then
      cat "$stderr_tmp" >&2 || true
    fi
  else
    IDD_SLOT_NUMBER="$n" \
      IDD_SLOT_WORKTREE="$wt" \
      PARALLEL_SLOTS="$PARALLEL_SLOTS" \
      REPO="$REPO" \
      REPO_DIR="$REPO_DIR" \
      "$SLOT_INIT_HOOK" || rc=$?
  fi

  if [ "$rc" -ne 0 ]; then
    local tail_text=""
    if [ -n "$stderr_tmp" ] && [ -f "$stderr_tmp" ]; then
      tail_text="$(tail -c 2000 "$stderr_tmp" 2>/dev/null || true)"
    fi
    echo "[$(date '+%F %T')] slot-${n}: ERROR: SLOT_INIT_HOOK が exit code ${rc} で失敗しました: $SLOT_INIT_HOOK" >&2
    if [ -n "$tail_text" ]; then
      echo "[$(date '+%F %T')] slot-${n}: hook stderr (tail):" >&2
      echo "$tail_text" >&2
    fi
  fi

  if [ -n "$stderr_tmp" ]; then
    rm -f "$stderr_tmp" 2>/dev/null || true
  fi

  if [ "$rc" -ne 0 ]; then
    return 1
  fi
  return 0
}
