#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# scaffolding-health-driver.sh — modules/scaffolding-health.sh（scaffolding health
#                                gate + doctor）の plain bash driver（Issue #46 / M2-5）
#
# 検証観点（Issue #46 受入基準）:
#   1. sh_inspect_scaffolding（純関数）: full / missing（片方・両方）/ indeterminate の
#      各判定と機械可読サマリ出力
#   2. sh_preflight_gate: 欠落時に該当 Issue の処理を skip すべきシグナル（rc=1）を
#      SCAFFOLDING_HEALTH_HALT=on で返し、既定（off）では WARN のみで継続（rc=0）すること。
#      full は NO-OP（gh 呼び出しなし）。indeterminate は HALT=on でも継続（fail-open）。
#      可視化シグナル（gh issue comment）の冪等性（既存マーカー検出で再投稿抑止）。
#   3. sh_doctor_check_* 一式（scaffolding / clis / labels / base_branch / full_auto）と
#      sh_doctor_run の集約（full / degraded）。
#
# 実装方針: 実 gh API を叩かないよう PATH shadowing（fake gh）を使う。git は実ローカル
#   bare origin + clone で base branch 解決を offline に検証する。
#
# 配置: tests/local-watcher/scaffolding-health/scaffolding-health-driver.sh
# 依存: bash 4+, git, jq, find, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_SRC="$_REPO_ROOT/local-watcher/bin/modules/scaffolding-health.sh"

if [ ! -f "$_SRC" ]; then
  echo "ERROR: scaffolding-health.sh not found at $_SRC" >&2
  exit 2
fi

# shellcheck source=/dev/null
. "$_SRC"

_TMP_ROOT="$(mktemp -d -t sh-health-drv-XXXXXX)"
trap 'rm -rf "$_TMP_ROOT"' EXIT

_pass=0
_fail=0
_failed=()

_ok()  { _pass=$((_pass + 1)); printf '  ok   %s\n' "$1"; }
_bad() { _fail=$((_fail + 1)); _failed+=("$1"); printf '  FAIL %s\n' "$1"; }

_assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then _ok "$label"; else
    _bad "$label"; printf '    expected: %q\n    actual:   %q\n' "$expected" "$actual" >&2
  fi
}
_assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then _ok "$label"; else
    _bad "$label"; printf '    expected to contain: %q\n    actual: %s\n' "$needle" "$haystack" >&2
  fi
}
_assert_not_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    _bad "$label"; printf '    expected NOT to contain: %q\n' "$needle" >&2
  else _ok "$label"; fi
}

# ── worktree fixture ヘルパ ──
_mk_full_wt() {
  local wt="$1"
  mkdir -p "$wt/.qwen/agents" "$wt/.qwen/rules"
  echo "developer role" > "$wt/.qwen/agents/developer.md"
  echo "ears format"    > "$wt/.qwen/rules/ears-format.md"
}
_mk_missing_agents_wt() {
  local wt="$1"
  mkdir -p "$wt/.qwen/rules"
  echo "ears format" > "$wt/.qwen/rules/ears-format.md"
  # .qwen/agents は作らない（不在 = missing）
}
_mk_missing_both_wt() {
  local wt="$1"
  mkdir -p "$wt"
  # .qwen 自体を作らない
}
_mk_empty_file_only_wt() {
  local wt="$1"
  mkdir -p "$wt/.qwen/agents" "$wt/.qwen/rules"
  : > "$wt/.qwen/agents/empty.md"   # 0 バイト = 非空とみなさない
  echo "ears format" > "$wt/.qwen/rules/ears-format.md"
}
_mk_indeterminate_wt() {
  local wt="$1"
  mkdir -p "$wt"
  : > "$wt/.qwen"   # .qwen がディレクトリでなくファイル → I/O 異常相当
}

echo "=== Part 1: sh_inspect_scaffolding（純関数）==="
{
  wt="$_TMP_ROOT/p1-full"; _mk_full_wt "$wt"
  out=""; rc=0; out=$(sh_inspect_scaffolding "$wt") || rc=$?
  _assert_eq "full: rc=0" "0" "$rc"
  _assert_eq "full: stdout 空" "" "$out"

  wt="$_TMP_ROOT/p1-missing-agents"; _mk_missing_agents_wt "$wt"
  out=""; rc=0; out=$(sh_inspect_scaffolding "$wt") || rc=$?
  _assert_eq "agents 欠落: rc=1" "1" "$rc"
  _assert_eq "agents 欠落: サマリ" "agents=missing rules=ok" "$out"

  wt="$_TMP_ROOT/p1-missing-both"; _mk_missing_both_wt "$wt"
  out=""; rc=0; out=$(sh_inspect_scaffolding "$wt") || rc=$?
  _assert_eq "両方欠落: rc=1" "1" "$rc"
  _assert_eq "両方欠落: サマリ" "agents=missing rules=missing" "$out"

  wt="$_TMP_ROOT/p1-empty-file"; _mk_empty_file_only_wt "$wt"
  out=""; rc=0; out=$(sh_inspect_scaffolding "$wt") || rc=$?
  _assert_eq "0 バイトファイルのみ: rc=1（非空とみなさない）" "1" "$rc"
  _assert_eq "0 バイトファイルのみ: サマリ" "agents=missing rules=ok" "$out"

  wt="$_TMP_ROOT/p1-indeterminate"; _mk_indeterminate_wt "$wt"
  rc=0; sh_inspect_scaffolding "$wt" >/dev/null 2>&1 || rc=$?
  _assert_eq "indeterminate（.qwen がファイル）: rc=2" "2" "$rc"

  rc=0; sh_inspect_scaffolding "" >/dev/null 2>&1 || rc=$?
  _assert_eq "空パス引数: rc=2（indeterminate）" "2" "$rc"
}

# ── fake gh ヘルパ（Part 2 / Part 3 共通）──
_FAKE_BIN="$_TMP_ROOT/fake-bin"
mkdir -p "$_FAKE_BIN"
_make_fake_gh() {
  cat > "$_FAKE_BIN/gh" <<'FAKE'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "issue view")
    echo "issue-view $*" >> "${FAKE_GH_CALL_LOG:-/dev/null}"
    [ "${FAKE_GH_ISSUE_VIEW_FAIL:-0}" = "1" ] && exit 1
    printf '%s' "${FAKE_GH_ISSUE_VIEW_BODY:-}"
    exit 0
    ;;
  "issue comment")
    echo "issue-comment $*" >> "${FAKE_GH_CALL_LOG:-/dev/null}"
    exit "${FAKE_GH_COMMENT_EXIT:-0}"
    ;;
  "label list")
    echo "label-list $*" >> "${FAKE_GH_CALL_LOG:-/dev/null}"
    [ "${FAKE_GH_LABEL_LIST_FAIL:-0}" = "1" ] && exit 1
    printf '%s' "${FAKE_GH_LABEL_LIST_JSON:-[]}"
    exit 0
    ;;
  *)
    echo "fake gh: unhandled args: $*" >&2
    exit 99
    ;;
esac
FAKE
  chmod +x "$_FAKE_BIN/gh"
}
_make_fake_gh
export PATH="$_FAKE_BIN:$PATH"

echo "=== Part 2: sh_preflight_gate（skip / warn / HALT 分岐）==="
{
  export REPO="owner/repo" NUMBER="123"

  # ── full: NO-OP。gh を一切呼ばない ──
  wt="$_TMP_ROOT/p2-full"; _mk_full_wt "$wt"
  call_log="$_TMP_ROOT/p2-full.callog"; : > "$call_log"
  rc=0
  out=$(FAKE_GH_CALL_LOG="$call_log" SCAFFOLDING_HEALTH_HALT=off sh_preflight_gate "$wt" 2>&1) || rc=$?
  _assert_eq "full: rc=0" "0" "$rc"
  _assert_contains "full: outcome=pass ログ" "$out" "outcome=pass scaffolding=full"
  _assert_eq "full: gh 呼び出しなし" "" "$(cat "$call_log")"

  # ── missing + HALT=off（既定）: WARN のみで継続、gh issue comment 1 回 ──
  wt="$_TMP_ROOT/p2-missing-off"; _mk_missing_both_wt "$wt"
  call_log="$_TMP_ROOT/p2-missing-off.callog"; : > "$call_log"
  rc=0
  out=$(FAKE_GH_CALL_LOG="$call_log" FAKE_GH_ISSUE_VIEW_BODY="" SCAFFOLDING_HEALTH_HALT=off \
        sh_preflight_gate "$wt" 2>&1) || rc=$?
  _assert_eq "missing+HALT=off: rc=0（継続）" "0" "$rc"
  _assert_contains "missing+HALT=off: WARN 出力あり" "$out" "WARN: 足場欠落を検出"
  _assert_contains "missing+HALT=off: outcome=continue ログ" "$out" "outcome=continue scaffolding=missing"
  _assert_eq "missing+HALT=off: gh issue comment が 1 回呼ばれる" "1" "$(grep -c '^issue-comment' "$call_log" || true)"

  # ── missing + HALT=on: 該当 Issue の処理を skip（rc=1）+ WARN ──
  wt="$_TMP_ROOT/p2-missing-on"; _mk_missing_both_wt "$wt"
  call_log="$_TMP_ROOT/p2-missing-on.callog"; : > "$call_log"
  rc=0
  out=$(FAKE_GH_CALL_LOG="$call_log" FAKE_GH_ISSUE_VIEW_BODY="" SCAFFOLDING_HEALTH_HALT=on \
        sh_preflight_gate "$wt" 2>&1) || rc=$?
  _assert_eq "missing+HALT=on: rc=1（呼び出し側が skip する契約）" "1" "$rc"
  _assert_contains "missing+HALT=on: WARN 出力あり" "$out" "WARN: 足場欠落を検出"
  _assert_contains "missing+HALT=on: outcome=halt ログ" "$out" "outcome=halt scaffolding=missing"
  # 呼び出し側契約の直接検証: slot-worker.sh と同じ if 文で「処理 skip」分岐に入ることを確認
  _skipped="no"
  if ! ( FAKE_GH_CALL_LOG="$call_log" FAKE_GH_ISSUE_VIEW_BODY="" SCAFFOLDING_HEALTH_HALT=on \
         sh_preflight_gate "$wt" >/dev/null 2>&1 ); then
    _skipped="yes"
  fi
  _assert_eq "missing+HALT=on: 呼び出し側 if 文で Issue 処理が skip される" "yes" "$_skipped"

  # ── HALT 値の非厳密一致は継続扱い（typo/大文字/true 等） ──
  wt="$_TMP_ROOT/p2-missing-typo"; _mk_missing_both_wt "$wt"
  call_log="$_TMP_ROOT/p2-missing-typo.callog"; : > "$call_log"
  rc=0
  out=$(FAKE_GH_CALL_LOG="$call_log" FAKE_GH_ISSUE_VIEW_BODY="" SCAFFOLDING_HEALTH_HALT="On" \
        sh_preflight_gate "$wt" 2>&1) || rc=$?
  _assert_eq "HALT=On（非厳密一致）: rc=0（継続扱い）" "0" "$rc"

  # ── indeterminate は HALT=on でも継続（fail-open） ──
  wt="$_TMP_ROOT/p2-indeterminate"; _mk_indeterminate_wt "$wt"
  call_log="$_TMP_ROOT/p2-indeterminate.callog"; : > "$call_log"
  rc=0
  out=$(FAKE_GH_CALL_LOG="$call_log" SCAFFOLDING_HEALTH_HALT=on sh_preflight_gate "$wt" 2>&1) || rc=$?
  _assert_eq "indeterminate+HALT=on: rc=0（fail-open で停止しない）" "0" "$rc"
  _assert_contains "indeterminate: outcome=continue ログ" "$out" "outcome=continue scaffolding=indeterminate"
  _assert_eq "indeterminate: gh 呼び出しなし" "" "$(cat "$call_log")"

  # ── 冪等性: 既存マーカー検出で再投稿を抑止 ──
  wt="$_TMP_ROOT/p2-idempotent"; _mk_missing_both_wt "$wt"
  call_log="$_TMP_ROOT/p2-idempotent.callog"; : > "$call_log"
  rc=0
  out=$(FAKE_GH_CALL_LOG="$call_log" \
        FAKE_GH_ISSUE_VIEW_BODY="既存コメント本文... <!-- scaffolding-health:missing --> ..." \
        SCAFFOLDING_HEALTH_HALT=off sh_preflight_gate "$wt" 2>&1) || rc=$?
  _assert_eq "冪等性: rc=0" "0" "$rc"
  _assert_contains "冪等性: 抑止ログ出力" "$out" "既存マーカー検出のためコメント投稿を抑止"
  _assert_eq "冪等性: gh issue comment は呼ばれない" "0" "$(grep -c '^issue-comment' "$call_log" || true)"
}

echo "=== Part 3: sh_doctor_check_* / sh_doctor_run ==="
{
  export REPO="owner/repo"

  # ── sh_doctor_check_scaffolding ──
  wt="$_TMP_ROOT/p3-full"; _mk_full_wt "$wt"
  rc=0; out=$(REPO_DIR="$wt" sh_doctor_check_scaffolding) || rc=$?
  _assert_eq "doctor scaffolding full: rc=0" "0" "$rc"
  _assert_contains "doctor scaffolding full: ok 表示" "$out" "ok"

  wt="$_TMP_ROOT/p3-missing"; _mk_missing_both_wt "$wt"
  rc=0; out=$(REPO_DIR="$wt" sh_doctor_check_scaffolding) || rc=$?
  _assert_eq "doctor scaffolding missing: rc=1" "1" "$rc"
  _assert_contains "doctor scaffolding missing: degraded 表示" "$out" "degraded"

  # ── sh_doctor_check_clis ──
  _cli_all="$_TMP_ROOT/cli-all"; mkdir -p "$_cli_all"
  for c in gh jq flock git qwen; do
    real="$(command -v "$c" 2>/dev/null || true)"
    if [ -n "$real" ]; then ln -sf "$real" "$_cli_all/$c"; else
      cat > "$_cli_all/$c" <<EOF
#!/usr/bin/env bash
exit 0
EOF
      chmod +x "$_cli_all/$c"
    fi
  done
  rc=0; out=$(PATH="$_cli_all" sh_doctor_check_clis) || rc=$?
  _assert_eq "doctor clis 全在: rc=0" "0" "$rc"
  _assert_contains "doctor clis 全在: ok 表示" "$out" "ok"

  _cli_missing_qwen="$_TMP_ROOT/cli-missing-qwen"; mkdir -p "$_cli_missing_qwen"
  for c in gh jq flock git; do
    real="$(command -v "$c" 2>/dev/null || true)"
    [ -n "$real" ] && ln -sf "$real" "$_cli_missing_qwen/$c"
  done
  rc=0; out=$(PATH="$_cli_missing_qwen" sh_doctor_check_clis) || rc=$?
  _assert_eq "doctor clis qwen欠落: rc=1" "1" "$rc"
  _assert_contains "doctor clis qwen欠落: missing に qwen を含む" "$out" "missing: qwen"

  # ── sh_doctor_check_labels ──
  _required_labels_json='[{"name":"auto-dev"},{"name":"qwen-claimed"},{"name":"qwen-picked-up"},{"name":"ready-for-review"},{"name":"qwen-failed"},{"name":"needs-decisions"},{"name":"awaiting-design-review"},{"name":"needs-iteration"},{"name":"needs-rebase"}]'
  rc=0
  out=$(FAKE_GH_LABEL_LIST_JSON="$_required_labels_json" sh_doctor_check_labels) || rc=$?
  _assert_eq "doctor labels 全在: rc=0" "0" "$rc"
  _assert_contains "doctor labels 全在: ok 表示" "$out" "ok"

  _missing_qwen_failed_json='[{"name":"auto-dev"},{"name":"qwen-claimed"},{"name":"qwen-picked-up"},{"name":"ready-for-review"},{"name":"needs-decisions"},{"name":"awaiting-design-review"},{"name":"needs-iteration"},{"name":"needs-rebase"}]'
  rc=0
  out=$(FAKE_GH_LABEL_LIST_JSON="$_missing_qwen_failed_json" sh_doctor_check_labels) || rc=$?
  _assert_eq "doctor labels qwen-failed欠落: rc=1" "1" "$rc"
  _assert_contains "doctor labels qwen-failed欠落: missing に qwen-failed を含む" "$out" "missing: qwen-failed"

  rc=0
  out=$(FAKE_GH_LABEL_LIST_FAIL=1 sh_doctor_check_labels) || rc=$?
  _assert_eq "doctor labels gh不達: rc=0（unknown は degraded 非算入）" "0" "$rc"
  _assert_contains "doctor labels gh不達: unknown 表示" "$out" "unknown"

  # ── sh_doctor_check_base_branch（実 git bare + clone）──
  _git_repo="$_TMP_ROOT/base-branch-repo"
  git init -q -b main --bare "${_git_repo}.git"
  git clone -q "${_git_repo}.git" "$_git_repo" 2>/dev/null
  git -C "$_git_repo" -c user.email=t@example.com -c user.name=tester commit -q --allow-empty -m init
  git -C "$_git_repo" -c user.email=t@example.com -c user.name=tester push -q origin main

  rc=0; out=$(REPO_DIR="$_git_repo" BASE_BRANCH="main" sh_doctor_check_base_branch) || rc=$?
  _assert_eq "doctor base_branch 解決可: rc=0" "0" "$rc"
  _assert_contains "doctor base_branch 解決可: ok 表示" "$out" "ok"

  rc=0; out=$(REPO_DIR="$_git_repo" BASE_BRANCH="does-not-exist" sh_doctor_check_base_branch) || rc=$?
  _assert_eq "doctor base_branch 解決不能: rc=1" "1" "$rc"
  _assert_contains "doctor base_branch 解決不能: degraded 表示" "$out" "degraded"

  # ── sh_doctor_check_full_auto（常に rc=0）──
  rc=0; out=$(FULL_AUTO_ENABLED=true sh_doctor_check_full_auto) || rc=$?
  _assert_eq "doctor full_auto enabled: rc=0" "0" "$rc"
  _assert_contains "doctor full_auto enabled: enabled 表示" "$out" "enabled"

  rc=0; out=$(FULL_AUTO_ENABLED=false sh_doctor_check_full_auto) || rc=$?
  _assert_eq "doctor full_auto disabled: rc=0" "0" "$rc"
  _assert_contains "doctor full_auto disabled: disabled 表示" "$out" "disabled"

  # ── sh_doctor_run（集約 full / degraded）── base branch 解決には実 git repo が要るため
  # 既存 _git_repo（origin/main 解決可）に .qwen scaffolding を追加投入して流用する。
  _mk_full_wt "$_git_repo"
  rc=0
  out=$(REPO="owner/repo" REPO_DIR="$_git_repo" BASE_BRANCH="main" FULL_AUTO_ENABLED=false \
        PATH="$_cli_all:$_FAKE_BIN:$PATH" \
        FAKE_GH_LABEL_LIST_JSON="$_required_labels_json" \
        sh_doctor_run) || rc=$?
  _assert_eq "doctor_run 全項目 ok: rc=0" "0" "$rc"
  _assert_contains "doctor_run 全項目 ok: RESULT: full" "$out" "RESULT: full"

  _missing_wt="$_TMP_ROOT/p3-doctor-run-degraded"; _mk_missing_both_wt "$_missing_wt"
  rc=0
  out=$(REPO="owner/repo" REPO_DIR="$_missing_wt" BASE_BRANCH="main" FULL_AUTO_ENABLED=false \
        PATH="$_cli_all:$_FAKE_BIN:$PATH" \
        FAKE_GH_LABEL_LIST_JSON="$_required_labels_json" \
        sh_doctor_run) || rc=$?
  _assert_eq "doctor_run scaffolding欠落: rc=0（レポート出力自体は成功）" "0" "$rc"
  _assert_contains "doctor_run scaffolding欠落: RESULT: degraded" "$out" "RESULT: degraded"
}

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
