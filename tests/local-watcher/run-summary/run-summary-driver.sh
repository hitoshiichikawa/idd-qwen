#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# run-summary-driver.sh — modules/run-summary.sh（Per-Run Evidence Summary）の
#                         plain bash driver（Issue #46 / M2-5）
#
# 検証観点（Issue #46 受入基準）:
#   1. rs_init がサイクル開始時に状態変数を既定値へリセットする（サイクル開始統計）
#   2. rs_set_mode / rs_set_issue / rs_record_stage（重複排除・prime 表記）/
#      rs_set_scaffolding / rs_record_reviewer / rs_record_sav / rs_record_error /
#      rs_set_result の記録関数がそれぞれ正しく状態を更新する
#   3. rs_emit がサイクル終端で蓄積状態を 1 行に整形出力する（サイクル終了統計）。
#      RUN_SUMMARY_ENABLED=false での無効化、未初期化時のフェイルセーフ既定値も検証
#   4. rs_scan_degraded_log が 'No such file or directory' パターンで errors=yes に
#      上げること、LOG 不在時は fail-open で errors を変えないこと
#   5. 2 サイクル分（rs_init → 記録 → rs_emit）を連続実行し、サイクル間で状態が
#      正しくリセットされ前サイクルの値が漏れないこと
#
# 配置: tests/local-watcher/run-summary/run-summary-driver.sh
# 依存: bash 4+, grep, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_SRC="$_REPO_ROOT/local-watcher/bin/modules/run-summary.sh"

if [ ! -f "$_SRC" ]; then
  echo "ERROR: run-summary.sh not found at $_SRC" >&2
  exit 2
fi

# shellcheck source=/dev/null
. "$_SRC"

_TMP_ROOT="$(mktemp -d -t run-summary-drv-XXXXXX)"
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

echo "=== Part 1: rs_init（サイクル開始時の既定値リセット）==="
{
  rs_init
  _assert_eq "issue 既定値" "#?" "$RUN_SUMMARY_ISSUE"
  _assert_eq "mode 既定値" "unknown" "$RUN_SUMMARY_MODE"
  _assert_eq "stages 既定値（空）" "" "$RUN_SUMMARY_STAGES"
  _assert_eq "reviewer 既定値" "n/a" "$RUN_SUMMARY_REVIEWER"
  _assert_eq "stage-a-verify 既定値" "n/a" "$RUN_SUMMARY_SAV"
  _assert_eq "scaffolding 既定値" "unknown" "$RUN_SUMMARY_SCAFFOLDING"
  _assert_eq "errors 既定値" "no" "$RUN_SUMMARY_ERRORS"
  _assert_eq "result 既定値" "unknown" "$RUN_SUMMARY_RESULT"
}

echo "=== Part 2: 個別記録関数 ==="
{
  rs_init
  rs_set_issue "239"
  _assert_eq "rs_set_issue: 数値のみ → # 付与" "#239" "$RUN_SUMMARY_ISSUE"
  rs_set_issue "#240"
  _assert_eq "rs_set_issue: 既に # 付き → そのまま" "#240" "$RUN_SUMMARY_ISSUE"
  rs_set_issue ""
  _assert_eq "rs_set_issue: 空引数 → #?" "#?" "$RUN_SUMMARY_ISSUE"

  rs_set_mode "impl"
  _assert_eq "rs_set_mode: impl" "impl" "$RUN_SUMMARY_MODE"
  rs_set_mode "design"
  _assert_eq "rs_set_mode: design（上書き）" "design" "$RUN_SUMMARY_MODE"

  rs_init
  rs_record_stage "A"
  rs_record_stage "A"
  _assert_eq "rs_record_stage: 重複排除" "A" "$RUN_SUMMARY_STAGES"
  rs_record_stage "A'"
  _assert_eq "rs_record_stage: prime 表記 Ap へ正規化 + 蓄積" "A,Ap" "$RUN_SUMMARY_STAGES"
  rs_record_stage "B"
  rs_record_stage "B'"
  rs_record_stage "C"
  _assert_eq "rs_record_stage: 実行順に蓄積" "A,Ap,B,Bp,C" "$RUN_SUMMARY_STAGES"

  rs_set_scaffolding "ok"
  _assert_eq "rs_set_scaffolding: ok" "ok" "$RUN_SUMMARY_SCAFFOLDING"
  rs_set_scaffolding "missing"
  _assert_eq "rs_set_scaffolding: missing" "missing" "$RUN_SUMMARY_SCAFFOLDING"

  rs_record_reviewer "independent" "approve" "1"
  _assert_eq "rs_record_reviewer: independent+approve+round" "independent:approve:r1" "$RUN_SUMMARY_REVIEWER"
  rs_record_reviewer "independent" "reject" "2"
  _assert_eq "rs_record_reviewer: independent+reject+round（上書き）" "independent:reject:r2" "$RUN_SUMMARY_REVIEWER"
  rs_record_reviewer "degraded" "" "1"
  _assert_eq "rs_record_reviewer: degraded（verdict なし）" "degraded:r1" "$RUN_SUMMARY_REVIEWER"
  rs_record_reviewer "independent" "" ""
  _assert_eq "rs_record_reviewer: round 未指定 → r?" "independent:r?" "$RUN_SUMMARY_REVIEWER"

  rs_record_sav "round1"
  _assert_eq "rs_record_sav: round1" "round1" "$RUN_SUMMARY_SAV"
  rs_record_sav "success"
  _assert_eq "rs_record_sav: success（上書き）" "success" "$RUN_SUMMARY_SAV"
  rs_record_sav ""
  _assert_eq "rs_record_sav: 空引数は no-op（既存値維持）" "success" "$RUN_SUMMARY_SAV"

  rs_init
  _assert_eq "rs_record_error 前: errors=no" "no" "$RUN_SUMMARY_ERRORS"
  rs_record_error "any-reason"
  _assert_eq "rs_record_error: errors=yes" "yes" "$RUN_SUMMARY_ERRORS"

  rs_set_result "ready-for-review"
  _assert_eq "rs_set_result: ready-for-review" "ready-for-review" "$RUN_SUMMARY_RESULT"
  rs_set_result "qwen-failed"
  _assert_eq "rs_set_result: qwen-failed（Qwen 命名を呼び出し側が渡す契約）" "qwen-failed" "$RUN_SUMMARY_RESULT"
}

echo "=== Part 3: rs_scan_degraded_log（degraded 兆候検出）==="
{
  _log_ok="$_TMP_ROOT/ok.log"
  echo "normal line, nothing wrong here" > "$_log_ok"
  rs_init
  rs_scan_degraded_log "$_log_ok"
  _assert_eq "degraded 兆候なし: errors=no" "no" "$RUN_SUMMARY_ERRORS"

  _log_bad="$_TMP_ROOT/bad.log"
  {
    echo "some output"
    echo "cat: /tmp/x: No such file or directory"
  } > "$_log_bad"
  rs_init
  rs_scan_degraded_log "$_log_bad"
  _assert_eq "'No such file or directory' 検出: errors=yes" "yes" "$RUN_SUMMARY_ERRORS"

  # Qwen 適応: Claude Code 純正サブエージェント委譲失敗パターンは意図的に除外済み。
  # 該当テキストのみのログでは errors=no のままであることを確認する。
  _log_claude_native="$_TMP_ROOT/claude-native.log"
  echo "Agent type 'developer' not found" > "$_log_claude_native"
  rs_init
  rs_scan_degraded_log "$_log_claude_native"
  _assert_eq "Claude 純正サブエージェント文言は非検出（意図的除外 / errors=no）" "no" "$RUN_SUMMARY_ERRORS"

  rs_init
  rs_scan_degraded_log "$_TMP_ROOT/does-not-exist.log"
  _assert_eq "LOG 不在: fail-open で errors=no のまま" "no" "$RUN_SUMMARY_ERRORS"
}

echo "=== Part 4: rs_emit（サイクル終了統計の整形出力）==="
{
  rs_init
  rs_set_issue "246"
  rs_set_mode "impl"
  rs_record_stage "A"
  rs_record_stage "B"
  rs_record_stage "C"
  rs_set_scaffolding "ok"
  rs_record_reviewer "independent" "approve" "1"
  rs_record_sav "success"
  rs_set_result "ready-for-review"

  out="$(REPO="owner/repo" rs_emit)"
  _assert_contains "rs_emit: prefix" "$out" "] [owner/repo] run-summary:"
  _assert_contains "rs_emit: issue=#246" "$out" "issue=#246"
  _assert_contains "rs_emit: mode=impl" "$out" "mode=impl"
  _assert_contains "rs_emit: stages=A,B,C" "$out" "stages=A,B,C"
  _assert_contains "rs_emit: reviewer=independent:approve:r1" "$out" "reviewer=independent:approve:r1"
  _assert_contains "rs_emit: stage-a-verify=success" "$out" "stage-a-verify=success"
  _assert_contains "rs_emit: scaffolding=ok" "$out" "scaffolding=ok"
  _assert_contains "rs_emit: errors=no" "$out" "errors=no"
  _assert_contains "rs_emit: result=ready-for-review" "$out" "result=ready-for-review"

  # stages 空のときは none 表示
  rs_init
  out2="$(REPO="owner/repo" rs_emit)"
  _assert_contains "rs_emit: stages 未記録 → none 表示" "$out2" "stages=none"

  # RUN_SUMMARY_ENABLED=false で出力抑止
  out3="$(RUN_SUMMARY_ENABLED=false REPO="owner/repo" rs_emit)"
  _assert_eq "rs_emit: RUN_SUMMARY_ENABLED=false で出力なし" "" "$out3"

  # 未初期化（rs_init 未呼び出し）でも既定値 1 行を吐く（サブシェルで新規変数空間を模擬）
  out4="$(bash -c '. "'"$_SRC"'"; REPO="owner/repo" rs_emit')"
  _assert_contains "rs_emit: 未初期化でもフェイルセーフ既定値を出す" "$out4" "issue=#?"
  _assert_contains "rs_emit: 未初期化 result=unknown" "$out4" "result=unknown"
}

echo "=== Part 5: 2 サイクル連続実行（サイクル間の状態リーク防止）==="
{
  # サイクル1: qwen-failed で終了
  rs_init
  rs_set_issue "100"
  rs_set_mode "impl"
  rs_record_stage "A"
  rs_record_error "boom"
  rs_set_result "qwen-failed"
  cycle1="$(REPO="owner/repo" rs_emit)"
  _assert_contains "サイクル1: issue=#100" "$cycle1" "issue=#100"
  _assert_contains "サイクル1: errors=yes" "$cycle1" "errors=yes"
  _assert_contains "サイクル1: result=qwen-failed" "$cycle1" "result=qwen-failed"

  # サイクル2: 別 Issue、rs_init で完全リセットされ前サイクルの値が漏れないこと
  rs_init
  rs_set_issue "101"
  rs_set_mode "design"
  rs_record_stage "A"
  rs_set_result "ready-for-review"
  cycle2="$(REPO="owner/repo" rs_emit)"
  _assert_contains "サイクル2: issue=#101" "$cycle2" "issue=#101"
  _assert_contains "サイクル2: errors=no（サイクル1 の yes が漏れていない）" "$cycle2" "errors=no"
  _assert_contains "サイクル2: stages=A（サイクル1 の蓄積が漏れていない）" "$cycle2" "stages=A"
  _assert_contains "サイクル2: result=ready-for-review" "$cycle2" "result=ready-for-review"
  _assert_not_contains "サイクル2: qwen-failed が残留していない" "$cycle2" "qwen-failed"
}

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
