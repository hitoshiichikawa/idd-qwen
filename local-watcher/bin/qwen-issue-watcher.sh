#!/usr/bin/env bash
# =============================================================================
# idd-qwen local issue watcher
#
# GitHub Issue をポーリングし、auto-dev ラベルが付いた未処理 Issue を検出して
# Qwen Code でローカル実行する（idd-claude の issue-watcher.sh を Qwen 用に参照移植 /
# docs/porting/strategy.md §2 命名置換表 / §3 実行ラッパー契約）。
#
# 3 つのモードを状態機械で管理:
#   - design        : PM → Architect → PjM（設計 PR 作成、awaiting-design-review 付与）
#   - impl          : PM → Developer → PjM（小〜中規模、Architect 不要）
#   - impl-resume   : Developer → PjM（設計 PR が merge 済みで docs/specs/<N>-*/ が main に存在）
#
# ラベルによる状態遷移（Qwen 適応: claude-* → qwen-* / strategy.md §2）:
#   auto-dev  → qwen-claimed (Dispatcher claim) → Triage
#                            → (needs-decisions | awaiting-design-review | qwen-picked-up)
#                            → ready-for-review / qwen-failed
#
# 本体（このファイル）の構成（idd-claude #455 分割完了を踏襲）:
#   config source（watcher-config.sh）→ Config 由来 helper（本体残置 3 関数 / load-order pin）
#   → bootstrap（gtimeout fallback / 前提ツールチェック + qwen version 下限 / module loader /
#   guard hook 配線 / 起動 config log / --doctor dispatch / flock / repo 最新化）→ main loop
#   （各 processor の top-level 呼び出し）→ Phase C Dispatcher（slot 並列化の入口）。
#   processor / gate / pipeline ヘルパーの実体はすべて modules/*.sh 側にある。
#
# ─── M1-3 移植適応（idd-claude との差分。本 Issue #41 の明示スコープ）───
#   idd-claude の REQUIRED_MODULES は全 48 モジュールを「欠落＝停止」の必須として扱うが、
#   idd-qwen は段階移植中（M1〜M7）で大半のモジュールが未移植のため、次の 2 段構成に
#   適応する:
#     - REQUIRED（欠落で停止）: core_utils.sh / env-loader.sh（本体同階層の watcher-config.sh も
#       起動時に別途 [ -f ] チェックで必須化 / 現時点で移植済みの基盤層）
#     - OPTIONAL（存在すればロード・なければ当該 Phase を warn ログ付きで skip）: 残り 46 モジュール。
#   これにより、後続 Issue が modules/<name>.sh を追加 merge するだけで、対応する Phase が
#   自動的に有効化される（本体の再編集不要）。各 Phase 呼び出しは `_idd_run_processor` で
#   「モジュール未配置なら skip」に包む。Phase C Dispatcher は slot-worker.sh の存在を gate にする。
#   詳細な移植記録は本 PR の報告と各 skip ログ（`phase skip:` prefix）で観測可能。
#
# 配置先: ~/bin/qwen-issue-watcher.sh（同階層に watcher-config.sh と modules/*.sh を要配置）
# 依存  : gh / jq / qwen / flock / git / timeout（macOS は gtimeout フォールバック）
#         qwen はバージョン下限 v0.19+（判定不能・下限未満は WARN 続行 / 下記参照）
#
# セットアップ: 環境ごとの設定は同階層 watcher-config.sh を編集する。配置は install.sh
#   --local、起動登録は launchd (macOS) / cron (Linux)。README.md を参照。
# =============================================================================

set -euo pipefail

# cron / launchd は対話シェルの profile を読まないため PATH が最小限になり、
# ~/.local/bin や /usr/local/bin にインストールした qwen / gh が見つからない。
# 一般的なインストール先を先頭に足しておき、どの起動経路でも同じ挙動にする。
export PATH="$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Config（環境に合わせて書き換える）→ watcher-config.sh へ分離済み（idd-claude #460）
#
# set -euo pipefail 下・module loader / --doctor dispatch より前の本位置で source する。
# 配置先解決は $HOME 直書きせず BASH_SOURCE 基準にし、開発 repo 直実行（local-watcher/bin/）と
# インストール後（$HOME/bin/）の双方で同一ロジックが効くようにする。
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
IDD_CONFIG_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)/watcher-config.sh"
[ -f "$IDD_CONFIG_FILE" ] || { echo "Error: watcher-config.sh が見つかりません: $IDD_CONFIG_FILE" >&2; echo "  install.sh --local を再実行してください。" >&2; exit 1; }
# shellcheck source=/dev/null
. "$IDD_CONFIG_FILE"

# ─── Config ブロック由来の helper 関数（本体残置 / idd-claude #460）───
# 以下 3 関数（full_auto_enabled / extract_review_result_token / parse_review_result）は
# idd-claude #348 / #375 / #385 で Config ブロック近傍に「前出し」された純粋 helper。
# load-order 近接テスト（full_auto_enabled_load_order / pr_reviewer_parse_review_result_load_order）が
# 「定義行 < caller 行」を qwen-issue-watcher.sh 単一ファイル内で検証するため、config 分離後も
# 本体に残置する（watcher-config.sh のヘッダ「本体残置分」節が M1-3 での本体追加を予告済み）。
# config source より後・全 caller より前の本位置に置くことで従来と同じ load-order を保つ。
# これらは CLI 非依存（review-notes.md の RESULT トークン解釈）で Qwen 適応の対象外。
#
# Issue #348 / #375 相当: full-auto 系 processor の単一 kill switch 判定関数。
# 引数: なし / 戻り値: 0 = kill switch ON（full-auto 許可） / 1 = OFF（全 full-auto 抑止）
# `FULL_AUTO_ENABLED` env を `=true` 厳密一致で判定する。未設定 / 空 / typo はすべて OFF。
# 全 full-auto 系 processor の入口で AND 条件として参照される（消費側は modules/*.sh）。
# 本体残置理由（load-order）: 全 caller より前に定義される必要がある。末尾に置くと前方参照で
# `command not found` (rc=127) の silent no-op を招く。回帰は load-order テストが機械検証する。
full_auto_enabled() {
  case "${FULL_AUTO_ENABLED:-false}" in
    true) return 0 ;;
    *) return 1 ;;
  esac
}

# ─── extract_review_result_token <path> ───
#
# review-notes.md 全文を scan し、`RESULT: approve` または `RESULT: reject` トークンの
# **最後のマッチ**を採用して `approve` / `reject` を stdout に echo する（idd-claude #63）。
# 抽出ルール: 全文 scan / 装飾（バッククォート / bullet / blockquote / 引用符 / 空白）許容 /
# 同一行末尾プローズ許容 / 複数マッチはファイル順で最後を採用 / lowercase の approve|reject のみ /
# 後続が単語文字なら不採用（word boundary 相当）。
# 戻り値: 0 = マッチあり（stdout に approve/reject） / 1 = マッチなし（stdout 空、ファイル無含む）
# 本体残置理由（load-order）: parse_review_result の依存関数として同じく前出し配置する。
extract_review_result_token() {
  local path="$1"
  [ -f "$path" ] || return 1

  # `RESULT:` の後に空白 + approve|reject、直後が非単語文字（or 行末）の場合のみマッチ。
  # grep -oE で全マッチ抽出 → tail -1 で最後を採用。set -euo pipefail 下で grep no-match
  # (rc=1) を呑み込むため `|| true` を付与。
  local matches last
  matches=$(grep -oE 'RESULT:[[:space:]]+(approve|reject)([^[:alnum:]_]|$)' "$path" 2>/dev/null || true)
  [ -n "$matches" ] || return 1
  last=$(printf '%s\n' "$matches" | tail -n 1)

  case "$last" in
    *approve*) echo "approve"; return 0 ;;
    *reject*)  echo "reject";  return 0 ;;
  esac
  return 1
}

# ─── parse_review_result <path> ───
#
# review-notes.md から RESULT 行（最後に出現するもの）と Findings の Category / Target を
# 抽出する。RESULT 行抽出は extract_review_result_token に委譲し、装飾・インライン記述に耐性を持つ。
# stdout に TSV 1 行で出力: <result>\t<categories>\t<target_ids>
#   - result      ∈ {approve, reject}
#   - categories  = カンマ区切り（reject 時のみ。approve 時は空文字）
#   - target_ids  = カンマ区切り requirement ID または `boundary:<component>` 形式
# 戻り値: 0 = 抽出成功 / 2 = ファイル有だが RESULT 欠落・値不正 / 3 = ファイル不在
# 本体残置理由（load-order）: catch-up 経路（process_qwen_review_status_catchup / pr-reviewer.sh）が
# `declare -F parse_review_result` で存在確認するため、定義が call site より後だと safe-skip する。
parse_review_result() {
  local path="$1"
  if [ ! -f "$path" ]; then
    # ファイル不在は装飾起因 parse 失敗（rc=2）とは区別して rc=3 で返す。
    return 3
  fi

  local result
  if ! result=$(extract_review_result_token "$path"); then
    # ファイル存在下での RESULT 抽出失敗は装飾起因 parse 失敗として rc=2。
    return 2
  fi
  case "$result" in
    approve|reject) ;;
    *) return 2 ;;
  esac

  local categories=""
  local target_ids=""
  if [ "$result" = "reject" ]; then
    categories=$(grep -E '^[[:space:]]*-[[:space:]]+\*\*Category\*\*:' "$path" \
                   | sed -E 's/^[[:space:]]*-[[:space:]]+\*\*Category\*\*:[[:space:]]*//' \
                   | sed -E 's/[[:space:]]+$//' \
                   | paste -sd, - || true)
    target_ids=$(grep -E '^[[:space:]]*-[[:space:]]+\*\*Target\*\*:' "$path" \
                   | sed -E 's/^[[:space:]]*-[[:space:]]+\*\*Target\*\*:[[:space:]]*//' \
                   | sed -E 's/（.*$//' \
                   | sed -E 's/[[:space:]]+$//' \
                   | paste -sd, - || true)
  fi

  printf '%s\t%s\t%s\n' "$result" "$categories" "$target_ids"
  return 0
}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# gtimeout 透過フォールバック（macOS coreutils 互換 / idd-claude #168）
#
# macOS には GNU coreutils の `timeout` が標準搭載されておらず、`brew install coreutils`
# で導入しても通常 `gtimeout` という名前でインストールされる。`timeout` が PATH 上に
# 無く `gtimeout` がある環境では、`timeout` 呼び出しを `gtimeout` に解決するシェル関数を
# 定義する。`export -f` で `bash -c` 経由の子 bash にも継承させる。Linux など `timeout` が
# 存在する環境ではこの関数を定義しないため挙動は一切変わらない。Qwen 適応の対象外。
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
if ! command -v timeout >/dev/null 2>&1 && command -v gtimeout >/dev/null 2>&1; then
  # shellcheck disable=SC2317  # 関数本体は後続の `timeout ...` 呼び出しから実行される
  timeout() { gtimeout "$@"; }
  export -f timeout
fi

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# 前提ツールチェック（Qwen 適応: claude → qwen / strategy.md §2）
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# 依存バイナリ（gh / jq / qwen / git / flock）の存在を確認する。欠落は復旧手掛かりを添えて
# exit 1 で明示停止（silent fail を作らない）。idd-claude では `claude` だったバイナリを
# Qwen 版では `qwen` に置換する（本 Issue #41 の中核適応）。
for cmd in gh jq qwen git flock; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "Error: $cmd が見つかりません。PATH を確認してください。" >&2
    exit 1
  }
done

# timeout は gtimeout フォールバック込みで判定する。いずれも無い場合は macOS 向けの
# 解決手順を添えて明示エラーで停止する。
command -v timeout >/dev/null 2>&1 || {
  echo "Error: timeout コマンドが見つかりません。PATH を確認してください。" >&2
  echo "  macOS では 'brew install coreutils' で gtimeout を導入すると自動検出されます。" >&2
  exit 1
}

# ─── qwen バージョン下限チェック（v0.19+ / Qwen 適応・新規 / Issue #41）───
# idd-claude には CLI バージョンの下限チェックは無かった（Claude Code 側で暗黙管理）。
# Qwen Code は fork 元 gemini-cli の派生でバージョン間の互換差があり得るため、下限 v0.19+ を
# 起動時に確認する。ただし `qwen --version` の出力形式が未確定（strategy.md リスク表）のため、
# パースは寛容に行う:
#   - 出力から最初の `X.Y` / `X.Y.Z` 形式トークンを抽出して major.minor を比較する
#   - トークン抽出不能（判定不能）→ WARN に留めて続行（安全側 / パース失敗で watcher を止めない）
#   - 下限未満（明確に古い）→ WARN に留めて続行（format 不確実性を踏まえ M1 は起動を優先。
#     format 確定後に別 Issue で hard-fail 化を検討する）
# いずれのケースでも exit しないことで、format 差異による偽陽性が watcher の起動を阻害しない。
IDD_QWEN_MIN_MAJOR=0
IDD_QWEN_MIN_MINOR=19
# _idd_check_qwen_version — qwen のバージョン下限充足を判定して WARN を出す（常に return 0）。
# 副作用: 下限未満 / 判定不能のとき stderr に WARN 1 行を出す（続行）。
_idd_check_qwen_version() {
  local raw ver major minor rest
  raw="$(qwen --version 2>/dev/null || true)"
  # 最初の X.Y または X.Y.Z 形式のバージョントークンを抽出（"qwen 0.19.3" / "v0.19" 等に耐性）。
  ver="$(printf '%s\n' "$raw" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1 || true)"
  if [ -z "$ver" ]; then
    echo "[$(date '+%F %T')] WARN: qwen のバージョンを判定できませんでした（下限 v${IDD_QWEN_MIN_MAJOR}.${IDD_QWEN_MIN_MINOR}+ チェックを skip して続行）: '${raw:-<empty>}'" >&2
    return 0
  fi
  major="${ver%%.*}"
  rest="${ver#*.}"
  minor="${rest%%.*}"
  case "$major" in ''|*[!0-9]*) major=0 ;; esac
  case "$minor" in ''|*[!0-9]*) minor=0 ;; esac
  if [ "$major" -gt "$IDD_QWEN_MIN_MAJOR" ] || { [ "$major" -eq "$IDD_QWEN_MIN_MAJOR" ] && [ "$minor" -ge "$IDD_QWEN_MIN_MINOR" ]; }; then
    return 0
  fi
  echo "[$(date '+%F %T')] WARN: qwen のバージョン ${ver} は下限 v${IDD_QWEN_MIN_MAJOR}.${IDD_QWEN_MIN_MINOR}+ を満たしません（続行しますが更新を推奨）" >&2
  return 0
}
_idd_check_qwen_version

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# モジュール動的ロード基盤（idd-claude #177 Part 1 / M1-3 適応で 2 段構成に拡張）
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# 本体と同階層の modules/ からモジュールを source する。install.sh が
# local-watcher/bin/modules/ → $HOME/bin/modules/ に配置する。配置先解決は $HOME 直書きせず
# BASH_SOURCE 基準にし、開発 repo 直実行とインストール後の双方で同一ロジックが効くようにする。
#
# M1-3 適応（idd-claude との差分）:
#   idd-claude は全 48 モジュールを必須（欠落＝exit 1）としていたが、idd-qwen は段階移植中の
#   ため 2 段構成にする:
#     - REQUIRED（欠落＝exit 1）: 現時点で移植済みの基盤層のみ（core_utils / env-loader）
#     - OPTIONAL（存在すればロード / なければ当該 Phase を skip）: 残りの全モジュール
#   OPTIONAL の source 順は idd-claude の REQUIRED_MODULES と同一に保ち、将来モジュールが
#   揃った時点で load 順序が idd-claude と一致するようにする（前方参照は bash 遅延束縛で
#   呼び出し時に解決されるため機能的には順不同でも可）。
#   各モジュール source 後、`<mod>_init`（`.sh` 除去・`-`→`_` 置換 + `_init`）が定義されていれば
#   1 回呼び出す（現行モジュールは未定義のため no-op。将来の初期化フック用 / Issue #41 スコープ）。
IDD_MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)/modules"

# 移植済みで欠落＝停止の必須モジュール（load 順は idd-claude 先頭 2 件と一致）。
IDD_REQUIRED_MODULES=( "core_utils.sh" "env-loader.sh" )

# 未移植を含む OPTIONAL モジュール（存在すればロード・なければ Phase skip）。
# 並びは idd-claude の REQUIRED_MODULES（先頭 2 件を除く 46 件）を厳密に踏襲する。
IDD_OPTIONAL_MODULES=( \
  "quota-aware.sh" "merge-queue.sh" "auto-rebase.sh" "auto-merge.sh" "auto-merge-design.sh" \
  "auto-merge-disarm.sh" "path-overlap.sh" "promote-pipeline.sh" "pr-iteration-comments.sh" \
  "pr-iteration-state.sh" "pr-iteration-oos.sh" "pr-iteration-exec.sh" "pr-iteration.sh" \
  "pr-reviewer-exec.sh" "pr-reviewer-publish.sh" "pr-reviewer.sh" "adjudicator.sh" \
  "pr-design-reviewer.sh" "stage-a-verify.sh" "scaffolding-health.sh" "run-summary.sh" \
  "token-usage.sh" "security-review.sh" "guard-hook.sh" "context-map.sh" \
  "failed-recovery-attempt.sh" "failed-recovery-invoke.sh" "failed-recovery.sh" \
  "stale-pickup-reaper.sh" "needs-decisions-auto.sh" "dep-cycle-detect.sh" "slack-notify.sh" \
  "auto-merge-merged.sh" "design-review-release.sh" "tasks-count-gate.sh" "debugger-gate.sh" \
  "stage-checkpoint.sh" "per-task-loop-diffrange.sh" "per-task-loop-exec.sh" \
  "per-task-loop-prompt.sh" "per-task-loop.sh" "impl-pipeline-prompt.sh" "impl-pipeline-review.sh" \
  "impl-pipeline.sh" "dependency-resolver.sh" "slot-worker.sh" \
)

# ロード済みモジュール台帳（Phase dispatch の gate に使う）: basename -> "1"
declare -A IDD_MODULE_LOADED=()

# _idd_source_module <basename> — modules/<basename> を source し、`<mod>_init` があれば呼ぶ。
# 台帳 IDD_MODULE_LOADED に記録する。戻り値: 0 = ロード成功 / 1 = ファイル不在。
_idd_source_module() {
  local mod="$1"
  local mod_path="$IDD_MODULE_DIR/$mod"
  [ -f "$mod_path" ] || return 1
  # shellcheck source=/dev/null
  . "$mod_path"
  IDD_MODULE_LOADED["$mod"]=1
  # `<mod>_init` フック（未定義なら no-op / 将来のモジュール初期化用 / Issue #41 スコープ）。
  local init_fn="${mod%.sh}"
  init_fn="${init_fn//-/_}_init"
  if declare -F "$init_fn" >/dev/null 2>&1; then
    "$init_fn"
  fi
  return 0
}

# REQUIRED: 欠落は復旧手順を添えて exit 1 で安全停止（silent fail を作らない）。
for _idd_mod in "${IDD_REQUIRED_MODULES[@]}"; do
  if ! _idd_source_module "$_idd_mod"; then
    echo "Error: 必須モジュールが見つかりません: $IDD_MODULE_DIR/$_idd_mod" >&2
    echo "  install.sh --local を再実行して modules/ を配置してください。" >&2
    exit 1
  fi
done

# OPTIONAL: 存在すればロード、無ければ台帳に載せない（当該 Phase は main loop で skip）。
for _idd_mod in "${IDD_OPTIONAL_MODULES[@]}"; do
  _idd_source_module "$_idd_mod" || true
done
unset _idd_mod

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase dispatch ヘルパー（M1-3 適応: OPTIONAL モジュール未配置の Phase を skip）
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# _idd_run_processor <module-basename> <processor-fn> <warn-fn>
#   - モジュール未ロード → `phase skip:` の 1 行 warn を出して skip（後続 Issue の merge で有効化）
#   - モジュールロード済み → processor を実行。非 0 なら warn-fn（無ければ cu_warn）で
#     fail-continue 1 行 warn を出す（idd-claude の `process_X || xx_warn "..."` 契約と等価）。
# 常に return 0（main loop が 1 processor の失敗で停止しない / idd-claude と同じ fail-continue）。
_idd_run_processor() {
  local mod="$1" fn="$2" warnfn="$3"
  if [ -z "${IDD_MODULE_LOADED[$mod]:-}" ]; then
    cu_warn "phase skip: $fn（モジュール $mod 未配置 / 後続 Issue で有効化）"
    return 0
  fi
  if ! "$fn"; then
    if declare -F "$warnfn" >/dev/null 2>&1; then
      "$warnfn" "$fn が想定外のエラーで終了しました（後続処理は継続）"
    else
      cu_warn "$fn が想定外のエラーで終了しました（後続処理は継続）"
    fi
  fi
  return 0
}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# PreToolUse Guard Hook 配線（idd-claude #294 / Issue #56 で本体移植済み）
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# guard-hook.sh の関数（gh_is_enabled / gh_preflight / gh_inject_settings / gh_build_args）を
# 呼ぶ。opt-in 時は preflight ゲート通過後、guard hooks を user-scope settings
# （~/.qwen/settings.json）の `"hooks"` キーへ冪等マージ注入する。
# Qwen 適応（Issue #56）: Qwen Code には `claude --settings <file>` 相当の CLI フラグが存在
#   しないため、CLI 引数（CLAUDE_HOOK_ARGS）での注入は行わず settings ファイルマージで注入
#   する。CLAUDE_HOOK_ARGS は gh_build_args により opt-in / opt-out いずれでも空配列となり、
#   下流 qwen 起動 callsite には不正な --settings を渡さない（空展開）。
# 注: 変数名 CLAUDE_HOOK_ARGS / IDD_CLAUDE_HOOKS_* は idd-claude パリティで温存
#   （Issue #56 リネーム判断: 据置。CLAUDE_HOOK_ARGS は本体 + 8 モジュール + 3 driver が
#   同名参照するため一貫リネームは M6-4 スコープ外 + 21 driver 回帰リスク）。
# guard-hook.sh 未ロード時（OPTIONAL 不在の隔離テスト等）は配線を skip し空配列だけ定義する。
# shellcheck disable=SC2034  # 下流 qwen 起動箇所が展開する
CLAUDE_HOOK_ARGS=()
if [ -n "${IDD_MODULE_LOADED[guard-hook.sh]:-}" ]; then
  if gh_is_enabled; then
    gh_preflight || exit $?
    export IDD_HOOK_BASE_BRANCH="$BASE_BRANCH"
    # Qwen 適応: guard hooks を user-scope settings の "hooks" キーへ注入（移植戦略 §2 /
    # Issue #56）。注入失敗は fail-open（WARN のみ・watcher は継続）。注入先は env で override 可。
    gh_inject_settings "${IDD_QWEN_USER_SETTINGS:-$HOME/.qwen/settings.json}" \
      || gh_warn "guard hooks の settings 注入に失敗（guard 未適用のまま継続）"
  fi
  gh_build_args
else
  cu_warn "phase skip: guard hook 配線（モジュール guard-hook.sh 未配置）"
fi

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# プロンプトテンプレート存在チェック（消費モジュールがロード済みのときのみ必須化）
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# M1-3 適応: idd-claude は Triage テンプレートを無条件必須（欠落＝exit 1）にしていたが、
# 消費側の slot-worker.sh（Triage 起動元）が未移植のうちは template も未配置のため、
# 「消費モジュールがロード済みのときのみ template を必須化」に緩める。これにより
# M1 時点でも watcher が起動でき、モジュールが揃った将来は idd-claude と同じ必須チェックに戻る。
if [ -n "${IDD_MODULE_LOADED[slot-worker.sh]:-}" ]; then
  [ -f "$TRIAGE_TEMPLATE" ] || {
    echo "Error: Triage テンプレートが見つかりません: $TRIAGE_TEMPLATE" >&2
    exit 1
  }
fi

# PR Iteration テンプレート（pr-iteration.sh ロード済み + 有効化時のみ必須）。
if [ -n "${IDD_MODULE_LOADED[pr-iteration.sh]:-}" ] \
   && [ "$PR_ITERATION_ENABLED" = "true" ] && [ ! -f "$ITERATION_TEMPLATE" ]; then
  echo "Error: Iteration テンプレートが見つかりません: $ITERATION_TEMPLATE" >&2
  echo "  install.sh --local 再実行で配置されます。" >&2
  exit 1
fi

# 設計 PR Iteration テンプレート（pr-iteration.sh ロード済み + design 有効化時のみ必須）。
if [ -n "${IDD_MODULE_LOADED[pr-iteration.sh]:-}" ] \
   && [ "$PR_ITERATION_ENABLED" = "true" ] \
   && [ "$PR_ITERATION_DESIGN_ENABLED" = "true" ] \
   && [ ! -f "$ITERATION_TEMPLATE_DESIGN" ]; then
  echo "Error: 設計 PR 用 Iteration テンプレートが見つかりません: $ITERATION_TEMPLATE_DESIGN" >&2
  echo "  install.sh --local 再実行で配置されます。" >&2
  exit 1
fi

# Auto Rebase テンプレート（auto-rebase.sh ロード済み + AUTO_REBASE_MODE!=off のみ必須）。
if [ -n "${IDD_MODULE_LOADED[auto-rebase.sh]:-}" ] \
   && [ "$AUTO_REBASE_MODE" != "off" ] && [ ! -f "$AUTO_REBASE_TEMPLATE" ]; then
  echo "Error: Auto Rebase テンプレートが見つかりません: $AUTO_REBASE_TEMPLATE" >&2
  echo "  install.sh --local 再実行で配置されます。" >&2
  exit 1
fi

mkdir -p "$LOG_DIR"

# 解決済みの起動 config を 1 行で log 出力（運用者が `grep '<token>='` で各 gate の現在状態を
# 事後判別できるようにする / idd-claude と同一トークン集合。値は watcher-config.sh の解決値）。
_idd_sn_resolved="off"
if [ "${SLACK_NOTIFY_ENABLED:-false}" = "true" ]; then
  _idd_sn_resolved="on"
fi
echo "[$(date '+%F %T')] base-branch=${BASE_BRANCH} merge-queue-base=${MERGE_QUEUE_BASE_BRANCH} auto-rebase=${AUTO_REBASE_MODE} auto-rebase-semantic=${AUTO_REBASE_SEMANTIC} auto-merge=${AUTO_MERGE_ENABLED} auto-merge-design=${AUTO_MERGE_DESIGN_ENABLED} full-auto=${FULL_AUTO_ENABLED} needs-decisions-mode=${NEEDS_DECISIONS_MODE} slack-notify=${_idd_sn_resolved} pr-reviewer-adjudicator=${PR_REVIEWER_ADJUDICATOR_ENABLED} design-reviewer=${DESIGN_REVIEWER_ENABLED} oos-enabled=${PR_ITERATION_OOS_ENABLED}"
unset _idd_sn_resolved

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# doctor サブコマンド dispatch（idd-claude #238 / Decision 2）
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# `qwen-issue-watcher.sh --doctor` は full watcher サイクルを回さず read-only で装備状態を点検し
# レポートして終了する。module source 完了後・flock 取得の前に置く（稼働中 watcher が flock を
# 握っていても doctor は即実行できる / doctor は多重起動防止の対象外）。
#
# M1-3 適応: 本来の統合レポート `sh_doctor_run`（scaffolding-health.sh / M2-5）が未移植のため:
#   - sh_doctor_run が定義済み（モジュールロード済み）→ それを呼ぶ（idd-claude と等価）
#   - 未定義 → 本体内蔵の最小 doctor（依存バイナリ / qwen version / モジュールロード状況を
#     read-only でレポート）を出して exit 0。scaffolding-health.sh 移植後は自動で本来の
#     統合レポートに切り替わる。

# _idd_builtin_doctor — scaffolding-health.sh 未移植時の最小 doctor（read-only）。
# 依存バイナリ / qwen version / モジュールロード状況を集約レポートする。常に exit 0 相当。
# 注: case dispatch より前に定義しておく（bash 遅延束縛だが --doctor 実行時に既定義である必要）。
_idd_builtin_doctor() {
  echo "=== qwen-issue-watcher doctor (builtin / scaffolding-health.sh 未移植) ==="
  echo "repo=${REPO} repo-dir=${REPO_DIR} base-branch=${BASE_BRANCH}"
  echo "--- 依存バイナリ ---"
  local c
  for c in gh jq qwen git flock timeout; do
    if command -v "$c" >/dev/null 2>&1; then
      echo "  ok      $c"
    else
      echo "  MISSING $c"
    fi
  done
  echo "--- qwen version（下限 v${IDD_QWEN_MIN_MAJOR}.${IDD_QWEN_MIN_MINOR}+）---"
  local raw ver
  raw="$(qwen --version 2>/dev/null || true)"
  ver="$(printf '%s\n' "$raw" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1 || true)"
  echo "  raw='${raw:-<empty>}' parsed='${ver:-<unparsed>}'"
  echo "--- モジュールロード状況（loaded / missing）---"
  local m
  for m in "${IDD_REQUIRED_MODULES[@]}"; do
    echo "  required $m: $([ -n "${IDD_MODULE_LOADED[$m]:-}" ] && echo loaded || echo MISSING)"
  done
  for m in "${IDD_OPTIONAL_MODULES[@]}"; do
    echo "  optional $m: $([ -n "${IDD_MODULE_LOADED[$m]:-}" ] && echo loaded || echo not-ported)"
  done
  return 0
}

case "${1:-}" in
  --doctor)
    if declare -F sh_doctor_run >/dev/null 2>&1; then
      sh_doctor_run
      exit $?
    fi
    _idd_builtin_doctor
    exit $?
    ;;
esac

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# 多重起動防止
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
exec 200>"$LOCK_FILE"
flock -n 200 || {
  echo "[$(date '+%F %T')] 他のインスタンスが実行中のためスキップ"
  # flock skip path-overlap 可視化フック（idd-claude #243）。PATH_OVERLAP_CHECK=true かつ
  # path-overlap.sh ロード済みのときのみ実行。off/未設定/不正値/未移植では一切呼ばない。
  if [ "${PATH_OVERLAP_CHECK:-off}" = "true" ] \
     && [ -n "${IDD_MODULE_LOADED[path-overlap.sh]:-}" ] \
     && declare -F po_run_flock_skip_visibility >/dev/null 2>&1; then
    po_run_flock_skip_visibility || true   # 失敗でも exit 0 を維持
  fi
  exit 0   # exit code 不変
}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# リポジトリを最新化
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
cd "$REPO_DIR"
git fetch origin --prune

# working tree が dirty なまま `git checkout $BASE_BRANCH` に進むと git 純正 stderr が
# repo 識別子なしで cron.log に流れ、複数リポ運用時に silent failure を grep で検知できない。
# `git status --porcelain` で先読みし、dirty なら 4 行を `watcher:` prefix で 1 イベント連続
# 出力し、processor ステージを開始せず exit 非 0 で抜ける（可視化のみ。auto-recover は別 Issue）。
_dirty_status=$(git status --porcelain 2>/dev/null || true)
if [ -n "$_dirty_status" ]; then
  _current_branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")
  _dirty_files=$(printf '%s\n' "$_dirty_status" | wc -l | tr -d ' ')
  _head_sha=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")
  echo "[$(date '+%F %T')] watcher: [$REPO] dirty working tree blocks BASE_BRANCH checkout" >&2
  echo "[$(date '+%F %T')] watcher: [$REPO]   current_branch=${_current_branch}" >&2
  echo "[$(date '+%F %T')] watcher: [$REPO]   dirty_files=${_dirty_files}" >&2
  echo "[$(date '+%F %T')] watcher: [$REPO]   head=${_head_sha}" >&2
  echo "[$(date '+%F %T')] watcher: [$REPO]   action=escalate" >&2
  exit 1
fi
unset _dirty_status

git checkout "$BASE_BRANCH"
git pull --ff-only origin "$BASE_BRANCH"

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# メインループ: Processor / Gate 実行順序（idd-claude と同一順序）
#
# 各 processor / gate / pipeline ヘルパーの実体は modules/*.sh 側にある。本体には top-level
# 呼び出しのみが残る。M1-3 では各呼び出しを `_idd_run_processor <module> <fn> <warn-fn>` に
# 包み、モジュール未配置なら当該 Phase を skip する（後続 Issue の merge で自動有効化）。
# 呼び出し順序は idd-claude issue-watcher.sh と厳密に一致させる（下表の順序）。
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Quota Resume Processor を全 Processor の先頭で実行する。
_idd_run_processor "quota-aware.sh"          process_quota_resume                       qa_warn

# Phase A 本体ループの直前に Re-check Processor を 1 回起動。
_idd_run_processor "merge-queue.sh"          process_merge_queue_recheck                mqr_warn

# ピックアップ済み Issue の処理ループに入る前に 1 回だけ起動。
_idd_run_processor "merge-queue.sh"          process_merge_queue                        mq_warn

# Phase D: Auto Rebase Processor（Re-check → Phase A 本体の直後に直列配置）。
_idd_run_processor "auto-rebase.sh"          process_auto_rebase                        ar_warn

# Auto-Merge Processor（実装 PR に GitHub ネイティブ auto-merge を arm / Phase D 直後）。
_idd_run_processor "auto-merge.sh"           process_auto_merge                         am_warn

# Design Auto-Merge Processor（設計 PR に auto-merge を arm / #352 直後・Promote 前）。
_idd_run_processor "auto-merge-design.sh"    process_auto_merge_design                  amd_warn

# Auto-Merge Disarm Processor（terminal ラベル遷移で native auto-merge を取り消す / arm 源の直後）。
_idd_run_processor "auto-merge-disarm.sh"    process_auto_merge_disarm                  amx_warn

# Auto-Merge Merged Notify Processor（arm 済み PR の実 merge 完了を観測して Slack 通知）。
_idd_run_processor "auto-merge-merged.sh"    process_auto_merge_merged                  amm_warn

# Phase A 直後に Promote Pipeline Processor を 1 回起動。
_idd_run_processor "promote-pipeline.sh"     process_promote_pipeline                   pp_warn

# PR Reviewer Processor を PR Iteration の直前に実行（needs-iteration を同一 flock で引き継ぐ）。
_idd_run_processor "pr-reviewer.sh"          process_pr_reviewer                        pr_warn

# qwen-review Catch-up Processor を PR Reviewer の直後に実行（PR 作成前に WARN skip した分を
# open PR scan で読み直して publish する catch-up 経路 / idd-claude では claude-review）。
_idd_run_processor "pr-reviewer.sh"          process_qwen_review_status_catchup         pr_warn

# Merge Gate Visibility Processor を catch-up の直後に実行（qwen-review が required だが未 publish の
# 停滞 PR を可視化）。
_idd_run_processor "pr-reviewer.sh"          process_qwen_review_merge_gate_visibility  pr_warn

# Design PR Reviewer Processor（設計 PR 専用の独立レビュアを起動 / impl 経路が一巡してから）。
_idd_run_processor "pr-design-reviewer.sh"   process_pr_design_reviewer                 pdr_warn

# Security Review Processor を PR Reviewer の直後・PR Iteration の直前に実行（advisory 固定）。
_idd_run_processor "security-review.sh"      process_security_review                    sec_warn

# Phase A 直後に PR Iteration Processor を実行（同一 flock 内で直列実行）。
_idd_run_processor "pr-iteration.sh"         process_pr_iteration                       pi_warn

# Failed Recovery Processor を PR Iteration の直後・Design Review Release の直前に実行。
_idd_run_processor "failed-recovery.sh"      process_failed_recovery                    fr_warn

# Stale Pickup Reaper を Failed Recovery の直後・Design Review Release の直前に実行。
_idd_run_processor "stale-pickup-reaper.sh"  process_stale_pickup_reaper                sr_warn

# Design Review Release Processor を Issue 処理ループの直前に実行。
_idd_run_processor "design-review-release.sh" process_design_review_release             drr_warn

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase C: Dispatcher
#
# 1 サイクル中に 1 度起動される。Issue 候補をローカルキューに pop し、空き slot を探索して
# claim（qwen-claimed ラベル付与）してから Slot Runner をバックグラウンド起動する。サイクル
# 終端で `wait` により全 Worker 完了を待ち合わせる。
#
# M1-3 適応: 本 Dispatcher が依存する _slot_run_issue / check_existing_impl_pr /
# check_open_design_pr / dispatcher_log / dispatcher_warn / _parallel_validate_slots は
# slot-worker.sh（M2-1 で移植予定）が提供し、po_* / dr_unblock_sweep も未移植モジュールに属する。
# そのため Dispatcher 関数は本体に inline 定義（idd-claude パリティ）しつつ、実行（trap 設定 +
# _dispatcher_run 呼び出し）は slot-worker.sh のロードを gate にする。未ロード時は Phase C を
# skip する（後続 Issue M2-1 の merge で自動有効化）。
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Dispatcher が抱える slot_n -> PID マッピング（bash associative array, 4.0+）。
declare -A _DISPATCHER_SLOT_PIDS

# Dispatcher のシグナル捕捉（SIGINT / SIGTERM）。fork 済み slot worker（サブシェル）が孤立して
# `.broken-*` worktree が蓄積するのを防ぐ。再入ガード _DISPATCHER_SIGNAL_HANDLED で 1 回に制限。
_DISPATCHER_SIGNAL_HANDLED=0
# shellcheck disable=SC2317  # trap 経由で間接呼び出しされるため到達不能に見えるが正しく実行される
_dispatcher_on_signal() {
  local sig="$1"
  if [ "$_DISPATCHER_SIGNAL_HANDLED" -ne 0 ]; then
    return 0
  fi
  _DISPATCHER_SIGNAL_HANDLED=1
  dispatcher_warn "シグナル ${sig} を受信。fork 済み slot worker を終了し worktree prune を実行します"

  local n pid
  for n in "${!_DISPATCHER_SLOT_PIDS[@]}"; do
    pid="${_DISPATCHER_SLOT_PIDS[$n]}"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  wait 2>/dev/null || true

  git -C "$REPO_DIR" worktree prune >/dev/null 2>&1 || true

  local rc=143
  case "$sig" in
    INT) rc=130 ;;
    TERM) rc=143 ;;
  esac
  exit "$rc"
}

# 完了した子プロセスを slot_pid map から prune する（`kill -0 <pid>` 失敗＝slot 解放）。
# shellcheck disable=SC2317  # Phase C（slot-worker.sh ロード時）からのみ呼ばれる
_dispatcher_reap_finished_slots() {
  local n pid
  for n in "${!_DISPATCHER_SLOT_PIDS[@]}"; do
    pid="${_DISPATCHER_SLOT_PIDS[$n]}"
    if [ -z "$pid" ]; then
      unset '_DISPATCHER_SLOT_PIDS['"$n"']'
      continue
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null || true
      unset '_DISPATCHER_SLOT_PIDS['"$n"']'
      dispatcher_log "slot-${n}: completed (pid=$pid)"
    fi
  done
}

# 空き slot を探す（reap → 1..PARALLEL_SLOTS で _slot_acquire）。
# 戻り値: 0 = 取得成功（slot 番号を stdout に echo） / 1 = 全 slot busy
# shellcheck disable=SC2317  # Phase C（slot-worker.sh ロード時）からのみ呼ばれる
_dispatcher_find_free_slot() {
  _dispatcher_reap_finished_slots
  local n
  for ((n=1; n<=PARALLEL_SLOTS; n++)); do
    if [ -n "${_DISPATCHER_SLOT_PIDS[$n]:-}" ]; then
      continue
    fi
    if _slot_acquire "$n"; then
      echo "$n"
      return 0
    fi
  done
  return 1
}

# 1 サイクル分の Dispatcher を実行する。
# 戻り値: 0 = 正常完了（個々の Worker の成否は Issue ラベル経由で表現）/ 非ゼロ = 致命的失敗
# shellcheck disable=SC2317  # Phase C（slot-worker.sh ロード時）からのみ呼ばれる
_dispatcher_run() {
  # PARALLEL_SLOTS 検証 → 不正なら ERROR ログ + exit 1
  if ! _parallel_validate_slots; then
    return 1
  fi

  # Dependency Auto-Unblock Sweep をメイン候補クエリより前段で 1 回実行（DEP_AUTO_UNBLOCK_ENABLED=true
  # のときのみ起動 / fail-open）。dependency-resolver.sh 未ロード時は関数不在のため declare -F で skip。
  if declare -F dr_unblock_sweep >/dev/null 2>&1; then
    dr_unblock_sweep || true
  fi

  # Issue 取得クエリ（フィルタ・limit 5）。PR 専用ラベル needs-iteration 等を除外する。
  local search_filter="-label:\"$LABEL_NEEDS_DECISIONS\" -label:\"$LABEL_AWAITING_DESIGN\" -label:\"$LABEL_CLAIMED\" -label:\"$LABEL_PICKED\" -label:\"$LABEL_READY\" -label:\"$LABEL_FAILED\" -label:\"$LABEL_NEEDS_ITERATION\" -label:\"$LABEL_NEEDS_QUOTA_WAIT\" -label:\"$LABEL_STAGED_FOR_RELEASE\" -label:\"$LABEL_BLOCKED\""
  local DISPATCH_LIMIT=5

  local hotfix_issues all_issues
  # (1) hotfix ティア: created-asc で取得（最も古い hotfix を limit 切り出しで失わない）
  hotfix_issues=$(gh issue list \
    --repo "$REPO" \
    --label "$LABEL_TRIGGER" \
    --label "$LABEL_HOTFIX" \
    --state open \
    --search "$search_filter sort:created-asc" \
    --json number,title,body,url,labels \
    --limit "$DISPATCH_LIMIT")
  # (2) 全候補（hotfix / 非 hotfix 混在）: created-asc で取得（最も古い Issue を失わない）
  all_issues=$(gh issue list \
    --repo "$REPO" \
    --label "$LABEL_TRIGGER" \
    --state open \
    --search "$search_filter sort:created-asc" \
    --json number,title,body,url,labels \
    --limit "$DISPATCH_LIMIT")

  # 両クエリ結果を結合し、hotfix ティア優先 + 各ティア内 Issue 番号昇順で安定ソート、
  # number で dedup して先頭 $DISPATCH_LIMIT 件に切り詰める。
  local issues
  issues=$(jq -c -n \
    --argjson limit "$DISPATCH_LIMIT" \
    --arg hotfix "$LABEL_HOTFIX" \
    --slurpfile hf <(printf '%s' "$hotfix_issues") \
    --slurpfile al <(printf '%s' "$all_issues") '
    ([ $hf[0][]?, $al[0][]? ])
    | map(. + { _is_hotfix: ((.labels // []) | map(.name) | index($hotfix) != null) })
    | unique_by(.number)
    | sort_by([ (if ._is_hotfix then 0 else 1 end), .number ])
    | .[0:$limit]
    | map(del(._is_hotfix))
  ')

  local count
  count=$(echo "$issues" | jq 'length')
  if [ "$count" -eq 0 ]; then
    echo "[$(date '+%F %T')] 処理対象の Issue なし"
    return 0
  fi

  # サイクル開始ログ（処理対象件数 + 利用可能 slot 数）
  dispatcher_log "対象 Issue ${count} 件 / 利用可能 slot ${PARALLEL_SLOTS} 件"

  # PARALLEL_SLOTS=1 のときも従来と同じ（prefix なし）件数 echo を出す（既存 grep 監視の互換）。
  if [ "$PARALLEL_SLOTS" -eq 1 ]; then
    echo "[$(date '+%F %T')] $count 件の Issue を処理します"
  fi

  # Issue キューを 1 件ずつ pop して slot に投入
  local issue
  while IFS= read -r issue; do
    [ -z "$issue" ] && continue
    local issue_number
    issue_number=$(echo "$issue" | jq -r '.number')

    # ── Pre-Claim Filter ──: claim 直前に linked impl PR を確認し OPEN/MERGED があれば skip。
    if ! check_existing_impl_pr "$issue_number"; then
      continue
    fi

    # ── Open Design PR Guard ──: 対応する design PR の OPEN が存在すれば skip（二重防御）。
    if ! check_open_design_pr "$issue_number"; then
      continue
    fi

    # ── Phase E: Path Overlap Gate ──: PATH_OVERLAP_CHECK=true のときのみ有効（off で早期 return）。
    local labels_json
    labels_json=$(echo "$issue" | jq -c '.labels')
    if ! po_check_dispatch_gate "$issue_number" "$labels_json"; then
      continue
    fi

    # ── 空き slot 探索（busy なら 1 件完了するまで待機）──
    local slot=""
    while true; do
      if slot=$(_dispatcher_find_free_slot); then
        break
      fi
      if [ "${#_DISPATCHER_SLOT_PIDS[@]}" -eq 0 ]; then
        dispatcher_warn "全 slot がロック中（_slot_acquire いずれも失敗）。Issue #${issue_number} は次サイクルへ持ち越し"
        slot=""
        break
      fi
      wait -n 2>/dev/null || true
      _dispatcher_reap_finished_slots
    done

    if [ -z "$slot" ]; then
      # 候補が全 gate を通過したが空き slot を確保できず当該サイクルの dispatch を見送った。
      po_check_busy_wait "$issue_number" "空き slot 不足（先行 Issue 処理中 / 別インスタンス稼働）" || true
      continue
    fi

    # 空き slot 確保見込み → 多忙サイクル待ちの連続見送り tick state をリセット。
    if [ "${PATH_OVERLAP_CHECK:-off}" = "true" ]; then
      po_busy_wait_reset "$issue_number"
    fi

    # ── claim（qwen-claimed ラベル付与）──
    if ! gh issue edit "$issue_number" --repo "$REPO" --add-label "$LABEL_CLAIMED" >/dev/null 2>&1; then
      dispatcher_warn "Issue #${issue_number}: ${LABEL_CLAIMED} ラベル付与に失敗、slot-${slot} を解放して次 Issue へ"
      _slot_release "$slot"
      continue
    fi

    # 投入時刻ログ
    dispatcher_log "dispatched #${issue_number} -> slot-${slot}"

    # ── Slot Runner をバックグラウンド起動 ── サブシェル `( ... ) &` で fork。
    ( _slot_run_issue "$slot" "$issue" ) &
    local pid=$!
    _DISPATCHER_SLOT_PIDS[$slot]=$pid

    # 親 Dispatcher 側の fd を解放（subshell が lock を保持 → claim atomicity の構造的保証）。
    _slot_release "$slot"
  done <<< "$(echo "$issues" | jq -c '.[]')"

  # サイクル終端で全 Worker を待ち合わせる（各 Worker 内で qwen-failed 化等は完結済）。
  if [ "${#_DISPATCHER_SLOT_PIDS[@]}" -gt 0 ]; then
    dispatcher_log "全 Worker 完了を待機中 (${#_DISPATCHER_SLOT_PIDS[@]} 件 in flight)"
    wait
    _dispatcher_reap_finished_slots
  fi

  dispatcher_log "サイクル完了"
  return 0
}

# Phase C 実行 gate: slot-worker.sh がロード済みのときのみ Dispatcher を起動する。
# 未ロード時は skip（trap も張らない / 後続 Issue M2-1 の merge で自動有効化）。
if [ -n "${IDD_MODULE_LOADED[slot-worker.sh]:-}" ]; then
  trap '_dispatcher_on_signal INT' INT
  trap '_dispatcher_on_signal TERM' TERM

  _dispatcher_run
  DISPATCHER_RC=$?
  if [ "$DISPATCHER_RC" -ne 0 ]; then
    # PARALLEL_SLOTS 不正値などで _dispatcher_run が non-zero を返した場合はサイクル中断。
    exit "$DISPATCHER_RC"
  fi
else
  cu_warn "phase skip: Phase C Dispatcher（モジュール slot-worker.sh 未配置 / 後続 Issue M2-1 で有効化）"
fi

echo "[$(date '+%F %T')] 完了"
exit 0
