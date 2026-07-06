#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# pr-reviewer-driver.sh — PR Reviewer family + adjudicator の plain bash driver（M4-2）
#
#   対象モジュール:
#     - modules/pr-reviewer.sh          : エントリ / tool 解決 / 候補取得 / catch-up /
#                                          merge gate visibility
#     - modules/pr-reviewer-exec.sh     : レビュー実行（既定 qwen / opt-in codex・antigravity）
#     - modules/pr-reviewer-publish.sh  : コメント / VERDICT 検出 / commit status publish
#     - modules/adjudicator.sh          : Findings 分類（legitimate / excessive / out-of-scope）
#     - modules/pr-iteration-oos.sh     : adj_route_out_of_scope の委譲先（OOS 還流）
#
#   検証観点（Issue #50 受入基準）:
#     1. pr_resolve_tool: 既定 qwen / codex・antigravity opt-in / conflict / none 明示 opt-out
#     2. PR_REVIEWER_ENABLED opt-in 時のみ動作（既定 false で no-op / gh 呼び出しゼロ）
#     3. qwen 既定レビュアー経路（fake qwen）/ 外部ツール opt-in 経路（fake codex）e2e
#     4. adjudicator Findings 分類（legitimate → needs-iteration / excessive → 却下）
#     5. commit status 公開（fake gh で verdict 反映確認 / codex-review advisory + qwen-review）
#     6. OOS 投稿書式が pr-iteration.sh の decisions 再構成 regex と整合
#
#   実装方針（既存 design-pr-flow-driver.sh 等の踏襲）:
#     - 実 qwen / gh / codex を叩かないよう PATH shadowing（fake CLI）を使う。
#       fake qwen は stream-json result イベント（.result = 応答本文）を emit し、
#       core_utils.sh の qwen_stream_result_text による抽出経路を再現する。
#       fake gh は全呼び出しを $GH_CALL_LOG に記録し、fixture JSON を返す（--jq / --body honor）。
#     - git 依存の pr_run_review_for_pr は実ローカル git（bare origin + head branch）で offline 検証。
#
#   配置: tests/local-watcher/pr-reviewer/pr-reviewer-driver.sh
#   依存: bash 4+, git, jq, timeout, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN_SRC="$_REPO_ROOT/local-watcher/bin"
_CORE_UTILS_SRC="$_BIN_SRC/modules/core_utils.sh"
_PR_EXEC_SRC="$_BIN_SRC/modules/pr-reviewer-exec.sh"
_PR_PUB_SRC="$_BIN_SRC/modules/pr-reviewer-publish.sh"
_PR_SRC="$_BIN_SRC/modules/pr-reviewer.sh"
_ADJ_SRC="$_BIN_SRC/modules/adjudicator.sh"
_OOS_SRC="$_BIN_SRC/modules/pr-iteration-oos.sh"

for f in "$_CORE_UTILS_SRC" "$_PR_EXEC_SRC" "$_PR_PUB_SRC" "$_PR_SRC" "$_ADJ_SRC" "$_OOS_SRC"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-pr-reviewer-XXXXXX)"
cleanup() { rm -rf "$_TMP_ROOT"; }
trap cleanup EXIT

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

# fake qwen: qwen_run_stage の起動を再現。stream-json の result イベントを emit
#   (.result = $QWEN_RESULT_FILE の内容)。QWEN_FAIL=1 で非ゼロ終了、QWEN_MODIFY=1 で
#   CWD の tracked file を書き換え（read-only invariant 違反の再現）。
cat > "$_FAKE_BIN/qwen" <<'FAKE_QWEN'
#!/usr/bin/env bash
set -u
if [ -n "${QWEN_CALL_LOG:-}" ]; then
  { printf 'qwen'; for a in "$@"; do printf ' %q' "$a"; done; printf '\n'; } >> "$QWEN_CALL_LOG"
fi
if [ "${QWEN_MODIFY:-0}" = "1" ]; then
  printf 'reviewer illegally wrote this\n' >> "${QWEN_MODIFY_FILE:-README.md}"
fi
if [ "${QWEN_FAIL:-0}" = "1" ]; then
  echo "qwen exec boom" >&2
  exit "${QWEN_FAIL_RC:-1}"
fi
resp="${QWEN_RESULT_FILE:?QWEN_RESULT_FILE required}"
jq -c -n --rawfile r "$resp" '{type:"result",subtype:"success",is_error:false,result:$r,num_turns:3}'
exit 0
FAKE_QWEN
chmod +x "$_FAKE_BIN/qwen"

# fake codex: 外部ツール経路の再現。$CODEX_RESULT_FILE の内容を stdout に流す。
cat > "$_FAKE_BIN/codex" <<'FAKE_CODEX'
#!/usr/bin/env bash
set -u
if [ -n "${CODEX_CALL_LOG:-}" ]; then printf 'codex %s\n' "$*" >> "$CODEX_CALL_LOG"; fi
resp="${CODEX_RESULT_FILE:?CODEX_RESULT_FILE required}"
cat "$resp"
exit 0
FAKE_CODEX
chmod +x "$_FAKE_BIN/codex"

# fake gh: 全呼び出しを $GH_CALL_LOG に記録し、subcommand ごとに fixture を返す。
#   --jq を honor。pr comment の --body を $GH_COMMENT_BODIES に区切り付き追記する。
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"; fi
args=("$@")
jqexpr=""; jsonval=""; body=""
for ((i=0;i<${#args[@]};i++)); do
  case "${args[$i]}" in
    --jq)   jqexpr="${args[$((i+1))]:-}" ;;
    --json) jsonval="${args[$((i+1))]:-}" ;;
    --body) body="${args[$((i+1))]:-}" ;;
  esac
done
_emit() { if [ -n "$jqexpr" ]; then printf '%s' "$1" | jq -r "$jqexpr" 2>/dev/null || true
  else printf '%s' "$1"; fi; }
_readf() { if [ -n "${1:-}" ] && [ -f "$1" ]; then cat "$1"; else printf '%s' "$2"; fi; }
case "${1:-}" in
  pr)
    case "${2:-}" in
      view)
        case "$jsonval" in
          *comments*) _emit "$(_readf "${GH_PR_COMMENTS_FILE:-}" '{"comments":[]}')" ;;
          *labels*)   _emit "$(_readf "${GH_PR_LABELS_FILE:-}"   '{"labels":[]}')" ;;
          *body*)     _emit "$(_readf "${GH_PR_BODY_FILE:-}"     '{"body":""}')" ;;
          *)          _emit '{}' ;;
        esac ;;
      list) _emit "$(_readf "${GH_PR_LIST_FILE:-}" '[]')" ;;
      comment)
        if [ -n "${GH_COMMENT_BODIES:-}" ]; then
          printf '%s\n===COMMENT-SEP===\n' "$body" >> "$GH_COMMENT_BODIES"
        fi ;;
      edit) : ;;  # log-only
    esac ;;
  api)
    case "$*" in
      *"-X POST"*"/statuses/"*) : ;;  # commit status publish（log-only）
      *"/branches/"*"/protection"*)
        if [ -n "${GH_API_PROTECTION_FILE:-}" ] && [ -f "${GH_API_PROTECTION_FILE}" ]; then
          _emit "$(cat "$GH_API_PROTECTION_FILE")"
        else exit 1; fi ;;
      *"/commits/"*"/statuses"*) _emit "$(_readf "${GH_API_COMMIT_STATUSES_FILE:-}" '[]')" ;;
      *"/comments"*)             _emit "$(_readf "${GH_API_COMMENTS_FILE:-}" '[]')" ;;
      *)                         _emit '[]' ;;
    esac ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

export PATH="$_FAKE_BIN:$PATH"

# 現在のサブシェルに core_utils + PR Reviewer family + adjudicator + oos を source する。
_src() {
  REPO="${REPO:-o/r}"
  # shellcheck source=/dev/null
  . "$_CORE_UTILS_SRC"
  # shellcheck source=/dev/null
  . "$_PR_EXEC_SRC"
  # shellcheck source=/dev/null
  . "$_PR_PUB_SRC"
  # shellcheck source=/dev/null
  . "$_PR_SRC"
  # shellcheck source=/dev/null
  . "$_OOS_SRC"
  # shellcheck source=/dev/null
  . "$_ADJ_SRC"
}

# 共通 env（config を source しないため必要な既定を明示）。
_pr_common() {
  PR_REVIEWER_GIT_TIMEOUT="${PR_REVIEWER_GIT_TIMEOUT:-30}"
  PR_REVIEWER_EXEC_TIMEOUT="${PR_REVIEWER_EXEC_TIMEOUT:-30}"
  PR_REVIEWER_MAX_PRS="${PR_REVIEWER_MAX_PRS:-5}"
  PR_REVIEWER_HEAD_PATTERN="${PR_REVIEWER_HEAD_PATTERN:-^qwen/}"
  PR_REVIEWER_EXEC_FAIL_LIMIT="${PR_REVIEWER_EXEC_FAIL_LIMIT:-3}"
  PR_REVIEWER_STDERR_EXCERPT_BYTES="${PR_REVIEWER_STDERR_EXCERPT_BYTES:-8192}"
  PR_REVIEWER_ITERATION_PATTERN="${PR_REVIEWER_ITERATION_PATTERN:-^[[:space:]]*VERDICT:[[:space:]]*needs-iteration[[:space:]]*$}"
  PR_REVIEWER_CODEX_CMD="${PR_REVIEWER_CODEX_CMD:-codex exec --sandbox read-only \"\$(cat '{PROMPT_FILE}')\"}"
  LABEL_NEEDS_ITERATION="${LABEL_NEEDS_ITERATION:-needs-iteration}"
  LABEL_FAILED="${LABEL_FAILED:-qwen-failed}"
  LABEL_NEEDS_DECISIONS="${LABEL_NEEDS_DECISIONS:-needs-decisions}"
  BASE_BRANCH="${BASE_BRANCH:-main}"
}

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 1: pr_resolve_tool（既定 qwen / opt-in codex・antigravity / conflict / none） ==="
# ═════════════════════════════════════════════════════════════════════════════

_resolve() { ( _src; _pr_common; pr_resolve_tool ) 2>/dev/null || true; }
_resolve_rc() { local rc=0; ( _src; _pr_common; pr_resolve_tool ) >/dev/null 2>&1 || rc=$?; echo "$rc"; }

out=$(PR_REVIEWER_TOOL="" PR_REVIEWER_CODEX_ENABLED="" PR_REVIEWER_ANTIGRAVITY_ENABLED="" _resolve)
_assert_eq "pr_resolve_tool: 全未設定 → 既定 qwen" "qwen" "$out"
rc=$(PR_REVIEWER_TOOL="" _resolve_rc)
_assert_eq "pr_resolve_tool: 既定 qwen → rc0" "0" "$rc"

out=$(PR_REVIEWER_TOOL="codex" _resolve)
_assert_eq "pr_resolve_tool: TOOL=codex → codex" "codex" "$out"
out=$(PR_REVIEWER_TOOL="antigravity" _resolve)
_assert_eq "pr_resolve_tool: TOOL=antigravity → antigravity" "antigravity" "$out"

out=$(PR_REVIEWER_CODEX_ENABLED="true" _resolve)
_assert_eq "pr_resolve_tool: alias CODEX_ENABLED=true → codex" "codex" "$out"
out=$(PR_REVIEWER_ANTIGRAVITY_ENABLED="true" _resolve)
_assert_eq "pr_resolve_tool: alias ANTIGRAVITY_ENABLED=true → antigravity" "antigravity" "$out"

out=$(PR_REVIEWER_CODEX_ENABLED="true" PR_REVIEWER_ANTIGRAVITY_ENABLED="true" _resolve)
_assert_eq "pr_resolve_tool: 両 alias true → conflict" "conflict" "$out"
rc=$(PR_REVIEWER_CODEX_ENABLED="true" PR_REVIEWER_ANTIGRAVITY_ENABLED="true" _resolve_rc)
_assert_eq "pr_resolve_tool: conflict → rc1" "1" "$rc"

out=$(PR_REVIEWER_TOOL="none" _resolve)
_assert_eq "pr_resolve_tool: TOOL=none 明示 → none" "none" "$out"
rc=$(PR_REVIEWER_TOOL="none" _resolve_rc)
_assert_eq "pr_resolve_tool: TOOL=none → rc2（明示 opt-out）" "2" "$rc"

# 不正値 + alias 未設定 → 既定 qwen（WARN + fallback）
out=$(PR_REVIEWER_TOOL="bogus" _resolve)
_assert_eq "pr_resolve_tool: 不正値 + alias 未設定 → 既定 qwen" "qwen" "$out"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 2: 純粋 helper（marker / VERDICT 検出 / status gate） ==="
# ═════════════════════════════════════════════════════════════════════════════

out=$( ( _src; pr_build_marker "abc123" "review" "qwen" ) )
_assert_eq "pr_build_marker: idd-qwen prefix + tool 属性" \
  "<!-- idd-qwen:pr-reviewer sha=abc123 kind=review tool=qwen -->" "$out"

# pr_detect_iteration_keyword: VERDICT: needs-iteration を 1 件検出
n=$( ( _src; _pr_common; pr_detect_iteration_keyword 5 "$(printf '## 結論\nVERDICT: needs-iteration')" ) 2>/dev/null )
_assert_eq "pr_detect_iteration_keyword: needs-iteration → 1" "1" "$n"
n=$( ( _src; _pr_common; pr_detect_iteration_keyword 5 "$(printf '## 結論\nVERDICT: approve')" ) 2>/dev/null )
_assert_eq "pr_detect_iteration_keyword: approve → 0" "0" "$n"

# pr_status_check_enabled: AND 二重 opt-in
rc=0; ( _src; PR_REVIEWER_STATUS_CHECK_ENABLED=true FULL_AUTO_ENABLED=true pr_status_check_enabled ) || rc=$?
_assert_eq "pr_status_check_enabled: 両 ON → rc0" "0" "$rc"
rc=0; ( _src; PR_REVIEWER_STATUS_CHECK_ENABLED=true FULL_AUTO_ENABLED=false pr_status_check_enabled ) || rc=$?
_assert_eq "pr_status_check_enabled: FULL_AUTO OFF → rc1" "1" "$rc"
rc=0; ( _src; PR_REVIEWER_STATUS_CHECK_ENABLED=false FULL_AUTO_ENABLED=true pr_status_check_enabled ) || rc=$?
_assert_eq "pr_status_check_enabled: STATUS_CHECK OFF → rc1" "1" "$rc"

# pr_publish_qwen_status: gate OFF は no-op（gh 呼び出しゼロ）
d="$_TMP_ROOT/pub-off"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _pr_common; REPO=o/r GH_CALL_LOG="$d/gh.log" \
  PR_REVIEWER_STATUS_CHECK_ENABLED=false FULL_AUTO_ENABLED=false \
  pr_publish_qwen_status 5 "$(printf '%040d' 0 | tr 0 a)" approve "url" ) >/dev/null 2>&1 || true
_assert_file_not_contains "pr_publish_qwen_status: gate OFF → statuses POST なし" "$d/gh.log" "statuses/"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 3: adjudicator 純粋関数（gate / extract / validate / synthesize） ==="
# ═════════════════════════════════════════════════════════════════════════════

rc=0; ( _src; PR_REVIEWER_ADJUDICATOR_ENABLED=true adj_gate_enabled ) || rc=$?
_assert_eq "adj_gate_enabled: true → rc0（既定 ON）" "0" "$rc"
rc=0; ( _src; PR_REVIEWER_ADJUDICATOR_ENABLED=false adj_gate_enabled ) || rc=$?
_assert_eq "adj_gate_enabled: false → rc1" "1" "$rc"

# adj_extract_findings: `## 指摘事項` から 2 件抽出（em dash）
_review2=$(printf '## 概要\n総評\n## 指摘事項\n- [high] src/a.ts:10 — バグ\n- [low] src/b.ts:20 — 好み\n## 結論\nVERDICT: needs-iteration\n')
fjson=$( ( _src; adj_extract_findings "$_review2" ) )
cnt=$(printf '%s' "$fjson" | jq 'length')
_assert_eq "adj_extract_findings: 2 件抽出" "2" "$cnt"
sev=$(printf '%s' "$fjson" | jq -r '.[0].severity')
_assert_eq "adj_extract_findings: severity 転記" "high" "$sev"

# 指摘なし → []
fnone=$( ( _src; adj_extract_findings "$(printf '## 指摘事項\n指摘なし\n')" ) )
_assert_eq "adj_extract_findings: 指摘なし → []" "[]" "$(printf '%s' "$fnone" | jq -c '.')"

# adj_validate_decisions: 件数一致 + verdict + summary 整合（valid）
_dec2='{"decisions":[{"id":1,"severity":"high","file":"src/a.ts","line":10,"verdict":"legitimate","reason":"r1"},{"id":2,"severity":"low","file":"src/b.ts","line":20,"verdict":"excessive","reason":"r2"}],"summary":{"total":2,"legitimate":1,"excessive":1}}'
rc=0; ( _src; adj_validate_decisions "$fjson" "$_dec2" ) >/dev/null 2>&1 || rc=$?
_assert_eq "adj_validate_decisions: 整合 decisions → valid(rc0)" "0" "$rc"
# 件数不一致 → invalid
_dec1='{"decisions":[{"id":1,"severity":"high","file":"a","line":1,"verdict":"legitimate","reason":"r"}],"summary":{"total":1,"legitimate":1,"excessive":0}}'
rc=0; ( _src; adj_validate_decisions "$fjson" "$_dec1" ) >/dev/null 2>&1 || rc=$?
_assert_eq "adj_validate_decisions: 件数不一致 → invalid(rc1)" "1" "$rc"

# adj_extract_legitimate_count
lc=$( ( _src; adj_extract_legitimate_count "$_dec2" ) )
_assert_eq "adj_extract_legitimate_count: → 1" "1" "$lc"

# adj_synthesize_all_legitimate_decisions（fallback）
synth=$( ( _src; adj_synthesize_all_legitimate_decisions "$fjson" ) )
_assert_eq "adj_synthesize: 全件 legitimate" "2" "$(printf '%s' "$synth" | jq -r '.summary.legitimate')"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 4: adj_classify_findings（fake qwen で stream-json 分類） ==="
# ═════════════════════════════════════════════════════════════════════════════

_sha40="$(printf '%040d' 0 | tr 0 a)"
_qres="$_TMP_ROOT/adj-decisions.json"
printf '%s' "$_dec2" > "$_qres"
d="$_TMP_ROOT/adj-classify"; mkdir -p "$d"; : > "$d/qwen.log"
dec=$( ( _src; _pr_common; cd "$d"
  REPO=o/r PR_REVIEWER_ADJUDICATOR_PROMPT="dummy {REVIEW_TEXT}" \
  QWEN_RESULT_FILE="$_qres" QWEN_CALL_LOG="$d/qwen.log" \
  adj_classify_findings 5 "$_sha40" "$fjson" "" main qwen/issue-5-impl-foo ) )
_assert_eq "adj_classify_findings: fake qwen decisions を unwrap" "1" \
  "$(printf '%s' "$dec" | jq -r '.summary.legitimate')"
_assert_file_contains "adj_classify_findings: qwen_run_stage 経由で qwen 起動" "$d/qwen.log" "stream-json"
_assert_file_contains "adj_classify_findings: STAGE_MODEL=adjudicator model 反映" "$d/qwen.log" "qwen3-coder-flash"
# findings 空 → qwen 未起動
d2="$_TMP_ROOT/adj-classify-empty"; mkdir -p "$d2"; : > "$d2/qwen.log"
dec0=$( ( _src; _pr_common; cd "$d2"
  REPO=o/r PR_REVIEWER_ADJUDICATOR_PROMPT="dummy" QWEN_RESULT_FILE="$_qres" QWEN_CALL_LOG="$d2/qwen.log" \
  adj_classify_findings 5 "$_sha40" "[]" "" main qwen/issue-5-impl-foo ) )
_assert_eq "adj_classify_findings: findings 空 → decisions 空 / qwen 未起動" "0" \
  "$(printf '%s' "$dec0" | jq -r '.summary.total')"
if [ ! -s "$d2/qwen.log" ]; then _ok "adj_classify_findings: findings 空 → qwen 呼び出しゼロ"; else
  _bad "adj_classify_findings: findings 空 → qwen 呼び出しゼロ"; fi

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 5: adj_run_for_pr e2e（legitimate → needs-iteration / excessive → 却下 / status 反映） ==="
# ═════════════════════════════════════════════════════════════════════════════

# (a) legitimate=1（>0）→ needs-iteration 付与 + qwen-review=failure
_qres_leg="$_TMP_ROOT/dec-leg.json"; printf '%s' "$_dec2" > "$_qres_leg"
d="$_TMP_ROOT/adj-leg"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _pr_common; cd "$d"
  REPO=o/r GH_CALL_LOG="$d/gh.log" QWEN_RESULT_FILE="$_qres_leg" \
  PR_REVIEWER_ADJUDICATOR_ENABLED=true PR_REVIEWER_ADJUDICATOR_PROMPT="dummy {REVIEW_TEXT}" \
  PR_REVIEWER_STATUS_CHECK_ENABLED=true FULL_AUTO_ENABLED=true \
  adj_run_for_pr 5 "$_sha40" "$_review2" "https://github.com/o/r/pull/5" qwen/issue-5-impl-foo ) >"$d/out.log" 2>&1 || true
_assert_file_contains "adj_run_for_pr(legit): needs-iteration 付与" "$d/gh.log" "pr edit 5 --repo o/r --add-label needs-iteration"
_assert_file_contains "adj_run_for_pr(legit): qwen-review=failure publish" "$d/gh.log" "context=qwen-review"
_assert_file_contains "adj_run_for_pr(legit): state=failure（verdict 反映）" "$d/gh.log" "state=failure"
_assert_file_contains "adj_run_for_pr(legit): 裁定サマリコメント投稿" "$d/gh.log" "pr comment 5"

# (b) excessive のみ（legitimate=0）→ needs-iteration 解消 + qwen-review=success（却下 = merge 許可）
_dec_exc='{"decisions":[{"id":1,"severity":"low","file":"src/b.ts","line":20,"verdict":"excessive","reason":"nitpick"}],"summary":{"total":1,"legitimate":0,"excessive":1}}'
_review1=$(printf '## 指摘事項\n- [low] src/b.ts:20 — 好み\n## 結論\nVERDICT: needs-iteration\n')
_qres_exc="$_TMP_ROOT/dec-exc.json"; printf '%s' "$_dec_exc" > "$_qres_exc"
d="$_TMP_ROOT/adj-exc"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _pr_common; cd "$d"
  REPO=o/r GH_CALL_LOG="$d/gh.log" QWEN_RESULT_FILE="$_qres_exc" \
  PR_REVIEWER_ADJUDICATOR_ENABLED=true PR_REVIEWER_ADJUDICATOR_PROMPT="dummy {REVIEW_TEXT}" \
  PR_REVIEWER_STATUS_CHECK_ENABLED=true FULL_AUTO_ENABLED=true \
  adj_run_for_pr 5 "$_sha40" "$_review1" "https://github.com/o/r/pull/5" qwen/issue-5-impl-foo ) >"$d/out.log" 2>&1 || true
_assert_file_contains "adj_run_for_pr(excessive): needs-iteration 解消（却下）" "$d/gh.log" "pr edit 5 --repo o/r --remove-label needs-iteration"
_assert_file_contains "adj_run_for_pr(excessive): qwen-review=success publish" "$d/gh.log" "state=success"
_assert_file_contains "adj_run_for_pr(excessive): excessive marker コメント" "$d/gh.log" "pr comment 5"

# (c) gate OFF → 完全 no-op（gh 呼び出しゼロ）
d="$_TMP_ROOT/adj-off"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _pr_common; cd "$d"
  REPO=o/r GH_CALL_LOG="$d/gh.log" PR_REVIEWER_ADJUDICATOR_ENABLED=false \
  adj_run_for_pr 5 "$_sha40" "$_review2" "url" qwen/issue-5-impl-foo ) >/dev/null 2>&1 || true
if [ ! -s "$d/gh.log" ]; then _ok "adj_run_for_pr: gate OFF → gh 呼び出しゼロ"; else
  _bad "adj_run_for_pr: gate OFF → gh 呼び出しゼロ"; fi

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 6: OOS 投稿書式が pr-iteration.sh の decisions 再構成 regex と整合 ==="
# ═════════════════════════════════════════════════════════════════════════════

# adj_post_decision_comment が out-of-scope marker コメントを投稿し、その本文を
# pr-iteration.sh の再構成 jq（^- severity: / ^- file: / ^- 理由（…）: ）で復元できること。
_dec_oos='{"decisions":[{"id":1,"severity":"high","file":"src/x.ts","line":10,"verdict":"out-of-scope","reason":"design.md の AC 2.1 と矛盾し impl PR では是正不能"}],"summary":{"total":1,"legitimate":0,"excessive":0,"out_of_scope":1}}'
_foos='[{"severity":"high","file":"src/x.ts","line":10,"message":"m"}]'
d="$_TMP_ROOT/adj-oos"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/bodies.txt"
( _src; _pr_common; cd "$d"
  REPO=o/r GH_CALL_LOG="$d/gh.log" GH_COMMENT_BODIES="$d/bodies.txt" \
  PR_REVIEWER_ADJUDICATOR_ENABLED=true PR_ITERATION_OOS_ENABLED=true \
  adj_post_decision_comment 5 "$_sha40" "$_foos" "$_dec_oos" ) >/dev/null 2>&1 || true
_assert_file_contains "adj_post_decision_comment: out-of-scope marker 投稿" "$d/bodies.txt" "idd-qwen:pr-adjudicator-out-of-scope id=1"
_assert_file_contains "adj_post_decision_comment: OOS 本文 - severity: 行" "$d/bodies.txt" "- severity: high"
_assert_file_contains "adj_post_decision_comment: OOS 本文 - 理由（…）: 行" "$d/bodies.txt" "- 理由（矛盾する確定事項 / 是正不能の根拠）: "

# out-of-scope コメント本文を切り出し、pr-iteration.sh と同一の再構成 jq を適用する。
_oos_block=$(awk 'BEGIN{RS="===COMMENT-SEP===\n"} /idd-qwen:pr-adjudicator-out-of-scope/{print; exit}' "$d/bodies.txt")
_recon=$(printf '%s' "$_oos_block" | jq -Rs '[{body: .}]' | jq -c '
  { decisions: [ .[]
    | .body as $b
    | { verdict: "out-of-scope",
        severity: (($b | capture("(?m)^- severity: (?<v>.*)$").v) // ""),
        file:     (($b | capture("(?m)^- file: (?<v>.*)$").v) // ""),
        message:  (($b | capture("(?m)^- 理由（[^）]*）: (?<v>.*)$").v) // "") }
  ] }')
_assert_eq "OOS 再構成: severity 復元" "high" "$(printf '%s' "$_recon" | jq -r '.decisions[0].severity')"
_assert_eq "OOS 再構成: file 復元" "src/x.ts" "$(printf '%s' "$_recon" | jq -r '.decisions[0].file')"
_assert_eq "OOS 再構成: message（理由）復元" \
  "design.md の AC 2.1 と矛盾し impl PR では是正不能" "$(printf '%s' "$_recon" | jq -r '.decisions[0].message')"
# fingerprint が算出可能（pr-iteration-oos.sh の pi_oos_fingerprint と互換）
_fp=$( ( _src; pi_oos_fingerprint "$_recon" ) )
if [ -n "$_fp" ] && [ "$_fp" != "0" ]; then _ok "OOS 再構成: pi_oos_fingerprint 算出可"; else
  _bad "OOS 再構成: pi_oos_fingerprint 算出可"; fi

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 7: process_pr_reviewer opt-in gate（既定 false で no-op） ==="
# ═════════════════════════════════════════════════════════════════════════════

d="$_TMP_ROOT/proc-off"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _pr_common; REPO=o/r GH_CALL_LOG="$d/gh.log" PR_REVIEWER_ENABLED=false \
  process_pr_reviewer ) >/dev/null 2>&1 || true
if [ ! -s "$d/gh.log" ]; then _ok "process_pr_reviewer: gate OFF → gh 呼び出しゼロ"; else
  _bad "process_pr_reviewer: gate OFF → gh 呼び出しゼロ"; fi

# gate ON + tool=none 明示 → 早期 skip（候補列挙前に return / gh 呼び出しゼロ）
d="$_TMP_ROOT/proc-none"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _pr_common; REPO=o/r GH_CALL_LOG="$d/gh.log" PR_REVIEWER_ENABLED=true PR_REVIEWER_TOOL=none \
  process_pr_reviewer ) >"$d/out.log" 2>&1 || true
if [ ! -s "$d/gh.log" ]; then _ok "process_pr_reviewer: gate ON + tool=none → gh 呼び出しゼロ"; else
  _bad "process_pr_reviewer: gate ON + tool=none → gh 呼び出しゼロ"; fi

# gate ON + 候補 0 件 → サマリのみ（qwen 既定 tool）
d="$_TMP_ROOT/proc-empty"; mkdir -p "$d"; : > "$d/gh.log"; printf '[]' > "$d/prlist.json"
( _src; _pr_common; cd "$d"; REPO=o/r GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
  PR_REVIEWER_ENABLED=true process_pr_reviewer ) >"$d/out.log" 2>&1 || true
_assert_file_contains "process_pr_reviewer: 既定 qwen tool でサマリ出力" "$d/out.log" "tool=qwen reviewed=0"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 8: pr_run_review_for_pr e2e（git-backed: fake qwen / fake codex） ==="
# ═════════════════════════════════════════════════════════════════════════════

# bare origin + work clone（main + head branch qwen/issue-5-impl-foo）を用意する。
_setup_repo() {
  local name="$1"
  local origin="$_TMP_ROOT/$name-origin.git"
  local work="$_TMP_ROOT/$name-work"
  git init --quiet --bare "$origin"
  git clone --quiet "$origin" "$work" 2>/dev/null
  (
    cd "$work"
    git config user.email t@e.x; git config user.name t
    git checkout -q -b main
    printf 'base\n' > f.txt; git add f.txt; git commit -q -m base
    git push -q origin main
    git checkout -q -b qwen/issue-5-impl-foo
    printf 'change\n' >> f.txt; git add f.txt; git commit -q -m change
    git push -q origin qwen/issue-5-impl-foo
    git checkout -q main
  )
  echo "$work"
}

# head sha を取得して pr_json を組み立てるヘルパ。
_pr_json_for() {
  local work="$1" sha
  sha=$(git -C "$work" rev-parse "origin/qwen/issue-5-impl-foo")
  jq -nc --arg sha "$sha" \
    '{number:5, headRefName:"qwen/issue-5-impl-foo", baseRefName:"main", headRefOid:$sha, url:"https://github.com/o/r/pull/5"}'
}

# (a) 既定 qwen 経路: fake qwen が needs-iteration レビューを返す → コメント投稿 + ラベル付与
_qreview="$_TMP_ROOT/review-ni.txt"
printf '## 概要\n総評\n## 指摘事項\n- [high] f.txt:1 — バグ\n## 結論\nVERDICT: needs-iteration\n' > "$_qreview"
_work=$(_setup_repo qwenpath)
d="$_TMP_ROOT/run-qwen"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
prjson=$(_pr_json_for "$_work")
( _src; _pr_common; cd "$_work"
  REPO=o/r GH_CALL_LOG="$d/gh.log" QWEN_CALL_LOG="$d/qwen.log" QWEN_RESULT_FILE="$_qreview" \
  PR_REVIEWER_ADJUDICATOR_ENABLED=false \
  pr_run_review_for_pr "$prjson" qwen ) >"$d/out.log" 2>&1 || true
_assert_file_contains "pr_run_review_for_pr(qwen): qwen_run_stage 起動" "$d/qwen.log" "stream-json"
_assert_file_contains "pr_run_review_for_pr(qwen): PR_REVIEWER_MODEL 反映" "$d/qwen.log" "qwen3-coder-plus"
_assert_file_contains "pr_run_review_for_pr(qwen): レビュー結果コメント投稿" "$d/gh.log" "pr comment 5"
_assert_file_contains "pr_run_review_for_pr(qwen): needs-iteration 付与（VERDICT 検出）" "$d/gh.log" "pr edit 5 --repo o/r --add-label needs-iteration"

# (b) 既定 qwen 経路 + status publish gate ON → codex-review advisory を verdict 反映で publish
_work=$(_setup_repo qwenstatus)
d="$_TMP_ROOT/run-qwen-status"; mkdir -p "$d"; : > "$d/gh.log"
prjson=$(_pr_json_for "$_work")
( _src; _pr_common; cd "$_work"
  REPO=o/r GH_CALL_LOG="$d/gh.log" QWEN_RESULT_FILE="$_qreview" \
  PR_REVIEWER_ADJUDICATOR_ENABLED=false \
  PR_REVIEWER_STATUS_CHECK_ENABLED=true FULL_AUTO_ENABLED=true \
  pr_run_review_for_pr "$prjson" qwen ) >"$d/out.log" 2>&1 || true
_assert_file_contains "pr_run_review_for_pr(qwen): advisory codex-review publish" "$d/gh.log" "context=codex-review"
_assert_file_contains "pr_run_review_for_pr(qwen): needs-iteration → state=failure（verdict 反映）" "$d/gh.log" "state=failure"

# (c) 外部ツール opt-in 経路: fake codex が approve レビューを返す → コメント投稿（ラベルなし）
_creview="$_TMP_ROOT/review-approve.txt"
printf '## 概要\n問題なし\n## 指摘事項\n指摘なし\n## 結論\nVERDICT: approve\n' > "$_creview"
_work=$(_setup_repo codexpath)
d="$_TMP_ROOT/run-codex"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/codex.log"
prjson=$(_pr_json_for "$_work")
( _src; _pr_common; cd "$_work"
  REPO=o/r GH_CALL_LOG="$d/gh.log" CODEX_CALL_LOG="$d/codex.log" CODEX_RESULT_FILE="$_creview" \
  PR_REVIEWER_ADJUDICATOR_ENABLED=false \
  pr_run_review_for_pr "$prjson" codex ) >"$d/out.log" 2>&1 || true
_assert_file_contains "pr_run_review_for_pr(codex): 外部ツール codex 起動" "$d/codex.log" "codex exec"
_assert_file_contains "pr_run_review_for_pr(codex): レビュー結果コメント投稿" "$d/gh.log" "pr comment 5"
_assert_file_not_contains "pr_run_review_for_pr(codex): approve なら needs-iteration 付与なし" "$d/gh.log" "--add-label needs-iteration"

# (d) qwen read-only invariant 違反（QWEN_MODIFY=1）→ workspace-modified で exec-error(rc3)
_work=$(_setup_repo qwenmodify)
d="$_TMP_ROOT/run-qwen-mod"; mkdir -p "$d"; : > "$d/gh.log"
prjson=$(_pr_json_for "$_work")
rc=0
( _src; _pr_common; cd "$_work"
  REPO=o/r GH_CALL_LOG="$d/gh.log" QWEN_RESULT_FILE="$_qreview" \
  QWEN_MODIFY=1 QWEN_MODIFY_FILE="f.txt" PR_REVIEWER_ADJUDICATOR_ENABLED=false \
  pr_run_review_for_pr "$prjson" qwen ) >"$d/out.log" 2>&1 || rc=$?
_assert_eq "pr_run_review_for_pr(qwen): read-only 違反 → rc3（exec-error）" "3" "$rc"
_assert_file_contains "pr_run_review_for_pr(qwen): workspace-modified エラーコメント" "$d/gh.log" "pr comment 5"

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
