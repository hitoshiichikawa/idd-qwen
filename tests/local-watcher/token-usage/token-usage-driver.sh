#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# token-usage-driver.sh — modules/token-usage.sh（Token Usage Report）の fixture
#                         ベース plain bash driver（Issue #46 / M2-5）
#
# 検証観点（Issue #46 受入基準）:
#   1. tu_enabled: TOKEN_REPORT_ENABLED の正規化（false/0/no/off のみ無効）
#   2. tu_mark_log_offset: $LOG 行数取得（未設定/不在時は 0）
#   3. tu_extract_last_result_json: offset 以降からの最後の result イベント抽出
#      （fixtures/*.jsonl。core-utils の malformed-lines.jsonl を再利用してノイズ耐性も確認）
#   4. tu_format_usage_kv（Qwen 適応の核心）: 複数の usage スキーマ仮説
#      （Claude 風 snake_case / Gemini 風 camelCase / usage 欠落）それぞれで正しい
#      k=v 抽出ができること（fixtures/result-usage-*.jsonl）
#   5. tu_report_stage_usage: stage 完了時の 1 行 echo と offset による前 stage 混入防止
#   6. tu_emit_issue_summary: 複数 stage 行の集計（in/cache_read/cache_write/out/turns/cost_usd/stages）
#
# 配置: tests/local-watcher/token-usage/token-usage-driver.sh
# 依存: bash 4+, jq, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_SRC="$_REPO_ROOT/local-watcher/bin/modules/token-usage.sh"
_FIXTURES="$_DRV_DIR/fixtures"
_CORE_UTILS_FIXTURES="$_REPO_ROOT/tests/local-watcher/core-utils/fixtures"

if [ ! -f "$_SRC" ]; then
  echo "ERROR: token-usage.sh not found at $_SRC" >&2
  exit 2
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "ERROR: jq not found on PATH (required by the token-usage parser)" >&2
  exit 2
fi

# shellcheck source=/dev/null
. "$_SRC"

_TMP_ROOT="$(mktemp -d -t token-usage-drv-XXXXXX)"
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

echo "=== Part 1: tu_enabled（正規化）==="
{
  _assert_eq "未設定 → 有効(rc0)" "0" "$(tu_enabled >/dev/null 2>&1; echo $?)"
  _assert_eq "空文字 → 有効(rc0)" "0" "$(TOKEN_REPORT_ENABLED="" tu_enabled >/dev/null 2>&1; echo $?)"
  _assert_eq "typo(TRUE) → 有効(rc0)" "0" "$(TOKEN_REPORT_ENABLED=TRUE tu_enabled >/dev/null 2>&1; echo $?)"
  _assert_eq "false → 無効(rc1)" "1" "$(TOKEN_REPORT_ENABLED=false tu_enabled >/dev/null 2>&1; echo $?)"
  _assert_eq "0 → 無効(rc1)" "1" "$(TOKEN_REPORT_ENABLED=0 tu_enabled >/dev/null 2>&1; echo $?)"
  _assert_eq "no → 無効(rc1)" "1" "$(TOKEN_REPORT_ENABLED=no tu_enabled >/dev/null 2>&1; echo $?)"
  _assert_eq "off → 無効(rc1)" "1" "$(TOKEN_REPORT_ENABLED=off tu_enabled >/dev/null 2>&1; echo $?)"
}

echo "=== Part 2: tu_mark_log_offset ==="
{
  _assert_eq "LOG 未設定 → 0" "0" "$(unset LOG 2>/dev/null; tu_mark_log_offset)"
  _log3="$_TMP_ROOT/three-lines.log"
  printf 'l1\nl2\nl3\n' > "$_log3"
  _assert_eq "3 行の LOG → 3" "3" "$(LOG="$_log3" tu_mark_log_offset)"
  _assert_eq "LOG 不在パス → 0" "0" "$(LOG="$_TMP_ROOT/nope.log" tu_mark_log_offset)"
}

echo "=== Part 3: tu_extract_last_result_json ==="
{
  _assert_eq "result-usage-claude-style: num_turns=6" \
    "6" \
    "$(tu_extract_last_result_json "$_FIXTURES/result-usage-claude-style.jsonl" | jq -r '.num_turns')"
  _assert_eq "result-no-usage: usage 不在でも result 抽出できる" \
    "Done." \
    "$(tu_extract_last_result_json "$_FIXTURES/result-no-usage.jsonl" | jq -r '.result')"
  if [ -d "$_CORE_UTILS_FIXTURES" ]; then
    _assert_eq "core-utils malformed-lines.jsonl 再利用: noise を無視して抽出" \
      "2" \
      "$(tu_extract_last_result_json "$_CORE_UTILS_FIXTURES/malformed-lines.jsonl" | jq -r '.num_turns')"
  fi
  _assert_eq "不在ファイル → 空" "" "$(tu_extract_last_result_json "$_TMP_ROOT/does-not-exist.jsonl")"

  # offset 挙動: 2 件の result イベントを含む合成 LOG から offset 以降のみ拾う
  _multi_log="$_TMP_ROOT/multi-result.jsonl"
  {
    echo '{"type":"result","subtype":"success","is_error":false,"result":"first","num_turns":1}'
    echo '{"type":"result","subtype":"success","is_error":false,"result":"second","num_turns":2}'
  } > "$_multi_log"
  _assert_eq "offset=0: 最後(2件目)を採用" "second" "$(tu_extract_last_result_json "$_multi_log" 0 | jq -r '.result')"
  _assert_eq "offset=1: 1件目より後 → 2件目のみ" "second" "$(tu_extract_last_result_json "$_multi_log" 1 | jq -r '.result')"
  _assert_eq "offset=2: 2件目より後 → 該当なし(空)" "" "$(tu_extract_last_result_json "$_multi_log" 2)"
}

echo "=== Part 4: tu_format_usage_kv（Qwen usage スキーマ仮説 fallback）==="
{
  _claude_json="$(tu_extract_last_result_json "$_FIXTURES/result-usage-claude-style.jsonl")"
  _kv="$(tu_format_usage_kv "$_claude_json")"
  _assert_contains "claude-style: in=1000" "$_kv" "in=1000"
  _assert_contains "claude-style: cache_read=200" "$_kv" "cache_read=200"
  _assert_contains "claude-style: cache_write=50" "$_kv" "cache_write=50"
  _assert_contains "claude-style: out=300" "$_kv" "out=300"
  _assert_contains "claude-style: turns=6" "$_kv" "turns=6"
  _assert_contains "claude-style: cost_usd=0.0123" "$_kv" "cost_usd=0.0123"
  _assert_contains "claude-style: models=qwen3-coder-plus" "$_kv" "models=qwen3-coder-plus"

  _gemini_json="$(tu_extract_last_result_json "$_FIXTURES/result-usage-gemini-style.jsonl")"
  _kv2="$(tu_format_usage_kv "$_gemini_json")"
  _assert_contains "gemini-style: in=500 (promptTokenCount フォールバック)" "$_kv2" "in=500"
  _assert_contains "gemini-style: cache_read=40 (cachedContentTokenCount フォールバック)" "$_kv2" "cache_read=40"
  _assert_contains "gemini-style: out=120 (candidatesTokenCount フォールバック)" "$_kv2" "out=120"
  _assert_contains "gemini-style: turns=3" "$_kv2" "turns=3"
  _assert_contains "gemini-style: cost_usd 欠落 → 0" "$_kv2" "cost_usd=0"
  _assert_contains "gemini-style: modelUsage 欠落 → models=-" "$_kv2" "models=-"

  _nousage_json="$(tu_extract_last_result_json "$_FIXTURES/result-no-usage.jsonl")"
  _kv3="$(tu_format_usage_kv "$_nousage_json")"
  _assert_contains "usage 全欠落: in=0" "$_kv3" "in=0"
  _assert_contains "usage 全欠落: out=0" "$_kv3" "out=0"
  _assert_contains "usage 全欠落: turns=2" "$_kv3" "turns=2"
  _assert_contains "usage 全欠落: models=-" "$_kv3" "models=-"

  _assert_eq "result_json 空引数 → 空出力" "" "$(tu_format_usage_kv "")"
}

echo "=== Part 5: tu_report_stage_usage（stage 完了時の 1 行 echo + offset 分離）==="
{
  _log="$_TMP_ROOT/stage.log"
  : > "$_log"
  _off0=$(LOG="$_log" tu_mark_log_offset)
  grep -v '^#' "$_FIXTURES/result-usage-claude-style.jsonl" >> "$_log"
  out1="$(LOG="$_log" REPO="owner/repo" tu_report_stage_usage "Stage-A" "$_off0")"
  _assert_contains "Stage-A 行: prefix" "$out1" "] [owner/repo] token-usage: stage=Stage-A"
  _assert_contains "Stage-A 行: in=1000" "$out1" "in=1000"

  # 2 stage 目を追記。offset は Stage-A 完了直後の行数（前回 stage の result を再集計しない）。
  _off1=$(LOG="$_log" tu_mark_log_offset)
  grep -v '^#' "$_FIXTURES/result-usage-gemini-style.jsonl" >> "$_log"
  out2="$(LOG="$_log" REPO="owner/repo" tu_report_stage_usage "Stage-B" "$_off1")"
  _assert_contains "Stage-B 行: in=500（Stage-A の 1000 を誤集計しない）" "$out2" "in=500"

  # 無効化時は出力なし
  out3="$(TOKEN_REPORT_ENABLED=false LOG="$_log" REPO="owner/repo" tu_report_stage_usage "Stage-C" "$_off1")"
  _assert_eq "TOKEN_REPORT_ENABLED=false: 出力なし" "" "$out3"

  # result 行が offset 以降に無い場合は出力なし
  _off_end=$(LOG="$_log" tu_mark_log_offset)
  out4="$(LOG="$_log" REPO="owner/repo" tu_report_stage_usage "Stage-D" "$_off_end")"
  _assert_eq "offset 以降に result なし: 出力なし" "" "$out4"
}

echo "=== Part 6: tu_emit_issue_summary（Issue 単位集計）==="
{
  _log="$_TMP_ROOT/summary.log"
  : > "$_log"
  {
    echo "[2026-07-06 10:00:00] [owner/repo] token-usage: stage=Stage-A in=1000 cache_read=200 cache_write=50 out=300 turns=6 cost_usd=0.0123 models=qwen3-coder-plus"
    echo "[2026-07-06 10:05:00] [owner/repo] token-usage: stage=Stage-B in=500 cache_read=40 cache_write=0 out=120 turns=3 cost_usd=0.0050 models=qwen3-coder-plus"
  } >> "$_log"
  out="$(LOG="$_log" REPO="owner/repo" NUMBER="246" tu_emit_issue_summary)"
  _assert_contains "summary: prefix" "$out" "] [owner/repo] token-usage: issue=#246 total"
  _assert_contains "summary: in=1500" "$out" "in=1500"
  _assert_contains "summary: cache_read=240" "$out" "cache_read=240"
  _assert_contains "summary: cache_write=50" "$out" "cache_write=50"
  _assert_contains "summary: out=420" "$out" "out=420"
  _assert_contains "summary: turns=9" "$out" "turns=9"
  _assert_contains "summary: cost_usd=0.0173" "$out" "cost_usd=0.0173"
  _assert_contains "summary: stages=2" "$out" "stages=2"

  # stage 行が 0 件なら出力なし
  _empty_log="$_TMP_ROOT/empty-summary.log"
  echo "no token-usage lines here" > "$_empty_log"
  out2="$(LOG="$_empty_log" REPO="owner/repo" NUMBER="1" tu_emit_issue_summary)"
  _assert_eq "stage 行ゼロ: 出力なし" "" "$out2"

  # 無効化時は出力なし
  out3="$(TOKEN_REPORT_ENABLED=false LOG="$_log" REPO="owner/repo" NUMBER="246" tu_emit_issue_summary)"
  _assert_eq "TOKEN_REPORT_ENABLED=false: 出力なし" "" "$out3"
}

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
