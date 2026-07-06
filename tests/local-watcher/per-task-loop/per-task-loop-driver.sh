#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# per-task-loop-driver.sh — modules/per-task-loop*.sh（per-task TDD ループ family）
#                           の plain bash driver（Issue #43 / M2-2）
#
# 検証観点（Issue #43 受入基準）:
#   1. tasks.md パース: pt_extract_pending_tasks（numeric 階層昇順 / `- [ ]*` deferrable
#      除外 / `- [x]` 除外）、`- [ ]`→`- [x]` 行内編集の検出（pt_check_task_completed）、
#      pt_has_subtasks
#   2. 進捗 commit メッセージ `docs(tasks): mark <id> as done` の解決
#      （pt_resolve_diff_range: 単記 / suffix 付き / 連記 fallback / false positive 防止）
#      と、fake qwen + 使い捨て repo によるタスクごと独立セッション実行 +
#      進捗 commit 積み上げ（run_per_task_loop e2e）
#   3. fail-fast: pt_check_fail_fast（共有 Finding tuple + テスト差分なしで成立 /
#      テスト差分ありで不成立 / snapshot 不在で不成立）
#   4. exit 53（--max-session-turns 到達）がタスク失敗として分類される
#      （run_per_task_implementer rc=1 / run_per_task_loop → per-task-implementer-failed /
#      Reviewer は拡張 turn 予算で 1 回だけ再実行後 rc=6）
#   5. 未移植モジュール向け fallback shim（per_task_loop_init）と post-marker 判定
#
# 実装方針: 実 qwen / gh を叩かないよう PATH shadowing（fake qwen / fake gh）を使う。
#   git 操作を伴うテストはすべて一時ディレクトリの使い捨て git repo で行う。
#   本体残置 helper（extract_review_result_token / parse_review_result）と watcher-config
#   残置 helper（reviewer_is_error_max_turns 等）は、実ファイルから関数定義を隔離抽出して
#   source する（コピー定義との乖離を防ぐ）。
#
# 配置: tests/local-watcher/per-task-loop/per-task-loop-driver.sh
# 依存: bash 4+, git, jq, awk, sed（システム）/ mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN_SRC="$_REPO_ROOT/local-watcher/bin"
_CORE_UTILS_SRC="$_BIN_SRC/modules/core_utils.sh"
_PT_LOOP_SRC="$_BIN_SRC/modules/per-task-loop.sh"
_PT_DIFFRANGE_SRC="$_BIN_SRC/modules/per-task-loop-diffrange.sh"
_PT_EXEC_SRC="$_BIN_SRC/modules/per-task-loop-exec.sh"
_PT_PROMPT_SRC="$_BIN_SRC/modules/per-task-loop-prompt.sh"
_WATCHER_SRC="$_BIN_SRC/qwen-issue-watcher.sh"
_CONFIG_SRC="$_BIN_SRC/watcher-config.sh"
_FIXTURES="$_DRV_DIR/fixtures"

for f in "$_CORE_UTILS_SRC" "$_PT_LOOP_SRC" "$_PT_DIFFRANGE_SRC" "$_PT_EXEC_SRC" \
         "$_PT_PROMPT_SRC" "$_WATCHER_SRC" "$_CONFIG_SRC"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-per-task-loop-drv-XXXXXX)"
cleanup() { rm -rf "$_TMP_ROOT"; }
trap cleanup EXIT

_pass=0
_fail=0
_failed=()

_ok()  { _pass=$((_pass + 1)); printf '  ok   %s\n' "$1"; }
_bad() { _fail=$((_fail + 1)); _failed+=("$1"); printf '  FAIL %s\n' "$1"; }

_assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    _ok "$label"
  else
    _bad "$label"
    printf '    expected: %q  actual: %q\n' "$expected" "$actual" >&2
  fi
}

_assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    _ok "$label"
  else
    _bad "$label"
    printf '    expected to contain: %q\n    actual: %s\n' "$needle" "$haystack" >&2
  fi
}

_assert_not_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    _bad "$label"
    printf '    expected NOT to contain: %q\n' "$needle" >&2
  else
    _ok "$label"
  fi
}

_assert_file_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then
    _ok "$label"
  else
    _bad "$label"
    printf '    expected file %s to contain: %q\n' "$file" "$needle" >&2
    if [ -f "$file" ]; then sed 's/^/      /' "$file" | tail -40 >&2; fi
  fi
}

# ─── 本体残置 helper の隔離抽出（qwen-issue-watcher.sh / watcher-config.sh から）───
# per-task-loop-exec.sh が参照する extract_review_result_token / parse_review_result
# （本体残置）と reviewer_normalize_extended_max_turns / reviewer_is_error_max_turns
# （watcher-config.sh 残置 / Qwen 適応: exit code 判定）を、トップレベル副作用を持つ
# 実ファイルを source せずに関数定義だけ抽出して読み込む。
_EXTRACTED_FNS="$_TMP_ROOT/extracted-fns.sh"
{
  awk '/^extract_review_result_token\(\) \{/,/^\}/' "$_WATCHER_SRC"
  awk '/^parse_review_result\(\) \{/,/^\}/' "$_WATCHER_SRC"
  awk '/^reviewer_normalize_extended_max_turns\(\) \{/,/^\}/' "$_CONFIG_SRC"
  awk '/^reviewer_is_error_max_turns\(\) \{/,/^\}/' "$_CONFIG_SRC"
} > "$_EXTRACTED_FNS"
for fn in extract_review_result_token parse_review_result reviewer_is_error_max_turns; do
  grep -q "^${fn}() {" "$_EXTRACTED_FNS" || { echo "ERROR: 関数抽出失敗: $fn" >&2; exit 2; }
done

# ─── fake CLI 群（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"

# fake qwen:
#   - 呼び出しごとに `qwen model=<m> turns=<n> wall=<w>` を $QWEN_CALL_LOG に 1 行記録
#   - 動作は FAKE_QWEN_MODE（dev モデル向け）/ FAKE_QWEN_REVIEWER_MODE（reviewer モデル向け）
#     で切替:
#       exit53    : result イベント（error_max_turns 相当）を出して exit 53
#       implement : $FAKE_REPO_DIR の $FAKE_TASKS_REL から最初の未完了 task を行内編集で
#                   `- [ ]`→`- [x]` に flip し `docs(tasks): mark <id> as done` を commit
#       approve   : $FAKE_REPO_DIR/$FAKE_SPEC_DIR_REL/review-notes.md に RESULT: approve を書く
#       noop      : 何もせず成功（進捗ゼロ / review-notes 未生成の再現）
cat > "$_FAKE_BIN/qwen" <<'FAKE_QWEN'
#!/usr/bin/env bash
set -u
model=""; turns=""; wall=""; prev=""
for a in "$@"; do
  case "$prev" in
    --model) model="$a" ;;
    --max-session-turns) turns="$a" ;;
    --max-wall-time) wall="$a" ;;
  esac
  prev="$a"
done
if [ -n "${QWEN_CALL_LOG:-}" ]; then
  printf 'qwen model=%s turns=%s wall=%s\n' "$model" "$turns" "$wall" >> "$QWEN_CALL_LOG"
fi
mode="${FAKE_QWEN_MODE:-noop}"
if [ "$model" = "${FAKE_REVIEWER_MODEL:-rev-model-x}" ]; then
  mode="${FAKE_QWEN_REVIEWER_MODE:-approve}"
fi
case "$mode" in
  exit53)
    printf '%s\n' '{"type":"result","subtype":"error_max_turns","is_error":true,"result":"","num_turns":53}'
    exit 53
    ;;
  implement)
    cd "${FAKE_REPO_DIR:?}"
    tid=$(grep -m1 -E '^- \[ \] [0-9]+(\.[0-9]+)*\.? ' "${FAKE_TASKS_REL:?}" \
      | sed -E 's/^- \[ \] ([0-9]+(\.[0-9]+)*)\.? .*/\1/' || true)
    if [ -n "$tid" ]; then
      tid_re="${tid//./\\.}"
      sed -i -E "s/^- \[ \] (${tid_re})(\.?) /- [x] \1\2 /" "$FAKE_TASKS_REL"
      git add "$FAKE_TASKS_REL"
      git -c commit.gpgsign=false commit -qm "docs(tasks): mark ${tid} as done"
    fi
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"done","num_turns":3}'
    exit 0
    ;;
  approve)
    mkdir -p "${FAKE_REPO_DIR:?}/${FAKE_SPEC_DIR_REL:?}"
    printf '## Summary\n\nverified.\n\nRESULT: approve\n' > "$FAKE_REPO_DIR/$FAKE_SPEC_DIR_REL/review-notes.md"
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"approve","num_turns":3}'
    exit 0
    ;;
  noop|*)
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"done","num_turns":1}'
    exit 0
    ;;
esac
FAKE_QWEN
chmod +x "$_FAKE_BIN/qwen"

# fake gh: 全呼び出しを $GH_CALL_LOG へ記録（escalation 経路の観測用）。view は空 JSON。
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then
  printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"
fi
case "${1:-} ${2:-}" in
  "issue view") echo '{"comments":[]}' ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

export PATH="$_FAKE_BIN:$PATH"

# ─── 共通 source ヘルパー ───
# per-task-loop family + core_utils + 隔離抽出 helper を現在のサブシェルに source する。
# per_task_loop_init は module loader の `<mod>_init` フック相当として明示的に呼ぶ。
_src() {
  # 以下のグローバル変数は source される module 群（prompt builder / runner / escalation）
  # の関数が参照する（module 単体解析では cross-file 可視性がなく SC2034 が誤検知される）。
  # shellcheck disable=SC2034
  REPO="o/r"
  # shellcheck disable=SC2034
  REPO_SLUG="o-r"
  NUMBER="${NUMBER:-9}"
  # shellcheck disable=SC2034
  TITLE="Add Foo"
  # shellcheck disable=SC2034
  URL="https://github.com/o/r/issues/9"
  # shellcheck disable=SC2034
  BODY="fixture body"
  # shellcheck disable=SC2034
  BRANCH="qwen/issue-9-impl-add-foo"
  BASE_BRANCH="${BASE_BRANCH:-main}"
  # shellcheck disable=SC2034
  MODE="impl"
  SPEC_DIR_REL="${SPEC_DIR_REL:-docs/specs/9-add-foo}"
  # shellcheck disable=SC2034
  CLAUDE_HOOK_ARGS=()
  DEV_MODEL="${DEV_MODEL:-dev-model-x}"
  DEV_MAX_TURNS="${DEV_MAX_TURNS:-60}"
  DEV_WALL_TIME="${DEV_WALL_TIME:-45m}"
  REVIEWER_MODEL="${REVIEWER_MODEL:-rev-model-x}"
  REVIEWER_MAX_TURNS="${REVIEWER_MAX_TURNS:-7}"
  REVIEWER_MAX_TURNS_EXTENDED="${REVIEWER_MAX_TURNS_EXTENDED:-14}"
  REVIEWER_WALL_TIME="${REVIEWER_WALL_TIME:-9m}"
  POST_MARKER_DOCS_ALLOWLIST="${POST_MARKER_DOCS_ALLOWLIST:-**/impl-notes.md,docs/specs/**/*.md}"
  # shellcheck source=/dev/null
  . "$_CORE_UTILS_SRC"
  # shellcheck source=/dev/null
  . "$_PT_DIFFRANGE_SRC"
  # shellcheck source=/dev/null
  . "$_PT_EXEC_SRC"
  # shellcheck source=/dev/null
  . "$_PT_PROMPT_SRC"
  # shellcheck source=/dev/null
  . "$_PT_LOOP_SRC"
  per_task_loop_init >/dev/null
  # shellcheck source=/dev/null
  . "$_EXTRACTED_FNS"
}

# 使い捨て git repo を作る。$1 = dir。main に初期 commit を積む。
_mk_repo() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "tester"
  echo "# seed" > "$dir/README.md"
  git -C "$dir" add -A
  git -C "$dir" -c commit.gpgsign=false commit -qm "init"
}

_commit_all() { # $1 = dir, $2 = message
  git -C "$1" add -A
  git -C "$1" -c commit.gpgsign=false commit -qm "$2"
}

_head_sha() { git -C "$1" rev-parse HEAD; }

echo "=== Section 1: tasks.md パース（抽出 / 行内編集検出 / deferrable 扱い） ==="

out=$( ( _src; pt_extract_pending_tasks "$_FIXTURES/tasks-mixed.md" ) )
_assert_eq "extract_pending: numeric 階層昇順（1 < 1.2 < 1.10 < 2 / sort -V）" \
  "1
1.2
1.10
2" "$out"
_assert_not_contains "extract_pending: deferrable \`- [ ]*\` (1.3 / 2.1) は除外" "$out" "1.3"
_assert_not_contains "extract_pending: 完了済み \`- [x]\` (3) は除外" "$out" "3"

rc=0; ( _src; pt_extract_pending_tasks "$_TMP_ROOT/no-such-tasks.md" ) >/dev/null 2>&1 || rc=$?
_assert_eq "extract_pending: tasks.md 不在 → rc1" "1" "$rc"

rc=0; ( _src; pt_check_task_completed "$_FIXTURES/tasks-mixed.md" "1.1" ) || rc=$?
_assert_eq "check_completed: - [x] 済み子タスク → rc0" "0" "$rc"
rc=0; ( _src; pt_check_task_completed "$_FIXTURES/tasks-mixed.md" "3" ) || rc=$?
_assert_eq "check_completed: - [x] 済み親タスク（末尾 . 付き）→ rc0" "0" "$rc"
rc=0; ( _src; pt_check_task_completed "$_FIXTURES/tasks-mixed.md" "1.2" ) || rc=$?
_assert_eq "check_completed: - [ ] のまま → rc1（進捗ゼロ）" "1" "$rc"
rc=0; ( _src; pt_check_task_completed "$_FIXTURES/tasks-mixed.md" "9.9" ) || rc=$?
_assert_eq "check_completed: 該当行不在 → rc2（fail-safe）" "2" "$rc"
rc=0; ( _src; pt_check_task_completed "$_TMP_ROOT/no-such-tasks.md" "1" ) || rc=$?
_assert_eq "check_completed: tasks.md 不在 → rc2（fail-safe）" "2" "$rc"

# `- [ ]` → `- [x]` の行内編集（Implementer 契約と同じ 1 行 flip）で rc1 → rc0 に遷移する
_flip_md="$_TMP_ROOT/tasks-flip.md"
cp "$_FIXTURES/tasks-mixed.md" "$_flip_md"
sed -i -E 's/^- \[ \] (1\.2) /- [x] \1 /' "$_flip_md"
rc=0; ( _src; pt_check_task_completed "$_flip_md" "1.2" ) || rc=$?
_assert_eq "check_completed: 行内編集 flip 後の 1.2 → rc0" "0" "$rc"
out=$( ( _src; pt_extract_pending_tasks "$_flip_md" ) )
_assert_not_contains "extract_pending: flip 後の 1.2 は pending から消える" "$out" "1.2"

rc=0; ( _src; pt_has_subtasks "$_FIXTURES/tasks-mixed.md" "1" ) || rc=$?
_assert_eq "has_subtasks: 親 1（子 1.1/1.2/1.10 あり）→ rc0" "0" "$rc"
rc=0; ( _src; pt_has_subtasks "$_FIXTURES/tasks-mixed.md" "2" ) || rc=$?
_assert_eq "has_subtasks: 親 2（deferrable 子 - [ ]* 2.1 のみ）→ rc0" "0" "$rc"
rc=0; ( _src; pt_has_subtasks "$_FIXTURES/tasks-mixed.md" "1.2" ) || rc=$?
_assert_eq "has_subtasks: 末端 1.2 → rc1" "1" "$rc"
rc=0; ( _src; pt_has_subtasks "$_TMP_ROOT/no-such-tasks.md" "1" ) || rc=$?
_assert_eq "has_subtasks: tasks.md 不在 → rc2" "2" "$rc"

echo "=== Section 2: learnings / Findings / Debugger セクション抽出 ==="

out=$( ( _src; pt_extract_learnings "$_FIXTURES/impl-notes.md" ) )
_assert_contains "learnings: 見出し自体を含む" "$out" "## Implementation Notes"
_assert_contains "learnings: Task 1 の learning を含む" "$out" "### Task 1"
_assert_not_contains "learnings: 次の ## 見出し（確認事項）は含まない" "$out" "## 確認事項"
out=$( ( _src; pt_extract_learnings "$_TMP_ROOT/no-such-notes.md" ) )
_assert_eq "learnings: ファイル不在 → 空文字 + rc0" "" "$out"

rc=0; out=$( ( _src; pt_extract_findings_block "$_FIXTURES/review-notes-reject-r2.md" ) ) || rc=$?
_assert_eq "findings: 抽出成功 → rc0" "0" "$rc"
_assert_contains "findings: Finding 2 まで含む" "$out" "boundary:CoreUtils"
_assert_not_contains "findings: RESULT 行は含まない" "$out" "RESULT: reject"
rc=0; out=$( ( _src; pt_extract_findings_block "$_FIXTURES/impl-notes.md" ) ) || rc=$?
_assert_eq "findings: 見出し不在 → rc1" "1" "$rc"

rc=0; out=$( ( _src; pt_extract_debugger_section "$_FIXTURES/debugger-notes.md" "1.2" ) ) || rc=$?
_assert_eq "debugger section: Task 1.2 抽出成功 → rc0" "0" "$rc"
_assert_contains "debugger section: 見出しを含む" "$out" "## Task 1.2"
_assert_not_contains "debugger section: 他 task（## Task 2）は含まない" "$out" "## Task 2"
rc=0; ( _src; pt_extract_debugger_section "$_FIXTURES/debugger-notes.md" "9" ) >/dev/null || rc=$?
_assert_eq "debugger section: 該当見出し不在 → rc1" "1" "$rc"

echo "=== Section 3: pt_resolve_diff_range（進捗 commit メッセージ解決 / 使い捨て repo） ==="

_R3="$_TMP_ROOT/repo3"
_mk_repo "$_R3"
_R3_MAIN_SHA=$(_head_sha "$_R3")
git -C "$_R3" checkout -q -b qwen/issue-9-impl-add-foo
echo a > "$_R3/a.txt"; _commit_all "$_R3" "feat: impl task 1"
echo flip1 >> "$_R3/a.txt"; _commit_all "$_R3" "docs(tasks): mark 1 as done"
_R3_M1=$(_head_sha "$_R3")
echo b > "$_R3/b.txt"; _commit_all "$_R3" "feat: impl task 1.1"
echo flip11 >> "$_R3/b.txt"; _commit_all "$_R3" "docs(tasks): mark 1.1 as done (#43)"
_R3_M2=$(_head_sha "$_R3")
echo c > "$_R3/c.txt"; _commit_all "$_R3" "feat: impl task 2 + 2.1"
echo flip2 >> "$_R3/c.txt"; _commit_all "$_R3" "docs(tasks): mark 2 / 2.1 as done"
_R3_M3=$(_head_sha "$_R3")
echo d > "$_R3/d.txt"; _commit_all "$_R3" "docs(tasks): mark 11 as done"

out=$( ( _src; cd "$_R3"; pt_resolve_diff_range "1" 2>/dev/null ) )
_assert_eq "resolve: 単記 marker（task 1）→ start=main, end=M1" \
  "$(printf '%s\t%s' "$_R3_MAIN_SHA" "$_R3_M1")" "$out"

err=$_TMP_ROOT/r3-err-11
out=$( ( _src; cd "$_R3"; pt_resolve_diff_range "1.1" 2>"$err" ) )
_assert_eq "resolve: suffix 付き単記 marker（1.1 (#43)）→ start=M1, end=M2" \
  "$(printf '%s\t%s' "$_R3_M1" "$_R3_M2")" "$out"
_assert_file_contains "resolve: suffix 経由の via タグを stderr に記録" \
  "$err" "via=single-id-marker-with-suffix"

err=$_TMP_ROOT/r3-err-21
out=$( ( _src; cd "$_R3"; pt_resolve_diff_range "2.1" 2>"$err" ) )
_assert_eq "resolve: 連記 marker fallback（2 / 2.1）→ start=M2, end=M3" \
  "$(printf '%s\t%s' "$_R3_M2" "$_R3_M3")" "$out"
_assert_file_contains "resolve: 連記経由の via タグを stderr に記録" \
  "$err" "via=multi-id-marker"

# false positive 防止: task 1 は `mark 11 as done` にマッチしない（末尾 decoy 追加後も M1 のまま）
out=$( ( _src; cd "$_R3"; pt_resolve_diff_range "1" 2>/dev/null ) )
_assert_eq "resolve: task 1 は decoy \`mark 11 as done\` に誤マッチしない" \
  "$(printf '%s\t%s' "$_R3_MAIN_SHA" "$_R3_M1")" "$out"

rc=0; ( _src; cd "$_R3"; pt_resolve_diff_range "99" ) >/dev/null 2>&1 || rc=$?
_assert_eq "resolve: marker 不在（task 99）→ rc1" "1" "$rc"

echo "=== Section 4: 親 checkbox-only diff 判定 + Reviewer スキップ ==="

_R4="$_TMP_ROOT/repo4"
mkdir -p "$_R4/docs/specs/9-add-foo"
cat > "$_R4/docs/specs/9-add-foo/tasks.md" <<'TASKS'
- [ ] 1. Parent task
  - _Requirements: 1.1_
- [ ] 1.1 Child task
  - _Requirements: 1.1_
TASKS
_mk_repo "$_R4"  # README + tasks.md を含めて init（_mk_repo は add -A する）
git -C "$_R4" checkout -q -b qwen/issue-9-impl-add-foo
mkdir -p "$_R4/src"; echo impl > "$_R4/src/impl.txt"
_commit_all "$_R4" "feat: impl task 1.1"
sed -i -E 's/^- \[ \] (1\.1) /- [x] \1 /' "$_R4/docs/specs/9-add-foo/tasks.md"
_commit_all "$_R4" "docs(tasks): mark 1.1 as done"
_R4_M11=$(_head_sha "$_R4")
sed -i -E 's/^- \[ \] (1)(\.) /- [x] \1\2 /' "$_R4/docs/specs/9-add-foo/tasks.md"
_commit_all "$_R4" "docs(tasks): mark 1 as done"
_R4_M1=$(_head_sha "$_R4")

rc=0; ( _src; cd "$_R4"; REPO_DIR="$_R4" pt_is_parent_checkbox_only_diff "1" "$_R4_M11" "$_R4_M1" ) || rc=$?
_assert_eq "parent-checkbox-only: tasks.md 単独 + flip 1 ペアのみ → rc0" "0" "$rc"
rc=0; ( _src; cd "$_R4"; REPO_DIR="$_R4" pt_is_parent_checkbox_only_diff "1.1" "" "$_R4_M11" ) 2>/dev/null || rc=$?
_assert_eq "parent-checkbox-only: 不正 range（空 SHA）→ rc1（fail-safe）" "1" "$rc"
rc=0; ( _src; cd "$_R4"; REPO_DIR="$_R4" pt_is_parent_checkbox_only_diff "1.1" "$(git -C "$_R4" rev-parse main)" "$_R4_M11" ) || rc=$?
_assert_eq "parent-checkbox-only: コード変更を含む range → rc1" "1" "$rc"

out=$( ( _src; cd "$_R4"; REPO_DIR="$_R4" pt_should_skip_reviewer "1" ) ) && rc=0 || rc=$?
_assert_eq "should_skip_reviewer: 親 1 の checkbox-only marker → rc0（スキップ成立）" "0" "$rc"
_assert_contains "should_skip_reviewer: 判定根拠ログ 1 行" "$out" "reviewer skipped reason=parent-task-checkbox-only-diff"
rc=0; ( _src; cd "$_R4"; REPO_DIR="$_R4" pt_should_skip_reviewer "1.1" ) >/dev/null || rc=$?
_assert_eq "should_skip_reviewer: 末端 1.1 → rc1（通常どおり Reviewer 起動）" "1" "$rc"

echo "=== Section 5: fail-fast（pt_check_fail_fast） ==="

_R5="$_TMP_ROOT/repo5"
_mk_repo "$_R5"
_R5_BEFORE=$(_head_sha "$_R5")
mkdir -p "$_R5/src"; echo change > "$_R5/src/app.txt"
_commit_all "$_R5" "fix: redo without test"
_R5_AFTER=$(_head_sha "$_R5")

rc=0; out=$( ( _src; cd "$_R5"; pt_check_fail_fast "1.2" \
  "$_FIXTURES/review-notes-reject-r1.md" "$_FIXTURES/review-notes-reject-r2.md" \
  "$_R5_BEFORE" "$_R5_AFTER" ) ) || rc=$?
_assert_eq "fail-fast: 共有 tuple + テスト差分なし → rc0（成立）" "0" "$rc"
_assert_contains "fail-fast: match ログに category / target / range" "$out" "fail-fast match category=missing test target=1.2 test-diff-empty"

mkdir -p "$_R5/tests"; echo t > "$_R5/tests/sample_case.txt"
_commit_all "$_R5" "test: add regression fixture"
_R5_AFTER2=$(_head_sha "$_R5")
rc=0; out=$( ( _src; cd "$_R5"; pt_check_fail_fast "1.2" \
  "$_FIXTURES/review-notes-reject-r1.md" "$_FIXTURES/review-notes-reject-r2.md" \
  "$_R5_BEFORE" "$_R5_AFTER2" ) ) || rc=$?
_assert_eq "fail-fast: tests/ 配下の差分あり → rc1（不成立）" "1" "$rc"
_assert_contains "fail-fast: skip 理由 test-diff-present" "$out" "reason=test-diff-present"

rc=0; out=$( ( _src; cd "$_R5"; pt_check_fail_fast "1.2" \
  "$_FIXTURES/review-notes-reject-r1.md" "$_FIXTURES/review-notes-no-shared.md" \
  "$_R5_BEFORE" "$_R5_AFTER" ) ) || rc=$?
_assert_eq "fail-fast: 共有 tuple なし → rc1（不成立）" "1" "$rc"
_assert_contains "fail-fast: skip 理由 no-shared-finding" "$out" "reason=no-shared-finding"

rc=0; out=$( ( _src; cd "$_R5"; pt_check_fail_fast "1.2" "" \
  "$_FIXTURES/review-notes-reject-r2.md" "$_R5_BEFORE" "$_R5_AFTER" ) ) || rc=$?
_assert_eq "fail-fast: prev snapshot 不在 → rc1（不成立）" "1" "$rc"
_assert_contains "fail-fast: skip 理由 prev-snapshot-missing" "$out" "reason=prev-snapshot-missing"

echo "=== Section 6: post-marker 検出 / docs-only auto-refresh ==="

_R6="$_TMP_ROOT/repo6"
mkdir -p "$_R6/docs/specs/9-add-foo"
echo "- [ ] 1. Task" > "$_R6/docs/specs/9-add-foo/tasks.md"
_mk_repo "$_R6"
git -C "$_R6" checkout -q -b qwen/issue-9-impl-add-foo
sed -i -E 's/^- \[ \] (1)(\.) /- [x] \1\2 /' "$_R6/docs/specs/9-add-foo/tasks.md"
_commit_all "$_R6" "docs(tasks): mark 1 as done"
_R6_M1=$(_head_sha "$_R6")

rc=0; ( _src; cd "$_R6"; pt_detect_post_marker_commits "$_R6_M1" ) >/dev/null 2>&1 || rc=$?
_assert_eq "post-marker: marker=HEAD（後続 commit なし）→ rc1" "1" "$rc"

echo learn > "$_R6/docs/specs/9-add-foo/impl-notes.md"
_commit_all "$_R6" "docs(impl-notes): learning 追記"
_R6_D1=$(_head_sha "$_R6")
rc=0; out=$( ( _src; cd "$_R6"; pt_detect_post_marker_commits "$_R6_M1" ) 2>/dev/null ) || rc=$?
_assert_eq "post-marker: docs commit 検出 → rc0" "0" "$rc"
_assert_eq "post-marker: 検出 SHA リスト（新しい順）" "$_R6_D1" "$out"

# range_start はそのまま透過されるため任意文字列（"start-sha"）で透過確認を兼ねる
rc=0; out=$( ( _src; cd "$_R6"; pt_handle_post_marker_commits "1" 1 "start-sha" "$_R6_M1" "$_R6_D1" ) 2>"$_TMP_ROOT/r6-err1" ) || rc=$?
_assert_eq "post-marker handle: docs-only（default mode）→ rc0（auto-refresh）" "0" "$rc"
_assert_eq "post-marker handle: 新 range は start 透過 + range_end=HEAD" \
  "$(printf '%s\t%s' "start-sha" "$_R6_D1")" "$out"
_assert_file_contains "post-marker handle: recovery=docs-only-auto-refresh を記録" \
  "$_TMP_ROOT/r6-err1" "recovery=docs-only-auto-refresh"

mkdir -p "$_R6/src"; echo code > "$_R6/src/code.txt"
_commit_all "$_R6" "fix: post-marker code change"
rc=0; ( _src; cd "$_R6"; pt_handle_post_marker_commits "1" 1 "start-sha" "$_R6_M1" "$_R6_D1" ) >/dev/null 2>"$_TMP_ROOT/r6-err2" || rc=$?
_assert_eq "post-marker handle: mixed（コード混在 / default mode）→ rc5（fail-with-diagnostic）" "5" "$rc"
_assert_file_contains "post-marker handle: recovery=fail-with-diagnostic を記録" \
  "$_TMP_ROOT/r6-err2" "recovery=fail-with-diagnostic"

_R6_HEAD=$(_head_sha "$_R6")
rc=0; out=$( ( _src; cd "$_R6"; POST_MARKER_RECOVERY_MODE=extend-range \
  pt_handle_post_marker_commits "1" 1 "start-sha" "$_R6_M1" "$_R6_D1" ) 2>/dev/null ) || rc=$?
_assert_eq "post-marker handle: extend-range mode → rc0" "0" "$rc"
_assert_eq "post-marker handle: extend-range の新 range" \
  "$(printf '%s\t%s' "start-sha" "$_R6_HEAD")" "$out"

echo "=== Section 7: fallback shim（per_task_loop_init） ==="

rc=0; ( _src; cm_enabled ) || rc=$?
_assert_eq "shim: cm_enabled → rc1（context-map OFF / M3-2 未移植）" "1" "$rc"
rc=0; ( _src; detect_blocked_marker "/tmp/whatever" ) >/dev/null || rc=$?
_assert_eq "shim: detect_blocked_marker → rc1（BLOCKED 経路 skip）" "1" "$rc"
rc=0; ( _src; detect_debugger_already_invoked "1" ) || rc=$?
_assert_eq "shim: detect_debugger_already_invoked → rc0（既起動扱い）" "0" "$rc"
out=$( ( _src
  _slot_mark_failed() { echo "slot-mark stage=$1 extra=$2"; }
  mark_issue_failed "test-stage" "extra-body" ) )
_assert_contains "shim: mark_issue_failed → _slot_mark_failed へ委譲" "$out" "slot-mark stage=test-stage"
out=$( ( _src
  _slot_mark_failed() { echo "slot-mark stage=$1"; }
  publish_terminal_failure_artifacts "term-stage" "extra" ) )
_assert_contains "shim: publish_terminal_failure_artifacts → mark_issue_failed 委譲" "$out" "slot-mark stage=term-stage"

echo "=== Section 8: exec（fake qwen / exit 53 分類 / 拡張リトライ） ==="

# ── 8a: run_per_task_implementer が exit 53 をタスク失敗（rc1）として分類する ──
_S8A="$_TMP_ROOT/s8a"; mkdir -p "$_S8A"
_R8A="$_S8A/repo"
mkdir -p "$_R8A/docs/specs/9-add-foo"
echo "- [ ] 1. Task" > "$_R8A/docs/specs/9-add-foo/tasks.md"
_mk_repo "$_R8A"
rc=0
( _src; cd "$_R8A"
  REPO_DIR="$_R8A" LOG="$_S8A/watcher.log" \
  QWEN_CALL_LOG="$_S8A/qwen.log" FAKE_QWEN_MODE=exit53 \
    run_per_task_implementer "1"
) >/dev/null 2>&1 || rc=$?
_assert_eq "exit53: run_per_task_implementer → rc1（タスク失敗として分類）" "1" "$rc"
_assert_file_contains "exit53: LOG に status=max-turns の分類行" "$_S8A/watcher.log" "status=max-turns"
_assert_file_contains "exit53: qwen は DEV_MODEL + DEV_MAX_TURNS + DEV_WALL_TIME で起動" \
  "$_S8A/qwen.log" "qwen model=dev-model-x turns=60 wall=45m"

# ── 8b: run_per_task_reviewer の turn 切れ拡張リトライ（exit 53 → EXTENDED で 1 回 → rc6） ──
_S8B="$_TMP_ROOT/s8b"; mkdir -p "$_S8B"
_R8B="$_S8B/repo"
mkdir -p "$_R8B/docs/specs/9-add-foo"
echo "- [ ] 1. Task" > "$_R8B/docs/specs/9-add-foo/tasks.md"
_mk_repo "$_R8B"
git -C "$_R8B" checkout -q -b qwen/issue-9-impl-add-foo
sed -i -E 's/^- \[ \] (1)(\.) /- [x] \1\2 /' "$_R8B/docs/specs/9-add-foo/tasks.md"
_commit_all "$_R8B" "docs(tasks): mark 1 as done"
rc=0
( _src; cd "$_R8B"
  REPO_DIR="$_R8B" LOG="$_S8B/watcher.log" \
  QWEN_CALL_LOG="$_S8B/qwen.log" FAKE_QWEN_REVIEWER_MODE=exit53 \
    run_per_task_reviewer "1" 1
) >/dev/null 2>&1 || rc=$?
_assert_eq "reviewer exit53: 拡張リトライ後も枯渇 → rc6" "6" "$rc"
_assert_file_contains "reviewer exit53: 1 回目は REVIEWER_MAX_TURNS=7" \
  "$_S8B/qwen.log" "qwen model=rev-model-x turns=7 wall=9m"
_assert_file_contains "reviewer exit53: 2 回目は REVIEWER_MAX_TURNS_EXTENDED=14" \
  "$_S8B/qwen.log" "qwen model=rev-model-x turns=14 wall=9m"
_assert_eq "reviewer exit53: qwen 起動は 2 回のみ（1 回限定リトライ）" \
  "2" "$(grep -c '^qwen ' "$_S8B/qwen.log")"
_assert_file_contains "reviewer exit53: LOG に max-turns-exhausted" \
  "$_S8B/watcher.log" "reason=max-turns-exhausted"

# ── 8c: review-notes.md 不在の 1 回限定リトライ → rc4 ──
_S8C="$_TMP_ROOT/s8c"; mkdir -p "$_S8C"
_R8C="$_S8C/repo"
mkdir -p "$_R8C/docs/specs/9-add-foo"
echo "- [ ] 1. Task" > "$_R8C/docs/specs/9-add-foo/tasks.md"
_mk_repo "$_R8C"
git -C "$_R8C" checkout -q -b qwen/issue-9-impl-add-foo
sed -i -E 's/^- \[ \] (1)(\.) /- [x] \1\2 /' "$_R8C/docs/specs/9-add-foo/tasks.md"
_commit_all "$_R8C" "docs(tasks): mark 1 as done"
rc=0
( _src; cd "$_R8C"
  REPO_DIR="$_R8C" LOG="$_S8C/watcher.log" \
  QWEN_CALL_LOG="$_S8C/qwen.log" FAKE_QWEN_REVIEWER_MODE=noop \
    run_per_task_reviewer "1" 1
) >/dev/null 2>&1 || rc=$?
_assert_eq "reviewer missing-file: リトライ後も未生成 → rc4" "4" "$rc"
_assert_eq "reviewer missing-file: qwen 起動は 2 回（attempt=1,2）" \
  "2" "$(grep -c '^qwen ' "$_S8C/qwen.log")"

echo "=== Section 9: run_per_task_loop e2e（fake qwen + 使い捨て repo） ==="

# 共通 loop runner: $1=scenario dir $2=repo dir、env は呼び出し側 export 済み前提
_run_loop() {
  local sdir="$1" repo="$2"
  local rc=0
  ( _src; cd "$repo"
    # loop 検証用 stub（per_task_loop_init の shim を上書き）
    publish_qwen_review_status() { return 0; }
    mark_issue_failed() { echo "mark stage=$1" >> "$MARK_LOG"; }
    publish_terminal_failure_artifacts() { mark_issue_failed "$@"; }
    REPO_DIR="$repo" LOG="$sdir/watcher.log" TMPDIR="$sdir" run_per_task_loop
  ) >/dev/null 2>&1 || rc=$?
  echo "$rc"
}

# ── 9a: 2 task をタスクごと独立セッションで消化 + 進捗 commit が積まれる ──
_S9A="$_TMP_ROOT/s9a"; mkdir -p "$_S9A"
_R9A="$_S9A/repo"
mkdir -p "$_R9A/docs/specs/9-add-foo"
cat > "$_R9A/docs/specs/9-add-foo/tasks.md" <<'TASKS'
- [ ] 1. First task
  - _Requirements: 1.1_
- [ ] 2. Second task
  - _Requirements: 2.1_
TASKS
_mk_repo "$_R9A"
git -C "$_R9A" checkout -q -b qwen/issue-9-impl-add-foo
export QWEN_CALL_LOG="$_S9A/qwen.log" GH_CALL_LOG="$_S9A/gh.log" MARK_LOG="$_S9A/mark.log"
export FAKE_QWEN_MODE=implement FAKE_QWEN_REVIEWER_MODE=approve
export FAKE_REPO_DIR="$_R9A" FAKE_TASKS_REL="docs/specs/9-add-foo/tasks.md" \
       FAKE_SPEC_DIR_REL="docs/specs/9-add-foo" FAKE_REVIEWER_MODEL="rev-model-x"
: > "$QWEN_CALL_LOG"; : > "$MARK_LOG"
rc=$(_run_loop "$_S9A" "$_R9A")
_assert_eq "loop e2e: 全 task 消化 → rc0" "0" "$rc"
_git_log_out=$(git -C "$_R9A" log --format=%s)
_assert_contains "loop e2e: 進捗 commit \`docs(tasks): mark 1 as done\`" "$_git_log_out" "docs(tasks): mark 1 as done"
_assert_contains "loop e2e: 進捗 commit \`docs(tasks): mark 2 as done\`" "$_git_log_out" "docs(tasks): mark 2 as done"
_assert_eq "loop e2e: タスクごと独立セッション（dev 2 回）" \
  "2" "$(grep -c 'model=dev-model-x' "$QWEN_CALL_LOG")"
_assert_eq "loop e2e: タスクごと独立セッション（reviewer 2 回）" \
  "2" "$(grep -c 'model=rev-model-x' "$QWEN_CALL_LOG")"
_assert_eq "loop e2e: tasks.md に未完了 task が残らない" \
  "0" "$(grep -cE '^- \[ \] ' "$_R9A/docs/specs/9-add-foo/tasks.md" || true)"
_assert_eq "loop e2e: mark_issue_failed 未発火" "0" "$( (grep -c . "$MARK_LOG") || true)"

# ── 9b: 進捗ゼロ（rc0 だが checkbox 未遷移）→ per-task-implementer-no-progress ──
_S9B="$_TMP_ROOT/s9b"; mkdir -p "$_S9B"
_R9B="$_S9B/repo"
mkdir -p "$_R9B/docs/specs/9-add-foo"
echo "- [ ] 1. Only task" > "$_R9B/docs/specs/9-add-foo/tasks.md"
_mk_repo "$_R9B"
git -C "$_R9B" checkout -q -b qwen/issue-9-impl-add-foo
export QWEN_CALL_LOG="$_S9B/qwen.log" MARK_LOG="$_S9B/mark.log"
export FAKE_QWEN_MODE=noop FAKE_REPO_DIR="$_R9B"
: > "$QWEN_CALL_LOG"; : > "$MARK_LOG"
rc=$(_run_loop "$_S9B" "$_R9B")
_assert_eq "loop no-progress: rc1" "1" "$rc"
_assert_file_contains "loop no-progress: per-task-implementer-no-progress で失敗遷移" \
  "$MARK_LOG" "mark stage=per-task-implementer-no-progress"

# ── 9c: Implementer exit 53 → per-task-implementer-failed（タスク失敗として分類） ──
_S9C="$_TMP_ROOT/s9c"; mkdir -p "$_S9C"
_R9C="$_S9C/repo"
mkdir -p "$_R9C/docs/specs/9-add-foo"
echo "- [ ] 1. Only task" > "$_R9C/docs/specs/9-add-foo/tasks.md"
_mk_repo "$_R9C"
git -C "$_R9C" checkout -q -b qwen/issue-9-impl-add-foo
export QWEN_CALL_LOG="$_S9C/qwen.log" MARK_LOG="$_S9C/mark.log"
export FAKE_QWEN_MODE=exit53 FAKE_REPO_DIR="$_R9C"
: > "$QWEN_CALL_LOG"; : > "$MARK_LOG"
rc=$(_run_loop "$_S9C" "$_R9C")
_assert_eq "loop exit53: rc1" "1" "$rc"
_assert_file_contains "loop exit53: per-task-implementer-failed で失敗遷移" \
  "$MARK_LOG" "mark stage=per-task-implementer-failed"
_assert_file_contains "loop exit53: LOG に exit 53 分類行" "$_S9C/watcher.log" "status=max-turns"

# ── 9d: PER_TASK_MAX_TASKS 超過 → 起動前停止（qwen 未起動） ──
_S9D="$_TMP_ROOT/s9d"; mkdir -p "$_S9D"
_R9D="$_S9D/repo"
mkdir -p "$_R9D/docs/specs/9-add-foo"
cat > "$_R9D/docs/specs/9-add-foo/tasks.md" <<'TASKS'
- [ ] 1. First task
- [ ] 2. Second task
TASKS
_mk_repo "$_R9D"
git -C "$_R9D" checkout -q -b qwen/issue-9-impl-add-foo
export QWEN_CALL_LOG="$_S9D/qwen.log" MARK_LOG="$_S9D/mark.log"
export FAKE_QWEN_MODE=implement FAKE_REPO_DIR="$_R9D" FAKE_TASKS_REL="docs/specs/9-add-foo/tasks.md"
export PER_TASK_MAX_TASKS=1
: > "$QWEN_CALL_LOG"; : > "$MARK_LOG"
rc=$(_run_loop "$_S9D" "$_R9D")
unset PER_TASK_MAX_TASKS
_assert_eq "loop max-tasks: rc1" "1" "$rc"
_assert_file_contains "loop max-tasks: per-task-max-tasks-exceeded で失敗遷移" \
  "$MARK_LOG" "mark stage=per-task-max-tasks-exceeded"
_assert_eq "loop max-tasks: qwen は未起動（ループ起動前に停止）" \
  "0" "$( (grep -c '^qwen ' "$QWEN_CALL_LOG") || true)"

# ── 9e: tasks.md 不在 → 防御ガード no-op rc0 / pending 0 件 → no-op rc0 ──
_S9E="$_TMP_ROOT/s9e"; mkdir -p "$_S9E"
_R9E="$_S9E/repo"
_mk_repo "$_R9E"
export QWEN_CALL_LOG="$_S9E/qwen.log" MARK_LOG="$_S9E/mark.log"
: > "$QWEN_CALL_LOG"; : > "$MARK_LOG"
rc=$(_run_loop "$_S9E" "$_R9E")
_assert_eq "loop tasks.md 不在: 防御ガード no-op rc0" "0" "$rc"
mkdir -p "$_R9E/docs/specs/9-add-foo"
echo "- [x] 1. Done task" > "$_R9E/docs/specs/9-add-foo/tasks.md"
rc=$(_run_loop "$_S9E" "$_R9E")
_assert_eq "loop pending 0 件: no-op rc0（Stage A 完了相当）" "0" "$rc"
_assert_eq "loop 9e: mark_issue_failed 未発火" "0" "$( (grep -c . "$MARK_LOG") || true)"

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
