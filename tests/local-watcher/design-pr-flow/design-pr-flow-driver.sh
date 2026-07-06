#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# design-pr-flow-driver.sh — 設計 PR フロー 3 モジュールの plain bash driver（M3-1）
#
#   対象モジュール:
#     - modules/pr-design-reviewer.sh   : 設計 PR 検出 → Qwen 自動レビュー → 判定パース
#     - modules/design-review-release.sh: 設計 PR merge 後の awaiting-design-review 解除
#     - modules/tasks-count-gate.sh     : tasks.md 件数ゲート（通常 / 警告 / エスカレーション）
#
#   検証観点（Issue #47 受入基準）:
#     1. 設計 PR 検出 → 自動レビュー起動 → 判定パース（approve / reject / VERDICT 欠落）
#        + read-only invariant / fail-closed / per-sha dedup / gate & 資産解決
#     2. design-review-release: merged 設計 PR 検出 → awaiting-design-review 解除 →
#        impl-resume 再入ハンドオフ（コメント + hidden marker）
#     3. tasks-count-gate: 閾値内 pass / 閾値超過で needs-decisions 人間エスカレーション
#
#   実装方針（既存 slot-worker-driver.sh 等の踏襲）:
#     - 実 qwen / gh API を叩かないよう PATH shadowing（fake qwen / fake gh）を使う。
#       fake qwen は stream-json result イベント（.result = Reviewer 応答本文）を emit し、
#       core_utils.sh の qwen_stream_result_text による抽出経路を再現する。
#       fake gh は全呼び出しを $GH_CALL_LOG に記録し、fixture JSON を返す（--jq も honor）。
#     - pdr_invoke_reviewer / pdr_resolve_spec_dir は実ローカル git（bare origin +
#       design ブランチに docs/specs/<N>-<slug>/ を commit）で offline に検証する。
#
#   配置: tests/local-watcher/design-pr-flow/design-pr-flow-driver.sh
#   依存: bash 4+, git, jq, timeout, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN_SRC="$_REPO_ROOT/local-watcher/bin"
_CORE_UTILS_SRC="$_BIN_SRC/modules/core_utils.sh"
_PDR_SRC="$_BIN_SRC/modules/pr-design-reviewer.sh"
_DRR_SRC="$_BIN_SRC/modules/design-review-release.sh"
_TC_SRC="$_BIN_SRC/modules/tasks-count-gate.sh"
_FIXTURES="$_DRV_DIR/fixtures"

for f in "$_CORE_UTILS_SRC" "$_PDR_SRC" "$_DRR_SRC" "$_TC_SRC"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-design-pr-flow-XXXXXX)"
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

# fake qwen: pr-design-reviewer.sh の Reviewer 起動を再現する。
#   - 全呼び出しを $QWEN_CALL_LOG に記録
#   - QWEN_PDR_MODIFY=1 → CWD の tracked file を書き換え（read-only invariant 違反の再現）
#   - QWEN_PDR_FAIL=1 → exit $QWEN_PDR_FAIL_RC（qwen 実行失敗の再現）
#   - それ以外 → stream-json の result イベントを emit（.result = $QWEN_PDR_RESPONSE_FILE の内容）
cat > "$_FAKE_BIN/qwen" <<'FAKE_QWEN'
#!/usr/bin/env bash
set -u
if [ -n "${QWEN_CALL_LOG:-}" ]; then
  { printf 'qwen'; for a in "$@"; do printf ' %q' "$a"; done; printf '\n'; } >> "$QWEN_CALL_LOG"
fi
if [ "${QWEN_PDR_MODIFY:-0}" = "1" ]; then
  printf 'reviewer illegally wrote this\n' >> "${QWEN_PDR_MODIFY_FILE:-README.md}"
fi
if [ "${QWEN_PDR_FAIL:-0}" = "1" ]; then
  echo "qwen exec boom" >&2
  exit "${QWEN_PDR_FAIL_RC:-1}"
fi
resp="${QWEN_PDR_RESPONSE_FILE:?QWEN_PDR_RESPONSE_FILE required}"
jq -c -n --rawfile r "$resp" '{type:"result",subtype:"success",is_error:false,result:$r,num_turns:3}'
exit 0
FAKE_QWEN
chmod +x "$_FAKE_BIN/qwen"

# fake gh: 全呼び出しを $GH_CALL_LOG に記録し、subcommand ごとに fixture を返す。--jq を honor。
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
_readf() { if [ -n "${1:-}" ] && [ -f "$1" ]; then cat "$1"; else printf '%s' "$2"; fi; }
case "${1:-}" in
  issue)
    case "${2:-}" in
      view)
        case "$jsonval" in
          *comments*) _emit "$(_readf "${GH_ISSUE_COMMENTS_FILE:-}" '{"comments":[]}')" ;;
          *)          _emit "$(_readf "${GH_ISSUE_LABELS_FILE:-}"   '{"labels":[]}')" ;;
        esac ;;
      list) _emit "$(_readf "${GH_ISSUE_LIST_FILE:-}" '[]')" ;;
      edit|comment) : ;;  # log-only
    esac ;;
  pr)
    case "${2:-}" in
      list) _emit "$(_readf "${GH_PR_LIST_FILE:-}" '[]')" ;;
      edit|comment) : ;;  # log-only
    esac ;;
  api) _emit "$(_readf "${GH_API_FILE:-}" '[]')" ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

export PATH="$_FAKE_BIN:$PATH"

# 現在のサブシェルに core_utils + 3 モジュールを source する共通ヘルパ。
_src() {
  REPO="${REPO:-o/r}"
  # shellcheck source=/dev/null
  . "$_CORE_UTILS_SRC"
  # shellcheck source=/dev/null
  . "$_TC_SRC"
  # shellcheck source=/dev/null
  . "$_DRR_SRC"
  # shellcheck source=/dev/null
  . "$_PDR_SRC"
}

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 1: tasks-count-gate（件数計数 / 分類 / gate / エスカレーション） ==="
# ═════════════════════════════════════════════════════════════════════════════

# tc_count_tasks（正準 regex: 最上位・未完了・deferrable のみ計上）
out=$( ( _src; tc_count_tasks "$_FIXTURES/tasks-count-normal.md" ) )
_assert_eq "tc_count_tasks: normal fixture → 5" "5" "$out"
out=$( ( _src; tc_count_tasks "$_FIXTURES/tasks-count-mixed.md" ) )
_assert_eq "tc_count_tasks: mixed（子/完了除外・deferrable 含む）→ 8" "8" "$out"
out=$( ( _src; tc_count_tasks "$_FIXTURES/tasks-count-escalate.md" ) )
_assert_eq "tc_count_tasks: escalate fixture → 12" "12" "$out"
rc=0; ( _src; tc_count_tasks "$_TMP_ROOT/no-such.md" ) >/dev/null 2>&1 || rc=$?
_assert_eq "tc_count_tasks: ファイル不在 → rc1" "1" "$rc"

# tc_classify（既定閾値 warn 8-10 / escalate ≥11）
_cls() { ( _src; TC_WARN_LOWER=8 TC_WARN_UPPER=10 TC_ESCALATE_LOWER=11 tc_classify "$1" ); }
_assert_eq "tc_classify: 5 → normal"    "normal"   "$(_cls 5)"
_assert_eq "tc_classify: 7 → normal"    "normal"   "$(_cls 7)"
_assert_eq "tc_classify: 8 → warn"      "warn"     "$(_cls 8)"
_assert_eq "tc_classify: 10 → warn"     "warn"     "$(_cls 10)"
_assert_eq "tc_classify: 11 → escalate" "escalate" "$(_cls 11)"
_assert_eq "tc_classify: 20 → escalate" "escalate" "$(_cls 20)"

# tc_should_run: opt-out / tasks.md 不在 / already needs-decisions
_TC_ENV="$_TMP_ROOT/tc"; mkdir -p "$_TC_ENV/docs/specs/9-foo"
cp "$_FIXTURES/tasks-count-mixed.md" "$_TC_ENV/docs/specs/9-foo/tasks.md"
rc=0; ( _src; REPO=o/r REPO_DIR="$_TC_ENV" NUMBER=9 SPEC_DIR_REL="docs/specs/9-foo" \
  LABEL_NEEDS_DECISIONS="needs-decisions" TC_ENABLED=false tc_should_run ) >/dev/null 2>&1 || rc=$?
_assert_eq "tc_should_run: TC_ENABLED=false → skip(rc1)" "1" "$rc"
rc=0; ( _src; REPO=o/r REPO_DIR="$_TC_ENV" NUMBER=9 SPEC_DIR_REL="docs/specs/missing" \
  LABEL_NEEDS_DECISIONS="needs-decisions" TC_ENABLED=true tc_should_run ) >/dev/null 2>&1 || rc=$?
_assert_eq "tc_should_run: tasks.md 不在 → skip(rc1)" "1" "$rc"
# already needs-decisions（fake gh issue view --json labels が付与済みを返す）
printf '%s' '{"labels":[{"name":"needs-decisions"}]}' > "$_TC_ENV/labels-nd.json"
rc=0; ( _src; REPO=o/r REPO_DIR="$_TC_ENV" NUMBER=9 SPEC_DIR_REL="docs/specs/9-foo" \
  LABEL_NEEDS_DECISIONS="needs-decisions" TC_ENABLED=true \
  GH_CALL_LOG="$_TC_ENV/gh0.log" GH_ISSUE_LABELS_FILE="$_TC_ENV/labels-nd.json" tc_should_run ) >/dev/null 2>&1 || rc=$?
_assert_eq "tc_should_run: 既に needs-decisions → skip(rc1)" "1" "$rc"
rc=0; ( _src; REPO=o/r REPO_DIR="$_TC_ENV" NUMBER=9 SPEC_DIR_REL="docs/specs/9-foo" \
  LABEL_NEEDS_DECISIONS="needs-decisions" TC_ENABLED=true \
  GH_CALL_LOG="$_TC_ENV/gh0b.log" tc_should_run ) >/dev/null 2>&1 || rc=$?
_assert_eq "tc_should_run: 有効 + tasks.md あり + 未ラベル → run(rc0)" "0" "$rc"

# tc_run_post_architect_check e2e（normal / warn / escalate）
_tc_run() { # $1 = tasks fixture ; env: NUMBER/SPEC_DIR_REL/logs
  local fixture="$1" scen="$2"
  local d="$_TC_ENV/$scen"; mkdir -p "$d/docs/specs/9-foo"
  cp "$_FIXTURES/$fixture" "$d/docs/specs/9-foo/tasks.md"
  ( _src; REPO=o/r REPO_DIR="$d" NUMBER=9 SPEC_DIR_REL="docs/specs/9-foo" \
    TC_ENABLED=true TC_WARN_LOWER=8 TC_WARN_UPPER=10 TC_ESCALATE_LOWER=11 \
    LABEL_NEEDS_DECISIONS="needs-decisions" \
    GH_CALL_LOG="$d/gh.log" tc_run_post_architect_check ) >/dev/null 2>&1 || true
  echo "$d/gh.log"
}
gl=$(_tc_run tasks-count-normal.md normal)
_assert_file_not_contains "tasks-count normal(5): needs-decisions 付与なし" "$gl" "--add-label needs-decisions"
_assert_file_not_contains "tasks-count normal(5): コメント投稿なし"        "$gl" "issue comment"
gl=$(_tc_run tasks-count-mixed.md warn)
_assert_file_contains     "tasks-count warn(8): 警告コメント投稿"          "$gl" "issue comment"
_assert_file_not_contains "tasks-count warn(8): needs-decisions 付与なし"  "$gl" "--add-label needs-decisions"
gl=$(_tc_run tasks-count-escalate.md escalate)
_assert_file_contains     "tasks-count escalate(12): エスカレーションコメント投稿" "$gl" "issue comment"
_assert_file_contains     "tasks-count escalate(12): needs-decisions 人間エスカレーション" "$gl" "--add-label needs-decisions"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 2: pr-design-reviewer（純粋関数: gate / classify / parse / validate） ==="
# ═════════════════════════════════════════════════════════════════════════════

rc=0; ( _src; DESIGN_REVIEWER_ENABLED=true  pdr_gate_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_gate_enabled: ON → rc0"  "0" "$rc"
rc=0; ( _src; DESIGN_REVIEWER_ENABLED=false pdr_gate_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_gate_enabled: false → rc1" "1" "$rc"

rc=0; ( _src; DESIGN_REVIEWER_HEAD_PATTERN='^qwen/issue-[0-9]+-design-' \
  pdr_classify_design_pr "qwen/issue-42-design-foo" ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_classify_design_pr: qwen/issue-42-design-* → design(rc0)" "0" "$rc"
rc=0; ( _src; DESIGN_REVIEWER_HEAD_PATTERN='^qwen/issue-[0-9]+-design-' \
  pdr_classify_design_pr "qwen/issue-42-impl-foo" ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_classify_design_pr: impl PR → 非design(rc1)" "1" "$rc"

# pdr_parse_verdict（text: approve / reject / VERDICT 欠落 / JSON）
tsv=$( ( _src; pdr_parse_verdict text < "$_FIXTURES/response-approve.txt" ) )
_assert_eq "pdr_parse_verdict: text approve → verdict" "approve" "$(printf '%s' "$tsv" | cut -f1)"
tsv=$( ( _src; pdr_parse_verdict text < "$_FIXTURES/response-reject.txt" ) )
_assert_eq "pdr_parse_verdict: text reject → verdict"  "reject"  "$(printf '%s' "$tsv" | cut -f1)"
rc=0; ( _src; pdr_parse_verdict text < "$_FIXTURES/response-missing-verdict.txt" ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_parse_verdict: VERDICT 欠落 → parse 失敗(rc1)" "1" "$rc"
printf '%s' '{"verdict":"reject","ac_coverage":{"reason":"a"},"design_tasks_alignment":{"reason":"b"},"traceability":{"reason":"c"}}' > "$_TMP_ROOT/resp.json"
tsv=$( ( _src; pdr_parse_verdict json < "$_TMP_ROOT/resp.json" ) )
_assert_eq "pdr_parse_verdict: JSON reject → verdict" "reject" "$(printf '%s' "$tsv" | cut -f1)"

# pdr_validate_verdict
rc=0; ( _src; pdr_validate_verdict approve a b c ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_validate_verdict: approve + 3 reason → valid(rc0)" "0" "$rc"
rc=0; ( _src; pdr_validate_verdict approve "" b c ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_validate_verdict: reason 空 → invalid(rc1)" "1" "$rc"
rc=0; ( _src; pdr_validate_verdict maybe a b c ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_validate_verdict: 不正 verdict → invalid(rc1)" "1" "$rc"

# pdr_already_processed（per-sha dedup / fake gh api comments）
printf '%s' '[{"body":"<!-- idd-qwen:pr-design-reviewer sha=abc1234 kind=decision -->"}]' > "$_TMP_ROOT/api-hit.json"
rc=0; ( _src; REPO=o/r GH_CALL_LOG="$_TMP_ROOT/gha1.log" GH_API_FILE="$_TMP_ROOT/api-hit.json" \
  pdr_already_processed 5 abc1234 ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_already_processed: 同一 sha marker あり → 処理済み(rc0)" "0" "$rc"
rc=0; ( _src; REPO=o/r GH_CALL_LOG="$_TMP_ROOT/gha2.log" GH_API_FILE="$_TMP_ROOT/api-hit.json" \
  pdr_already_processed 5 deadbee ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_already_processed: 別 sha → 未処理(rc1)" "1" "$rc"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 3: pr-design-reviewer e2e（qwen 起動 + spec head 取得 + read-only + fail-closed） ==="
# ═════════════════════════════════════════════════════════════════════════════

# design ブランチ（docs/specs/42-foo/{requirements,design,tasks}.md）を持つローカル origin を構築。
_PDR_REPO_DIR=""
_setup_pdr_repo() {
  local root="$_TMP_ROOT/pdr-git"
  rm -rf "$root"; mkdir -p "$root"
  local seed="$root/seed"
  mkdir -p "$seed"; git -C "$seed" init -q -b main
  git -C "$seed" config user.email t@e.com; git -C "$seed" config user.name t
  echo "# seed" > "$seed/README.md"
  git -C "$seed" add -A; git -C "$seed" -c commit.gpgsign=false commit -qm init
  git -C "$seed" checkout -q -b qwen/issue-42-design-foo
  mkdir -p "$seed/docs/specs/42-foo"
  printf '# Requirements\n\n### 1.1 foo\nThe Foo Service shall bar.\n' > "$seed/docs/specs/42-foo/requirements.md"
  printf '# Design\n\n## Components and Interfaces\nFooService\n' > "$seed/docs/specs/42-foo/design.md"
  printf '# Tasks\n\n- [ ] 1. impl\n  - _Requirements: 1.1_\n  - _Boundary: FooService_\n' > "$seed/docs/specs/42-foo/tasks.md"
  git -C "$seed" add -A; git -C "$seed" -c commit.gpgsign=false commit -qm "design spec"
  git -C "$seed" checkout -q main
  git clone -q --bare "$seed" "$root/origin.git"
  git clone -q "$root/origin.git" "$root/repo"
  git -C "$root/repo" config user.email t@e.com; git -C "$root/repo" config user.name t
  git -C "$root/repo" fetch -q origin
  _PDR_REPO_DIR="$root/repo"
}
_setup_pdr_repo
_DESIGN_SHA="$(git -C "$_PDR_REPO_DIR" rev-parse origin/qwen/issue-42-design-foo)"

# pdr_resolve_spec_dir_from_head_ref（head ブランチの docs/specs/<N>- を解決）
out=$( ( _src; cd "$_PDR_REPO_DIR"; REPO=o/r \
  pdr_resolve_spec_dir_from_head_ref "qwen/issue-42-design-foo" ) )
_assert_eq "pdr_resolve_spec_dir: head ブランチから docs/specs/42-foo を解決" "docs/specs/42-foo" "$out"

# pdr_invoke_reviewer: approve 応答 → rc0 + 応答テキストに VERDICT: approve
out="$( ( _src; cd "$_PDR_REPO_DIR"; \
  REPO=o/r DESIGN_REVIEWER_PROMPT='Review {SPEC_DIR}: {REQUIREMENTS_MD} / {DESIGN_MD} / {TASKS_MD}' \
  DESIGN_REVIEWER_MODEL="design-model-x" DESIGN_REVIEWER_WALL_TIME="5m" \
  QWEN_CALL_LOG="$_TMP_ROOT/qwen-pdr.log" QWEN_PDR_RESPONSE_FILE="$_FIXTURES/response-approve.txt" \
  pdr_invoke_reviewer 5 "$_DESIGN_SHA" "qwen/issue-42-design-foo" "main" "docs/specs/42-foo" ) )"
rc=$?
_assert_eq "pdr_invoke_reviewer: approve 応答 → rc0" "0" "$rc"
if printf '%s' "$out" | grep -qF "VERDICT: approve"; then
  _ok "pdr_invoke_reviewer: stream-json から Reviewer 応答テキストを抽出（VERDICT: approve）"
else
  _bad "pdr_invoke_reviewer: stream-json から Reviewer 応答テキストを抽出（VERDICT: approve）"
  printf '    got: %q\n' "$out" >&2
fi
_assert_file_contains "pdr_invoke_reviewer: qwen は DESIGN_REVIEWER_MODEL で起動" \
  "$_TMP_ROOT/qwen-pdr.log" "--model design-model-x"
_assert_file_contains "pdr_invoke_reviewer: 壁時間は DESIGN_REVIEWER_WALL_TIME（--max-wall-time）" \
  "$_TMP_ROOT/qwen-pdr.log" "--max-wall-time 5m"
_assert_file_contains "pdr_invoke_reviewer: stream-json 出力形式で起動" \
  "$_TMP_ROOT/qwen-pdr.log" "--output-format stream-json"

# pdr_invoke_reviewer: spec_dir_rel 空 → fail-closed(rc3)
rc=0; ( _src; cd "$_PDR_REPO_DIR"; REPO=o/r DESIGN_REVIEWER_PROMPT='x {SPEC_DIR}' \
  QWEN_PDR_RESPONSE_FILE="$_FIXTURES/response-approve.txt" \
  pdr_invoke_reviewer 5 "$_DESIGN_SHA" "qwen/issue-42-design-foo" "main" "" ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_invoke_reviewer: spec dir 解決不能 → fail-closed(rc3)" "3" "$rc"

# pdr_invoke_reviewer: qwen 実行失敗 → rc1（pending 据え置き）
rc=0; ( _src; cd "$_PDR_REPO_DIR"; REPO=o/r DESIGN_REVIEWER_PROMPT='x {SPEC_DIR}' \
  QWEN_PDR_RESPONSE_FILE="$_FIXTURES/response-approve.txt" QWEN_PDR_FAIL=1 QWEN_PDR_FAIL_RC=2 \
  pdr_invoke_reviewer 5 "$_DESIGN_SHA" "qwen/issue-42-design-foo" "main" "docs/specs/42-foo" ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_invoke_reviewer: qwen 非ゼロ終了 → rc1" "1" "$rc"

# pdr_invoke_reviewer: workspace 改変（read-only 違反）→ rc2 + tracked 変更は破棄
rc=0; ( _src; cd "$_PDR_REPO_DIR"; REPO=o/r DESIGN_REVIEWER_PROMPT='x {SPEC_DIR}' \
  QWEN_PDR_RESPONSE_FILE="$_FIXTURES/response-approve.txt" QWEN_PDR_MODIFY=1 QWEN_PDR_MODIFY_FILE="README.md" \
  pdr_invoke_reviewer 5 "$_DESIGN_SHA" "qwen/issue-42-design-foo" "main" "docs/specs/42-foo" ) >/dev/null 2>&1 || rc=$?
_assert_eq "pdr_invoke_reviewer: workspace 改変（read-only 違反）→ rc2" "2" "$rc"
if [ -z "$(git -C "$_PDR_REPO_DIR" status --porcelain)" ]; then
  _ok "pdr_invoke_reviewer: read-only 違反後に tracked 変更を破棄（git checkout -- .）"
else
  _bad "pdr_invoke_reviewer: read-only 違反後に tracked 変更を破棄（git checkout -- .）"
fi

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 4: pr-design-reviewer オーケストレーション（run_review_for_pr / process） ==="
# ═════════════════════════════════════════════════════════════════════════════

_pr_json() { # $1 = sha
  printf '{"number":5,"headRefName":"qwen/issue-42-design-foo","headRefOid":"%s","baseRefName":"main","url":"https://github.com/o/r/pull/5"}' "$1"
}
# 共通 env で pdr_run_review_for_pr を起動し gh.log を返す
_run_pdr() { # $1 = response fixture ; $2 = api file(dedup) ; $3 = scen
  local resp="$1" apifile="$2" scen="$3"
  local d="$_TMP_ROOT/pdr-$scen"; mkdir -p "$d"; : > "$d/gh.log"
  ( _src; cd "$_PDR_REPO_DIR"; \
    REPO=o/r DESIGN_REVIEWER_PROMPT='Review {SPEC_DIR}: {REQUIREMENTS_MD}' \
    DESIGN_REVIEWER_MODEL="design-model-x" DESIGN_REVIEWER_WALL_TIME="5m" DESIGN_REVIEWER_OUTPUT_FORMAT=text \
    LABEL_NEEDS_ITERATION="needs-iteration" BASE_BRANCH=main \
    GH_CALL_LOG="$d/gh.log" GH_API_FILE="$apifile" \
    QWEN_PDR_RESPONSE_FILE="$_FIXTURES/$resp" \
    pdr_run_review_for_pr "$(_pr_json "$_DESIGN_SHA")" ) >"$d/out.log" 2>&1 || true
  echo "$d"
}
printf '%s' '[]' > "$_TMP_ROOT/api-empty.json"

d=$(_run_pdr response-approve.txt "$_TMP_ROOT/api-empty.json" approve)
_assert_file_contains "run_review_for_pr(approve): needs-iteration 解消（--remove-label）" \
  "$d/gh.log" "pr edit 5 --repo o/r --remove-label needs-iteration"
_assert_file_contains "run_review_for_pr(approve): 判定コメント投稿" "$d/gh.log" "pr comment 5"
_assert_file_contains "run_review_for_pr(approve): decision marker（idd-qwen）" "$d/out.log" "verdict=approve"

d=$(_run_pdr response-reject.txt "$_TMP_ROOT/api-empty.json" reject)
_assert_file_contains "run_review_for_pr(reject): needs-iteration 付与（--add-label）" \
  "$d/gh.log" "pr edit 5 --repo o/r --add-label needs-iteration"

d=$(_run_pdr response-missing-verdict.txt "$_TMP_ROOT/api-empty.json" missing)
_assert_file_contains "run_review_for_pr(VERDICT欠落): 保守的 approve（--remove-label / false-reject 回避）" \
  "$d/gh.log" "pr edit 5 --repo o/r --remove-label needs-iteration"
_assert_file_contains "run_review_for_pr(VERDICT欠落): 保守的 approve へフォールバックの WARN" \
  "$d/out.log" "保守的に approve"

# publish 未移植 guard（pr_publish_qwen_status 不在）→ no-op ログ
_assert_file_contains "run_review_for_pr: qwen-review publish は M4-2 未移植で skip（no-op）" \
  "$d/out.log" "publish 未移植のため skip"

# per-sha dedup: marker 済み → skip（qwen 未起動）
printf '%s' "$(jq -c -n --arg s "$_DESIGN_SHA" '[{body:("<!-- idd-qwen:pr-design-reviewer sha=" + $s + " kind=decision -->")}]')" > "$_TMP_ROOT/api-dedup.json"
d=$(_run_pdr response-approve.txt "$_TMP_ROOT/api-dedup.json" dedup)
_assert_file_contains "run_review_for_pr: 同一 sha 判定済み → skip" "$d/out.log" "既に判定済み"
_assert_file_not_contains "run_review_for_pr: dedup skip 時はラベル操作なし" "$d/gh.log" "pr edit 5"

# process_pr_design_reviewer: gate OFF → 完全 no-op（gh 呼び出しゼロ）
d="$_TMP_ROOT/pdr-gateoff"; mkdir -p "$d"; : > "$d/gh.log"
( _src; cd "$_PDR_REPO_DIR"; REPO=o/r DESIGN_REVIEWER_ENABLED=false GH_CALL_LOG="$d/gh.log" \
  process_pr_design_reviewer ) >/dev/null 2>&1 || true
if [ ! -s "$d/gh.log" ]; then _ok "process_pr_design_reviewer: gate OFF → gh 呼び出しゼロ"; else
  _bad "process_pr_design_reviewer: gate OFF → gh 呼び出しゼロ"; fi

# process_pr_design_reviewer: プロンプト資産解決不能 → WARN + no-op
d="$_TMP_ROOT/pdr-noasset"; mkdir -p "$d"; : > "$d/gh.log"
( _src; cd "$_PDR_REPO_DIR"; REPO=o/r DESIGN_REVIEWER_ENABLED=true DESIGN_REVIEWER_PROMPT="" HOME="$d/nohome" \
  GH_CALL_LOG="$d/gh.log" process_pr_design_reviewer ) >"$d/out.log" 2>&1 || true
_assert_file_contains "process_pr_design_reviewer: 資産解決不能 → WARN skip" "$d/out.log" "プロンプトテンプレート未解決"
if [ ! -s "$d/gh.log" ]; then _ok "process_pr_design_reviewer: 資産解決不能 → gh 呼び出しゼロ（冪等再試行）"; else
  _bad "process_pr_design_reviewer: 資産解決不能 → gh 呼び出しゼロ（冪等再試行）"; fi

# process_pr_design_reviewer: 候補 fetch → dispatch（fake gh pr list が設計 PR 1 件を返す）
d="$_TMP_ROOT/pdr-process"; mkdir -p "$d"; : > "$d/gh.log"
printf '%s' "$(jq -c -n --arg s "$_DESIGN_SHA" \
  '[{number:5,headRefName:"qwen/issue-42-design-foo",headRefOid:$s,baseRefName:"main",isDraft:false,url:"https://github.com/o/r/pull/5",headRepositoryOwner:{login:"o"}}]')" > "$d/prlist.json"
( _src; cd "$_PDR_REPO_DIR"; \
  REPO=o/r DESIGN_REVIEWER_ENABLED=true DESIGN_REVIEWER_PROMPT='Review {SPEC_DIR}: {REQUIREMENTS_MD}' \
  DESIGN_REVIEWER_MODEL="design-model-x" DESIGN_REVIEWER_WALL_TIME="5m" DESIGN_REVIEWER_MAX_PRS=5 \
  DESIGN_REVIEWER_HEAD_PATTERN='^qwen/issue-[0-9]+-design-' DESIGN_REVIEWER_OUTPUT_FORMAT=text \
  LABEL_NEEDS_ITERATION="needs-iteration" BASE_BRANCH=main \
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" GH_API_FILE="$_TMP_ROOT/api-empty.json" \
  QWEN_PDR_RESPONSE_FILE="$_FIXTURES/response-approve.txt" \
  process_pr_design_reviewer ) >"$d/out.log" 2>&1 || true
_assert_file_contains "process_pr_design_reviewer: 設計 PR 検出 → 自動レビュー → approve で needs-iteration 解消" \
  "$d/gh.log" "pr edit 5 --repo o/r --remove-label needs-iteration"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 5: design-review-release（merged 設計 PR 検出 → awaiting-design-review 解除） ==="
# ═════════════════════════════════════════════════════════════════════════════

# drr_find_merged_design_pr: strict prefix 一致 → PR 番号 / トークンノイズ → 空
printf '%s' '[{"number":12,"headRefName":"qwen/issue-7-design-foo","mergedAt":"2026-01-01T00:00:00Z"}]' > "$_TMP_ROOT/drr-hit.json"
out=$( ( _src; REPO=o/r DRR_GH_TIMEOUT=60 GH_CALL_LOG="$_TMP_ROOT/drr1.log" GH_PR_LIST_FILE="$_TMP_ROOT/drr-hit.json" \
  drr_find_merged_design_pr 7 ) )
_assert_eq "drr_find_merged_design_pr: qwen/issue-7-design-* merged → #12" "12" "$out"
printf '%s' '[{"number":12,"headRefName":"qwen/issue-77-design-foo","mergedAt":"2026-01-01T00:00:00Z"}]' > "$_TMP_ROOT/drr-noise.json"
out=$( ( _src; REPO=o/r DRR_GH_TIMEOUT=60 GH_CALL_LOG="$_TMP_ROOT/drr2.log" GH_PR_LIST_FILE="$_TMP_ROOT/drr-noise.json" \
  drr_find_merged_design_pr 7 ) )
_assert_eq "drr_find_merged_design_pr: strict prefix 不一致（#77 ノイズ）→ 空" "" "$out"

# drr_already_processed: marker あり/なし
printf '%s' '{"comments":[{"body":"<!-- idd-qwen:design-review-release issue=7 pr=12 -->"}]}' > "$_TMP_ROOT/drr-comments-hit.json"
out=$( ( _src; REPO=o/r DRR_GH_TIMEOUT=60 GH_CALL_LOG="$_TMP_ROOT/drr3.log" GH_ISSUE_COMMENTS_FILE="$_TMP_ROOT/drr-comments-hit.json" \
  drr_already_processed 7 ) )
_assert_eq "drr_already_processed: marker あり → true" "true" "$out"
out=$( ( _src; REPO=o/r DRR_GH_TIMEOUT=60 GH_CALL_LOG="$_TMP_ROOT/drr4.log" \
  drr_already_processed 7 ) )
_assert_eq "drr_already_processed: marker なし → false" "false" "$out"

# drr_remove_label_and_comment: ラベル除去 + コメント（marker 付き）
d="$_TMP_ROOT/drr-remove"; mkdir -p "$d"; : > "$d/gh.log"
( _src; REPO=o/r DRR_GH_TIMEOUT=60 LABEL_AWAITING_DESIGN="awaiting-design-review" \
  GH_CALL_LOG="$d/gh.log" drr_remove_label_and_comment 7 12 ) >/dev/null 2>&1 || true
_assert_file_contains "drr_remove_label_and_comment: awaiting-design-review 除去" \
  "$d/gh.log" "issue edit 7 --repo o/r --remove-label awaiting-design-review"
_assert_file_contains "drr_remove_label_and_comment: ステータスコメント投稿" "$d/gh.log" "issue comment 7"

# process_design_review_release: gate OFF → no-op
d="$_TMP_ROOT/drr-gateoff"; mkdir -p "$d"; : > "$d/gh.log"
( _src; REPO=o/r DESIGN_REVIEW_RELEASE_ENABLED=false GH_CALL_LOG="$d/gh.log" \
  process_design_review_release ) >/dev/null 2>&1 || true
if [ ! -s "$d/gh.log" ]; then _ok "process_design_review_release: gate OFF → gh 呼び出しゼロ"; else
  _bad "process_design_review_release: gate OFF → gh 呼び出しゼロ"; fi

# process_design_review_release e2e: awaiting Issue + merged 設計 PR → ラベル解除（impl-resume 再入）
d="$_TMP_ROOT/drr-e2e"; mkdir -p "$d"; : > "$d/gh.log"
printf '%s' '[{"number":7,"title":"Add Foo","url":"https://github.com/o/r/issues/7","labels":[{"name":"awaiting-design-review"}]}]' > "$d/issues.json"
printf '%s' '[{"number":12,"headRefName":"qwen/issue-7-design-foo","mergedAt":"2026-01-01T00:00:00Z"}]' > "$d/prlist.json"
printf '%s' '{"comments":[]}' > "$d/comments.json"
( _src; REPO=o/r DESIGN_REVIEW_RELEASE_ENABLED=true DESIGN_REVIEW_RELEASE_MAX_ISSUES=10 \
  DESIGN_REVIEW_RELEASE_HEAD_PATTERN='^qwen/issue-[0-9]+-design-' DRR_GH_TIMEOUT=60 \
  LABEL_AWAITING_DESIGN="awaiting-design-review" LABEL_FAILED="qwen-failed" \
  LABEL_NEEDS_DECISIONS="needs-decisions" LABEL_NEEDS_ITERATION="needs-iteration" \
  GH_CALL_LOG="$d/gh.log" GH_ISSUE_LIST_FILE="$d/issues.json" GH_PR_LIST_FILE="$d/prlist.json" \
  GH_ISSUE_COMMENTS_FILE="$d/comments.json" \
  process_design_review_release ) >"$d/out.log" 2>&1 || true
_assert_file_contains "process_design_review_release: 設計 PR merge 検出 → awaiting-design-review 解除" \
  "$d/gh.log" "issue edit 7 --repo o/r --remove-label awaiting-design-review"
_assert_file_contains "process_design_review_release: impl-resume 再入コメント投稿" "$d/gh.log" "issue comment 7"
_assert_file_contains "process_design_review_release: サマリ removed=1" "$d/out.log" "removed=1"

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
