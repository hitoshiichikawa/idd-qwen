#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# run-driver.sh — modules/stage-a-verify.sh の統合ランナー / verify 失敗ラベル遷移
#                 回帰テスト（Issue #45 / M2-4）
#
# 検証観点:
#   1. stage_a_verify_run の outcome × 戻り値契約:
#        DISABLED (=false)              → rc0 / outcome=disabled
#        SKIPPED (no verify task)       → rc0 / outcome=skip
#        SUCCESS (env cmd = true)       → rc0 / outcome=success / round counter リセット
#        FAILED round=1 (env cmd=false) → rc1 / outcome=round1 / gh issue comment（差し戻し）
#                                         / round counter=1 / mark_issue_failed 未呼出
#        FAILED round=2 (env cmd=false) → rc2 / outcome=round2 / mark_issue_failed 呼出
#                                         （qwen-failed 相当）/ round counter リセット
#        tool-missing (exit 127)        → rc0 / outcome=warn-tool-missing / round counter 不変
#   2. stage_a_verify_resolve_command の 4 段 fallback（structured-block > env > heuristic > skip）
#   3. stage_a_verify_extract_verify_block（センチネル + fence の決定論抽出）
#   4. round counter 永続化パスが `.qwen-issue-watcher`（Qwen 適応）系に載ること
#
# 実装方針: 実 gh を叩かないよう PATH shadowing（fake gh）を使う。verify コマンドは
#   STAGE_A_VERIFY_COMMAND env で注入し（Gate 3 keyword チェックを bypass）、`true` /
#   `false` / 未検出コマンドで exit code を制御する。round counter は
#   STAGE_A_VERIFY_STATE_DIR（tmp）へ隔離する。mark_issue_failed は stub 化して呼出を記録。
#
# 配置: tests/local-watcher/stage-a-verify/run-driver.sh
# 依存: bash 4+, awk, git（未使用だが module 依存）, setsid, timeout, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_SAV_SRC="$_REPO_ROOT/local-watcher/bin/modules/stage-a-verify.sh"

[ -f "$_SAV_SRC" ] || { echo "ERROR: stage-a-verify.sh not found at $_SAV_SRC" >&2; exit 2; }

_TMP_ROOT="$(mktemp -d -t qwen-sav-run-drv-XXXXXX)"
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

# ─── fake gh（PATH shadowing）: 全呼び出しを $GH_CALL_LOG に記録し exit 0 ───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"; fi
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"
export PATH="$_FAKE_BIN:$PATH"

# ─── scenario runner ───
# 各 scenario を専用サブシェルで実行し、モジュールスコープ変数 _SAV_LAST_OUTCOME を
# 同一プロセスで読み出す（command substitution 越えを避ける）。stdout の最終行に
# `RESULT rc=<rc> outcome=<outcome>` を出す。副作用（gh / mark_issue_failed）は
# ファイルへ記録して呼び出し側で検査する。
_run_sav() {
  # 引数はすべて env として渡す（呼び出し側で export 済み）。
  (
    # shellcheck source=/dev/null
    . "$_SAV_SRC"
    # mark_issue_failed stub（round=2 escalate 経路の観測）。
    mark_issue_failed() {
      echo "MARK_ISSUE_FAILED stage=$1" >> "$MIF_LOG"
      return 0
    }
    local _rc=0
    stage_a_verify_run || _rc=$?
    printf 'RESULT rc=%s outcome=%s\n' "$_rc" "${_SAV_LAST_OUTCOME:-}"
  )
}

# 共通 spec dir を用意する（tasks.md は scenario ごとに上書き）。
_mk_spec() {
  local repo="$1" tasks_body="$2"
  mkdir -p "$repo/docs/specs/45-test"
  printf '%s\n' "$tasks_body" > "$repo/docs/specs/45-test/tasks.md"
}

echo "=== Section 1: stage_a_verify_run outcome × 戻り値契約 ==="

# 1a: DISABLED
_S=$_TMP_ROOT/1a; mkdir -p "$_S"; _mk_spec "$_S/repo" "- 1. impl"
out=$(
  export REPO="o/r" NUMBER=45 BRANCH="qwen/issue-45-impl-test" \
    SPEC_DIR_REL="docs/specs/45-test" REPO_DIR="$_S/repo" LOG="$_S/watcher.log" \
    STAGE_A_VERIFY_STATE_DIR="$_S/state" STAGE_A_VERIFY_ENABLED=false \
    MIF_LOG="$_S/mif.log" GH_CALL_LOG="$_S/gh.log"
  _run_sav
)
_assert_eq "DISABLED: rc0 outcome=disabled" "RESULT rc=0 outcome=disabled" "$(printf '%s' "$out" | tail -1)"

# 1b: SKIPPED（verify task なし / env cmd なし）
_S=$_TMP_ROOT/1b; mkdir -p "$_S"; _mk_spec "$_S/repo" "- 1. ドキュメント更新のみ（build/test なし）"
out=$(
  export REPO="o/r" NUMBER=45 BRANCH="qwen/issue-45-impl-test" \
    SPEC_DIR_REL="docs/specs/45-test" REPO_DIR="$_S/repo" LOG="$_S/watcher.log" \
    STAGE_A_VERIFY_STATE_DIR="$_S/state" STAGE_A_VERIFY_ENABLED=true \
    STAGE_A_VERIFY_COMMAND="" MIF_LOG="$_S/mif.log" GH_CALL_LOG="$_S/gh.log"
  _run_sav
)
_assert_eq "SKIPPED: rc0 outcome=skip" "RESULT rc=0 outcome=skip" "$(printf '%s' "$out" | tail -1)"

# 1c: SUCCESS（env cmd = true）+ round counter リセット確認
_S=$_TMP_ROOT/1c; mkdir -p "$_S"; _mk_spec "$_S/repo" "- 1. impl"
out=$(
  export REPO="o/r" NUMBER=45 BRANCH="qwen/issue-45-impl-test" \
    SPEC_DIR_REL="docs/specs/45-test" REPO_DIR="$_S/repo" LOG="$_S/watcher.log" \
    STAGE_A_VERIFY_STATE_DIR="$_S/state" STAGE_A_VERIFY_ENABLED=true \
    STAGE_A_VERIFY_COMMAND="true" MIF_LOG="$_S/mif.log" GH_CALL_LOG="$_S/gh.log"
  _run_sav
)
_assert_eq "SUCCESS: rc0 outcome=success" "RESULT rc=0 outcome=success" "$(printf '%s' "$out" | tail -1)"
_round_files=$(find "$_S/state" -name '*.stage-a-verify-round' 2>/dev/null | wc -l || true)
_assert_eq "SUCCESS: round counter リセット済み（sidecar 不在）" "0" "$_round_files"

echo "=== Section 2: verify 失敗ラベル遷移（round=1 差し戻し → round=2 escalate） ==="

# 2: 同一 NUMBER/BRANCH/STATE_DIR で 2 連続失敗 → 1 回目 round1（rc1 / 差し戻し）
#    → 2 回目 round2（rc2 / mark_issue_failed）
_S=$_TMP_ROOT/2; mkdir -p "$_S"; _mk_spec "$_S/repo" "- 1. impl"
_common_env=(
  REPO="o/r" NUMBER=45 BRANCH="qwen/issue-45-impl-test"
  SPEC_DIR_REL="docs/specs/45-test" REPO_DIR="$_S/repo" LOG="$_S/watcher.log"
  STAGE_A_VERIFY_STATE_DIR="$_S/state" STAGE_A_VERIFY_ENABLED=true
  STAGE_A_VERIFY_COMMAND="false" MIF_LOG="$_S/mif.log" GH_CALL_LOG="$_S/gh.log"
)
out1=$( export "${_common_env[@]}"; _run_sav )
_assert_eq "round=1: rc1 outcome=round1（差し戻し）" "RESULT rc=1 outcome=round1" "$(printf '%s' "$out1" | tail -1)"
_round_val=$(find "$_S/state" -name '*.stage-a-verify-round' -exec cat {} \; 2>/dev/null | tr -d '[:space:]' || true)
_assert_eq "round=1: round counter = 1" "1" "$_round_val"
if [ -f "$_S/gh.log" ] && grep -q 'issue comment' "$_S/gh.log"; then
  _ok "round=1: gh issue comment（差し戻しコメント）投稿"
else
  _bad "round=1: gh issue comment 未投稿"
fi
_assert_eq "round=1: mark_issue_failed 未呼出" "0" "$([ -f "$_S/mif.log" ] && wc -l < "$_S/mif.log" || echo 0)"

out2=$( export "${_common_env[@]}"; _run_sav )
_assert_eq "round=2: rc2 outcome=round2（escalate）" "RESULT rc=2 outcome=round2" "$(printf '%s' "$out2" | tail -1)"
if [ -f "$_S/mif.log" ] && grep -q 'MARK_ISSUE_FAILED stage=stageA-verify' "$_S/mif.log"; then
  _ok "round=2: mark_issue_failed（qwen-failed 相当）呼出"
else
  _bad "round=2: mark_issue_failed 未呼出"
fi
_round_files2=$(find "$_S/state" -name '*.stage-a-verify-round' 2>/dev/null | wc -l || true)
_assert_eq "round=2: round counter リセット済み" "0" "$_round_files2"

echo "=== Section 3: tool-missing（exit 127）は WARN 降格（round counter 不変） ==="

_S=$_TMP_ROOT/3; mkdir -p "$_S"; _mk_spec "$_S/repo" "- 1. impl"
out=$(
  export REPO="o/r" NUMBER=45 BRANCH="qwen/issue-45-impl-test" \
    SPEC_DIR_REL="docs/specs/45-test" REPO_DIR="$_S/repo" LOG="$_S/watcher.log" \
    STAGE_A_VERIFY_STATE_DIR="$_S/state" STAGE_A_VERIFY_ENABLED=true \
    STAGE_A_VERIFY_COMMAND="qwen_sav_definitely_missing_tool_xyz --run" \
    MIF_LOG="$_S/mif.log" GH_CALL_LOG="$_S/gh.log"
  _run_sav
)
_assert_eq "tool-missing: rc0 outcome=warn-tool-missing" \
  "RESULT rc=0 outcome=warn-tool-missing" "$(printf '%s' "$out" | tail -1)"
_round_files3=$(find "$_S/state" -name '*.stage-a-verify-round' 2>/dev/null | wc -l || true)
_assert_eq "tool-missing: round counter 不変（bump されない）" "0" "$_round_files3"

echo "=== Section 4: resolve_command / extract_verify_block ==="

# 4a: structured-block（センチネル + fence）が env / heuristic より優先される
_S=$_TMP_ROOT/4a; mkdir -p "$_S/repo/docs/specs/45-test"
cat > "$_S/repo/docs/specs/45-test/tasks.md" <<'TASKS'
- [ ] 1. build
<!-- stage-a-verify -->
```sh
make verify
```
- [ ] 1.3 lint `npm test`
TASKS
out=$(
  export REPO="o/r" REPO_DIR="$_S/repo" SPEC_DIR_REL="docs/specs/45-test" \
    STAGE_A_VERIFY_COMMAND="cargo test"
  # shellcheck source=/dev/null
  . "$_SAV_SRC"
  stage_a_verify_resolve_command 2>/dev/null
)
_assert_eq "resolve: structured-block 優先（env より前）" "make verify" "$out"

# 4b: structured-block 不在時は env が heuristic より優先
_S=$_TMP_ROOT/4b; mkdir -p "$_S/repo/docs/specs/45-test"
printf -- '- [ ] 1.3 verify `npm test`\n' > "$_S/repo/docs/specs/45-test/tasks.md"
out=$(
  export REPO="o/r" REPO_DIR="$_S/repo" SPEC_DIR_REL="docs/specs/45-test" \
    STAGE_A_VERIFY_COMMAND="cargo test"
  # shellcheck source=/dev/null
  . "$_SAV_SRC"
  stage_a_verify_resolve_command 2>/dev/null
)
_assert_eq "resolve: env-command（structured 不在 → env が heuristic より優先）" "cargo test" "$out"

# 4c: structured/env 不在時は heuristic 抽出
_S=$_TMP_ROOT/4c; mkdir -p "$_S/repo/docs/specs/45-test"
printf -- '- [ ] 1.3 verify `go test ./...`\n' > "$_S/repo/docs/specs/45-test/tasks.md"
out=$(
  export REPO="o/r" REPO_DIR="$_S/repo" SPEC_DIR_REL="docs/specs/45-test" \
    STAGE_A_VERIFY_COMMAND=""
  # shellcheck source=/dev/null
  . "$_SAV_SRC"
  stage_a_verify_resolve_command 2>/dev/null
)
_assert_eq "resolve: heuristic fallback" "go test ./..." "$out"

# 4d: extract_verify_block 単体（複数行コマンドを改行込みで保持）
_S=$_TMP_ROOT/4d; mkdir -p "$_S/repo/docs/specs/45-test"
cat > "$_S/repo/docs/specs/45-test/tasks.md" <<'TASKS'
<!-- stage-a-verify -->
```bash
npm ci
npm test
```
TASKS
out=$(
  export REPO_DIR="$_S/repo" SPEC_DIR_REL="docs/specs/45-test"
  # shellcheck source=/dev/null
  . "$_SAV_SRC"
  stage_a_verify_extract_verify_block
)
_assert_eq "extract_verify_block: 複数行コマンドを改行込みで抽出" "$(printf 'npm ci\nnpm test')" "$out"

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
