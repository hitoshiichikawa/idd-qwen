#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# quota-deps-driver.sh — quota-aware + needs-decisions-auto + dependency-resolver +
#                        dep-cycle-detect の plain bash driver（Issue #54 / M6-2）
#
#   対象モジュール:
#     - modules/quota-aware.sh          : Qwen quota 検出 / Stage wrapper / reset 永続化 / Resume
#     - modules/needs-decisions-auto.sh : safe 分類の自動続行（AND 二重 opt-in）
#     - modules/dependency-resolver.sh  : 依存ゲート / blocked 付与 / Auto-Unblock Sweep
#     - modules/dep-cycle-detect.sh     : Tarjan SCC による依存閉路検出 / エスカレーション
#
#   検証観点（Issue #54 受入基準）:
#     Q. quota 枯渇検出（Qwen 適応 429 / quota tokens）→ needs-quota-wait 付与 + 下流停止 →
#        reset+grace 経過検出 → 自動再開（qa_detect / qa_run_qwen_stage / persist/load /
#        qa_handle_quota_exceeded / process_quota_resume の一巡）。
#     N. needs-decisions-auto: safe 全件 → auto-continue（classified/all-auto）、human-only 混在は
#        モードによらず halt（hard safety boundary）、mode=all-human / FULL_AUTO off は halt。
#     D. dependency-resolver: 記法パース（canonical + alias + fence/quote 除外）、依存解決判定、
#        未解決で blocked 付与、全解決で Triage 続行、Auto-Unblock（opt-in / 全解決解除・未解決維持）。
#     C. dep-cycle-detect: 2-node / self-loop 検出、DAG は非検出、閉路メンバー escalate（冪等）、
#        閉路メンバーは Auto-Unblock 対象から除外。
#     I. issue-dependency.md 記法の fixture パース（canonical / alias / 複数値 / 逆ブロッキング非採用）。
#
#   実装方針（既存 19 driver パターン踏襲）:
#     - 実 gh / qwen API を叩かないよう PATH shadowing（fake gh）+ 関数再定義
#       （dr_gh_graphql_closed_by / full_auto_enabled / sn_notify stub）を使う。
#     - 状態ディレクトリは使い捨て（mktemp -d）。qwen quota stage は fake command 関数を注入。
#     - core_utils.sh（ロガー / qwen_run_stage）を source。config は driver 内で最小定義。
#
#   配置: tests/local-watcher/quota-deps/quota-deps-driver.sh
#   依存: bash 4+, jq, date, mktemp, grep, awk, sort
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_MOD="$_REPO_ROOT/local-watcher/bin/modules"

_CORE="$_MOD/core_utils.sh"
_QA="$_MOD/quota-aware.sh"
_NDA="$_MOD/needs-decisions-auto.sh"
_DC="$_MOD/dep-cycle-detect.sh"
_DR="$_MOD/dependency-resolver.sh"

for f in "$_CORE" "$_QA" "$_NDA" "$_DC" "$_DR"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-quota-deps-XXXXXX)"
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

# ─── config / env（watcher-config.sh 相当の最小定義）───
export REPO="octo/demo"
export REPO_SLUG="octo-demo"
export BASE_BRANCH="main"
export LABEL_TRIGGER="auto-dev"
export LABEL_CLAIMED="qwen-claimed"
export LABEL_PICKED="qwen-picked-up"
export LABEL_FAILED="qwen-failed"
export LABEL_NEEDS_DECISIONS="needs-decisions"
export LABEL_NEEDS_QUOTA_WAIT="needs-quota-wait"
export LABEL_BLOCKED="blocked"
export LABEL_STAGED_FOR_RELEASE="staged-for-release"
export QUOTA_AWARE_ENABLED="true"
export QUOTA_RESUME_GRACE_SEC="60"
export QUOTA_AWARE_DEFAULT_COOLDOWN_SEC="900"
export NEEDS_DECISIONS_MODE="all-human"
export FULL_AUTO_ENABLED="false"
export DEP_AUTO_UNBLOCK_ENABLED="false"
export LOG_DIR="$_TMP_ROOT/logs"
export LOG="$_TMP_ROOT/logs/cycle.log"
mkdir -p "$LOG_DIR"
# quota-aware.sh は module-level で QUOTA_RESET_STATE_FILE を $LOG_DIR から算出するが、
# テスト隔離のため明示 override（各 quota テストで初期化する）。
export QUOTA_RESET_STATE_FILE="$_TMP_ROOT/quota-reset.json"

# full_auto_enabled（本体 qwen-issue-watcher.sh 定義のミラー）
full_auto_enabled() {
  case "${FULL_AUTO_ENABLED:-false}" in
    true) return 0 ;;
    *) return 1 ;;
  esac
}

# ─── gate/mode/base を dynamic-scoped local で差し替えて rc を返すヘルパー ───
# （subshell で export 変数を変更する pattern の SC2030/2031 回避。bash の dynamic scope により
#   内部で呼ぶ module 関数は local 値を参照する）。
_gate_rc() { local DEP_AUTO_UNBLOCK_ENABLED="$1"; if dr_unblock_gate_enabled; then echo 0; else echo 1; fi; }
_mode_rc() { local NEEDS_DECISIONS_MODE="$1"; if nda_resolve_mode_enabled; then echo 0; else echo 1; fi; }
_resolve_base_rc() { local BASE_BRANCH="$1"; dr_resolve_one "$2"; }
# sn_notify は slack-notify.sh（M6-4 未移植）。nda は declare -F guard で呼ぶため未定義で OK。
# NUMBER は slot 実行時のグローバル（needs-decisions-auto が参照）。
export NUMBER=0

# ─── fake gh（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"; fi
_all="$*"
case "$_all" in
  *"issue list"*)
    if printf '%s' "$_all" | grep -q "needs-quota-wait"; then
      printf '%s' "${GH_QUOTA_LIST_JSON:-[]}"
    else
      printf '%s' "${GH_SWEEP_LIST_JSON:-[]}"
    fi
    exit 0 ;;
  *"issue view"*)
    if printf '%s' "$_all" | grep -q -- "--json comments"; then
      # 注: `${VAR:-{...}}` はデフォルト値中の `}` が展開を早期終了させ stray `}` を生むため使わない。
      if [ -n "${GH_COMMENTS_JSON:-}" ]; then printf '%s' "$GH_COMMENTS_JSON"; else printf '%s' '{"comments":[]}'; fi
    else
      # --json body --jq .body → body 素通し
      printf '%s' "${GH_BODY:-}"
    fi
    exit 0 ;;
  *"issue edit"*)
    [ "${GH_EDIT_FAIL:-0}" = "1" ] && exit 1
    exit 0 ;;
  *"issue comment"*)
    [ "${GH_COMMENT_FAIL:-0}" = "1" ] && exit 1
    exit 0 ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"
export PATH="$_FAKE_BIN:$PATH"

export GH_CALL_LOG="$_TMP_ROOT/gh-calls.log"
_reset_gh() {
  : > "$GH_CALL_LOG"
  unset GH_QUOTA_LIST_JSON GH_SWEEP_LIST_JSON GH_COMMENTS_JSON GH_BODY \
        GH_EDIT_FAIL GH_COMMENT_FAIL 2>/dev/null || true
}

# ─── source under test ───
# shellcheck source=/dev/null
. "$_CORE"
# shellcheck source=/dev/null
. "$_QA"
# shellcheck source=/dev/null
. "$_NDA"
# loader order: dep-cycle-detect の前に dependency-resolver は無いが、dc は dr_* を遅延束縛。
# shellcheck source=/dev/null
. "$_DC"
# shellcheck source=/dev/null
. "$_DR"

# ═════════════════════════════════════════════════════════════════════════════
# Group Q: quota-aware
# ═════════════════════════════════════════════════════════════════════════════
echo "== Group Q: quota-aware =="

# Q1: qwen 429 result → qwen_quota_exhausted / synthetic_429_result、epoch 数値
q1=$(printf '%s\n' '{"type":"result","subtype":"error","is_error":true,"api_error_status":429,"result":"429 Too Many Requests"}' | qa_detect_rate_limit)
_assert_contains "Q1 429 result detected" "$q1" "synthetic_429_result"
q1_epoch="${q1##*$'\t'}"
if printf '%s' "$q1_epoch" | grep -qE '^[0-9]+$'; then _ok "Q1 epoch is numeric (fallback)"; else _bad "Q1 epoch numeric"; fi

# Q1b: error.type insufficient_quota + retry_after → qwen_quota_exhausted with now+retry
q1b=$(printf '%s\n' '{"type":"result","is_error":true,"error":{"type":"insufficient_quota","retry_after":120}}' | qa_detect_rate_limit)
_assert_contains "Q1b insufficient_quota detected" "$q1b" "qwen_quota_exhausted"

# Q2: normal success (is_error false, prose mentions rate limit) → NO detection
q2=$(printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"added rate limit handling to code"}' | qa_detect_rate_limit)
_assert_eq "Q2 success not detected (empty)" "" "$q2"

# Q3: explicit rate_limit_event_v1 with resetsAt → epoch preserved exactly
q3=$(printf '%s\n' '{"type":"rate_limit_event","status":"exceeded","resetsAt":1893456000}' | qa_detect_rate_limit)
_assert_eq "Q3 explicit reset preserved" "rate_limit_event_v1	1893456000" "$q3"

# Q4: qa_run_qwen_stage detects quota → returns 99, reset_file has epoch
_reset_gh
_emit_429_cmd() {
  printf '%s\n' '{"type":"result","is_error":true,"api_error_status":429,"result":"429"}'
  return 0
}
q4_reset="$_TMP_ROOT/q4-reset"
q4_rc=0
qa_run_qwen_stage "TestStage" "$q4_reset" -- _emit_429_cmd || q4_rc=$?
_assert_eq "Q4 qa_run_qwen_stage returns 99 on quota" "99" "$q4_rc"
q4_val=$(cat "$q4_reset" 2>/dev/null || echo "")
if printf '%s' "$q4_val" | grep -qE '^[0-9]+$'; then _ok "Q4 reset_file has epoch"; else _bad "Q4 reset_file epoch ($q4_val)"; fi

# Q4b: qa_run_qwen_stage no quota → returns command rc, reset_file empty
_emit_ok_cmd() { printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"done"}'; return 0; }
q4b_reset="$_TMP_ROOT/q4b-reset"
q4b_rc=0
qa_run_qwen_stage "TestStage" "$q4b_reset" -- _emit_ok_cmd || q4b_rc=$?
_assert_eq "Q4b returns 0 (no quota)" "0" "$q4b_rc"
_assert_eq "Q4b reset_file empty" "" "$(cat "$q4b_reset" 2>/dev/null || echo "")"

# Q4c: opt-out passthrough (QUOTA_AWARE_ENABLED=false) → raw rc, no detection
_emit_fail_cmd() { echo "boom"; return 7; }
q4c_reset="$_TMP_ROOT/q4c-reset"
q4c_rc=0
QUOTA_AWARE_ENABLED=false qa_run_qwen_stage "TestStage" "$q4c_reset" -- _emit_fail_cmd || q4c_rc=$?
_assert_eq "Q4c opt-out passthrough rc" "7" "$q4c_rc"

# Q5: persist + load roundtrip
export QUOTA_RESET_STATE_FILE="$_TMP_ROOT/q5-reset.json"
rm -f "$QUOTA_RESET_STATE_FILE"
if qa_persist_reset_time 42 1893456789; then _ok "Q5 persist ok"; else _bad "Q5 persist"; fi
q5_load=$(qa_load_reset_time 42 || echo "")
_assert_eq "Q5 load roundtrip" "1893456789" "$q5_load"
# malformed epoch not persisted
if qa_persist_reset_time 43 "not-a-number" 2>/dev/null; then _bad "Q5 malformed epoch rejected"; else _ok "Q5 malformed epoch rejected"; fi

# Q6: process_quota_resume — past reset+grace → remove label; future → keep
export QUOTA_RESET_STATE_FILE="$_TMP_ROOT/q6-reset.json"
rm -f "$QUOTA_RESET_STATE_FILE"
_now=$(date -u +%s)
qa_persist_reset_time 101 "$((_now - 1000))"   # past → should resume
qa_persist_reset_time 102 "$((_now + 100000))" # future → keep
_reset_gh
export GH_QUOTA_LIST_JSON='[{"number":101},{"number":102}]'
process_quota_resume >/dev/null 2>&1 || true
if grep -q "issue edit 101.*remove-label needs-quota-wait" "$GH_CALL_LOG"; then _ok "Q6 past issue resumed (label removed)"; else _bad "Q6 past resumed"; fi
if grep -q "issue edit 102" "$GH_CALL_LOG"; then _bad "Q6 future issue kept (should NOT edit)"; else _ok "Q6 future issue kept"; fi

# Q7: full quota flow — qa_handle_quota_exceeded persists + labels, then resume clears
export QUOTA_RESET_STATE_FILE="$_TMP_ROOT/q7-reset.json"
rm -f "$QUOTA_RESET_STATE_FILE"
_reset_gh
export NUMBER=300
qa_handle_quota_exceeded 300 "PerTask-Impl-1.1" "$((_now - 500))" >/dev/null 2>&1 || true
if grep -q "issue edit 300.*add-label needs-quota-wait" "$GH_CALL_LOG"; then _ok "Q7 handle_quota adds needs-quota-wait"; else _bad "Q7 handle_quota label"; fi
if grep -q "issue edit 300.*qwen-failed" "$GH_CALL_LOG"; then _bad "Q7 must NOT add qwen-failed"; else _ok "Q7 no qwen-failed added"; fi
q7_persisted=$(qa_load_reset_time 300 || echo "")
_assert_eq "Q7 reset persisted" "$((_now - 500))" "$q7_persisted"
# now resume
_reset_gh
export GH_QUOTA_LIST_JSON='[{"number":300}]'
process_quota_resume >/dev/null 2>&1 || true
if grep -q "issue edit 300.*remove-label needs-quota-wait" "$GH_CALL_LOG"; then _ok "Q7 auto-resumed after reset+grace"; else _bad "Q7 auto-resume"; fi

# ═════════════════════════════════════════════════════════════════════════════
# Group N: needs-decisions-auto
# ═════════════════════════════════════════════════════════════════════════════
echo "== Group N: needs-decisions-auto =="

_mk_triage() { # $1=path $2=json
  printf '%s' "$2" > "$1"
}
_tri_safe="$_TMP_ROOT/triage-safe.json"
_tri_mixed="$_TMP_ROOT/triage-mixed.json"
_tri_human="$_TMP_ROOT/triage-human.json"
_tri_norec="$_TMP_ROOT/triage-norec.json"
_mk_triage "$_tri_safe" '{"status":"needs-decisions","decisions":[{"classification":"safe","recommendation":"デフォルト A を採用"},{"classification":"safe","recommendation":"B"}]}'
_mk_triage "$_tri_mixed" '{"status":"needs-decisions","decisions":[{"classification":"safe","recommendation":"A"},{"classification":"human-only","recommendation":"B"}]}'
_mk_triage "$_tri_human" '{"status":"needs-decisions","decisions":[{"classification":"human-only","recommendation":"機密判断"}]}'
_mk_triage "$_tri_norec" '{"status":"needs-decisions","decisions":[{"classification":"safe"}]}'

# N1: classification extraction
_assert_eq "N1 all safe → safe" "safe" "$(nda_extract_classification "$_tri_safe")"
_assert_eq "N1 mixed → human-only" "human-only" "$(nda_extract_classification "$_tri_mixed")"
_assert_eq "N1 human → human-only" "human-only" "$(nda_extract_classification "$_tri_human")"
_assert_eq "N1 missing file → human-only" "human-only" "$(nda_extract_classification /nonexistent)"

# N2: mode gate
_assert_eq "N2 all-human disabled" "1" "$(_mode_rc all-human)"
_assert_eq "N2 classified enabled" "0" "$(_mode_rc classified)"
_assert_eq "N2 all-auto enabled" "0" "$(_mode_rc all-auto)"

# N3: evaluate — FULL_AUTO off → halt(1)
export NUMBER=400
_reset_gh
rc=0; FULL_AUTO_ENABLED=false NEEDS_DECISIONS_MODE=all-auto nda_evaluate_auto_continue "$_tri_safe" >/dev/null 2>&1 || rc=$?
_assert_eq "N3 FULL_AUTO off → halt" "1" "$rc"
_assert_eq "N3 halt = no gh side effect" "0" "$(wc -l < "$GH_CALL_LOG" | tr -d ' ')"

# N3b: mode all-human → halt even with FULL_AUTO on
_reset_gh
rc=0; FULL_AUTO_ENABLED=true NEEDS_DECISIONS_MODE=all-human nda_evaluate_auto_continue "$_tri_safe" >/dev/null 2>&1 || rc=$?
_assert_eq "N3b all-human → halt" "1" "$rc"

# N3c: human-only classification → halt even in all-auto (hard safety boundary)
_reset_gh
rc=0; FULL_AUTO_ENABLED=true NEEDS_DECISIONS_MODE=all-auto nda_evaluate_auto_continue "$_tri_human" >/dev/null 2>&1 || rc=$?
_assert_eq "N3c human-only → halt (safety)" "1" "$rc"
_assert_eq "N3c safety = no gh side effect" "0" "$(wc -l < "$GH_CALL_LOG" | tr -d ' ')"

# N3d: mixed safe+human → halt (all must be safe)
_reset_gh
rc=0; FULL_AUTO_ENABLED=true NEEDS_DECISIONS_MODE=all-auto nda_evaluate_auto_continue "$_tri_mixed" >/dev/null 2>&1 || rc=$?
_assert_eq "N3d mixed → halt" "1" "$rc"

# N3e: safe + missing recommendation → halt
_reset_gh
rc=0; FULL_AUTO_ENABLED=true NEEDS_DECISIONS_MODE=all-auto nda_evaluate_auto_continue "$_tri_norec" >/dev/null 2>&1 || rc=$?
_assert_eq "N3e safe but no recommendation → halt" "1" "$rc"

# N4: all pass (FULL_AUTO on + classified + all safe + recommendation) → auto-continue(0)
_reset_gh
export NUMBER=401
rc=0; FULL_AUTO_ENABLED=true NEEDS_DECISIONS_MODE=classified nda_evaluate_auto_continue "$_tri_safe" >/dev/null 2>&1 || rc=$?
_assert_eq "N4 safe + double opt-in → auto-continue" "0" "$rc"
if grep -q "issue comment 401" "$GH_CALL_LOG"; then _ok "N4 audit comment posted"; else _bad "N4 comment"; fi
if grep -q "issue edit 401.*remove-label qwen-claimed" "$GH_CALL_LOG"; then _ok "N4 qwen-claimed removed"; else _bad "N4 label remove"; fi

# ═════════════════════════════════════════════════════════════════════════════
# Group I + D: dependency-resolver notation + resolution
# ═════════════════════════════════════════════════════════════════════════════
echo "== Group I/D: dependency-resolver =="

# I1: canonical + alias + multi + comma
body_deps=$'## 関連\n- Depends on: #12 #34\n- 前提依存: #56\n- Blocked by: #78, #90'
extracted=$(dr_extract_deps "$body_deps")
_assert_eq "I1 extract canonical+alias+multi" $'12\n34\n56\n78\n90' "$extracted"

# I2: fenced / quoted dependency markers are excluded
body_fence=$'Depends on: #100\n\n```\nDepends on: #999\n```\n> Depends on: #888'
extracted2=$(dr_extract_deps "$body_fence")
_assert_eq "I2 fence+quote excluded" "100" "$extracted2"

# I3: no notation → empty
_assert_eq "I3 no deps → empty" "" "$(dr_extract_deps "just a normal issue body")"

# I4: reverse-blocking `Blocks:` is NOT a dependency (canonical rejects it)
_assert_eq "I4 Blocks: not extracted" "" "$(dr_extract_deps 'Blocks: #150')"

# D2: dr_resolve_one via mocked GraphQL indirection
_mock_graphql() {
  # redefined dr_gh_graphql_closed_by: emit fixture per dep number ($3)
  case "$3" in
    150) printf '%s' '{"data":{"repository":{"issue":{"state":"CLOSED","labels":{"nodes":[]},"closedByPullRequestsReferences":{"nodes":[{"number":9,"state":"MERGED"}]}}}}}' ;;
    151) printf '%s' '{"data":{"repository":{"issue":{"state":"OPEN","labels":{"nodes":[]},"closedByPullRequestsReferences":{"nodes":[]}}}}}' ;;
    152) printf '%s' '{"data":{"repository":{"issue":{"state":"CLOSED","labels":{"nodes":[]},"closedByPullRequestsReferences":{"nodes":[{"number":8,"state":"CLOSED"}]}}}}}' ;;
    153) printf '%s' '{"errors":[{"message":"boom"}]}' ;;
    160) printf '%s' '{"data":{"repository":{"issue":{"state":"OPEN","labels":{"nodes":[{"name":"staged-for-release"}]},"closedByPullRequestsReferences":{"nodes":[]}}}}}' ;;
    *)   printf '%s' '{"data":{"repository":{"issue":null}}}' ;;
  esac
  return 0
}
dr_gh_graphql_closed_by() { _mock_graphql "$@"; }

_assert_eq "D2 merged PR → resolved" "resolved" "$(dr_resolve_one 150)"
_assert_eq "D2 open issue → open" "open" "$(dr_resolve_one 151)"
_assert_eq "D2 closed unmerged" "closed unmerged" "$(dr_resolve_one 152)"
_assert_eq "D2 graphql errors → api error" "api error" "$(dr_resolve_one 153)"

# D2b: base 相対化 — BASE_BRANCH != main + staged-for-release → resolved
_assert_eq "D2b staged-for-release (non-main base) → resolved" "resolved" "$(_resolve_base_rc develop 160)"
_assert_eq "D2b same on main base → open" "open" "$(_resolve_base_rc main 160)"

# D3: dr_check_dependencies — all resolved → 0 (continue)
_reset_gh
rc=0; dr_check_dependencies 500 "Depends on: #150" "auto-dev" >/dev/null 2>&1 || rc=$?
_assert_eq "D3 all resolved → continue(0)" "0" "$rc"

# D3b: unresolved dep → block(1) + blocked applied
_reset_gh
rc=0; dr_check_dependencies 501 "Depends on: #151" "auto-dev" >/dev/null 2>&1 || rc=$?
_assert_eq "D3b unresolved → block(1)" "1" "$rc"
if grep -q "issue edit 501.*add-label blocked" "$GH_CALL_LOG"; then _ok "D3b blocked label applied"; else _bad "D3b blocked label"; fi
if grep -q "issue comment 501" "$GH_CALL_LOG"; then _ok "D3b escalation comment posted"; else _bad "D3b comment"; fi

# D3c: already blocked → idempotent (1) no gh side effect
_reset_gh
rc=0; dr_check_dependencies 502 "Depends on: #151" $'auto-dev\nblocked' >/dev/null 2>&1 || rc=$?
_assert_eq "D3c already blocked → 1" "1" "$rc"
_assert_eq "D3c idempotent (no gh calls)" "0" "$(wc -l < "$GH_CALL_LOG" | tr -d ' ')"

# D5: gate enabled
_assert_eq "D5 gate off (default)" "1" "$(_gate_rc false)"
_assert_eq "D5 gate on (=true)" "0" "$(_gate_rc true)"
_assert_eq "D5 typo → off" "1" "$(_gate_rc True)"

# D4: dr_unblock_sweep opt-in — all-resolved issue unblocked, unresolved kept
_reset_gh
export FULL_AUTO_ENABLED=true DEP_AUTO_UNBLOCK_ENABLED=true
export GH_SWEEP_LIST_JSON='[{"number":600,"body":"Depends on: #150"},{"number":601,"body":"Depends on: #151"}]'
export GH_COMMENTS_JSON='{"comments":[]}'
dr_unblock_sweep >/dev/null 2>&1 || true
if grep -q "issue edit 600.*remove-label blocked" "$GH_CALL_LOG"; then _ok "D4 all-resolved → blocked removed"; else _bad "D4 unblock 600"; fi
if grep -q "issue edit 601.*remove-label blocked" "$GH_CALL_LOG"; then _bad "D4 unresolved 601 must be kept"; else _ok "D4 unresolved kept"; fi
export FULL_AUTO_ENABLED=false DEP_AUTO_UNBLOCK_ENABLED=false

# D4b: gate off → sweep no-op (no gh calls)
_reset_gh
export FULL_AUTO_ENABLED=true DEP_AUTO_UNBLOCK_ENABLED=false
dr_unblock_sweep >/dev/null 2>&1 || true
_assert_eq "D4b gate off → no gh calls" "0" "$(wc -l < "$GH_CALL_LOG" | tr -d ' ')"
export FULL_AUTO_ENABLED=false

# ═════════════════════════════════════════════════════════════════════════════
# Group C: dep-cycle-detect
# ═════════════════════════════════════════════════════════════════════════════
echo "== Group C: dep-cycle-detect =="

# C1: dc_find_cycles — 2-node cycle
_assert_eq "C1 2-node cycle" "1 2" "$(printf '1 2\n2 1\n' | { edges=$(cat); dc_find_cycles "$edges"; })"
# C1b: self-loop
_assert_eq "C1b self-loop" "3" "$(dc_find_cycles "3 3")"
# C1c: DAG → no cycle
_assert_eq "C1c DAG no cycle" "" "$(dc_find_cycles $'4 5\n5 6')"
# C1d: 3-node cycle
_assert_eq "C1d 3-node cycle" "7 8 9" "$(dc_find_cycles $'7 8\n8 9\n9 7')"

# C2: dc_build_graph_lines from JSON (edges only among target set)
cj='[{"number":1,"body":"Depends on: #2"},{"number":2,"body":"Depends on: #1"},{"number":3,"body":"Depends on: #999"}]'
edges=$(dc_build_graph_lines "$cj")
_assert_contains "C2 edge 1->2" "$edges" "1 2"
_assert_contains "C2 edge 2->1" "$edges" "2 1"
_assert_not_contains "C2 external target excluded (3->999)" "$edges" "999"

# C3: dc_cycle_sweep — cycle members escalated + _DC_CYCLE_MEMBERS set
_reset_gh
export GH_COMMENTS_JSON='{"comments":[]}'
_DC_CYCLE_MEMBERS=""
dc_cycle_sweep "$cj" >/dev/null 2>&1 || true
if grep -q "issue edit 1.*add-label needs-decisions" "$GH_CALL_LOG"; then _ok "C3 member #1 escalated (needs-decisions)"; else _bad "C3 escalate 1"; fi
if grep -q "issue edit 2.*add-label needs-decisions" "$GH_CALL_LOG"; then _ok "C3 member #2 escalated"; else _bad "C3 escalate 2"; fi
_assert_eq "C3 _DC_CYCLE_MEMBERS set" "1 2" "${_DC_CYCLE_MEMBERS:-}"

# C3b: idempotency — marker present → no re-escalation
_reset_gh
export GH_COMMENTS_JSON='{"comments":[{"body":"prior <!-- idd-qwen:dep-cycle-detected:v1 --> note"}]}'
dc_cycle_sweep "$cj" >/dev/null 2>&1 || true
if grep -q "add-label needs-decisions" "$GH_CALL_LOG"; then _bad "C3b idempotent (should NOT re-add label)"; else _ok "C3b idempotent (marker → skip)"; fi

# C3c: no cycle (DAG) → no escalation, empty members
_reset_gh
export GH_COMMENTS_JSON='{"comments":[]}'
_DC_CYCLE_MEMBERS="stale"
dc_cycle_sweep '[{"number":10,"body":"Depends on: #11"},{"number":11,"body":"no deps"}]' >/dev/null 2>&1 || true
if grep -q "add-label needs-decisions" "$GH_CALL_LOG"; then _bad "C3c DAG must not escalate"; else _ok "C3c DAG no escalation"; fi
_assert_eq "C3c members empty on no-cycle" "" "${_DC_CYCLE_MEMBERS:-}"

# C4: cycle members excluded from Auto-Unblock Sweep (integration dr_unblock_sweep + dc)
_reset_gh
export FULL_AUTO_ENABLED=true DEP_AUTO_UNBLOCK_ENABLED=true
export GH_COMMENTS_JSON='{"comments":[]}'
# 700<->701 form a cycle (both blocked). dr_unblock_sweep must NOT remove blocked from cycle members.
export GH_SWEEP_LIST_JSON='[{"number":700,"body":"Depends on: #701"},{"number":701,"body":"Depends on: #700"}]'
dr_unblock_sweep >/dev/null 2>&1 || true
if grep -q "remove-label blocked" "$GH_CALL_LOG"; then _bad "C4 cycle member blocked must NOT be removed"; else _ok "C4 cycle members excluded from unblock"; fi
if grep -q "add-label needs-decisions" "$GH_CALL_LOG"; then _ok "C4 cycle escalated to needs-decisions"; else _bad "C4 cycle escalate"; fi
export FULL_AUTO_ENABLED=false DEP_AUTO_UNBLOCK_ENABLED=false

# ═════════════════════════════════════════════════════════════════════════════
# Group S: stage quota rc=99 rewiring 統合（M6-2 / Issue #78）
#   fake qwen が quota 枯渇 stream を返す → 各ステージ runner が
#   qwen_run_stage_quota_aware → qa_run_qwen_stage 経由で rc=99 を受け、
#   qa_handle_quota_exceeded で needs-quota-wait 遷移する（Phase 0 停止）。
#   runner モジュールは各サブシェルで隔離 source する（親の Group Q/N/D/C を汚さない）。
#   core_utils.sh / quota-aware.sh は driver 冒頭で source 済み（fork で継承される）。
# ═════════════════════════════════════════════════════════════════════════════
echo "== Group S: stage quota rc=99 rewiring (M6-2 #78) =="

# fake qwen（quota 枯渇 stream / 正常 stream）を $_FAKE_BIN に設置。runner は core_utils.sh の
# qwen_run_stage → ${QWEN_BIN} 経由でこれを起動する。
cat > "$_FAKE_BIN/qwen-quota" <<'FQ'
#!/usr/bin/env bash
# 引数は無視し、持続的レート制限（429）を示す stream-json を emit する。
printf '%s\n' '{"type":"system","subtype":"init","model":"x"}'
printf '%s\n' '{"type":"result","subtype":"error","is_error":true,"api_error_status":429,"result":"429 Too Many Requests"}'
exit 0
FQ
cat > "$_FAKE_BIN/qwen-ok" <<'FQ'
#!/usr/bin/env bash
# quota なしの正常 stream（rate limit を装う散文を含めても検出されないことの確認用）。
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"added rate limit handling"}'
exit 0
FQ
chmod +x "$_FAKE_BIN/qwen-quota" "$_FAKE_BIN/qwen-ok"

# runner が参照する共通 config（export して subshell へ継承させる）。
export DEV_MODEL="dev-x" DEV_MAX_TURNS="40" DEV_WALL_TIME="15m"
export TRIAGE_MODEL="tri-x" TRIAGE_MAX_TURNS="20" TRIAGE_WALL_TIME="10m"
export REVIEWER_MODEL="rev-x" REVIEWER_MAX_TURNS="30" REVIEWER_MAX_TURNS_EXTENDED="60" REVIEWER_WALL_TIME="10m"
export REPO_DIR="$_TMP_ROOT/repo-s"; export SPEC_DIR_REL="docs/specs/1-x"
mkdir -p "$REPO_DIR/$SPEC_DIR_REL"

# S1: per-task Implementer（per-task-loop-exec.sh の run_per_task_implementer）— quota → rc=99
_s1_gh="$_TMP_ROOT/s1-gh.log"
_s1_out=$(
  export QWEN_BIN="$_FAKE_BIN/qwen-quota" GH_CALL_LOG="$_s1_gh" NUMBER=701 \
         QUOTA_AWARE_ENABLED=true QUOTA_RESET_STATE_FILE="$_TMP_ROOT/s1-qr.json" \
         LOG="$_TMP_ROOT/s1.log"
  rm -f "$QUOTA_RESET_STATE_FILE"; : > "$_s1_gh"
  # shellcheck source=/dev/null
  . "$_MOD/per-task-loop-exec.sh"
  pt_log() { :; }; mark_issue_failed() { :; }
  build_per_task_implementer_prompt() { printf 'P %s\n' "$1"; }
  _rc=0; run_per_task_implementer "1.1" >/dev/null 2>&1 || _rc=$?
  printf 'rc=%s nqw=%s' "$_rc" "$(grep -c 'add-label needs-quota-wait' "$_s1_gh" 2>/dev/null || true)"
)
_assert_contains "S1 per-task implementer quota → rc=99" "$_s1_out" "rc=99"
_assert_contains "S1 per-task implementer → needs-quota-wait 付与" "$_s1_out" "nqw=1"

# S2: Triage（slot-worker.sh の _triage_attempt plain）— quota → rc=99
_s2_gh="$_TMP_ROOT/s2-gh.log"
_s2_out=$(
  export QWEN_BIN="$_FAKE_BIN/qwen-quota" GH_CALL_LOG="$_s2_gh" NUMBER=702 \
         QUOTA_AWARE_ENABLED=true QUOTA_RESET_STATE_FILE="$_TMP_ROOT/s2-qr.json" \
         LOG="$_TMP_ROOT/s2.log"
  rm -f "$QUOTA_RESET_STATE_FILE"; : > "$_s2_gh"
  # shellcheck source=/dev/null
  . "$_MOD/slot-worker.sh"
  _triage_ingest_result() { return 0; }
  _rc=0; _triage_attempt plain "TRIAGE PROMPT" "$_TMP_ROOT/s2-triage.json" >/dev/null 2>&1 || _rc=$?
  printf 'rc=%s nqw=%s' "$_rc" "$(grep -c 'add-label needs-quota-wait' "$_s2_gh" 2>/dev/null || true)"
)
_assert_contains "S2 Triage quota → rc=99" "$_s2_out" "rc=99"
_assert_contains "S2 Triage → needs-quota-wait 付与" "$_s2_out" "nqw=1"

# S3: impl-pipeline Developer（StageA inline 配線）— qwen_run_stage_quota_aware "StageA" → rc=99 →
#     qa_handle_quota_exceeded "StageA" が needs-quota-wait 遷移（run_impl_pipeline は重量級の
#     ため、Stage A inline 分岐が実行する 2 操作を等価に検証する）。
_s3_gh="$_TMP_ROOT/s3-gh.log"
_s3_out=$(
  export QWEN_BIN="$_FAKE_BIN/qwen-quota" GH_CALL_LOG="$_s3_gh" NUMBER=703 \
         QUOTA_AWARE_ENABLED=true QUOTA_RESET_STATE_FILE="$_TMP_ROOT/s3-qr.json" \
         LOG="$_TMP_ROOT/s3.log"
  rm -f "$QUOTA_RESET_STATE_FILE"; : > "$_s3_gh"
  _reset="$_TMP_ROOT/s3-reset"; _rc=0
  STAGE_MODEL="$DEV_MODEL" STAGE_MAX_TURNS="$DEV_MAX_TURNS" STAGE_WALL_TIME="$DEV_WALL_TIME" \
    qwen_run_stage_quota_aware "StageA" "$_reset" "STAGE A PROMPT" >/dev/null 2>&1 || _rc=$?
  _nqw=0
  if [ "$_rc" = "99" ]; then
    qa_handle_quota_exceeded "$NUMBER" "StageA" "$(cat "$_reset" 2>/dev/null || true)" >/dev/null 2>&1 || true
    _nqw=$(grep -c 'add-label needs-quota-wait' "$_s3_gh" 2>/dev/null || true)
  fi
  printf 'rc=%s nqw=%s stagelbl=%s' "$_rc" "$_nqw" "$(grep -c 'StageA' "$_s3_gh" 2>/dev/null || true)"
)
_assert_contains "S3 impl-pipeline StageA quota → rc=99" "$_s3_out" "rc=99"
_assert_contains "S3 impl-pipeline StageA → needs-quota-wait 付与" "$_s3_out" "nqw=1"
_assert_not_contains "S3 StageA escalation は StageA label 参照" "$_s3_out" "stagelbl=0"

# S4: Reviewer（impl-pipeline-review.sh の run_reviewer_stage）— quota → rc=99
_s4_gh="$_TMP_ROOT/s4-gh.log"
_s4_out=$(
  export QWEN_BIN="$_FAKE_BIN/qwen-quota" GH_CALL_LOG="$_s4_gh" NUMBER=704 \
         QUOTA_AWARE_ENABLED=true QUOTA_RESET_STATE_FILE="$_TMP_ROOT/s4-qr.json" \
         LOG="$_TMP_ROOT/s4.log"
  rm -f "$QUOTA_RESET_STATE_FILE"; : > "$_s4_gh"
  # shellcheck source=/dev/null
  . "$_MOD/impl-pipeline-review.sh"
  build_reviewer_prompt() { printf 'REVIEW round %s\n' "$1"; }
  rs_record_reviewer() { printf 'RS_REVIEWER %s\n' "$*" >> "$_s4_gh"; }
  _rc=0; run_reviewer_stage 1 >/dev/null 2>&1 || _rc=$?
  printf 'rc=%s nqw=%s rs=%s' "$_rc" \
    "$(grep -c 'add-label needs-quota-wait' "$_s4_gh" 2>/dev/null || true)" \
    "$(grep -c 'RS_REVIEWER independent quota' "$_s4_gh" 2>/dev/null || true)"
)
_assert_contains "S4 Reviewer quota → rc=99" "$_s4_out" "rc=99"
_assert_contains "S4 Reviewer → needs-quota-wait 付与" "$_s4_out" "nqw=1"
_assert_contains "S4 Reviewer → run-summary quota 記録" "$_s4_out" "rs=1"

# S5: no-false-positive — QUOTA_AWARE_ENABLED=true + 正常 stream → rc=0（検出なし / 遷移なし）
_s5_gh="$_TMP_ROOT/s5-gh.log"
_s5_out=$(
  export QWEN_BIN="$_FAKE_BIN/qwen-ok" GH_CALL_LOG="$_s5_gh" NUMBER=705 \
         QUOTA_AWARE_ENABLED=true QUOTA_RESET_STATE_FILE="$_TMP_ROOT/s5-qr.json" \
         LOG="$_TMP_ROOT/s5.log"
  rm -f "$QUOTA_RESET_STATE_FILE"; : > "$_s5_gh"
  # shellcheck source=/dev/null
  . "$_MOD/per-task-loop-exec.sh"
  pt_log() { :; }; mark_issue_failed() { :; }
  build_per_task_implementer_prompt() { printf 'P %s\n' "$1"; }
  _rc=0; run_per_task_implementer "1.1" >/dev/null 2>&1 || _rc=$?
  printf 'rc=%s nqw=%s' "$_rc" "$(grep -c 'add-label needs-quota-wait' "$_s5_gh" 2>/dev/null || true)"
)
_assert_contains "S5 正常 stream → rc=0（quota 誤検出なし）" "$_s5_out" "rc=0"
_assert_contains "S5 正常 stream → needs-quota-wait 非付与" "$_s5_out" "nqw=0"

# S6: opt-out 等価 — QUOTA_AWARE_ENABLED=false + quota stream → rc=0 パススルー（遷移なし）
_s6_gh="$_TMP_ROOT/s6-gh.log"
_s6_out=$(
  export QWEN_BIN="$_FAKE_BIN/qwen-quota" GH_CALL_LOG="$_s6_gh" NUMBER=706 \
         QUOTA_AWARE_ENABLED=false QUOTA_RESET_STATE_FILE="$_TMP_ROOT/s6-qr.json" \
         LOG="$_TMP_ROOT/s6.log"
  rm -f "$QUOTA_RESET_STATE_FILE"; : > "$_s6_gh"
  # shellcheck source=/dev/null
  . "$_MOD/per-task-loop-exec.sh"
  pt_log() { :; }; mark_issue_failed() { :; }
  build_per_task_implementer_prompt() { printf 'P %s\n' "$1"; }
  _rc=0; run_per_task_implementer "1.1" >/dev/null 2>&1 || _rc=$?
  printf 'rc=%s nqw=%s' "$_rc" "$(grep -c 'add-label needs-quota-wait' "$_s6_gh" 2>/dev/null || true)"
)
_assert_contains "S6 opt-out passthrough → rc=0（fake qwen exit 0）" "$_s6_out" "rc=0"
_assert_contains "S6 opt-out → needs-quota-wait 非付与（既存挙動互換）" "$_s6_out" "nqw=0"

# ─── summary ───
echo ""
echo "════════════════════════════════════════"
printf 'quota-deps driver: %d passed, %d failed\n' "$_pass" "$_fail"
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED:\n'
  for f in "${_failed[@]}"; do printf '  - %s\n' "$f"; done
  exit 1
fi
echo "ALL PASS"
exit 0
