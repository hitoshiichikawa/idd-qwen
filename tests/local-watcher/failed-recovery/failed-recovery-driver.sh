#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# failed-recovery-driver.sh — failed-recovery family (3 modules) + stale-pickup-reaper
#                             の plain bash driver（Issue #53 / M6-1）
#
#   対象モジュール:
#     - modules/failed-recovery.sh          : orchestrator（gate / 候補列挙 / dispatch）
#     - modules/failed-recovery-attempt.sh  : attempt budget / state 永続化 / terminate
#     - modules/failed-recovery-invoke.sh   : context 収集 / qwen 起動 / 即時失敗判定
#     - modules/stale-pickup-reaper.sh      : 3 観点 AND 判定 + revert
#
#   検証観点（Issue #53 受入基準）:
#     A. fr_invoke_qwen の exit code 由来分類（fake qwen を PATH shadow で駆動）:
#        exit 0=success / 1=即時失敗(98) / 53=max-turns→通常(53) / 55=budget-exceeded→通常(55) /
#        1+tool_use=通常(1)。53/55 が「即時失敗ではなくリトライ推奨の通常失敗」に分類される系。
#     B. fr_classify_immediate_failure の純粋関数レベル分岐（exit code 統合の網羅）。
#     C. attempt budget: MAX_ATTEMPTS 未満 → 自動リトライ（qwen-failed 据え置き・attempt++）、
#        到達 → 恒久 failed（max-attempts terminate / rs_set_result qwen-failed）。
#        exit 53 由来分類が budget 消費（非ロールバック）に反映される系 / 即時失敗のロールバック。
#     D. stale-pickup-reaper 3 観点 AND: age 閾値未満は非発火、aged + no-lock + no-session で
#        revert、active slot lock 保持時は誤爆せず keep（safety 条件）。多サイクル accrual。
#     E. gate（二重 opt-in / 単独 opt-in）と候補列挙 + terminated 除外（#417 idempotency）。
#
#   実装方針（既存 18 driver パターン踏襲）:
#     - 実 qwen / gh API を叩かないよう PATH shadowing（fake qwen / fake gh）を使う。
#     - orchestration（fr_run_recovery_attempt / _fr_dispatch_candidate）は invoke-layer 関数
#       （fr_invoke_qwen / fr_prepare_repo_worktree / fr_collect_issue_context）を bash の
#       関数再定義でテストダブルに差し替え、qwen_rc を決定的に注入して budget / terminate を検証。
#     - 状態ディレクトリは使い捨て（mktemp -d）。sn_notify（slack-notify.sh / M6-4 未移植）は
#       no-op stub、rs_set_result / rs_set_scaffolding は run-summary.sh（移植済み）を source。
#
#   配置: tests/local-watcher/failed-recovery/failed-recovery-driver.sh
#   依存: bash 4+, jq, git, timeout, mktemp, flock
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_MOD="$_REPO_ROOT/local-watcher/bin/modules"

_CORE="$_MOD/core_utils.sh"
_RS="$_MOD/run-summary.sh"
_FR_ATTEMPT="$_MOD/failed-recovery-attempt.sh"
_FR_INVOKE="$_MOD/failed-recovery-invoke.sh"
_FR_ORCH="$_MOD/failed-recovery.sh"
_SR="$_MOD/stale-pickup-reaper.sh"

for f in "$_CORE" "$_RS" "$_FR_ATTEMPT" "$_FR_INVOKE" "$_FR_ORCH" "$_SR"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-failed-recovery-XXXXXX)"
cleanup() { rm -rf "$_TMP_ROOT"; }
trap cleanup EXIT

# ─── harness ───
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
_assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then _ok "$label"; else
    _bad "$label"; printf '    expected to contain: %q\n    actual: %s\n' "$needle" "$haystack" >&2; fi
}
_assert_not_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    _bad "$label"; printf '    expected NOT to contain: %q\n    in: %s\n' "$needle" "$haystack" >&2
  else _ok "$label"; fi
}
_assert_file_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then _ok "$label"; else
    _bad "$label"; printf '    expected file %s to contain: %q\n' "$file" "$needle" >&2
    if [ -f "$file" ]; then sed 's/^/      /' "$file" | head -30 >&2 || true; fi
  fi
}
_assert_file_not_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then
    _bad "$label"; printf '    expected file %s NOT to contain: %q\n' "$file" "$needle" >&2
  else _ok "$label"; fi
}

# ─── fake CLI 群（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"

# fake qwen: fr_invoke_qwen の CLI 起動を再現。
#   - stream-json を stdout に emit（QWEN_FR_TOOLUSE=1 のとき tool_use イベント行を先に出す）
#   - exit code は QWEN_FR_RC（既定 0）。53/55/1 で分類経路を駆動する。
cat > "$_FAKE_BIN/qwen" <<'FAKE_QWEN'
#!/usr/bin/env bash
set -u
if [ -n "${QWEN_CALL_LOG:-}" ]; then
  { printf 'qwen'; for a in "$@"; do printf ' %q' "$a"; done; printf '\n'; } >> "$QWEN_CALL_LOG"
fi
if [ "${QWEN_FR_TOOLUSE:-0}" = "1" ]; then
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Edit"}]}}'
fi
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"done","num_turns":3}'
exit "${QWEN_FR_RC:-0}"
FAKE_QWEN
chmod +x "$_FAKE_BIN/qwen"

# fake gh: 全呼び出しを $GH_CALL_LOG に記録し、subcommand ごとに fixture を返す。--jq を honor。
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"; fi
args=("$@")
jqexpr=""
for ((i=0;i<${#args[@]};i++)); do
  [ "${args[$i]}" = "--jq" ] && jqexpr="${args[$((i+1))]:-}"
done
_emit() {
  if [ -n "$jqexpr" ]; then printf '%s' "$1" | jq -r "$jqexpr" 2>/dev/null || true
  else printf '%s' "$1"; fi
}
_readf() { if [ -n "${1:-}" ] && [ -f "${1:-}" ]; then cat "$1"; else printf '%s' "$2"; fi; }
case "${1:-}" in
  issue)
    case "${2:-}" in
      list)    _emit "$(_readf "${GH_ISSUE_LIST_FILE:-}" '[]')" ;;
      view)    _emit "$(_readf "${GH_ISSUE_VIEW_FILE:-}" '{"labels":[{"name":"auto-dev"}],"title":"t","body":"b","comments":[]}')" ;;
      comment) : ;;                # log-only
      edit)    : ;;                # log-only
      *)       : ;;
    esac
    ;;
  pr)
    case "${2:-}" in
      list)  _emit "$(_readf "${GH_PR_LIST_FILE:-}" '[]')" ;;
      view)  _emit "$(_readf "${GH_PR_VIEW_FILE:-}" '{}')" ;;
      checks) _emit "$(_readf "${GH_PR_CHECKS_FILE:-}" '[]')" ;;
      comment|edit) : ;;
      *) : ;;
    esac
    ;;
  run) _emit "" ;;
  *) : ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

export PATH="$_FAKE_BIN:$PATH"

# ─── module load ───
REPO="owner/repo"
REPO_SLUG="owner-repo"
# shellcheck source=/dev/null
. "$_CORE"
# shellcheck source=/dev/null
. "$_RS"
# shellcheck source=/dev/null
. "$_FR_ATTEMPT"
# shellcheck source=/dev/null
. "$_FR_INVOKE"
# shellcheck source=/dev/null
. "$_FR_ORCH"
# shellcheck source=/dev/null
. "$_SR"

# slack-notify.sh（M6-4 未移植）の sn_notify を no-op stub 化（terminate 経路が呼ぶ）。
sn_notify() { return 0; }

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Part A: fr_invoke_qwen — exit code 由来の即時失敗 / 通常失敗分類（fake qwen）==="
{
  _run_invoke() { # $1=rc $2=tooluse  -> echoes returned rc
    local rc=0
    LOG="$_TMP_ROOT/invoke.log" \
    QWEN_FR_RC="$1" QWEN_FR_TOOLUSE="$2" \
    FAILED_RECOVERY_DEV_MODEL="qwen3-coder-plus" \
    FAILED_RECOVERY_MAX_TURNS="60" \
    FAILED_RECOVERY_WALL_TIME="30m" \
    FAILED_RECOVERY_IMMEDIATE_FAIL_SECONDS="10" \
      fr_invoke_qwen "prompt" "failed-recovery-issue-1" "$_TMP_ROOT/ded-$1-$2.log" >/dev/null 2>&1 || rc=$?
    printf '%s' "$rc"
  }
  _assert_eq "exit 0 (success) → fr_invoke_qwen 0" "0" "$(_run_invoke 0 0)"
  _assert_eq "exit 1 + 無 tool_use + 短時間 → 即時失敗 98" "98" "$(_run_invoke 1 0)"
  _assert_eq "exit 53 (ターン上限) → 通常失敗 53（即時失敗 98 に落ちない）" "53" "$(_run_invoke 53 0)"
  _assert_eq "exit 55 (budget 上限) → 通常失敗 55" "55" "$(_run_invoke 55 0)"
  _assert_eq "exit 1 + tool_use 観測 → 通常失敗 1（既存ヒューリスティック温存）" "1" "$(_run_invoke 1 1)"

  # 観測ログ（fr_log は stdout へ出力）に status=<分類> が残ること
  # （NFR 4.1 / リトライ可否判定の根拠追跡）
  _invoke_out="$(LOG="$_TMP_ROOT/invoke.log" QWEN_FR_RC="53" QWEN_FR_TOOLUSE="0" \
    FAILED_RECOVERY_DEV_MODEL="m" FAILED_RECOVERY_MAX_TURNS="60" FAILED_RECOVERY_WALL_TIME="30m" \
    fr_invoke_qwen "p" "failed-recovery-issue-1" "$_TMP_ROOT/ded.log" 2>&1 || true)"
  _assert_contains "session end ログに status=max-turns" "$_invoke_out" "status=max-turns"

  # Qwen 契約フラグが渡っていること（QWEN_CALL_LOG）
  rm -f "$_TMP_ROOT/qwen-calls.log"; : > "$_TMP_ROOT/qwen-calls.log"
  LOG="$_TMP_ROOT/invoke2.log" QWEN_FR_RC="0" QWEN_CALL_LOG="$_TMP_ROOT/qwen-calls.log" \
  FAILED_RECOVERY_DEV_MODEL="qwen3-coder-plus" FAILED_RECOVERY_MAX_TURNS="60" FAILED_RECOVERY_WALL_TIME="30m" \
    fr_invoke_qwen "p" "failed-recovery-issue-1" "$_TMP_ROOT/ded2.log" >/dev/null 2>&1 || true
  _assert_file_contains "qwen 起動に --approval-mode yolo" "$_TMP_ROOT/qwen-calls.log" "--approval-mode yolo"
  _assert_file_contains "qwen 起動に --max-session-turns" "$_TMP_ROOT/qwen-calls.log" "--max-session-turns"
  _assert_file_contains "qwen 起動に --max-wall-time" "$_TMP_ROOT/qwen-calls.log" "--max-wall-time"
  _assert_file_not_contains "Claude 固有 --permission-mode は渡さない" "$_TMP_ROOT/qwen-calls.log" "--permission-mode"
}

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Part B: fr_classify_immediate_failure（exit code 統合の網羅 / 純粋関数）==="
{
  _cls() { local rc=0; fr_classify_immediate_failure "$@" && rc=0 || rc=$?; printf '%s' "$rc"; }
  # rc=immediate(0) / normal(1)
  _assert_eq "quota 検出は即時判定を適用しない → 通常(1)" "1" "$(_cls 1 1 0 0 10)"
  _assert_eq "success rc=0 → 通常(1)" "1" "$(_cls 0 0 0 0 10)"
  _assert_eq "exit 53 → 通常(1)（決定的シグナル）" "1" "$(_cls 53 0 0 0 10)"
  _assert_eq "exit 55 → 通常(1)" "1" "$(_cls 55 0 0 0 10)"
  _assert_eq "exit 1 + tool_use → 通常(1)" "1" "$(_cls 1 0 1 0 10)"
  _assert_eq "exit 1 + 経過>=閾値 → 通常(1)" "1" "$(_cls 1 0 0 20 10)"
  _assert_eq "exit 1 + 無 tool_use + 短時間 → 即時(0)" "0" "$(_cls 1 0 0 0 10)"
  _assert_eq "exit 130 (中断) + 無 tool_use + 短時間 → 即時(0)（決定的でない）" "0" "$(_cls 130 0 0 0 10)"
}

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Part C: attempt budget（自動リトライ / 恒久 failed / exit53 消費 / 即時ロールバック）==="
{
  _STATE="$_TMP_ROOT/fr-state"
  # invoke-layer をテストダブルに差し替え（orchestration のみを検証する）
  fr_prepare_repo_worktree() { printf '%s' "qwen/issue-$2-x"; return 0; }
  fr_collect_issue_context() { printf '%s' "fake failure context for #$1"; return 0; }
  fr_collect_pr_ci_context() { printf '%s' "fake pr ci context for #$1"; return 0; }
  fr_invoke_qwen() { return "${FR_TEST_QWEN_RC:-0}"; }

  _reset_cycle() {
    rm -rf "$_STATE"; mkdir -p "$_STATE"
    : > "$_TMP_ROOT/gh-c.log"
    export FR_PROCESSED_THIS_CYCLE=""
    RUN_SUMMARY_RESULT="unknown"
  }
  mkdir -p "$_TMP_ROOT/repo"
  _fr_env() {
    export FAILED_RECOVERY_ENABLED="true" FULL_AUTO_ENABLED="true"
    export FAILED_RECOVERY_MAX_ATTEMPTS="4" FAILED_RECOVERY_MAX_PRS="3"
    export FAILED_RECOVERY_GIT_TIMEOUT="10" FAILED_RECOVERY_IMMEDIATE_FAIL_MAX_STREAK="3"
    export FAILED_RECOVERY_STATE_DIR="$_STATE"
    export REPO="owner/repo" LABEL_FAILED="qwen-failed"
    # REPO_DIR は config グローバル（本体では常に定義済み）。テストダブル fr_invoke_qwen に
    # 到達する前の subshell `cd "$REPO_DIR"` が set -u で落ちないよう temp dir を割り当てる。
    export REPO_DIR="$_TMP_ROOT/repo"
    export GH_CALL_LOG="$_TMP_ROOT/gh-c.log"
    export LOG="$_TMP_ROOT/fr-c.log"
  }

  # C1: prev_total=0, qwen 通常失敗(rc=1) → 自動リトライ（attempt++ / qwen-failed 据え置き）
  _reset_cycle; _fr_env
  FR_TEST_QWEN_RC=1
  rc=0; fr_run_recovery_attempt "issue" "101" || rc=$?
  _assert_eq "C1: 通常失敗 → fr_run_recovery_attempt rc=1（次サイクル再試行）" "1" "$rc"
  _assert_eq "C1: attempt++ で total_attempts=1" "1" "$(jq -r '.total_attempts' "$_STATE/101.json")"
  _assert_eq "C1: last_status=in-progress（据え置き）" "in-progress" "$(jq -r '.last_status' "$_STATE/101.json")"
  _assert_file_not_contains "C1: qwen-failed は除去しない（自動リトライ）" "$_TMP_ROOT/gh-c.log" "--remove-label qwen-failed"
  _assert_file_contains "C1: 着手コメント投稿" "$_TMP_ROOT/gh-c.log" "issue comment 101"

  # C2: prev_total=4（既に上限）→ fr_run_recovery_attempt rc=2 → terminate max-attempts（恒久 failed）
  _reset_cycle; _fr_env
  printf '{"issue":102,"total_attempts":4,"last_status":"in-progress","last_failure_signature":"s","last_head_sha":"","immediate_failure_streak":0,"history":[]}\n' > "$_STATE/102.json"
  FR_TEST_QWEN_RC=1
  _fr_dispatch_candidate "issue" "102"
  _assert_eq "C2: last_status=max-attempts（恒久 failed に遷移）" "max-attempts" "$(jq -r '.last_status' "$_STATE/102.json")"
  _assert_file_contains "C2: max-attempts 終端コメント投稿" "$_TMP_ROOT/gh-c.log" "issue comment 102"
  _assert_file_not_contains "C2: qwen-failed 据え置き（除去しない）" "$_TMP_ROOT/gh-c.log" "--remove-label qwen-failed"
  _assert_eq "C2: rs_set_result qwen-failed（run-summary 連携）" "qwen-failed" "$RUN_SUMMARY_RESULT"

  # C3: qwen 成功(rc=0) → fr_finalize_success で qwen-failed 除去 + state succeeded
  _reset_cycle; _fr_env
  FR_TEST_QWEN_RC=0
  rc=0; fr_run_recovery_attempt "issue" "103" || rc=$?
  _assert_eq "C3: 成功 → rc=0" "0" "$rc"
  _assert_eq "C3: last_status=succeeded" "succeeded" "$(jq -r '.last_status' "$_STATE/103.json")"
  _assert_file_contains "C3: qwen-failed ラベル除去" "$_TMP_ROOT/gh-c.log" "--remove-label qwen-failed"

  # C4: exit 53（ターン上限）→ 通常失敗として budget 消費（非ロールバック）+ status/retry hint
  _reset_cycle; _fr_env
  FR_TEST_QWEN_RC=53
  rc=0; fr_run_recovery_attempt "issue" "104" || rc=$?
  _assert_eq "C4: exit53 → rc=1（通常失敗経路）" "1" "$rc"
  _assert_eq "C4: budget 消費 total_attempts=1（ロールバックしない）" "1" "$(jq -r '.total_attempts' "$_STATE/104.json")"
  _assert_eq "C4: immediate_failure_streak=0（即時失敗ではない）" "0" "$(jq -r '.immediate_failure_streak' "$_STATE/104.json")"

  # C5: 即時失敗(98) → attempt ロールバック + streak++
  _reset_cycle; _fr_env
  FR_TEST_QWEN_RC=98
  rc=0; fr_run_recovery_attempt "issue" "105" || rc=$?
  _assert_eq "C5: 即時失敗 → rc=1" "1" "$rc"
  _assert_eq "C5: attempt ロールバック total_attempts=0" "0" "$(jq -r '.total_attempts' "$_STATE/105.json")"
  _assert_eq "C5: immediate_failure_streak=1" "1" "$(jq -r '.immediate_failure_streak' "$_STATE/105.json")"

  # C6: 即時失敗連続上限到達 → terminate immediate-failure-streak（恒久 failed）
  _reset_cycle; _fr_env
  printf '{"issue":106,"total_attempts":1,"last_status":"in-progress","last_failure_signature":"s","last_head_sha":"","immediate_failure_streak":3,"history":[]}\n' > "$_STATE/106.json"
  FR_TEST_QWEN_RC=98
  _fr_dispatch_candidate "issue" "106"
  _assert_eq "C6: rs_set_result qwen-failed（immediate-failure-streak 終端）" "qwen-failed" "$RUN_SUMMARY_RESULT"
  _assert_file_contains "C6: immediate-failure-streak 終端コメント投稿" "$_TMP_ROOT/gh-c.log" "issue comment 106"

  # restore real invoke-layer functions（後続 Part で不要だが衛生的に）
  # shellcheck source=/dev/null
  . "$_FR_INVOKE"
}

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Part D: stale-pickup-reaper — 3 観点 AND 判定 + 誤爆防止（active slot lock）==="
{
  _SR_STATE="$_TMP_ROOT/sr-state"
  _LOCKD="$_TMP_ROOT/locks"
  mkdir -p "$_SR_STATE" "$_LOCKD"
  export STALE_PICKUP_REAPER_ENABLED="true"
  export STALE_PICKUP_REAPER_THRESHOLD_MINUTES="45"
  export STALE_PICKUP_REAPER_STATE_DIR="$_SR_STATE"
  export STALE_PICKUP_REAPER_MAX_ISSUES="20"
  export STALE_PICKUP_REAPER_GH_TIMEOUT="10"
  export SLOT_LOCK_DIR="$_LOCKD"
  export REPO_SLUG="owner-repo"
  export LABEL_PICKED="qwen-picked-up" LABEL_CLAIMED="qwen-claimed" LABEL_FAILED="qwen-failed"
  export LABEL_TRIGGER="auto-dev" LABEL_NEEDS_DECISIONS="needs-decisions"
  export LABEL_AWAITING_DESIGN="awaiting-design-review" LABEL_NEEDS_QUOTA_WAIT="needs-quota-wait"
  export LABEL_BLOCKED="blocked" LABEL_STAGED_FOR_RELEASE="staged-for-release"

  _fresh_iso="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  _old_iso="$(date -u -d '90 minutes ago' '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -v-90M '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '2000-01-01T00:00:00Z')"

  # D1: marker age 判定（観点 1）
  _rc=0; sr_check_marker_age "{\"first_seen_at\":\"$_fresh_iso\"}" && _rc=0 || _rc=$?
  _assert_eq "D1: fresh marker（閾値未満）→ fresh(1)" "1" "$_rc"
  _rc=0; sr_check_marker_age "{\"first_seen_at\":\"$_old_iso\"}" && _rc=0 || _rc=$?
  _assert_eq "D1: aged marker（90分 > 45分閾値）→ aged(0)" "0" "$_rc"
  _rc=0; sr_check_marker_age "{}" && _rc=0 || _rc=$?
  _assert_eq "D1: first_seen_at 不在 → safe-side fresh(1)" "1" "$_rc"

  # D2: 3 観点 AND — aged + no lock + no session → inactive(revert)
  rm -f "$_LOCKD"/*.lock 2>/dev/null || true
  _rc=0; sr_is_active "{\"issue\":201,\"first_seen_at\":\"$_old_iso\"}" && _rc=0 || _rc=$?
  _assert_eq "D2: aged + no-lock + no-session → inactive(1) revert へ" "1" "$_rc"

  # D3: 誤爆防止 — aged だが active slot lock 保持 → keep(0)
  _lock="$_LOCKD/owner-repo-slot-1.lock"
  : > "$_lock"
  exec 9>"$_lock"
  flock -x 9
  _rc=0; sr_is_active "{\"issue\":202,\"first_seen_at\":\"$_old_iso\"}" && _rc=0 || _rc=$?
  _assert_eq "D3: aged + active slot lock 保持 → keep(0)（誤爆防止 / 3観点 AND）" "0" "$_rc"
  # slot_lock 単体でも held を検出すること
  _rc=0; sr_check_slot_lock "{}" && _rc=0 || _rc=$?
  _assert_eq "D3: sr_check_slot_lock → held(1)" "1" "$_rc"
  exec 9>&-
  rm -f "$_lock"

  # D4: 1〜2 回観測（fresh）では発火しない → keep
  _rc=0; sr_is_active "{\"issue\":203,\"first_seen_at\":\"$_fresh_iso\"}" && _rc=0 || _rc=$?
  _assert_eq "D4: fresh（時間未経過 = 1〜2 回観測相当）→ keep(0) 非発火" "0" "$_rc"

  # D5: 多サイクル accrual + revert（process 経由 / gh でラベル除去を検証）
  export GH_CALL_LOG="$_TMP_ROOT/gh-d.log"; : > "$GH_CALL_LOG"
  export GH_ISSUE_LIST_FILE="$_TMP_ROOT/sr-list.json"
  # サイクル1: fresh 候補 → marker 作成のみ・revert しない
  printf '[{"number":204,"labels":[{"name":"qwen-picked-up"},{"name":"auto-dev"}],"title":"t","url":"u","updatedAt":"%s"}]\n' "$_fresh_iso" > "$GH_ISSUE_LIST_FILE"
  rm -f "$_LOCKD"/*.lock 2>/dev/null || true
  export SR_PROCESSED_THIS_CYCLE=""
  process_stale_pickup_reaper >/dev/null 2>&1 || true
  _assert_file_not_contains "D5: サイクル1（fresh）は revert しない（ラベル除去なし）" "$GH_CALL_LOG" "--remove-label"
  _assert_eq "D5: サイクル1 marker status=observing" "observing" "$(jq -r '.status' "$_SR_STATE/204.json")"
  # marker の first_seen_at を過去に書き換えて時間経過を模擬（accrual）
  jq --arg t "$_old_iso" '.first_seen_at=$t' "$_SR_STATE/204.json" > "$_SR_STATE/204.json.tmp" && mv "$_SR_STATE/204.json.tmp" "$_SR_STATE/204.json"
  : > "$GH_CALL_LOG"
  export SR_PROCESSED_THIS_CYCLE=""
  process_stale_pickup_reaper >/dev/null 2>&1 || true
  _assert_file_contains "D5: サイクル2（aged）で qwen-picked-up 除去" "$GH_CALL_LOG" "--remove-label qwen-picked-up"
  _assert_file_contains "D5: サイクル2 で qwen-claimed も除去" "$GH_CALL_LOG" "--remove-label qwen-claimed"
  _assert_eq "D5: revert 後 marker status=reverted" "reverted" "$(jq -r '.status' "$_SR_STATE/204.json")"

  unset GH_ISSUE_LIST_FILE GH_CALL_LOG || true
}

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Part E: gate（opt-in）+ 候補列挙 terminated 除外（#417）==="
{
  # 二重 opt-in gate
  _rc=0; FAILED_RECOVERY_ENABLED="true" FULL_AUTO_ENABLED="true" fr_is_enabled && _rc=0 || _rc=$?
  _assert_eq "E: fr_is_enabled 両 ON → 0" "0" "$_rc"
  _rc=0; FAILED_RECOVERY_ENABLED="true" FULL_AUTO_ENABLED="false" fr_is_enabled && _rc=0 || _rc=$?
  _assert_eq "E: fr_is_enabled FULL_AUTO OFF → 1（二重 opt-in）" "1" "$_rc"
  _rc=0; FAILED_RECOVERY_ENABLED="false" FULL_AUTO_ENABLED="true" fr_is_enabled && _rc=0 || _rc=$?
  _assert_eq "E: fr_is_enabled FR OFF → 1" "1" "$_rc"

  # 単独 opt-in gate（stale-pickup）
  _rc=0; STALE_PICKUP_REAPER_ENABLED="true" sr_is_enabled && _rc=0 || _rc=$?
  _assert_eq "E: sr_is_enabled true → 0" "0" "$_rc"
  _rc=0; STALE_PICKUP_REAPER_ENABLED="1" sr_is_enabled && _rc=0 || _rc=$?
  _assert_eq "E: sr_is_enabled '1' → 1（=true 厳密一致のみ）" "1" "$_rc"

  # process_failed_recovery gate off → 副作用ゼロ（gh 呼び出しなし）
  : > "$_TMP_ROOT/gh-e.log"
  FAILED_RECOVERY_ENABLED="false" FULL_AUTO_ENABLED="true" GH_CALL_LOG="$_TMP_ROOT/gh-e.log" \
    process_failed_recovery >/dev/null 2>&1 || true
  _assert_eq "E: gate off の process_failed_recovery は gh を呼ばない" "0" "$(wc -l < "$_TMP_ROOT/gh-e.log" | tr -d ' ')"

  # fr_filter_terminated_candidates: terminal(max-attempts) は列挙から除外
  _EST="$_TMP_ROOT/fr-filter-state"; mkdir -p "$_EST"
  export FAILED_RECOVERY_STATE_DIR="$_EST"
  printf '{"issue":301,"total_attempts":4,"last_status":"max-attempts","history":[]}\n' > "$_EST/301.json"
  printf '{"issue":302,"total_attempts":1,"last_status":"in-progress","history":[]}\n' > "$_EST/302.json"
  _cands='[{"number":301},{"number":302},{"number":303}]'
  # fr_filter は抑止時に fr_log（stdout）行を挟むため、JSON 結果は末尾行に出る（idd-claude と
  # 同一の出力契約 — 呼び出し側 fr_fetch_failed_* は jq で再パースする）。テストでは非 JSON 行を
  # 落として最終 JSON 配列だけを取り出す。
  _filtered_raw="$(fr_filter_terminated_candidates "issue" "$_cands")"
  _filtered="$(printf '%s\n' "$_filtered_raw" | jq -c -R 'fromjson? | select(type=="array")' 2>/dev/null | tail -n1)"
  _filtered_nums="$(printf '%s' "$_filtered" | jq -r '[.[].number] | join(",")' 2>/dev/null || echo "")"
  _assert_eq "E: terminated(#301) 除外 / #302,#303 残存（fail-open）" "302,303" "$_filtered_nums"
}

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
