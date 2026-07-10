#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# exit-code-driver.sh — core_utils.sh の Qwen 実行ラッパー exit code 分類テスト
#
# 用途:
#   `local-watcher/bin/modules/core_utils.sh` の
#     - qwen_classify_exit_code : exit code → 分類済みステータス文字列（純粋関数）
#     - qwen_run_stage          : qwen CLI 実行ラッパー（契約引数 / retry env / exit code 透過）
#   を検証する。qwen CLI は未インストールのため、PATH 上に fake `qwen` を置いて
#   任意の exit code を返させる方式で mock する（Issue #39 受入基準）。
#
#   検証観点:
#     - exit code 53=max-turns / 55=budget-exceeded / 130=interrupted / 0=success /
#       その他=error の分類
#     - qwen_run_stage が fake qwen の exit code をそのまま透過する
#     - 契約どおりの引数（--approval-mode yolo / --model / --max-session-turns /
#       --max-wall-time / --output-format stream-json / -p <prompt>）で起動する
#     - `QWEN_CODE_UNATTENDED_RETRY=1` が子プロセス env にセットされる
#     - STAGE_MODEL / STAGE_MAX_TURNS / STAGE_WALL_TIME 既定フォールバック
#     - 追加引数（--json-schema 等）の pass-through
#     - LOG 設定時に stream-json 出力が tee で $LOG へ追記される
#
# 配置: tests/local-watcher/core-utils/exit-code-driver.sh
# 依存: bash 4+, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_CORE_UTILS="$_REPO_ROOT/local-watcher/bin/modules/core_utils.sh"

if [ ! -f "$_CORE_UTILS" ]; then
  echo "ERROR: core_utils.sh not found at $_CORE_UTILS" >&2
  exit 2
fi

# 関数定義のみのモジュールを source する（トップレベル副作用なし）。
# shellcheck source=/dev/null
. "$_CORE_UTILS"

_pass=0
_fail=0
_failed=()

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

# ── Part 1: qwen_classify_exit_code（純粋関数）──
echo "=== qwen_classify_exit_code ==="
_assert_eq "0 → success"            "success"        "$(qwen_classify_exit_code 0)"
_assert_eq "53 → max-turns"         "max-turns"      "$(qwen_classify_exit_code 53)"
_assert_eq "55 → budget-exceeded"  "budget-exceeded" "$(qwen_classify_exit_code 55)"
_assert_eq "130 → interrupted"      "interrupted"    "$(qwen_classify_exit_code 130)"
_assert_eq "1 → error"              "error"          "$(qwen_classify_exit_code 1)"
_assert_eq "137 → error"            "error"          "$(qwen_classify_exit_code 137)"
_assert_eq "空文字 → error"          "error"          "$(qwen_classify_exit_code '')"
_assert_eq "非数値 → error"          "error"          "$(qwen_classify_exit_code abc)"

# ── fake qwen を PATH に配置 ──
# fake は引数と QWEN_CODE_UNATTENDED_RETRY を capture file に記録し、
# stdout へ synthetic result 行を出し、$FAKE_QWEN_EXIT で exit する。
_FAKE_DIR="$(mktemp -d -t qwen-fake-XXXXXX)"
trap 'rm -rf "$_FAKE_DIR"' EXIT
cat > "$_FAKE_DIR/qwen" <<'FAKE'
#!/usr/bin/env bash
# fake qwen (test mock) — captures argv + retry env, emits a synthetic stream-json
# result line, then exits with $FAKE_QWEN_EXIT.
if [ -n "${FAKE_QWEN_CAPTURE:-}" ]; then
  {
    printf 'ARGS:'
    for a in "$@"; do printf ' [%s]' "$a"; done
    printf '\n'
    printf 'RETRY: %s\n' "${QWEN_CODE_UNATTENDED_RETRY:-<unset>}"
  } > "$FAKE_QWEN_CAPTURE"
fi
echo '{"type":"result","subtype":"success","is_error":false,"result":"fake ok","num_turns":1}'
exit "${FAKE_QWEN_EXIT:-0}"
FAKE
chmod +x "$_FAKE_DIR/qwen"
export PATH="$_FAKE_DIR:$PATH"

# ── Part 2: qwen_run_stage の exit code 透過（PATH mock）──
echo "=== qwen_run_stage: exit code 透過（fake qwen via PATH）==="
for _code in 0 53 55 130 1; do
  _cap="$(mktemp -t qwen-cap-XXXXXX)"
  _rc=0
  FAKE_QWEN_CAPTURE="$_cap" FAKE_QWEN_EXIT="$_code" \
    STAGE_MODEL="qwen3-coder-plus" STAGE_MAX_TURNS="7" STAGE_WALL_TIME="9m" \
    qwen_run_stage "Test-$_code" "hello prompt" >/dev/null 2>&1 || _rc=$?
  _assert_eq "exit=$_code を透過 (rc)" "$_code" "$_rc"
  _assert_eq "exit=$_code を分類" "$(qwen_classify_exit_code "$_code")" "$(qwen_classify_exit_code "$_rc")"
  rm -f "$_cap"
done

# ── Part 3: 契約引数 / retry env / defaults / pass-through ──
echo "=== qwen_run_stage: 契約引数と env ==="
_cap="$(mktemp -t qwen-cap-XXXXXX)"
_rc=0
FAKE_QWEN_CAPTURE="$_cap" FAKE_QWEN_EXIT="0" \
  STAGE_MODEL="qwen3-coder-plus" STAGE_MAX_TURNS="7" STAGE_WALL_TIME="9m" \
  qwen_run_stage "Contract" "hello prompt" --json-schema /tmp/schema.json >/dev/null 2>&1 || _rc=$?
_args="$(cat "$_cap")"
rm -f "$_cap"

_grep_ok() {
  local label="$1" needle="$2"
  if printf '%s' "$_args" | grep -qF -- "$needle"; then
    _pass=$((_pass + 1)); printf '  ok   %s\n' "$label"
  else
    _fail=$((_fail + 1)); _failed+=("$label")
    printf '  FAIL %s (missing: %q)\n' "$label" "$needle"
    printf '    captured: %s\n' "$_args"
  fi
}
_grep_ok "-p <prompt>"                 "[-p] [hello prompt]"
_grep_ok "--approval-mode yolo"        "[--approval-mode] [yolo]"
_grep_ok "--model qwen3-coder-plus"    "[--model] [qwen3-coder-plus]"
_grep_ok "--max-session-turns 7"       "[--max-session-turns] [7]"
_grep_ok "--max-wall-time 9m"          "[--max-wall-time] [9m]"
_grep_ok "--output-format stream-json" "[--output-format] [stream-json]"
_grep_ok "--json-schema pass-through"  "[--json-schema] [/tmp/schema.json]"
_grep_ok "QWEN_CODE_UNATTENDED_RETRY=1 が子 env に伝播" "RETRY: 1"

echo "=== qwen_run_stage: STAGE_* 未設定時の既定フォールバック ==="
_cap="$(mktemp -t qwen-cap-XXXXXX)"
_rc=0
# STAGE_* を明示的に unset して既定（qwen3-coder-plus / 50 / 15m）を検証。
( unset STAGE_MODEL STAGE_MAX_TURNS STAGE_WALL_TIME
  FAKE_QWEN_CAPTURE="$_cap" FAKE_QWEN_EXIT="0" \
    qwen_run_stage "Defaults" "p" >/dev/null 2>&1 ) || _rc=$?
_args="$(cat "$_cap")"
rm -f "$_cap"
_grep_ok "default model=qwen3-coder-plus" "[--model] [qwen3-coder-plus]"
_grep_ok "default max-session-turns=50"   "[--max-session-turns] [50]"
_grep_ok "default max-wall-time=15m"      "[--max-wall-time] [15m]"

echo "=== qwen_run_stage: LOG 設定時に stream-json を tee 追記 ==="
_log="$(mktemp -t qwen-log-XXXXXX)"
_cap="$(mktemp -t qwen-cap-XXXXXX)"
_rc=0
LOG="$_log" FAKE_QWEN_CAPTURE="$_cap" FAKE_QWEN_EXIT="0" \
  STAGE_MODEL="qwen3-coder-plus" STAGE_MAX_TURNS="7" STAGE_WALL_TIME="9m" \
  qwen_run_stage "TeeCheck" "p" >/dev/null 2>&1 || _rc=$?
if grep -qF '"result":"fake ok"' "$_log"; then
  _pass=$((_pass + 1)); printf '  ok   %s\n' "LOG に qwen stream-json が tee 追記される"
else
  _fail=$((_fail + 1)); _failed+=("tee-to-LOG")
  printf '  FAIL %s\n' "LOG に qwen stream-json が tee 追記される"
fi
rm -f "$_log" "$_cap"

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
