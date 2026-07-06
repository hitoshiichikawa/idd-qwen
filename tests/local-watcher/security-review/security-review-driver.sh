#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# security-review-driver.sh — modules/security-review.sh（Security Review Processor）
#                             の plain bash driver（Issue #56 / M6-4）
#
# 検証観点:
#   Part 1  process_security_review: opt-in gate（=true 厳密一致以外は gh 呼び出しゼロで return）
#   Part 2  sec_build_marker: idd-qwen: prefix の hidden marker 生成
#   Part 3  sec_check_strict_request: advisory / strict / 不正値→advisory+WARN / STRICT deprecated
#   Part 4  sec_resolve_block_severity: 既定 high / 5 値 valid / 不正値→high+WARN
#   Part 5  sec_count_severities + sec_count_blocking_findings（advisory→blocking 判定の核）
#   Part 6  sec_resolve_spec_dir: ^qwen/issue- からの spec dir 解決（1件マッチ / 非qwenブランチ空）
#   Part 7  sec_already_processed + sec_apply_block_labels: marker 冪等 + strict ラベル付与
#   Part 8  process_security_review: 候補0件サイクル（mode=advisory/strict のサマリ出力）
#
# 実装方針: 実 qwen（スキャン実行）は未インストールのため対象外。gh は fake（PATH shadowing）で
#   候補列挙 / コメント / ラベル付与の呼び出しを検証する。git checkout 経路（候補あり loop）は
#   本 driver では踏まない（候補0件 + granular 関数で mode 遷移を検証）。
#
# 配置: tests/local-watcher/security-review/security-review-driver.sh
# 依存: bash 4+, jq, mktemp, timeout(coreutils)
# ─────────────────────────────────────────────────────────────────────────────

set -uo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_CORE="$_REPO_ROOT/local-watcher/bin/modules/core_utils.sh"
_SRC="$_REPO_ROOT/local-watcher/bin/modules/security-review.sh"
for f in "$_CORE" "$_SRC"; do [ -f "$f" ] || { echo "ERROR: not found: $f" >&2; exit 2; }; done

# shellcheck source=/dev/null
. "$_CORE"
# shellcheck source=/dev/null
. "$_SRC"

_TMP_ROOT="$(mktemp -d -t security-review-drv-XXXXXX)"
trap 'rm -rf "$_TMP_ROOT"' EXIT

export REPO="owner/repo"
export BASE_BRANCH="main"
export SECURITY_REVIEW_GIT_TIMEOUT="10"
export SECURITY_REVIEW_MAX_PRS="5"
export SECURITY_REVIEW_HEAD_PATTERN="^qwen/issue-"
export SECURITY_REVIEW_MODEL="qwen3-coder-plus"
export SECURITY_REVIEW_BLOCK_LABEL="needs-security-fix"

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

# ── fake gh（PATH shadowing）──
_FAKE_BIN="$_TMP_ROOT/fake-bin"; mkdir -p "$_FAKE_BIN"
cat > "$_FAKE_BIN/gh" <<'FAKE'
#!/usr/bin/env bash
echo "gh $*" >> "${FAKE_GH_LOG:-/dev/null}"
case "${1:-} ${2:-}" in
  "pr list")   printf '%s' "${FAKE_GH_PR_LIST:-[]}"; exit 0 ;;
  "api "*|"api")
    # /repos/.../issues/<n>/comments
    printf '%s' "${FAKE_GH_COMMENTS:-[]}"; exit 0 ;;
  "pr comment") exit "${FAKE_GH_COMMENT_EXIT:-0}" ;;
  "pr edit")    exit "${FAKE_GH_EDIT_EXIT:-0}" ;;
  *) echo "fake gh: unhandled: $*" >&2; exit 99 ;;
esac
FAKE
chmod +x "$_FAKE_BIN/gh"
export PATH="$_FAKE_BIN:$PATH"

echo "=== Part 1: process_security_review opt-in gate ==="
{
  # gate OFF（未設定）→ rc=0 かつ gh 呼び出しゼロ
  glog="$_TMP_ROOT/p1-off.log"; : > "$glog"
  rc=0
  ( unset SECURITY_REVIEW_ENABLED; FAKE_GH_LOG="$glog" process_security_review ) >/dev/null 2>&1 || rc=$?
  _assert_eq "gate OFF(未設定): rc=0" "0" "$rc"
  _assert_eq "gate OFF(未設定): gh 呼び出しゼロ" "" "$(cat "$glog")"

  # gate 値 typo（True）→ OFF 扱い
  glog="$_TMP_ROOT/p1-typo.log"; : > "$glog"
  rc=0
  ( SECURITY_REVIEW_ENABLED="True" FAKE_GH_LOG="$glog" process_security_review ) >/dev/null 2>&1 || rc=$?
  _assert_eq "gate 'True'(typo): rc=0" "0" "$rc"
  _assert_eq "gate 'True'(typo): gh 呼び出しゼロ" "" "$(cat "$glog")"
}

echo "=== Part 2: sec_build_marker（idd-qwen: prefix）==="
{
  out="$(sec_build_marker "abc123" "security-review")"
  _assert_eq "marker 形式（idd-qwen）" "<!-- idd-qwen:security-review sha=abc123 kind=security-review -->" "$out"
  _assert_contains "marker は idd-qwen prefix" "$out" "idd-qwen:security-review"
}

echo "=== Part 3: sec_check_strict_request（mode 解決）==="
{
  _assert_eq "MODE=advisory → advisory" "advisory" "$(SECURITY_REVIEW_MODE=advisory sec_check_strict_request 2>/dev/null)"
  _assert_eq "MODE=strict → strict"     "strict"   "$(SECURITY_REVIEW_MODE=strict   sec_check_strict_request 2>/dev/null)"
  _assert_eq "MODE 未設定 → advisory"   "advisory" "$(unset SECURITY_REVIEW_MODE; sec_check_strict_request 2>/dev/null)"
  _assert_eq "MODE=Strict(不正) → advisory fallback" "advisory" "$(SECURITY_REVIEW_MODE=Strict sec_check_strict_request 2>/dev/null)"
  # 不正値は WARN を出す
  warn="$(SECURITY_REVIEW_MODE=bogus sec_check_strict_request 2>&1 >/dev/null)"
  _assert_contains "MODE=bogus → WARN 出力" "$warn" "許容値"
  # deprecated STRICT alias は WARN のみ（mode は変えない）
  warn="$(SECURITY_REVIEW_MODE=advisory SECURITY_REVIEW_STRICT=1 sec_check_strict_request 2>&1 >/dev/null)"
  _assert_contains "STRICT deprecated alias → WARN" "$warn" "deprecated"
}

echo "=== Part 4: sec_resolve_block_severity ==="
{
  _assert_eq "未設定 → high(既定)" "high" "$(unset SECURITY_REVIEW_BLOCK_SEVERITY; sec_resolve_block_severity 2>/dev/null)"
  _assert_eq "critical → critical"  "critical" "$(SECURITY_REVIEW_BLOCK_SEVERITY=critical sec_resolve_block_severity 2>/dev/null)"
  _assert_eq "low → low"            "low"      "$(SECURITY_REVIEW_BLOCK_SEVERITY=low sec_resolve_block_severity 2>/dev/null)"
  _assert_eq "HIGH(不正) → high fallback" "high" "$(SECURITY_REVIEW_BLOCK_SEVERITY=HIGH sec_resolve_block_severity 2>/dev/null)"
  warn="$(SECURITY_REVIEW_BLOCK_SEVERITY=bogus sec_resolve_block_severity 2>&1 >/dev/null)"
  _assert_contains "不正値 → WARN" "$warn" "許容値"
}

echo "=== Part 5: severity 集計 + blocking 件数（advisory→blocking 判定核）==="
{
  # sec_severity_at_or_above
  rc=0; sec_severity_at_or_above "high" "high" || rc=$?;   _assert_eq "high >= high → 0" "0" "$rc"
  rc=0; sec_severity_at_or_above "critical" "high" || rc=$?; _assert_eq "critical >= high → 0" "0" "$rc"
  rc=0; sec_severity_at_or_above "medium" "high" || rc=$?; _assert_eq "medium < high → 1" "1" "$rc"

  # サンプル review_text（critical 1 / high 1 / low 1 相当の行）
  rt="$(printf 'Finding A: critical injection\nFinding B: high xss\nFinding C: low info leak\n')"
  summary="$(sec_count_severities "$rt")"
  _assert_contains "count_severities: total 抽出可" "$summary" "total="

  # threshold=high → critical + high を blocking として合算（>=1）
  bc="$(sec_count_blocking_findings "$summary" "high")"
  _assert_eq "blocking(threshold=high) >= 1（strict でラベル付与へ）" "1" "$([ "${bc:-0}" -ge 1 ] && echo 1 || echo 0)"

  # threshold=critical → high は非算入（critical のみ）
  bc_crit="$(sec_count_blocking_findings "$summary" "critical")"
  _assert_eq "blocking(threshold=critical) >= 1" "1" "$([ "${bc_crit:-0}" -ge 1 ] && echo 1 || echo 0)"

  # 不正 threshold → 0（安全側 advisory に倒す）
  _assert_eq "blocking(不正 threshold) → 0" "0" "$(sec_count_blocking_findings "$summary" "bogus")"
}

echo "=== Part 6: sec_resolve_spec_dir（^qwen/issue- 解決）==="
{
  rd="$_TMP_ROOT/repo"; mkdir -p "$rd/docs/specs/279-feat-security/"
  out="$(REPO_DIR="$rd" sec_resolve_spec_dir "qwen/issue-279-impl-feat-security")"
  _assert_eq "qwen/issue-279 → spec dir 1件マッチ" "$rd/docs/specs/279-feat-security" "$out"

  # 旧 claude/issue- ブランチは（Qwen 適応後）解決不能 = 空
  out="$(REPO_DIR="$rd" sec_resolve_spec_dir "claude/issue-279-impl-feat-security")"
  _assert_eq "claude/issue- ブランチ → 空（Qwen 適応で非対応）" "" "$out"

  # 該当 issue の spec dir が無い → 空
  out="$(REPO_DIR="$rd" sec_resolve_spec_dir "qwen/issue-999-impl-x")"
  _assert_eq "spec dir 不在 → 空" "" "$out"
}

echo "=== Part 7: sec_already_processed + sec_apply_block_labels（冪等 + strict ラベル）==="
{
  # (a) marker 不在 → 未処理（rc=1）
  glog="$_TMP_ROOT/p7a.log"; : > "$glog"
  rc=0
  ( FAKE_GH_LOG="$glog" FAKE_GH_COMMENTS="[]" sec_already_processed "42" "sha1" "security-review" ) || rc=$?
  _assert_eq "marker 不在 → rc=1(未処理)" "1" "$rc"

  # (b) marker 存在 → 既処理（rc=0）
  cj="$(jq -n '[{"body":"x <!-- idd-qwen:security-review sha=sha1 kind=security-review -->"}]')"
  rc=0
  ( FAKE_GH_COMMENTS="$cj" sec_already_processed "42" "sha1" "security-review" ) || rc=$?
  _assert_eq "同一 marker 存在 → rc=0(既処理 skip)" "0" "$rc"

  # (c) sec_apply_block_labels: 未処理 → ラベル付与（gh pr edit）+ marker コメント
  glog="$_TMP_ROOT/p7c.log"; : > "$glog"
  rc=0
  ( _sec_blocked_count=0; _sec_skipped_blocked_count=0
    FAKE_GH_LOG="$glog" FAKE_GH_COMMENTS="[]" \
    sec_apply_block_labels "42" "sha2" "3" "high" ) >/dev/null 2>&1 || rc=$?
  _assert_eq "apply_block_labels 新規: rc=0" "0" "$rc"
  _assert_contains "ラベル 2 枚を 1 コマンド原子付与（needs-security-fix,needs-iteration）" "$(cat "$glog")" "needs-security-fix,needs-iteration"
  _assert_contains "marker コメント投稿（security-block）" "$(cat "$glog")" "pr comment"

  # (d) sec_apply_block_labels 冪等: 同一 sha の security-block marker 存在 → skip（ラベル付与なし）
  glog="$_TMP_ROOT/p7d.log"; : > "$glog"
  cj="$(jq -n '[{"body":"x <!-- idd-qwen:security-review sha=sha3 kind=security-block -->"}]')"
  rc=0
  ( _sec_blocked_count=0; _sec_skipped_blocked_count=0
    FAKE_GH_LOG="$glog" FAKE_GH_COMMENTS="$cj" \
    sec_apply_block_labels "42" "sha3" "3" "high" ) >/dev/null 2>&1 || rc=$?
  _assert_eq "apply_block_labels 冪等: rc=0" "0" "$rc"
  _assert_eq "冪等: gh pr edit(ラベル付与) は呼ばれない" "" "$(grep 'pr edit' "$glog" || true)"
}

echo "=== Part 8: process_security_review 候補0件サイクル（mode サマリ）==="
{
  # advisory: 候補 0 件 → cycle start + サマリ（mode=advisory）を出力、rc=0
  glog="$_TMP_ROOT/p8a.log"; : > "$glog"
  rc=0
  out="$( ( SECURITY_REVIEW_ENABLED="true" SECURITY_REVIEW_MODE="advisory" \
    FAKE_GH_LOG="$glog" FAKE_GH_PR_LIST="[]" process_security_review ) 2>&1 )" || rc=$?
  _assert_eq "advisory 0件: rc=0" "0" "$rc"
  _assert_contains "advisory 0件: cycle start に mode=advisory" "$out" "mode=advisory"
  _assert_contains "advisory 0件: gh pr list 呼び出しあり" "$(cat "$glog")" "pr list"

  # strict: mode=strict + threshold が cycle start に出る
  glog="$_TMP_ROOT/p8b.log"; : > "$glog"
  rc=0
  out="$( ( SECURITY_REVIEW_ENABLED="true" SECURITY_REVIEW_MODE="strict" SECURITY_REVIEW_BLOCK_SEVERITY="high" \
    FAKE_GH_LOG="$glog" FAKE_GH_PR_LIST="[]" process_security_review ) 2>&1 )" || rc=$?
  _assert_eq "strict 0件: rc=0" "0" "$rc"
  _assert_contains "strict 0件: mode=strict 解決" "$out" "mode=strict"
  _assert_contains "strict 0件: threshold=high 出力" "$out" "threshold=high"
}

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
