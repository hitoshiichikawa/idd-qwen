#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# parser-driver.sh — core_utils.sh の Qwen stream-json パーサ fixture 回帰テスト
#
# 用途:
#   `local-watcher/bin/modules/core_utils.sh` の Qwen stream-json（NDJSON）パーサ
#     - qwen_stream_last_result_json
#     - qwen_stream_result_text
#     - qwen_stream_is_error
#   を `fixtures/*.jsonl` に対して走らせ、期待値と比較する。全件 pass で exit 0、
#   不一致あれば該当 fixture 名 / 期待 / 実測を出力して exit 1。
#
# ★ FIXTURE は SYNTHETIC（合成）★
#   ローカルに qwen CLI は未インストールのため、実 CLI 出力のキャプチャは行っていない。
#   `fixtures/*.jsonl` は Qwen Code（gemini-cli fork）の `--output-format stream-json`
#   （NDJSON。type: system/assistant/user/result 等のイベント）を手書きで模した合成
#   fixture である。実 Qwen Code 出力での再検証が必須（docs/porting/strategy.md リスク表）。
#
# 配置: tests/local-watcher/core-utils/parser-driver.sh
# 依存: bash 4+, jq, tail, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_CORE_UTILS="$_REPO_ROOT/local-watcher/bin/modules/core_utils.sh"
_FIXTURE_DIR="$_DRV_DIR/fixtures"

if [ ! -f "$_CORE_UTILS" ]; then
  echo "ERROR: core_utils.sh not found at $_CORE_UTILS" >&2
  exit 2
fi
if [ ! -d "$_FIXTURE_DIR" ]; then
  echo "ERROR: fixture dir not found at $_FIXTURE_DIR" >&2
  exit 2
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "ERROR: jq not found on PATH (required by the stream-json parser)" >&2
  exit 2
fi

# core_utils.sh は関数定義のみでトップレベル副作用を持たないため、モジュール全体を
# source して対象関数を得る（パーサは相互に呼び合うため関数抽出ではなく全体 source）。
# shellcheck source=/dev/null
. "$_CORE_UTILS"

_pass=0
_fail=0
_failed=()

# ── ヘルパ: 文字列比較アサーション ──
_assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    _pass=$((_pass + 1))
    printf '  ok   %s\n' "$label"
  else
    _fail=$((_fail + 1))
    _failed+=("$label")
    printf '  FAIL %s\n' "$label"
    printf '    expected: %q\n' "$expected"
    printf '    actual:   %q\n' "$actual"
  fi
}

# ── ヘルパ: return code アサーション（0 = error 検出想定 / 1 = 非検出想定）──
_assert_rc() {
  local label="$1" expected_rc="$2" actual_rc="$3"
  if [ "$actual_rc" = "$expected_rc" ]; then
    _pass=$((_pass + 1))
    printf '  ok   %s\n' "$label"
  else
    _fail=$((_fail + 1))
    _failed+=("$label")
    printf '  FAIL %s (expected rc=%s actual rc=%s)\n' "$label" "$expected_rc" "$actual_rc"
  fi
}

echo "=== qwen_stream_result_text (最終応答テキスト抽出) ==="
_assert_eq "result-success: .result を採用" \
  "Implemented feature X successfully." \
  "$(qwen_stream_result_text "$_FIXTURE_DIR/result-success.jsonl")"
_assert_eq "result-error-max-turns: .result 空 → assistant text へ fallback" \
  "Working..." \
  "$(qwen_stream_result_text "$_FIXTURE_DIR/result-error-max-turns.jsonl")"
_assert_eq "assistant-only-interrupted: result 不在 → assistant text 連結" \
  "Part one. Part two." \
  "$(qwen_stream_result_text "$_FIXTURE_DIR/assistant-only-interrupted.jsonl")"
_assert_eq "malformed-lines: noise 混在でも result を抽出" \
  "Done despite noise." \
  "$(qwen_stream_result_text "$_FIXTURE_DIR/malformed-lines.jsonl")"
_assert_eq "empty: 空ファイル → 空文字" \
  "" \
  "$(qwen_stream_result_text "$_FIXTURE_DIR/empty.jsonl")"
_assert_eq "missing-file: 不在ファイル → 空文字" \
  "" \
  "$(qwen_stream_result_text "$_FIXTURE_DIR/does-not-exist.jsonl")"

echo "=== qwen_stream_last_result_json (最後の result イベント抽出) ==="
_assert_eq "result-success: subtype=success" \
  "success" \
  "$(qwen_stream_last_result_json "$_FIXTURE_DIR/result-success.jsonl" | jq -r '.subtype')"
_assert_eq "malformed-lines: noise を無視して result を 1 件抽出" \
  "2" \
  "$(qwen_stream_last_result_json "$_FIXTURE_DIR/malformed-lines.jsonl" | jq -r '.num_turns')"
_assert_eq "assistant-only-interrupted: result 不在 → 空" \
  "" \
  "$(qwen_stream_last_result_json "$_FIXTURE_DIR/assistant-only-interrupted.jsonl")"

echo "=== qwen_stream_is_error (エラー判定 rc) ==="
# is_error==true → rc=0 / 非エラー・result 不在 → rc=1
_rc=0; qwen_stream_is_error "$_FIXTURE_DIR/result-success.jsonl" || _rc=$?
_assert_rc "result-success: is_error=false → rc=1" 1 "$_rc"
_rc=0; qwen_stream_is_error "$_FIXTURE_DIR/result-error-max-turns.jsonl" || _rc=$?
_assert_rc "result-error-max-turns: is_error=true → rc=0" 0 "$_rc"
_rc=0; qwen_stream_is_error "$_FIXTURE_DIR/error-subtype-only.jsonl" || _rc=$?
_assert_rc "error-subtype-only: subtype=error_* (is_error 欠落) → rc=0" 0 "$_rc"
_rc=0; qwen_stream_is_error "$_FIXTURE_DIR/assistant-only-interrupted.jsonl" || _rc=$?
_assert_rc "assistant-only-interrupted: result 不在 → rc=1" 1 "$_rc"
_rc=0; qwen_stream_is_error "$_FIXTURE_DIR/empty.jsonl" || _rc=$?
_assert_rc "empty: 空ファイル → rc=1" 1 "$_rc"

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
