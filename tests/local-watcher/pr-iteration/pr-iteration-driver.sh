#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# pr-iteration-driver.sh — pr-iteration ファミリ 5 モジュールの plain bash driver（M4-1）
#
#   対象モジュール:
#     - modules/pr-iteration.sh          : orchestrator（候補取得 / kind / round driver / finalize）
#     - modules/pr-iteration-comments.sh : 一般コメント収集 + filter chain
#     - modules/pr-iteration-state.sh    : hidden marker read/write + outcome / streak
#     - modules/pr-iteration-oos.sh      : out-of-scope 還流 / 検出 / 内容ベース no-progress
#     - modules/pr-iteration-exec.sh     : prompt 構築 / escalation / quota 検出 / auto-commit
#
#   検証観点（Issue #49 受入基準）:
#     1. needs-iteration 検出 → コメント収集 → 1 round → ready-for-review（実装 PR）の系
#     2. 設計 PR → awaiting-design-review の系（DESIGN_ENABLED opt-in 分岐含む）
#     3. no-progress 連続 → qwen-failed 打ち切り（marker streak 永続化 + escalation コメント）
#     4. out-of-scope 指摘の還流（OOS_ENABLED 分岐 / Developer marker / 内容ベース早期打ち切り）
#     5. ambiguous branch skip（impl/design 両 pattern 合致）
#     6. Qwen 適応の配線（qwen_run_stage 契約 / exit 53 = max-turns 分類 / idd-qwen: marker）
#
#   実装方針（既存 design-pr-flow-driver.sh 等 14 driver の踏襲）:
#     - 実 qwen / gh API を叩かないよう PATH shadowing（fake qwen / fake gh）を使う。
#       fake qwen は QWEN_PI_MODE（commit / dirty / oos / fail / noop）で 1 round の
#       Developer 挙動を再現し、stream-json result イベントを emit する。
#       fake gh は全呼び出しを $GH_CALL_LOG に記録し、fixture JSON を返す（--jq も honor）。
#     - pi_run_iteration / process_pr_iteration は実ローカル git（bare origin +
#       qwen/issue-7-{impl,design}-foo ブランチ）で offline に検証する。
#
#   配置: tests/local-watcher/pr-iteration/pr-iteration-driver.sh
#   依存: bash 4+, git, jq, timeout, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN_SRC="$_REPO_ROOT/local-watcher/bin"
_CORE_UTILS_SRC="$_BIN_SRC/modules/core_utils.sh"
_PI_COMMENTS_SRC="$_BIN_SRC/modules/pr-iteration-comments.sh"
_PI_STATE_SRC="$_BIN_SRC/modules/pr-iteration-state.sh"
_PI_OOS_SRC="$_BIN_SRC/modules/pr-iteration-oos.sh"
_PI_EXEC_SRC="$_BIN_SRC/modules/pr-iteration-exec.sh"
_PI_ORCH_SRC="$_BIN_SRC/modules/pr-iteration.sh"

for f in "$_CORE_UTILS_SRC" "$_PI_COMMENTS_SRC" "$_PI_STATE_SRC" "$_PI_OOS_SRC" "$_PI_EXEC_SRC" "$_PI_ORCH_SRC" \
         "$_BIN_SRC/iteration-prompt.tmpl" "$_BIN_SRC/iteration-prompt-design.tmpl"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-pr-iteration-XXXXXX)"
cleanup() { rm -rf "$_TMP_ROOT"; }
trap cleanup EXIT
mkdir -p "$_TMP_ROOT/logs"

_pass=0
_fail=0
_failed=()
_ok()  { _pass=$((_pass + 1)); printf '  ok   %s\n' "$1"; }
_bad() { _fail=$((_fail + 1)); _failed+=("$1"); printf '  FAIL %s\n' "$1"; }

_assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then _ok "$label"; else
    _bad "$label"; printf '    expected: %q  actual: %q\n' "$expected" "$actual" >&2; fi
}
_assert_file_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then _ok "$label"; else
    _bad "$label"; printf '    expected file %s to contain: %q\n' "$file" "$needle" >&2
    [ -f "$file" ] && sed 's/^/      /' "$file" | head -40 >&2; fi
}
_assert_file_not_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then
    _bad "$label"; printf '    expected file %s NOT to contain: %q\n' "$file" "$needle" >&2
  else _ok "$label"; fi
}

# ─── fake CLI 群（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"

# fake qwen: qwen_run_stage 経由の 1 round Developer 実行を再現する。
#   - 全呼び出しを $QWEN_CALL_LOG に記録（qwen_run_stage 契約の検証用）
#   - QWEN_PI_MODE=commit → CWD（head branch checkout 済み）にファイル追加 + 通常 commit
#                           （Developer 自身の commit+push 経路の HEAD 前進を再現）
#   - QWEN_PI_MODE=dirty  → untracked ファイルを残して終了（post-round auto-commit 経路）
#   - QWEN_PI_MODE=oos    → `OUT-OF-SCOPE: design` 行を出力（Developer 構造化マーカー）
#   - QWEN_PI_MODE=fail   → exit $QWEN_PI_FAIL_RC（既定 1。53=max-turns 分類の再現用）
#   - それ以外（noop）    → 何もしない（reply-only 相当 / no-progress 経路）
cat > "$_FAKE_BIN/qwen" <<'FAKE_QWEN'
#!/usr/bin/env bash
set -u
if [ -n "${QWEN_CALL_LOG:-}" ]; then
  { printf 'qwen'; for a in "$@"; do printf ' %q' "$a"; done; printf '\n'; } >> "$QWEN_CALL_LOG"
fi
mode="${QWEN_PI_MODE:-noop}"
case "$mode" in
  commit)
    echo "iteration fix" >> iteration-fix.txt
    git add -A >/dev/null 2>&1
    git -c commit.gpgsign=false commit -qm "fix: address review comments" >/dev/null 2>&1
    ;;
  dirty)
    echo "partial output" >> partial-output.txt
    ;;
  oos)
    echo "OUT-OF-SCOPE: design"
    ;;
  fail)
    echo "qwen boom" >&2
    exit "${QWEN_PI_FAIL_RC:-1}"
    ;;
  noop|*) : ;;
esac
jq -c -n '{type:"result",subtype:"success",is_error:false,result:"done",num_turns:3}'
exit 0
FAKE_QWEN
chmod +x "$_FAKE_BIN/qwen"

# fake gh: 全呼び出しを $GH_CALL_LOG に記録し、subcommand / API path ごとに fixture を返す。
# --jq を honor。pr edit / pr comment は log-only（本文含め "$*" 全体が log に残る）。
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"; fi
args=("$@")
jqexpr=""; jsonval=""
for ((i=0;i<${#args[@]};i++)); do
  [ "${args[$i]}" = "--jq" ]   && jqexpr="${args[$((i+1))]:-}"
  [ "${args[$i]}" = "--json" ] && jsonval="${args[$((i+1))]:-}"
done
_emit() { # $1 = json text
  if [ -n "$jqexpr" ]; then printf '%s' "$1" | jq -r "$jqexpr" 2>/dev/null || true
  else printf '%s' "$1"; fi
}
_readf() { if [ -n "${1:-}" ] && [ -f "${1:-}" ]; then cat "$1"; else printf '%s' "$2"; fi; }
case "${1:-}" in
  pr)
    case "${2:-}" in
      list) _emit "$(_readf "${GH_PR_LIST_FILE:-}" '[]')" ;;
      view)
        case "$jsonval" in
          *body*)
            if [ -n "${GH_PR_BODY_FILE:-}" ] && [ -f "${GH_PR_BODY_FILE:-}" ]; then
              _emit "$(jq -c -n --rawfile b "$GH_PR_BODY_FILE" '{body:$b}')"
            else
              _emit '{"body":""}'
            fi ;;
          *title*) _emit '{"title":"Fix foo"}' ;;
          *)       _emit '{}' ;;
        esac ;;
      edit|comment) : ;;  # log-only
    esac ;;
  api)
    path="${2:-}"
    case "$path" in
      */pulls/*/reviews/*/comments) _emit "$(_readf "${GH_API_REVIEW_COMMENTS_FILE:-}" '[]')" ;;
      */pulls/*/reviews)            _emit "$(_readf "${GH_API_REVIEWS_FILE:-}" '[]')" ;;
      */issues/*/comments)          _emit "$(_readf "${GH_API_ISSUE_COMMENTS_FILE:-}" '[]')" ;;
      *)                            _emit '[]' ;;
    esac ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

export PATH="$_FAKE_BIN:$PATH"

# 現在のサブシェルに core_utils + pr-iteration family を loader 順（sub → orchestrator）で
# source する共通ヘルパ。
_src() {
  REPO="${REPO:-o/r}"
  # shellcheck source=/dev/null
  . "$_CORE_UTILS_SRC"
  # shellcheck source=/dev/null
  . "$_PI_COMMENTS_SRC"
  # shellcheck source=/dev/null
  . "$_PI_STATE_SRC"
  # shellcheck source=/dev/null
  . "$_PI_OOS_SRC"
  # shellcheck source=/dev/null
  . "$_PI_EXEC_SRC"
  # shellcheck source=/dev/null
  . "$_PI_ORCH_SRC"
}

# e2e 用の共通 config env（watcher-config.sh の解決値相当）。module 側は同一シェルで参照する
# ため export 不要。fake 側（gh / qwen）が読む GH_* / QWEN_* は呼び出し箇所で env-prefix 渡し。
# NOTE: 変数は source 済み module の関数が遅延束縛で参照するため、shellcheck からは未使用に
# 見える（SC2034 false-positive）。関数単位で抑止する。
# shellcheck disable=SC2034
_pi_common() {
  REPO="o/r"
  BASE_BRANCH="main"
  PR_ITERATION_ENABLED="true"
  PR_ITERATION_GIT_TIMEOUT=60
  PR_ITERATION_HEAD_PATTERN='^qwen/issue-[0-9]+-impl-'
  PR_ITERATION_DESIGN_HEAD_PATTERN='^qwen/issue-[0-9]+-design-'
  PR_ITERATION_DESIGN_ENABLED="true"
  PR_ITERATION_MAX_ROUNDS=3
  PR_ITERATION_MAX_ROUNDS_LEGACY_SET="false"
  PR_ITERATION_MAX_ROUNDS_IMPL=""
  PR_ITERATION_MAX_ROUNDS_DESIGN=""
  PR_ITERATION_NO_PROGRESS_LIMIT=3
  PR_ITERATION_MAX_PRS=3
  PR_ITERATION_DEV_MODEL="qwen-iter-model"
  PR_ITERATION_MAX_TURNS=42
  PR_ITERATION_WALL_TIME="7m"
  PR_ITERATION_OOS_ENABLED="false"
  PR_ITERATION_OOS_ROUTE="needs-decisions"
  PR_ITERATION_OOS_NO_PROGRESS_LIMIT=2
  PR_REVIEWER_ADJUDICATOR_ENABLED="false"
  LABEL_NEEDS_ITERATION="needs-iteration"
  LABEL_FAILED="qwen-failed"
  LABEL_NEEDS_REBASE="needs-rebase"
  LABEL_READY="ready-for-review"
  LABEL_AWAITING_DESIGN="awaiting-design-review"
  LABEL_NEEDS_DECISIONS="needs-decisions"
  ITERATION_TEMPLATE="$_BIN_SRC/iteration-prompt.tmpl"
  ITERATION_TEMPLATE_DESIGN="$_BIN_SRC/iteration-prompt-design.tmpl"
  PI_GENERAL_MAX_COMMENTS=50
  LOG_DIR="$_TMP_ROOT/logs"
}

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 1: 純粋関数（kind / rounds / outcome / streak / marker read / fingerprint） ==="
# ═════════════════════════════════════════════════════════════════════════════

_kind() { # $1=head_ref $2=design_enabled [$3=impl_pattern]
  ( _src; PR_ITERATION_HEAD_PATTERN="${3:-^qwen/issue-[0-9]+-impl-}" \
    PR_ITERATION_DESIGN_HEAD_PATTERN='^qwen/issue-[0-9]+-design-' \
    PR_ITERATION_DESIGN_ENABLED="$2" pi_classify_pr_kind "$1" )
}
_assert_eq "pi_classify_pr_kind: impl branch → impl"                 "impl"      "$(_kind qwen/issue-7-impl-foo true)"
_assert_eq "pi_classify_pr_kind: design branch + enabled → design"   "design"    "$(_kind qwen/issue-7-design-foo true)"
_assert_eq "pi_classify_pr_kind: design branch + disabled → none"    "none"      "$(_kind qwen/issue-7-design-foo false)"
_assert_eq "pi_classify_pr_kind: 両 pattern 合致 → ambiguous"        "ambiguous" "$(_kind qwen/issue-7-design-foo true '^qwen/issue-[0-9]+-')"
_assert_eq "pi_classify_pr_kind: 規約外 branch → none"               "none"      "$(_kind feature/foo true)"
_assert_eq "pi_classify_pr_kind: claude/ prefix（旧規約）→ none"     "none"      "$(_kind claude/issue-7-impl-foo true)"

_rounds() { # $1=kind, env overrides via $2(impl) $3(design) $4(legacy_set) $5(legacy_val)
  ( _src; PR_ITERATION_MAX_ROUNDS_IMPL="${2:-}" PR_ITERATION_MAX_ROUNDS_DESIGN="${3:-}" \
    PR_ITERATION_MAX_ROUNDS_LEGACY_SET="${4:-false}" PR_ITERATION_MAX_ROUNDS="${5:-3}" \
    pi_resolve_max_rounds "$1" )
}
_assert_eq "pi_resolve_max_rounds: impl 既定 → 3"                    "3" "$(_rounds impl)"
_assert_eq "pi_resolve_max_rounds: design 既定 → 0（無制限）"        "0" "$(_rounds design)"
_assert_eq "pi_resolve_max_rounds: kind 固有 env 優先（impl=5）"     "5" "$(_rounds impl 5)"
_assert_eq "pi_resolve_max_rounds: kind 固有 env 優先（design=2）"   "2" "$(_rounds design '' 2)"
_assert_eq "pi_resolve_max_rounds: legacy 明示設定は design にも適用" "4" "$(_rounds design '' '' true 4)"
rc=0; ( _src; pi_resolve_max_rounds bogus ) >/dev/null 2>&1 || rc=$?
_assert_eq "pi_resolve_max_rounds: 未知 kind → rc1"                  "1" "$rc"

_assert_eq "pi_classify_round_outcome: commit あり → success"        "success"     "$( ( _src; pi_classify_round_outcome true 0 3 ) )"
_assert_eq "pi_classify_round_outcome: streak>=limit → escalate"     "escalate"    "$( ( _src; pi_classify_round_outcome false 3 3 ) )"
_assert_eq "pi_classify_round_outcome: streak<limit → no-progress"   "no-progress" "$( ( _src; pi_classify_round_outcome false 1 3 ) )"
_assert_eq "pi_classify_round_outcome: 不正入力 → no-progress（安全側）" "no-progress" "$( ( _src; pi_classify_round_outcome maybe x y ) )"

_assert_eq "pi_round_commit_pushed: SHA 変化 → true"                 "true"  "$( ( _src; pi_round_commit_pushed aaa bbb ) )"
_assert_eq "pi_round_commit_pushed: SHA 同一 → false"                "false" "$( ( _src; pi_round_commit_pushed aaa aaa ) )"
_assert_eq "pi_round_commit_pushed: SHA 欠落 → false（安全側）"      "false" "$( ( _src; pi_round_commit_pushed '' bbb ) )"

_assert_eq "pi_next_no_progress_streak: 進捗あり → 0 リセット"       "0" "$( ( _src; pi_next_no_progress_streak true 2 ) )"
_assert_eq "pi_next_no_progress_streak: 進捗なし → +1"               "3" "$( ( _src; pi_next_no_progress_streak false 2 ) )"
_assert_eq "pi_next_no_progress_streak: prev 非数値 → 1"             "1" "$( ( _src; pi_next_no_progress_streak false garbage ) )"

_assert_eq "pi_next_oos_no_progress_streak: fingerprint 同一 → +1"   "2" "$( ( _src; pi_next_oos_no_progress_streak abc abc 1 ) )"
_assert_eq "pi_next_oos_no_progress_streak: fingerprint 変化 → 0"    "0" "$( ( _src; pi_next_oos_no_progress_streak abc def 1 ) )"
_assert_eq "pi_next_oos_no_progress_streak: prev 空 → 0（初回安全側）" "0" "$( ( _src; pi_next_oos_no_progress_streak '' abc 1 ) )"

# pi_oos_fingerprint: 同一内容 → 同一 / 内容変化 → 変化 / 順序非依存
_fp_a='{"decisions":[{"verdict":"out-of-scope","severity":"major","file":"a.ts","message":"m1"},{"verdict":"out-of-scope","severity":"minor","file":"b.ts","message":"m2"}]}'
_fp_a_rev='{"decisions":[{"verdict":"out-of-scope","severity":"minor","file":"b.ts","message":"m2"},{"verdict":"out-of-scope","severity":"major","file":"a.ts","message":"m1"}]}'
_fp_b='{"decisions":[{"verdict":"out-of-scope","severity":"major","file":"a.ts","message":"CHANGED"}]}'
fp1="$( ( _src; pi_oos_fingerprint "$_fp_a" ) )"
fp2="$( ( _src; pi_oos_fingerprint "$_fp_a" ) )"
fp3="$( ( _src; pi_oos_fingerprint "$_fp_a_rev" ) )"
fp4="$( ( _src; pi_oos_fingerprint "$_fp_b" ) )"
_assert_eq "pi_oos_fingerprint: 同一入力 → 安定"          "$fp1" "$fp2"
_assert_eq "pi_oos_fingerprint: 順序非依存"                "$fp1" "$fp3"
if [ "$fp1" != "$fp4" ]; then _ok "pi_oos_fingerprint: 内容変化 → fingerprint 変化"; else
  _bad "pi_oos_fingerprint: 内容変化 → fingerprint 変化"; fi

# marker read 系（idd-qwen: prefix の marker を読む）
_MARKER_BODY='PR 本文です。

<!-- idd-qwen:pr-iteration round=2 last-run=2026-01-02T03:04:05Z no-progress-streak=1 oos-no-progress-streak=1 oos-fingerprint=deadbeef01 -->'
_assert_eq "pi_read_no_progress_streak: marker あり → 1"     "1"  "$( ( _src; pi_read_no_progress_streak "$_MARKER_BODY" ) )"
_assert_eq "pi_read_no_progress_streak: marker なし → 0"     "0"  "$( ( _src; pi_read_no_progress_streak 'plain body' ) )"
_assert_eq "pi_read_last_run: marker あり → TS"              "2026-01-02T03:04:05Z" "$( ( _src; pi_read_last_run "$_MARKER_BODY" ) )"
_assert_eq "pi_read_last_run: marker なし → 空"              ""   "$( ( _src; pi_read_last_run 'plain body' ) )"
_assert_eq "pi_read_oos_no_progress_streak: marker あり → 1" "1"  "$( ( _src; pi_read_oos_no_progress_streak "$_MARKER_BODY" ) )"
_assert_eq "pi_read_oos_fingerprint: marker あり → 値"       "deadbeef01" "$( ( _src; pi_read_oos_fingerprint "$_MARKER_BODY" ) )"
# 旧 idd-claude marker は読まない（命名置換の確認）
_CLAUDE_BODY='<!-- idd-claude:pr-iteration round=9 last-run=2026-01-01T00:00:00Z no-progress-streak=9 -->'
_assert_eq "pi_read_no_progress_streak: idd-claude marker は非対象 → 0" "0" "$( ( _src; pi_read_no_progress_streak "$_CLAUDE_BODY" ) )"

# pi_detect_developer_oos_marker
printf 'text\nOUT-OF-SCOPE: design\n' > "$_TMP_ROOT/oos-design.log"
printf 'OUT-OF-SCOPE: spec-stale  \n' > "$_TMP_ROOT/oos-stale.log"
printf 'OUT-OF-SCOPE: foo\n'          > "$_TMP_ROOT/oos-bad.log"
printf 'prefix OUT-OF-SCOPE: design\n' > "$_TMP_ROOT/oos-nonhead.log"
_assert_eq "pi_detect_developer_oos_marker: design 検出"       "design"     "$( ( _src; pi_detect_developer_oos_marker "$_TMP_ROOT/oos-design.log" ) )"
_assert_eq "pi_detect_developer_oos_marker: spec-stale 検出"   "spec-stale" "$( ( _src; pi_detect_developer_oos_marker "$_TMP_ROOT/oos-stale.log" ) )"
_assert_eq "pi_detect_developer_oos_marker: 語彙外 → 空"       ""           "$( ( _src; pi_detect_developer_oos_marker "$_TMP_ROOT/oos-bad.log" ) )"
_assert_eq "pi_detect_developer_oos_marker: 行頭以外 → 空"     ""           "$( ( _src; pi_detect_developer_oos_marker "$_TMP_ROOT/oos-nonhead.log" ) )"
_assert_eq "pi_detect_developer_oos_marker: ログ不在 → 空"     ""           "$( ( _src; pi_detect_developer_oos_marker "$_TMP_ROOT/no-such.log" ) )"

# pi_branch_is_qwen_pr_head（qwen/ 規約 / 旧 claude/ 規約は不一致）
rc=0; ( _src; pi_branch_is_qwen_pr_head "qwen/issue-12-impl-x" ) || rc=$?
_assert_eq "pi_branch_is_qwen_pr_head: qwen/issue-12-* → 一致(rc0)"  "0" "$rc"
rc=0; ( _src; pi_branch_is_qwen_pr_head "claude/issue-12-impl-x" ) || rc=$?
_assert_eq "pi_branch_is_qwen_pr_head: claude/ 規約 → 不一致(rc1)"   "1" "$rc"
rc=0; ( _src; pi_branch_is_qwen_pr_head "main" ) || rc=$?
_assert_eq "pi_branch_is_qwen_pr_head: main → 不一致(rc1)"           "1" "$rc"

# pi_select_template（kind → template path / 不在 → rc1）
out=$( ( _src; ITERATION_TEMPLATE="$_BIN_SRC/iteration-prompt.tmpl" ITERATION_TEMPLATE_DESIGN="$_BIN_SRC/iteration-prompt-design.tmpl" pi_select_template impl ) )
_assert_eq "pi_select_template: impl → ITERATION_TEMPLATE" "$_BIN_SRC/iteration-prompt.tmpl" "$out"
out=$( ( _src; ITERATION_TEMPLATE="$_BIN_SRC/iteration-prompt.tmpl" ITERATION_TEMPLATE_DESIGN="$_BIN_SRC/iteration-prompt-design.tmpl" pi_select_template design ) )
_assert_eq "pi_select_template: design → ITERATION_TEMPLATE_DESIGN" "$_BIN_SRC/iteration-prompt-design.tmpl" "$out"
rc=0; ( _src; ITERATION_TEMPLATE="$_TMP_ROOT/no-such.tmpl" pi_select_template impl ) >/dev/null 2>&1 || rc=$?
_assert_eq "pi_select_template: template 不在 → rc1" "1" "$rc"

# pi_pr_has_label
_pr_labels='{"labels":[{"name":"needs-iteration"},{"name":"bug"}]}'
rc=0; ( _src; pi_pr_has_label "$_pr_labels" "needs-iteration" ) || rc=$?
_assert_eq "pi_pr_has_label: 付与済み → rc0" "0" "$rc"
rc=0; ( _src; pi_pr_has_label "$_pr_labels" "qwen-failed" ) || rc=$?
_assert_eq "pi_pr_has_label: 未付与 → rc1" "1" "$rc"

# build_recovery_hint（qwen-failed 名義 + ラベル順序の注意書き）
out=$( ( _src; build_recovery_hint yes ) )
if printf '%s' "$out" | grep -qF 'ラベルを **先に付与** する' \
   && printf '%s' "$out" | grep -qF 'qwen-failed' \
   && ! printf '%s' "$out" | grep -qF 'claude-failed'; then
  _ok "build_recovery_hint(yes): ready-for-review 先付与 → qwen-failed 除去の順序を明記"
else
  _bad "build_recovery_hint(yes): ready-for-review 先付与 → qwen-failed 除去の順序を明記"
fi
out=$( ( _src; build_recovery_hint no ) )
if printf '%s' "$out" | grep -qF 'を除去すると次サイクルで watcher が再 pickup'; then
  _ok "build_recovery_hint(no): PR 無し時の再 pickup 説明"
else
  _bad "build_recovery_hint(no): PR 無し時の再 pickup 説明"
fi

# pi_detect_quota_soft_fail（構造温存の検証: rate_limit_event を合成入力で検出）
out=$(printf '%s\n%s\n' \
  '{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}' \
  '{"type":"rate_limit_event","status":"allowed_warning","surpassedThreshold":0.95}' \
  | ( _src; pi_detect_quota_soft_fail ) )
_assert_eq "pi_detect_quota_soft_fail: allowed_warning>=0.9 → 検出行" "rate_limit_warning	0.95" "$out"
out=$(printf '%s\n' '{"type":"rate_limit_event","status":"allowed_warning","surpassedThreshold":0.5}' \
  | ( _src; pi_detect_quota_soft_fail ) )
_assert_eq "pi_detect_quota_soft_fail: 閾値未満 → 無出力" "" "$out"
out=$(printf 'not-json\n{"type":"result"}\n' | ( _src; pi_detect_quota_soft_fail ) )
_assert_eq "pi_detect_quota_soft_fail: 非該当/非JSON → 無出力（resilience）" "" "$out"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 2: コメント filter chain + pi_collect_general_comments ==="
# ═════════════════════════════════════════════════════════════════════════════

# self filter: idd-qwen:pr-iteration* は除外 / 他系統 marker は keep
_comments='[
  {"id":1,"body":"human comment","created_at":"2026-01-01T00:00:00Z","user":"alice"},
  {"id":2,"body":"<!-- idd-qwen:pr-iteration-processing round=1 -->","created_at":"2026-01-01T00:01:00Z","user":"bot"},
  {"id":3,"body":"<!-- idd-qwen:pr-design-reviewer sha=abc kind=decision -->","created_at":"2026-01-01T00:02:00Z","user":"bot"}
]'
out=$(printf '%s' "$_comments" | ( _src; pi_general_filter_self ) | jq -c '[.[].id]')
_assert_eq "pi_general_filter_self: pr-iteration marker のみ除外（他系統 keep）" "[1,3]" "$out"

# resolved filter: last_run 境界は除外側 / 空 last_run は全採用
out=$(printf '%s' "$_comments" | ( _src; pi_general_filter_resolved "2026-01-01T00:01:00Z" ) | jq -c '[.[].id]')
_assert_eq "pi_general_filter_resolved: last_run 以前/同時刻を除外" "[3]" "$out"
out=$(printf '%s' "$_comments" | ( _src; pi_general_filter_resolved "" ) | jq 'length')
_assert_eq "pi_general_filter_resolved: last_run 空 → 全採用（初回 round）" "3" "$out"

# excessive filter gate（ON で idd-qwen:pr-adjudicator-excessive 除外 / OFF pass-through）
_exc='[{"id":1,"body":"x"},{"id":2,"body":"<!-- idd-qwen:pr-adjudicator-excessive id=1 sha=abc -->"}]'
out=$(printf '%s' "$_exc" | ( _src; PR_REVIEWER_ADJUDICATOR_ENABLED=true pi_general_filter_excessive ) | jq -c '[.[].id]')
_assert_eq "pi_general_filter_excessive: gate ON → marker 除外" "[1]" "$out"
out=$(printf '%s' "$_exc" | ( _src; PR_REVIEWER_ADJUDICATOR_ENABLED=false pi_general_filter_excessive ) | jq 'length')
_assert_eq "pi_general_filter_excessive: gate OFF → pass-through" "2" "$out"

# oos filter gate（ON で idd-qwen:pr-adjudicator-out-of-scope 除外 / OFF pass-through）
_oosc='[{"id":1,"body":"x"},{"id":2,"body":"<!-- idd-qwen:pr-adjudicator-out-of-scope id=1 sha=abc -->"}]'
out=$(printf '%s' "$_oosc" | ( _src; PR_ITERATION_OOS_ENABLED=true pi_general_filter_oos ) | jq -c '[.[].id]')
_assert_eq "pi_general_filter_oos: gate ON → marker 除外" "[1]" "$out"
out=$(printf '%s' "$_oosc" | ( _src; PR_ITERATION_OOS_ENABLED=false pi_general_filter_oos ) | jq 'length')
_assert_eq "pi_general_filter_oos: gate OFF → pass-through" "2" "$out"

# event-style filter（Bot / 空 body 除外）
_ev='[{"id":1,"body":"x","user":{"type":"User","login":"a"}},{"id":2,"body":"y","user":{"type":"Bot","login":"b"}},{"id":3,"body":"","user":{"type":"User","login":"c"}}]'
out=$(printf '%s' "$_ev" | ( _src; pi_general_filter_event_style ) | jq -c '[.[].id]')
_assert_eq "pi_general_filter_event_style: Bot / 空 body 除外" "[1]" "$out"

# truncate（古い順 drop / limit 以下 no-op）
_tr='[{"id":1,"created_at":"2026-01-01T00:00:00Z"},{"id":2,"created_at":"2026-01-03T00:00:00Z"},{"id":3,"created_at":"2026-01-02T00:00:00Z"}]'
out=$(printf '%s' "$_tr" | ( _src; pi_general_truncate 2 ) | jq -c '[.[].id]')
_assert_eq "pi_general_truncate: limit=2 → 古い id=1 を drop（新しい順維持）" "[3,2]" "$out"
out=$(printf '%s' "$_tr" | ( _src; pi_general_truncate 5 ) | jq 'length')
_assert_eq "pi_general_truncate: limit 以下 → no-op" "3" "$out"

# pi_collect_general_comments e2e（fake gh 経由: self/resolved/event 除外 + サマリログ）
_gc_fixture="$_TMP_ROOT/gc-comments.json"
jq -n '[
  {id:1, body:"old human comment", html_url:"u1", created_at:"2026-01-01T00:00:00Z", user:{login:"alice",type:"User"}},
  {id:2, body:"new human comment", html_url:"u2", created_at:"2026-02-01T00:00:00Z", user:{login:"bob",type:"User"}},
  {id:3, body:"<!-- idd-qwen:pr-iteration-processing round=1 -->", html_url:"u3", created_at:"2026-02-02T00:00:00Z", user:{login:"me",type:"User"}},
  {id:4, body:"bot noise", html_url:"u4", created_at:"2026-02-03T00:00:00Z", user:{login:"cibot",type:"Bot"}}
]' > "$_gc_fixture"
_gc_body='<!-- idd-qwen:pr-iteration round=1 last-run=2026-01-15T00:00:00Z no-progress-streak=0 -->'
d="$_TMP_ROOT/gc"; mkdir -p "$d"
out=$( ( _src; _pi_common
  GH_CALL_LOG="$d/gh.log" GH_API_ISSUE_COMMENTS_FILE="$_gc_fixture" \
    pi_collect_general_comments 7 "$_gc_body" ) 2>"$d/err.log" )
_assert_eq "pi_collect_general_comments: self/過去round/Bot 除外後は id=2 のみ" "[2]" "$(printf '%s' "$out" | jq -c '[.[].id]')"
_assert_file_contains "pi_collect_general_comments: サマリ 1 行ログ（filtered_oos=0 常時記録）" \
  "$d/err.log" "filtered_oos=0"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 3: marker write / 着手コメント / escalation（fake gh） ==="
# ═════════════════════════════════════════════════════════════════════════════

# pi_write_marker: marker 無し body → 追記
d="$_TMP_ROOT/wm-new"; mkdir -p "$d"; : > "$d/gh.log"
printf 'plain body\n' > "$d/body.txt"
( _src; _pi_common
  GH_CALL_LOG="$d/gh.log" GH_PR_BODY_FILE="$d/body.txt" \
    pi_write_marker 7 1 0 ) >/dev/null 2>&1 || true
_assert_file_contains "pi_write_marker: 新規 marker を追記（idd-qwen: prefix）" \
  "$d/gh.log" "idd-qwen:pr-iteration round=1 last-run="
_assert_file_contains "pi_write_marker: no-progress-streak を含む 3 フィールド形式" \
  "$d/gh.log" "no-progress-streak=0 -->"

# pi_write_marker: 既存 marker → 置換（旧値が残らない）
d="$_TMP_ROOT/wm-replace"; mkdir -p "$d"; : > "$d/gh.log"
printf 'body\n\n<!-- idd-qwen:pr-iteration round=1 last-run=2026-01-01T00:00:00Z no-progress-streak=0 -->\n' > "$d/body.txt"
( _src; _pi_common
  GH_CALL_LOG="$d/gh.log" GH_PR_BODY_FILE="$d/body.txt" \
    pi_write_marker 7 2 1 ) >/dev/null 2>&1 || true
_assert_file_contains     "pi_write_marker: 既存 marker を round=2 に置換" "$d/gh.log" "idd-qwen:pr-iteration round=2 last-run="
_assert_file_not_contains "pi_write_marker: 旧 marker（round=1 / 旧TS）は残らない" "$d/gh.log" "last-run=2026-01-01T00:00:00Z"

# pi_write_marker: OOS gate ON + oos 引数 → 5 フィールド形式
d="$_TMP_ROOT/wm-oos"; mkdir -p "$d"; : > "$d/gh.log"
printf 'body\n' > "$d/body.txt"
( _src; _pi_common
  PR_ITERATION_OOS_ENABLED=true GH_CALL_LOG="$d/gh.log" GH_PR_BODY_FILE="$d/body.txt" \
    pi_write_marker 7 1 0 1 cafebabe12 ) >/dev/null 2>&1 || true
_assert_file_contains "pi_write_marker: gate ON + oos 引数 → oos フィールド追記" \
  "$d/gh.log" "oos-no-progress-streak=1 oos-fingerprint=cafebabe12 -->"

# pi_post_processing_comment: max_rounds=0 → 無制限表記 + processing marker
d="$_TMP_ROOT/ppc"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _pi_common
  GH_CALL_LOG="$d/gh.log" pi_post_processing_comment 7 1 0 ) >/dev/null 2>&1 || true
_assert_file_contains "pi_post_processing_comment: max=0 → 無制限表記" "$d/gh.log" "(round 1/無制限)"
_assert_file_contains "pi_post_processing_comment: processing marker は idd-qwen: prefix" \
  "$d/gh.log" "<!-- idd-qwen:pr-iteration-processing round=1 -->"

# pi_escalate_to_failed: no-progress 理由 → qwen-failed 遷移 + 専用本文 + 復旧手順
d="$_TMP_ROOT/esc"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _pi_common
  GH_CALL_LOG="$d/gh.log" pi_escalate_to_failed 7 3 3 no-progress 3 ) >/dev/null 2>&1 || true
_assert_file_contains "pi_escalate_to_failed: needs-iteration → qwen-failed 遷移" \
  "$d/gh.log" "pr edit 7 --repo o/r --remove-label needs-iteration --add-label qwen-failed"
_assert_file_contains "pi_escalate_to_failed: no-progress 専用本文" \
  "$d/gh.log" "PR Iteration no-progress 上限到達"
_assert_file_contains "pi_escalate_to_failed: 手動復旧手順（build_recovery_hint yes）付き" \
  "$d/gh.log" "ラベルを **先に付与**"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 4: pi_run_iteration e2e（実ローカル git + fake qwen/gh） ==="
# ═════════════════════════════════════════════════════════════════════════════

# main + qwen/issue-7-{impl,design}-foo ブランチ（docs/specs/7-foo/ 同梱）の bare origin を構築。
_GIT_ROOT="$_TMP_ROOT/git"
mkdir -p "$_GIT_ROOT"
_seed="$_GIT_ROOT/seed"
mkdir -p "$_seed"; git -C "$_seed" init -q -b main
git -C "$_seed" config user.email t@e.com; git -C "$_seed" config user.name t
echo "# seed" > "$_seed/README.md"
mkdir -p "$_seed/docs/specs/7-foo"
printf '# Requirements\n\n### 1.1 foo\nThe Foo Service shall bar.\n' > "$_seed/docs/specs/7-foo/requirements.md"
git -C "$_seed" add -A; git -C "$_seed" -c commit.gpgsign=false commit -qm init
git -C "$_seed" branch -q qwen/issue-7-impl-foo
git -C "$_seed" branch -q qwen/issue-7-design-foo
git clone -q --bare "$_seed" "$_GIT_ROOT/origin.git"

_clone_repo() { # $1 = scenario name; stdout = clone path
  local dst="$_GIT_ROOT/repo-$1"
  git clone -q "$_GIT_ROOT/origin.git" "$dst"
  git -C "$dst" config user.email t@e.com
  git -C "$dst" config user.name t
  git -C "$dst" fetch -q origin
  echo "$dst"
}

_impl_pr_json()   { jq -c -n '{number:7,headRefName:"qwen/issue-7-impl-foo",baseRefName:"main",url:"https://github.com/o/r/pull/7",title:"Fix foo",body:""}'; }
_design_pr_json() { jq -c -n '{number:7,headRefName:"qwen/issue-7-design-foo",baseRefName:"main",url:"https://github.com/o/r/pull/7",title:"Design foo",body:""}'; }

# _run_iter <scenario> <pr_json> <qwen_mode> [body_file] [overrides...]
#   overrides は "VAR=VAL" 形式（module 側 config の上書き / eval で適用）。
#   stdout: rc を echo。ログは $_TMP_ROOT/it-<scenario>/{gh.log,qwen.log,out.log}。
_run_iter() {
  local scen="$1" pr_json="$2" mode="$3" bodyf="${4:-}"
  shift 3; [ $# -gt 0 ] && shift
  local d="$_TMP_ROOT/it-$scen"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
  local repo; repo=$(_clone_repo "$scen")
  local rc=0
  ( _src; _pi_common
    # shellcheck disable=SC2034  # REPO_DIR は sourced module（pi_build_iteration_prompt）が参照
    REPO_DIR="$repo"
    local ov
    for ov in "$@"; do
      [ "$ov" = "--" ] && continue
      eval "$ov"
    done
    cd "$repo"
    GH_CALL_LOG="$d/gh.log" QWEN_CALL_LOG="$d/qwen.log" QWEN_PI_MODE="$mode" \
    GH_PR_BODY_FILE="$bodyf" GH_API_ISSUE_COMMENTS_FILE="${PI_DRV_OOS_COMMENTS:-}" \
      pi_run_iteration "$pr_json"
  ) >"$d/out.log" 2>&1 || rc=$?
  echo "$rc"
}

# (a) 実装 PR: qwen が修正 commit → needs-iteration → ready-for-review
rc=$(_run_iter impl-commit "$(_impl_pr_json)" commit)
_assert_eq "impl+commit: pi_run_iteration → rc0（success）" "0" "$rc"
d="$_TMP_ROOT/it-impl-commit"
_assert_file_contains "impl+commit: ラベル遷移 needs-iteration → ready-for-review" \
  "$d/gh.log" "pr edit 7 --repo o/r --remove-label needs-iteration --add-label ready-for-review"
_assert_file_contains "impl+commit: 成功ログ（QWEN.md 責務境界の遷移先）" \
  "$d/out.log" "action=success (needs-iteration -> ready-for-review)"
_assert_file_contains "impl+commit: marker 書き込み（round=1 / streak=0）" \
  "$d/gh.log" "no-progress-streak=0 -->"
# Qwen 適応の配線検証: qwen_run_stage 契約（strategy.md §3）で起動されている
_assert_file_contains "impl+commit: qwen は PR_ITERATION_DEV_MODEL で起動" "$d/qwen.log" "--model qwen-iter-model"
_assert_file_contains "impl+commit: --max-session-turns=PR_ITERATION_MAX_TURNS" "$d/qwen.log" "--max-session-turns 42"
_assert_file_contains "impl+commit: --max-wall-time=PR_ITERATION_WALL_TIME" "$d/qwen.log" "--max-wall-time 7m"
_assert_file_contains "impl+commit: --approval-mode yolo（qwen_run_stage 契約）" "$d/qwen.log" "--approval-mode yolo"
_assert_file_contains "impl+commit: --output-format stream-json" "$d/qwen.log" "--output-format stream-json"
# 着手表明コメント（round 開始時）
_assert_file_contains "impl+commit: 着手表明コメント投稿（round 1/3）" "$d/gh.log" "(round 1/3)"

# (b) 設計 PR: qwen が spec commit → needs-iteration → awaiting-design-review
rc=$(_run_iter design-commit "$(_design_pr_json)" commit)
_assert_eq "design+commit: pi_run_iteration → rc0（success）" "0" "$rc"
d="$_TMP_ROOT/it-design-commit"
_assert_file_contains "design+commit: ラベル遷移 needs-iteration → awaiting-design-review" \
  "$d/gh.log" "pr edit 7 --repo o/r --remove-label needs-iteration --add-label awaiting-design-review"
_assert_file_contains "design+commit: 成功ログ（QWEN.md 責務境界の遷移先）" \
  "$d/out.log" "action=success (needs-iteration -> awaiting-design-review)"

# (c) 設計 PR + DESIGN_ENABLED=false → kind=none skip（opt-out gate）
rc=$(_run_iter design-disabled "$(_design_pr_json)" commit "" -- 'PR_ITERATION_DESIGN_ENABLED=false')
_assert_eq "design+disabled: rc3（skip）" "3" "$rc"
d="$_TMP_ROOT/it-design-disabled"
_assert_file_contains "design+disabled: kind=none ログ" "$d/out.log" "kind=none"
_assert_file_not_contains "design+disabled: ラベル操作なし" "$d/gh.log" "pr edit 7"
if [ ! -s "$d/qwen.log" ]; then _ok "design+disabled: qwen 未起動"; else _bad "design+disabled: qwen 未起動"; fi

# (d) ambiguous branch（impl pattern を広域化して両 pattern 合致）→ skip
rc=$(_run_iter ambiguous "$(_design_pr_json)" commit "" -- 'PR_ITERATION_HEAD_PATTERN=^qwen/issue-[0-9]+-')
_assert_eq "ambiguous: rc3（skip）" "3" "$rc"
d="$_TMP_ROOT/it-ambiguous"
_assert_file_contains "ambiguous: kind=ambiguous WARN ログ" "$d/out.log" "kind=ambiguous"
_assert_file_not_contains "ambiguous: ラベル操作なし" "$d/gh.log" "pr edit 7"
if [ ! -s "$d/qwen.log" ]; then _ok "ambiguous: qwen 未起動"; else _bad "ambiguous: qwen 未起動"; fi

# (e) noop round（commit なし / streak 0→1 / limit 3）→ needs-iteration 据え置き
rc=$(_run_iter noop-mid "$(_impl_pr_json)" noop)
_assert_eq "noop(streak 1/3): rc1（needs-iteration 据え置き）" "1" "$rc"
d="$_TMP_ROOT/it-noop-mid"
_assert_file_contains "noop(streak 1/3): marker に streak=1 を永続化" "$d/gh.log" "no-progress-streak=1 -->"
_assert_file_contains "noop(streak 1/3): action=no-progress ログ" "$d/out.log" "action=no-progress"
_assert_file_not_contains "noop(streak 1/3): finalize（ready-for-review）に進まない" \
  "$d/gh.log" "--add-label ready-for-review"
_assert_file_not_contains "noop(streak 1/3): qwen-failed にも倒れない" "$d/gh.log" "--add-label qwen-failed"

# (f) no-progress 連続上限到達（body marker streak=2 + noop → streak=3 >= limit 3）→ qwen-failed
_npbody="$_TMP_ROOT/np-body.txt"
printf 'PR body\n\n<!-- idd-qwen:pr-iteration round=1 last-run=2026-01-01T00:00:00Z no-progress-streak=2 -->\n' > "$_npbody"
rc=$(_run_iter noop-escalate "$(_impl_pr_json)" noop "$_npbody")
_assert_eq "no-progress 上限: rc2（escalated）" "2" "$rc"
d="$_TMP_ROOT/it-noop-escalate"
_assert_file_contains "no-progress 上限: needs-iteration → qwen-failed 遷移" \
  "$d/gh.log" "pr edit 7 --repo o/r --remove-label needs-iteration --add-label qwen-failed"
_assert_file_contains "no-progress 上限: reason=no-progress escalate ログ" \
  "$d/out.log" "reason=no-progress escalate"
_assert_file_contains "no-progress 上限: escalation コメント（no-progress 専用本文）" \
  "$d/gh.log" "PR Iteration no-progress 上限到達"

# (g) max-rounds 事前チェック（body marker round=3 / impl 既定 max=3）→ qwen 未起動で escalate
_mrbody="$_TMP_ROOT/mr-body.txt"
printf 'PR body\n\n<!-- idd-qwen:pr-iteration round=3 last-run=2026-01-01T00:00:00Z no-progress-streak=0 -->\n' > "$_mrbody"
rc=$(_run_iter max-rounds "$(_impl_pr_json)" commit "$_mrbody")
_assert_eq "max-rounds: rc2（escalated）" "2" "$rc"
d="$_TMP_ROOT/it-max-rounds"
_assert_file_contains "max-rounds: reason=max-rounds escalate ログ" "$d/out.log" "reason=max-rounds escalate"
_assert_file_contains "max-rounds: escalation コメント（上限到達本文）" "$d/gh.log" "PR Iteration 上限到達"
if [ ! -s "$d/qwen.log" ]; then _ok "max-rounds: qwen 未起動（round 消費なし）"; else
  _bad "max-rounds: qwen 未起動（round 消費なし）"; fi

# (h) qwen exit 53 → status=max-turns 分類 + needs-iteration 据え置き（Qwen 適応の中核）
rc=$(_run_iter fail-53 "$(_impl_pr_json)" fail "" -- 'export QWEN_PI_FAIL_RC=53')
_assert_eq "qwen exit53: rc1（needs-iteration 据え置き）" "1" "$rc"
d="$_TMP_ROOT/it-fail-53"
_assert_file_contains "qwen exit53: exit code 分類 status=max-turns を 1 行ログに記録" \
  "$d/out.log" "status=max-turns"
_assert_file_contains "qwen exit53: action=fail ログ" "$d/out.log" "action=fail (needs-iteration を残置)"
_assert_file_not_contains "qwen exit53: ラベル遷移なし（marker も据え置き）" "$d/gh.log" "--add-label"

# (i) dirty round（qwen が untracked を残す）→ auto-commit + push → success finalize
rc=$(_run_iter dirty-recover "$(_impl_pr_json)" dirty)
_assert_eq "dirty+auto-commit: rc0（success）" "0" "$rc"
d="$_TMP_ROOT/it-dirty-recover"
_assert_file_contains "dirty+auto-commit: post-round-recover action=success ログ" \
  "$d/out.log" "post-round-recover branch=qwen/issue-7-impl-foo action=success"
_assert_file_contains "dirty+auto-commit: finalize（ready-for-review）に到達" \
  "$d/gh.log" "--add-label ready-for-review"
_autocommit_msg=$(git -C "$_GIT_ROOT/origin.git" log -1 --format='%B' qwen/issue-7-impl-foo)
if printf '%s' "$_autocommit_msg" | grep -qF 'docs(specs): recover uncommitted round-1 output (auto)'; then
  _ok "dirty+auto-commit: origin に auto-commit が push されている"
else
  _bad "dirty+auto-commit: origin に auto-commit が push されている"
  printf '    origin last commit: %q\n' "$_autocommit_msg" >&2
fi
if printf '%s' "$_autocommit_msg" | grep -qF 'Co-Authored-By: Qwen'; then
  _ok "dirty+auto-commit: Co-Authored-By: Qwen trailer（命名置換）"
else
  _bad "dirty+auto-commit: Co-Authored-By: Qwen trailer（命名置換）"
fi

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 5: out-of-scope 還流（OOS_ENABLED 分岐 / Developer marker / 内容ベース） ==="
# ═════════════════════════════════════════════════════════════════════════════

# (a) gate ON + Developer marker（OUT-OF-SCOPE: design）→ needs-decisions 還流 + rc2
rc=$(_run_iter oos-marker "$(_impl_pr_json)" oos "" -- 'PR_ITERATION_OOS_ENABLED=true')
_assert_eq "oos gate ON + dev marker: rc2（escalated）" "2" "$rc"
d="$_TMP_ROOT/it-oos-marker"
_assert_file_contains "oos gate ON: needs-iteration 除去" "$d/gh.log" "pr edit 7 --repo o/r --remove-label needs-iteration"
_assert_file_contains "oos gate ON: needs-decisions 付与（還流ルート）" "$d/gh.log" "pr edit 7 --repo o/r --add-label needs-decisions"
_assert_file_contains "oos gate ON: 冪等 marker（idd-qwen:pr-iteration-oos-routed）付きコメント" \
  "$d/gh.log" "idd-qwen:pr-iteration-oos-routed sha="
_assert_file_contains "oos gate ON: developer-oos-marker ルーティングログ" \
  "$d/out.log" "reason=developer-oos-marker marker=design action=route-out-of-scope"

# (b) gate OFF（既定）+ 同じ Developer marker → 還流せず既存フロー（no-progress rc1）
rc=$(_run_iter oos-gate-off "$(_impl_pr_json)" oos)
_assert_eq "oos gate OFF: rc1（既存フロー byte 互換 / no-progress）" "1" "$rc"
d="$_TMP_ROOT/it-oos-gate-off"
_assert_file_not_contains "oos gate OFF: needs-decisions 付与なし" "$d/gh.log" "--add-label needs-decisions"
_assert_file_not_contains "oos gate OFF: 還流コメントなし" "$d/gh.log" "idd-qwen:pr-iteration-oos-routed"

# (c) gate ON + 内容ベース no-progress 早期打ち切り（fingerprint 連続一致 → limit 2 到達）
_oos_comment_body='自動裁定: out-of-scope
- id: 1
- severity: major
- file: src/a.ts
- line: 10
- 理由（out-of-scope）: design conflicts with spec
<!-- idd-qwen:pr-adjudicator-out-of-scope id=1 sha=deadbeef -->'
_oos_comments_fixture="$_TMP_ROOT/oos-comments.json"
jq -n --arg b "$_oos_comment_body" \
  '[{id:10, body:$b, html_url:"u", created_at:"2026-01-01T00:00:00Z", user:{login:"adj",type:"User"}}]' \
  > "$_oos_comments_fixture"
# 前 round と同一 fingerprint を marker に永続化しておく（モジュールが comment から再構成する
# decisions JSON と同形の入力で事前計算）
_oos_expected_json='{"decisions":[{"verdict":"out-of-scope","severity":"major","file":"src/a.ts","message":"design conflicts with spec"}]}'
_oos_fp=$( ( _src; pi_oos_fingerprint "$_oos_expected_json" ) )
_oosbody="$_TMP_ROOT/oos-body.txt"
printf 'PR body\n\n<!-- idd-qwen:pr-iteration round=1 last-run=2026-01-01T00:00:00Z no-progress-streak=0 oos-no-progress-streak=1 oos-fingerprint=%s -->\n' "$_oos_fp" > "$_oosbody"
rc=$(PI_DRV_OOS_COMMENTS="$_oos_comments_fixture" _run_iter oos-content "$(_impl_pr_json)" noop "$_oosbody" -- 'PR_ITERATION_OOS_ENABLED=true')
_assert_eq "oos 内容ベース no-progress: rc2（早期打ち切り）" "2" "$rc"
d="$_TMP_ROOT/it-oos-content"
_assert_file_contains "oos 内容ベース: reason=oos-content-no-progress ログ" \
  "$d/out.log" "reason=oos-content-no-progress"
_assert_file_contains "oos 内容ベース: needs-decisions へ還流" "$d/gh.log" "--add-label needs-decisions"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 6: process_pr_iteration（gate / 候補 fetch → dispatch → サマリ） ==="
# ═════════════════════════════════════════════════════════════════════════════

# gate OFF → 完全 no-op（gh 呼び出しゼロ）
d="$_TMP_ROOT/proc-gateoff"; mkdir -p "$d"; : > "$d/gh.log"
_repo_gateoff=$(_clone_repo proc-gateoff)
( _src; _pi_common; cd "$_repo_gateoff"
  PR_ITERATION_ENABLED=false REPO_DIR="$_repo_gateoff" GH_CALL_LOG="$d/gh.log" \
    process_pr_iteration ) >/dev/null 2>&1 || true
if [ ! -s "$d/gh.log" ]; then _ok "process_pr_iteration: gate OFF → gh 呼び出しゼロ"; else
  _bad "process_pr_iteration: gate OFF → gh 呼び出しゼロ"; fi

# 候補 1 件（impl / commit mode）→ 1 round 実行 → success=1 サマリ
d="$_TMP_ROOT/proc-e2e"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_repo_proc=$(_clone_repo proc-e2e)
jq -n '[{number:7,headRefName:"qwen/issue-7-impl-foo",baseRefName:"main",isDraft:false,
        url:"https://github.com/o/r/pull/7",labels:[{name:"needs-iteration"}],
        headRepositoryOwner:{login:"o"}, body:"", title:"Fix foo"}]' > "$d/prlist.json"
( _src; _pi_common; cd "$_repo_proc"
  REPO_DIR="$_repo_proc" GH_CALL_LOG="$d/gh.log" QWEN_CALL_LOG="$d/qwen.log" \
  QWEN_PI_MODE=commit GH_PR_LIST_FILE="$d/prlist.json" \
    process_pr_iteration ) >"$d/out.log" 2>&1 || true
_assert_file_contains "process_pr_iteration: サイクル開始ログ（解決済み round 上限）" \
  "$d/out.log" "max_rounds_impl=3, max_rounds_design=0"
_assert_file_contains "process_pr_iteration: needs-iteration 検出 → 1 round → ready-for-review" \
  "$d/gh.log" "--remove-label needs-iteration --add-label ready-for-review"
_assert_file_contains "process_pr_iteration: サマリ success=1" \
  "$d/out.log" "サマリ: success=1, fail=0, skip=0, escalated=0"

# fork PR（headRepositoryOwner が別 owner）→ candidate 段階で除外
d="$_TMP_ROOT/proc-fork"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_repo_fork=$(_clone_repo proc-fork)
jq -n '[{number:8,headRefName:"qwen/issue-8-impl-bar",baseRefName:"main",isDraft:false,
        url:"https://github.com/x/r/pull/8",labels:[{name:"needs-iteration"}],
        headRepositoryOwner:{login:"someone-else"}, body:"", title:"Fork"}]' > "$d/prlist.json"
( _src; _pi_common; cd "$_repo_fork"
  REPO_DIR="$_repo_fork" GH_CALL_LOG="$d/gh.log" QWEN_CALL_LOG="$d/qwen.log" \
  QWEN_PI_MODE=commit GH_PR_LIST_FILE="$d/prlist.json" \
    process_pr_iteration ) >"$d/out.log" 2>&1 || true
_assert_file_contains "process_pr_iteration: fork PR は候補除外（対象 0 件サマリ）" \
  "$d/out.log" "サマリ: success=0, fail=0, skip=0, escalated=0"
if [ ! -s "$d/qwen.log" ]; then _ok "process_pr_iteration: fork PR で qwen 未起動"; else
  _bad "process_pr_iteration: fork PR で qwen 未起動"; fi

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
