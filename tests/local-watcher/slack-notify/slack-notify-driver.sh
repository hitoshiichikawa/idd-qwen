#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# slack-notify-driver.sh — modules/slack-notify.sh（Slack 通知 emitter）の plain bash
#                          driver（Issue #56 / M6-4）
#
# 検証観点:
#   Part 1  sn_is_enabled: SLACK_NOTIFY_ENABLED の `=true` 厳密一致 gate
#   Part 2  sn_scrub_secrets: GitHub token / Slack webhook URL / 32桁英数字 の [REDACTED] 置換
#   Part 3  sn_build_payload: event_type enum（qwen-pickup 含む）/ number 検証 /
#                             [idd-qwen] prefix / jq sanitize
#   Part 4  sn_post_webhook: fake curl で 2xx=0 / 4xx=1 / 5xx=1 / transport-error=2
#   Part 5  sn_notify: opt-in gate（OFF=silent no-op）/ URL 未設定=warn no-op /
#                      成功時の webhook POST 発火 / fail-open（常に rc=0）
#
# 実装方針: HTTP は実送信せず fake curl（PATH shadowing）で payload / URL / rc を検証する。
#   webhook 実値はテストに一切埋め込まない（ダミー URL のみ）。
#
# 配置: tests/local-watcher/slack-notify/slack-notify-driver.sh
# 依存: bash 4+, jq, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -uo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_SRC="$_REPO_ROOT/local-watcher/bin/modules/slack-notify.sh"
[ -f "$_SRC" ] || { echo "ERROR: slack-notify.sh not found at $_SRC" >&2; exit 2; }

# shellcheck source=/dev/null
. "$_SRC"

_TMP_ROOT="$(mktemp -d -t slack-notify-drv-XXXXXX)"
trap 'rm -rf "$_TMP_ROOT"' EXIT

export REPO="owner/repo"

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

echo "=== Part 1: sn_is_enabled（=true 厳密一致 gate）==="
{
  rc=0; ( SLACK_NOTIFY_ENABLED="true"  sn_is_enabled ) || rc=$?; _assert_eq "true → 0(ON)" "0" "$rc"
  rc=0; ( SLACK_NOTIFY_ENABLED="True"  sn_is_enabled ) || rc=$?; _assert_eq "True → 1(OFF 安全側)" "1" "$rc"
  rc=0; ( SLACK_NOTIFY_ENABLED="1"     sn_is_enabled ) || rc=$?; _assert_eq "1 → 1(OFF)" "1" "$rc"
  rc=0; ( SLACK_NOTIFY_ENABLED="yes"   sn_is_enabled ) || rc=$?; _assert_eq "yes → 1(OFF)" "1" "$rc"
  rc=0; ( unset SLACK_NOTIFY_ENABLED;  sn_is_enabled ) || rc=$?; _assert_eq "未設定 → 1(OFF)" "1" "$rc"
}

echo "=== Part 2: sn_scrub_secrets（secret 候補 → [REDACTED]）==="
{
  out="$(sn_scrub_secrets "token=ghp_0123456789ABCDEFabcdef0123456789ABCDEFxyz done")"
  _assert_contains "GitHub token 置換" "$out" "[REDACTED]"
  _assert_not_contains "GitHub token 原文残存なし" "$out" "ghp_0123456789ABCDEFabcdef0123456789ABCDEFxyz"

  out="$(sn_scrub_secrets "url=https://hooks.slack.com/services/T000/B000/abcXYZ tail")"
  _assert_contains "Slack webhook URL 置換" "$out" "[REDACTED]"
  _assert_not_contains "Slack webhook URL 原文残存なし" "$out" "hooks.slack.com/services/T000"

  out="$(sn_scrub_secrets "plain head_ref=qwen/issue-1-impl")"
  _assert_eq "非 secret はそのまま温存" "plain head_ref=qwen/issue-1-impl" "$out"
}

echo "=== Part 3: sn_build_payload（enum / number / [idd-qwen] prefix）==="
{
  # qwen-pickup（Qwen 適応 enum）は valid
  rc=0; out="$(sn_build_payload "qwen-pickup" "42" "https://github.com/owner/repo/issues/42" "success" "mode=impl slot=1")" || rc=$?
  _assert_eq "qwen-pickup: rc=0" "0" "$rc"
  _assert_contains "payload に [idd-qwen] prefix" "$out" "[idd-qwen]"
  _assert_contains "payload に event_type" "$out" "qwen-pickup"
  # jq で valid JSON かつ text/blocks 構造を持つ
  _assert_eq "payload は valid JSON" "0" "$(printf '%s' "$out" | jq -e '.text and .blocks' >/dev/null 2>&1; echo $?)"
  _assert_not_contains "payload に [idd-claude] は含まれない" "$out" "[idd-claude]"

  # 他の enum も valid
  for ev in auto-merge auto-merge-design auto-merge-merged auto-merge-design-merged failed-recovery needs-decisions-auto-continue promote; do
    rc=0; sn_build_payload "$ev" "1" "https://x" "armed" "d" >/dev/null 2>&1 || rc=$?
    _assert_eq "enum valid: $ev → rc=0" "0" "$rc"
  done

  # claude-pickup（旧 Claude enum）は idd-qwen では invalid
  rc=0; sn_build_payload "claude-pickup" "1" "https://x" "success" "d" >/dev/null 2>&1 || rc=$?
  _assert_eq "旧 claude-pickup は invalid → rc=1" "1" "$rc"

  # 不正 event_type
  rc=0; sn_build_payload "bogus-event" "1" "https://x" "r" "d" >/dev/null 2>&1 || rc=$?
  _assert_eq "不正 event_type → rc=1" "1" "$rc"

  # number 非数値
  rc=0; sn_build_payload "promote" "not-a-number" "https://x" "r" "d" >/dev/null 2>&1 || rc=$?
  _assert_eq "number 非数値 → rc=1" "1" "$rc"

  # promote の sentinel 0 は許容
  rc=0; sn_build_payload "promote" "0" "https://x" "promote-success" "d" >/dev/null 2>&1 || rc=$?
  _assert_eq "promote number=0 sentinel → rc=0" "0" "$rc"

  # detail の secret は payload 内で scrub 済み
  out="$(sn_build_payload "promote" "0" "https://x" "r" "leak=ghp_0123456789ABCDEFabcdef0123456789ABCDEFxyz")"
  _assert_contains "payload 内 detail secret は [REDACTED]" "$out" "[REDACTED]"
}

# ── fake curl（Part 4/5 共通）──
_FAKE_BIN="$_TMP_ROOT/fake-bin"; mkdir -p "$_FAKE_BIN"
_make_fake_curl() {
  # FAKE_CURL_HTTP_CODE で返す HTTP コードを制御。FAKE_CURL_EXIT で curl 自体の非ゼロ exit。
  # 受け取った payload(stdin) と URL(最後の引数) を FAKE_CURL_LOG に記録。
  cat > "$_FAKE_BIN/curl" <<'FAKE'
#!/usr/bin/env bash
_payload="$(cat)"
_url="${!#}"   # 最後の引数 = URL（`-- <url>`）
{
  echo "PAYLOAD:${_payload}"
  echo "URL:${_url}"
} >> "${FAKE_CURL_LOG:-/dev/null}"
if [ "${FAKE_CURL_EXIT:-0}" != "0" ]; then
  echo "curl: simulated transport error" >&2
  exit "${FAKE_CURL_EXIT}"
fi
printf '%s' "${FAKE_CURL_HTTP_CODE:-200}"
exit 0
FAKE
  chmod +x "$_FAKE_BIN/curl"
}
_make_fake_curl
export PATH="$_FAKE_BIN:$PATH"

echo "=== Part 4: sn_post_webhook（fake curl で status 別 rc）==="
{
  export SLACK_WEBHOOK_URL="https://hooks.slack.com/services/DUMMY/DUMMY/DUMMY"
  payload='{"text":"x"}'

  rc=0; out="$(FAKE_CURL_HTTP_CODE=200 sn_post_webhook "$payload")" || rc=$?
  _assert_eq "2xx → rc=0" "0" "$rc"
  _assert_eq "2xx → status 出力 200" "200" "$out"

  rc=0; FAKE_CURL_HTTP_CODE=404 sn_post_webhook "$payload" >/dev/null 2>&1 || rc=$?
  _assert_eq "4xx → rc=1" "1" "$rc"

  rc=0; FAKE_CURL_HTTP_CODE=503 sn_post_webhook "$payload" >/dev/null 2>&1 || rc=$?
  _assert_eq "5xx → rc=1" "1" "$rc"

  rc=0; FAKE_CURL_EXIT=28 sn_post_webhook "$payload" >/dev/null 2>&1 || rc=$?
  _assert_eq "transport-error(curl exit) → rc=2" "2" "$rc"
}

echo "=== Part 5: sn_notify（opt-in gate / URL preflight / fail-open）==="
{
  # (a) gate OFF → silent no-op（curl 呼ばれない）
  clog="$_TMP_ROOT/n-off.log"; : > "$clog"
  rc=0
  ( SLACK_NOTIFY_ENABLED="false" SLACK_WEBHOOK_URL="https://hooks.slack.com/services/D/D/D" \
    FAKE_CURL_LOG="$clog" sn_notify qwen-pickup 42 "https://x" success "d" ) >/dev/null 2>&1 || rc=$?
  _assert_eq "gate OFF: rc=0" "0" "$rc"
  _assert_eq "gate OFF: curl 未発火" "" "$(cat "$clog")"

  # (b) gate ON + URL 未設定 → warn + no-op（curl 呼ばれない）, rc=0
  clog="$_TMP_ROOT/n-nourl.log"; : > "$clog"
  rc=0
  out="$( ( export SLACK_NOTIFY_ENABLED="true"; unset SLACK_WEBHOOK_URL; FAKE_CURL_LOG="$clog" \
    sn_notify qwen-pickup 42 "https://x" success "d" ) 2>&1 )" || rc=$?
  _assert_eq "gate ON + URL 未設定: rc=0(fail-open)" "0" "$rc"
  _assert_contains "gate ON + URL 未設定: warn 出力" "$out" "url-unset"
  _assert_eq "gate ON + URL 未設定: curl 未発火" "" "$(cat "$clog")"

  # (c) gate ON + URL 設定 + 2xx → curl 1 回発火 + payload に URL/[idd-qwen]、rc=0
  clog="$_TMP_ROOT/n-ok.log"; : > "$clog"
  rc=0
  ( SLACK_NOTIFY_ENABLED="true" SLACK_WEBHOOK_URL="https://hooks.slack.com/services/D/D/OK" \
    FAKE_CURL_HTTP_CODE=200 FAKE_CURL_LOG="$clog" \
    sn_notify qwen-pickup 42 "https://github.com/owner/repo/issues/42" success "mode=impl" ) >/dev/null 2>&1 || rc=$?
  _assert_eq "gate ON 成功: rc=0" "0" "$rc"
  _assert_contains "gate ON 成功: curl に payload 渡る" "$(cat "$clog")" "[idd-qwen]"
  _assert_contains "gate ON 成功: curl に webhook URL 渡る" "$(cat "$clog")" "hooks.slack.com/services/D/D/OK"

  # (d) fail-open: POST が 5xx でも sn_notify は rc=0
  clog="$_TMP_ROOT/n-5xx.log"; : > "$clog"
  rc=0
  ( SLACK_NOTIFY_ENABLED="true" SLACK_WEBHOOK_URL="https://hooks.slack.com/services/D/D/D" \
    FAKE_CURL_HTTP_CODE=500 FAKE_CURL_LOG="$clog" \
    sn_notify promote 0 "https://x" promote-success "d" ) >/dev/null 2>&1 || rc=$?
  _assert_eq "gate ON + 5xx: rc=0(fail-open)" "0" "$rc"
}

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
