#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# stage-checkpoint-driver.sh — modules/stage-checkpoint.sh の plain bash driver
#                              （Issue #45 / M2-4）
#
# 検証観点:
#   1. stage_checkpoint_find_impl_pr の rc/stdout 契約（slot-worker.sh の
#      _stage_checkpoint_has_resumable_state が依存する契約）:
#        OPEN 検出                       → rc0 / `<n>,OPEN`
#        MERGED + closed-issue           → rc0 / `<n>,MERGED`（terminal）
#        MERGED + open-issue + 未完了 task → rc1（non-terminal / 再開余地あり）
#        CLOSED のみ（include_closed=false） → rc1（除外）
#        CLOSED のみ（include_closed=true）  → rc0 / `<n>,CLOSED`
#        gh API エラー                    → rc2
#   2. stage_checkpoint_resolve_resume_point の decision table（START_STAGE 決定）:
#        既存 OPEN PR                     → TERMINAL_OK
#        impl-notes 無 / review 無         → A
#        impl-notes 有 / review 無 / tasks.md 無 → B
#        impl-notes 有 / review 無 / 未完了 task 有（#251）→ A
#        impl-notes 有 / approve           → C
#        impl-notes 有 / reject round=2     → TERMINAL_FAILED
#        impl-notes 有 / reject round=1     → A
#      round=N 判別は Qwen 適応後のマーカー `<!-- idd-qwen:review round=N -->` を grep する。
#   3. 状態ファイル（tracked 成果物）書込 → watcher 再起動想定（resolve 再実行）→ 未完了
#      ステージから再開の系（impl-notes.md のみ commit → START_STAGE=B）。
#   4. slot-worker.sh 側 guard の契約突合（本 module の find_impl_pr との統合）:
#        _stage_checkpoint_has_resumable_state: impl PR 検出時 rc0 / 全観点不在時 rc1
#        _stage_checkpoint_assert_slug_match:   slug 一致 rc0 / 不一致 rc1（escalate）
#
# 実装方針: 実 gh を叩かないよう PATH shadowing（fake gh は JSON を env で注入）。
#   tracked 判定を伴うテストは使い捨て git repo（bare origin 付き）で行う。本体残置 helper
#   （parse_review_result / extract_review_result_token）と per-task-loop / slot-worker の
#   関数は、トップレベル副作用を持つ実ファイルを source せず関数定義だけ隔離抽出して読み込む。
#
# 配置: tests/local-watcher/stage-checkpoint/stage-checkpoint-driver.sh
# 依存: bash 4+, git, jq, awk, sed, timeout, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN="$_REPO_ROOT/local-watcher/bin"
_SC_SRC="$_BIN/modules/stage-checkpoint.sh"
_WATCHER_SRC="$_BIN/qwen-issue-watcher.sh"
_PT_SRC="$_BIN/modules/per-task-loop.sh"
_SLOT_SRC="$_BIN/modules/slot-worker.sh"

for f in "$_SC_SRC" "$_WATCHER_SRC" "$_PT_SRC" "$_SLOT_SRC"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-sc-drv-XXXXXX)"
cleanup() { rm -rf "$_TMP_ROOT"; }
trap cleanup EXIT

_pass=0; _fail=0; _failed=()
_ok()  { _pass=$((_pass + 1)); printf '  ok   %s\n' "$1"; }
_bad() { _fail=$((_fail + 1)); _failed+=("$1"); printf '  FAIL %s\n' "$1"; }
_assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then _ok "$label"; else
    _bad "$label"; printf '    expected: %q  actual: %q\n' "$expected" "$actual" >&2; fi
}

# ─── 本体残置 / 他 module helper の隔離抽出 ───
_EXTRACTED="$_TMP_ROOT/extracted.sh"
{
  awk '/^extract_review_result_token\(\) \{/,/^\}/' "$_WATCHER_SRC"
  awk '/^parse_review_result\(\) \{/,/^\}/' "$_WATCHER_SRC"
  awk '/^pt_extract_pending_tasks\(\) \{/,/^\}/' "$_PT_SRC"
  awk '/^_stage_checkpoint_assert_slug_match\(\) \{/,/^\}/' "$_SLOT_SRC"
  awk '/^_stage_checkpoint_has_resumable_state\(\) \{/,/^\}/' "$_SLOT_SRC"
} > "$_EXTRACTED"
for fn in extract_review_result_token parse_review_result pt_extract_pending_tasks \
          _stage_checkpoint_assert_slug_match _stage_checkpoint_has_resumable_state; do
  grep -q "^${fn}() {" "$_EXTRACTED" || { echo "ERROR: 関数抽出失敗: $fn" >&2; exit 2; }
done

# ─── fake gh（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
args="$*"
if [ -n "${GH_CALL_LOG:-}" ]; then printf 'gh %s\n' "$args" >> "$GH_CALL_LOG"; fi
case "${1:-} ${2:-}" in
  "pr list")
    if [ "${FAKE_GH_PR_LIST_FAIL:-0}" = "1" ]; then exit 1; fi
    case "$args" in
      *"--json number,state"*) printf '%s\n' "${FAKE_PR_LIST_JSON:-[]}" ;;
      *)                       printf '%s\n' "${FAKE_DOCS_PR_JSON:-[]}" ;;
    esac
    ;;
  "issue view")
    case "$args" in
      *"--json labels"*) printf '%s\n' "${FAKE_ISSUE_LABELS_JSON:-EMPTY_LABELS}" ;;
      *"--json state"*)  printf '%s\n' "${FAKE_ISSUE_STATE:-OPEN}" ;;
      *)                 printf '%s\n' "{}" ;;
    esac
    ;;
esac
exit 0
FAKE_GH
# EMPTY_LABELS sentinel を空 labels JSON へ後段で解決するのは複雑なので、
# 未設定時は `{"labels":[]}` を返すよう置換しておく。
sed -i 's/EMPTY_LABELS/{"labels":[]}/' "$_FAKE_BIN/gh"
chmod +x "$_FAKE_BIN/gh"
export PATH="$_FAKE_BIN:$PATH"

# 使い捨て git repo（bare origin 付き）。$1=repo dir。以降の引数は "relpath:::body" 形式で
# 作成・commit する成果物。SPEC_DIR は docs/specs/45-add-foo 固定。
_BR="qwen/issue-45-impl-add-foo"
_mk_repo() {
  local repo="$1"; shift
  rm -rf "$repo" "${repo}.origin.git"
  mkdir -p "$repo/docs/specs/45-add-foo"
  echo "# seed" > "$repo/README.md"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email "t@example.com"
  git -C "$repo" config user.name "tester"
  local spec rel body
  for spec in "$@"; do
    rel="${spec%%:::*}"; body="${spec#*:::}"
    mkdir -p "$repo/$(dirname "$rel")"
    printf '%b\n' "$body" > "$repo/$rel"
  done
  git -C "$repo" add -A
  git -C "$repo" -c commit.gpgsign=false commit -qm "init"
  git init -q --bare "${repo}.origin.git"
  git -C "$repo" remote add origin "${repo}.origin.git"
  git -C "$repo" push -qu origin main
  git -C "$repo" checkout -qb "$_BR"
  git -C "$repo" push -qu origin "$_BR"
}

# find_impl_pr を隔離実行して `rc=<rc> out=<stdout>` を返す。
_run_find_pr() {
  local include="${1:-}"
  (
    export REPO="o/r" BRANCH="$_BR" NUMBER=45 LOG="$_S/watcher.log" REPO_DIR="$_S/repo"
    export SPEC_DIR_REL="docs/specs/45-add-foo"
    # shellcheck source=/dev/null
    . "$_SC_SRC"
    # shellcheck source=/dev/null
    . "$_EXTRACTED"
    local _rc=0 _out
    _out=$(stage_checkpoint_find_impl_pr "$include" 2>/dev/null) || _rc=$?
    printf 'rc=%s out=%s\n' "$_rc" "$_out"
  )
}

# resolve_resume_point を隔離実行して START_STAGE を返す。
_run_resolve() {
  (
    export REPO="o/r" BRANCH="$_BR" NUMBER=45 LOG="$_S/watcher.log" REPO_DIR="$_S/repo"
    export SPEC_DIR_REL="docs/specs/45-add-foo"
    # shellcheck source=/dev/null
    . "$_SC_SRC"
    # shellcheck source=/dev/null
    . "$_EXTRACTED"
    stage_checkpoint_resolve_resume_point >/dev/null 2>&1 || true
    printf '%s\n' "$START_STAGE"
  )
}

echo "=== Section 1: stage_checkpoint_find_impl_pr rc/stdout 契約 ==="

_S=$_TMP_ROOT/1a; mkdir -p "$_S"; _mk_repo "$_S/repo"
out=$( FAKE_PR_LIST_JSON='[{"number":10,"state":"OPEN"}]' _run_find_pr )
_assert_eq "find_impl_pr: OPEN → rc0 / 10,OPEN" "rc=0 out=10,OPEN" "$out"

_S=$_TMP_ROOT/1b; mkdir -p "$_S"; _mk_repo "$_S/repo" "docs/specs/45-add-foo/tasks.md:::- [x] 1. done"
out=$( FAKE_PR_LIST_JSON='[{"number":11,"state":"MERGED"}]' FAKE_ISSUE_STATE=CLOSED _run_find_pr )
_assert_eq "find_impl_pr: MERGED + closed-issue → rc0 / 11,MERGED" "rc=0 out=11,MERGED" "$out"

_S=$_TMP_ROOT/1c; mkdir -p "$_S"; _mk_repo "$_S/repo" "docs/specs/45-add-foo/tasks.md:::- [ ] 1. まだ\n- [ ] 2. 未完了"
out=$( FAKE_PR_LIST_JSON='[{"number":12,"state":"MERGED"}]' FAKE_ISSUE_STATE=OPEN _run_find_pr )
_assert_eq "find_impl_pr: MERGED + open-issue + 未完了 task → rc1（non-terminal）" "rc=1 out=" "$out"

_S=$_TMP_ROOT/1d; mkdir -p "$_S"; _mk_repo "$_S/repo"
out=$( FAKE_PR_LIST_JSON='[{"number":13,"state":"CLOSED"}]' _run_find_pr )
_assert_eq "find_impl_pr: CLOSED のみ（include_closed=false）→ rc1（除外）" "rc=1 out=" "$out"

out=$( FAKE_PR_LIST_JSON='[{"number":13,"state":"CLOSED"}]' _run_find_pr true )
_assert_eq "find_impl_pr: CLOSED のみ（include_closed=true）→ rc0 / 13,CLOSED" "rc=0 out=13,CLOSED" "$out"

_S=$_TMP_ROOT/1f; mkdir -p "$_S"; _mk_repo "$_S/repo"
out=$( FAKE_GH_PR_LIST_FAIL=1 _run_find_pr )
_assert_eq "find_impl_pr: gh API エラー → rc2" "rc=2 out=" "$out"

echo "=== Section 2: resolve_resume_point decision table（START_STAGE） ==="

# 2a: 既存 OPEN PR → TERMINAL_OK
_S=$_TMP_ROOT/2a; mkdir -p "$_S"; _mk_repo "$_S/repo"
out=$( FAKE_PR_LIST_JSON='[{"number":20,"state":"OPEN"}]' _run_resolve )
_assert_eq "resolve: 既存 OPEN PR → TERMINAL_OK" "TERMINAL_OK" "$out"

# 2b: impl-notes 無 / review 無 → A
_S=$_TMP_ROOT/2b; mkdir -p "$_S"; _mk_repo "$_S/repo"
out=$( FAKE_PR_LIST_JSON='[]' _run_resolve )
_assert_eq "resolve: no-checkpoint → A" "A" "$out"

# 2c: impl-notes 有 / review 無 / tasks.md 無 → B（Stage A skip / 再開）
_S=$_TMP_ROOT/2c; mkdir -p "$_S"
_mk_repo "$_S/repo" "docs/specs/45-add-foo/impl-notes.md:::# impl notes"
out=$( FAKE_PR_LIST_JSON='[]' _run_resolve )
_assert_eq "resolve: impl-notes only → B（未完了ステージ B から再開）" "B" "$out"

# 2d: impl-notes 有 / review 無 / 未完了 task 有（#251）→ A
_S=$_TMP_ROOT/2d; mkdir -p "$_S"
_mk_repo "$_S/repo" \
  "docs/specs/45-add-foo/impl-notes.md:::# impl notes" \
  "docs/specs/45-add-foo/tasks.md:::- [ ] 1. まだ\n- [ ] 2. 残タスク"
out=$( FAKE_PR_LIST_JSON='[]' _run_resolve )
_assert_eq "resolve: impl-notes + 未完了 task（#251）→ A" "A" "$out"

# 2e: impl-notes 有 / approve → C
_S=$_TMP_ROOT/2e; mkdir -p "$_S"
_mk_repo "$_S/repo" \
  "docs/specs/45-add-foo/impl-notes.md:::# impl notes" \
  "docs/specs/45-add-foo/review-notes.md:::# Review\nRESULT: approve"
out=$( FAKE_PR_LIST_JSON='[]' _run_resolve )
_assert_eq "resolve: impl-notes + approve → C" "C" "$out"

# 2f: impl-notes 有 / reject round=2（idd-qwen marker）→ TERMINAL_FAILED
_S=$_TMP_ROOT/2f; mkdir -p "$_S"
_mk_repo "$_S/repo" \
  "docs/specs/45-add-foo/impl-notes.md:::# impl notes" \
  "docs/specs/45-add-foo/review-notes.md:::<!-- idd-qwen:review round=2 model=qwen3-coder-plus timestamp=2026-07-06T00:00:00Z -->\n# Review\nRESULT: reject"
out=$( FAKE_PR_LIST_JSON='[]' _run_resolve )
_assert_eq "resolve: reject + idd-qwen round=2 marker → TERMINAL_FAILED" "TERMINAL_FAILED" "$out"

# 2g: impl-notes 有 / reject round=1（idd-qwen marker）→ A
_S=$_TMP_ROOT/2g; mkdir -p "$_S"
_mk_repo "$_S/repo" \
  "docs/specs/45-add-foo/impl-notes.md:::# impl notes" \
  "docs/specs/45-add-foo/review-notes.md:::<!-- idd-qwen:review round=1 model=qwen3-coder-plus timestamp=2026-07-06T00:00:00Z -->\n# Review\nRESULT: reject"
out=$( FAKE_PR_LIST_JSON='[]' _run_resolve )
_assert_eq "resolve: reject + idd-qwen round=1 marker → A（mid-tick fallback）" "A" "$out"

echo "=== Section 3: 状態ファイル書込 → 再起動想定 → 未完了ステージから再開 ==="

# Stage A で impl-notes.md のみ commit（Stage B 未達）→ watcher 再起動を想定して resolve を
# 2 回呼んでも決定論的に B（Stage A skip / Stage B から再開）を返すことを確認する。
_S=$_TMP_ROOT/3; mkdir -p "$_S"
_mk_repo "$_S/repo" "docs/specs/45-add-foo/impl-notes.md:::# impl notes（Stage A 完了時に commit）"
out1=$( FAKE_PR_LIST_JSON='[]' _run_resolve )
out2=$( FAKE_PR_LIST_JSON='[]' _run_resolve )
_assert_eq "再開: 1 回目 resolve → B" "B" "$out1"
_assert_eq "再開: 再起動想定の 2 回目 resolve も決定論的に B" "B" "$out2"

echo "=== Section 4: slot-worker 側 guard との契約突合 ==="

# 4a: _stage_checkpoint_has_resumable_state — impl PR 検出時 rc0（本 module find_impl_pr 経由）
_S=$_TMP_ROOT/4a; mkdir -p "$_S"; _mk_repo "$_S/repo"
rc=0
(
  export REPO="o/r" BRANCH="$_BR" NUMBER=45 LOG="$_S/watcher.log" REPO_DIR="$_S/repo"
  export FAKE_PR_LIST_JSON='[{"number":30,"state":"OPEN"}]'
  # shellcheck source=/dev/null
  . "$_SC_SRC"
  # shellcheck source=/dev/null
  . "$_EXTRACTED"
  _stage_checkpoint_has_resumable_state "$REPO_DIR/docs/specs/45-add-foo"
) >/dev/null 2>&1 || rc=$?
_assert_eq "has_resumable_state: 既存 impl PR 検出 → rc0（find_impl_pr 契約突合）" "0" "$rc"

# 4b: _stage_checkpoint_has_resumable_state — 全観点不在 → rc1（slug guard skip）
#   fresh issue 相当: impl PR 無 / origin に impl-* ブランチ無 / impl-notes・review-notes 未 tracked。
#   （_mk_repo は impl ブランチを push するため使わず、main のみの最小 repo を組む）
_S=$_TMP_ROOT/4b; mkdir -p "$_S"
_repo=$_S/repo
mkdir -p "$_repo/docs/specs/45-add-foo"
echo "# seed" > "$_repo/README.md"
git -C "$_repo" init -q -b main
git -C "$_repo" config user.email "t@example.com"
git -C "$_repo" config user.name "tester"
git -C "$_repo" add -A
git -C "$_repo" -c commit.gpgsign=false commit -qm "init"
git init -q --bare "${_repo}.origin.git"
git -C "$_repo" remote add origin "${_repo}.origin.git"
git -C "$_repo" push -qu origin main
rc=0
(
  export REPO="o/r" BRANCH="$_BR" NUMBER=45 LOG="$_S/watcher.log" REPO_DIR="$_repo"
  export FAKE_PR_LIST_JSON='[]'
  cd "$_repo"
  # shellcheck source=/dev/null
  . "$_SC_SRC"
  # shellcheck source=/dev/null
  . "$_EXTRACTED"
  _stage_checkpoint_has_resumable_state "$_repo/docs/specs/45-add-foo"
) >/dev/null 2>&1 || rc=$?
_assert_eq "has_resumable_state: 全観点不在 → rc1（slug guard skip）" "1" "$rc"

# 4c: _stage_checkpoint_assert_slug_match — slug 一致 → rc0
_S=$_TMP_ROOT/4c; mkdir -p "$_S"
rc=0
(
  export NUMBER=45 LOG="$_S/watcher.log"
  _slug_mismatch_escalate() { echo "ESCALATE" >> "$_S/escalate.log"; return 0; }
  # shellcheck source=/dev/null
  . "$_EXTRACTED"
  _stage_checkpoint_assert_slug_match "add-foo" "/wt/docs/specs/45-add-foo"
) >/dev/null 2>&1 || rc=$?
_assert_eq "assert_slug_match: slug 一致 → rc0" "0" "$rc"
_assert_eq "assert_slug_match: 一致時は escalate しない" "0" "$([ -f "$_S/escalate.log" ] && wc -l < "$_S/escalate.log" || echo 0)"

# 4d: _stage_checkpoint_assert_slug_match — slug 不一致 → rc1 + escalate
_S=$_TMP_ROOT/4d; mkdir -p "$_S"
rc=0
(
  export NUMBER=45 LOG="$_S/watcher.log"
  _slug_mismatch_escalate() { echo "ESCALATE" >> "$_S/escalate.log"; return 0; }
  # shellcheck source=/dev/null
  . "$_EXTRACTED"
  _stage_checkpoint_assert_slug_match "add-foo" "/wt/docs/specs/45-other-slug"
) >/dev/null 2>&1 || rc=$?
_assert_eq "assert_slug_match: slug 不一致 → rc1" "1" "$rc"
_assert_eq "assert_slug_match: 不一致時は escalate 発火" "1" "$([ -f "$_S/escalate.log" ] && wc -l < "$_S/escalate.log" || echo 0)"

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
