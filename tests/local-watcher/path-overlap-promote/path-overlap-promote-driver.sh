#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# path-overlap-promote-driver.sh — path-overlap.sh + promote-pipeline.sh の
#                                   plain bash driver（Issue #55 / M6-3）
#
#   対象モジュール:
#     - modules/path-overlap.sh    : Phase E hot-file 競合検出 / awaiting-slot 直列化 /
#                                    Triage edit_paths 永続化 / busy-wait 可視化
#     - modules/promote-pipeline.sh: Phase B staging/release 昇格 / ST check-run 連動 /
#                                    st-failed 遷移（PROMOTE_PIPELINE_ENABLED opt-in）
#
#   検証観点（Issue #55 受入基準）:
#     PO. Triage edit_paths 永続化（idd-qwen marker）→ hot-file 競合検出（top-level 粒度）→
#         awaiting-slot 付与 → 先行 Issue close/merge で in-flight から外れ overlap 解消 → 解除。
#         競合しないパスは並列 pass（awaiting-slot 付与なし）。holder ラベル集合の
#         dispatch×multi-branch 除外（staged-for-release）。busy-wait opt-in / 閾値。
#     PP. PROMOTE_PIPELINE_ENABLED opt-in（既定 off で process_promote_pipeline は no-op /
#         gh・git 副作用ゼロ）。linked issue 抽出（closingIssuesReferences + qwen head 経路 /
#         fork 除外）。ST 状態判定（success/failure/pending/missing/skip-warn）。
#         st-failed 遷移（ST failure → revert + st-failed 付与 + reopen + comment）。cron マッチ。
#     SH. slot-worker.sh の po_* pass-through shim 自動解除
#         （path-overlap.sh ロード時 slot_worker_init が shim を設置しないこと）。
#
#   実装方針（既存 20 driver パターン踏襲）:
#     - 実 gh / git を叩かないよう PATH shadowing（fake gh / fake git）+ 一部関数再定義
#       （pp_do_revert stub / sn_notify 未定義のまま declare -F guard）を使う。
#     - 状態ディレクトリ・fixture は使い捨て（mktemp -d）。
#     - core_utils.sh（ロガー）を source。config は driver 内で最小定義。
#
#   配置: tests/local-watcher/path-overlap-promote/path-overlap-promote-driver.sh
#   依存: bash 4+, jq, date, mktemp, grep, sort
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_MOD="$_REPO_ROOT/local-watcher/bin/modules"

_CORE="$_MOD/core_utils.sh"
_PO="$_MOD/path-overlap.sh"
_PP="$_MOD/promote-pipeline.sh"
_SLOT="$_MOD/slot-worker.sh"

for f in "$_CORE" "$_PO" "$_PP" "$_SLOT"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-po-pp-XXXXXX)"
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
_log_has() { grep -qF -- "$2" "$1"; }

# ─── config / env（watcher-config.sh 相当の最小定義）───
export REPO="octo/demo"
export REPO_SLUG="octo-demo"
export BASE_BRANCH="main"
export PROMOTION_TARGET_BRANCH="main"
export LABEL_TRIGGER="auto-dev"
export LABEL_CLAIMED="qwen-claimed"
export LABEL_PICKED="qwen-picked-up"
export LABEL_FAILED="qwen-failed"
export LABEL_NEEDS_DECISIONS="needs-decisions"
export LABEL_AWAITING_DESIGN="awaiting-design-review"
export LABEL_READY="ready-for-review"
export LABEL_NEEDS_ITERATION="needs-iteration"
export LABEL_NEEDS_REBASE="needs-rebase"
export LABEL_NEEDS_QUOTA_WAIT="needs-quota-wait"
export LABEL_STAGED_FOR_RELEASE="staged-for-release"
export LABEL_ST_FAILED="st-failed"
export LABEL_AWAITING_SLOT="awaiting-slot"
export LABEL_BLOCKED="blocked"
export PATH_OVERLAP_CHECK="off"
export PATH_OVERLAP_BUSY_WAIT_THRESHOLD="5"
export PROMOTE_PIPELINE_ENABLED="false"
export PROMOTE_MODE="on-demand"
export PROMOTE_CRON=""
export PROMOTE_FAIL_NOTIFY_ISSUE=""
export PROMOTE_GIT_TIMEOUT="60"
export ST_CHECK_RUN_NAME=""
export DRR_GH_TIMEOUT="60"
export MERGE_QUEUE_GIT_TIMEOUT="60"
export LOG_DIR="$_TMP_ROOT/logs"
export LOG="$_TMP_ROOT/logs/cycle.log"
mkdir -p "$LOG_DIR"

# ─── fixture store（per-issue gh view payload をファイルで供給）───
_FIX="$_TMP_ROOT/fix"
mkdir -p "$_FIX"
_set_comments() { printf '%s' "$2" > "$_FIX/$1.comments"; }       # $1=issue $2=comments JSON
_set_labels()   { printf '%s' "$2" > "$_FIX/$1.labels"; }         # $1=issue $2=labels JSON
_set_closedby() { printf '%s' "$2" > "$_FIX/$1.closedby"; }       # $1=issue $2=closedBy JSON
_set_prmerge()  { printf '%s' "$2" > "$_FIX/pr-$1.mergecommit"; } # $1=pr     $2=oid
# edit-paths sticky comment fixture（idd-qwen marker で構築）
_set_edit_paths() { # $1=issue $2=json-array
  _set_comments "$1" "$(jq -nc --argjson p "$2" \
    '{comments:[{body:("body\n<!-- idd-qwen:edit-paths:v1 -->\n<!-- idd-qwen:edit-paths-json:" + ($p|tojson) + " -->"),url:"https://x/y#issuecomment-1000"}]}')"
}

# ─── fake gh（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"
export GH_CALL_LOG="$_TMP_ROOT/gh-calls.log"
export GIT_CALL_LOG="$_TMP_ROOT/git-calls.log"
export LAST_BODY_FILE="$_TMP_ROOT/last-body.txt"
export GH_FIX_DIR="$_FIX"

cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
[ -n "${GH_CALL_LOG:-}" ] && printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"
# --body / -f body= を捕捉（marker 検証用）
_prev=""
for _a in "$@"; do
  case "$_prev" in
    --body) printf '%s' "$_a" > "${LAST_BODY_FILE:-/dev/null}" ;;
  esac
  case "$_a" in
    body=*) printf '%s' "${_a#body=}" > "${LAST_BODY_FILE:-/dev/null}" ;;
  esac
  _prev="$_a"
done
_grp="${1:-}"; _sub="${2:-}"; _num="${3:-}"
_all="$*"
_fix="${GH_FIX_DIR:-/nonexistent}"
case "$_grp $_sub" in
  "issue view")
    if printf '%s' "$_all" | grep -q -- "--json comments"; then
      [ -f "$_fix/$_num.comments" ] && cat "$_fix/$_num.comments" || printf '%s' '{"comments":[]}'
    elif printf '%s' "$_all" | grep -q -- "--json labels"; then
      [ -f "$_fix/$_num.labels" ] && cat "$_fix/$_num.labels" || printf '%s' '{"labels":[]}'
    elif printf '%s' "$_all" | grep -q -- "closedByPullRequestsReferences"; then
      [ -f "$_fix/$_num.closedby" ] && cat "$_fix/$_num.closedby" || printf '%s' '{"closedByPullRequestsReferences":[]}'
    else
      printf '%s' '{}'
    fi
    exit 0 ;;
  "issue list")
    printf '%s' "${GH_ISSUE_LIST_JSON:-[]}"
    exit 0 ;;
  "issue edit")
    [ "${GH_EDIT_FAIL:-0}" = "1" ] && exit 1
    exit 0 ;;
  "issue comment")
    [ "${GH_COMMENT_FAIL:-0}" = "1" ] && exit 1
    exit 0 ;;
  "issue reopen")
    exit 0 ;;
  "pr list")
    printf '%s' "${GH_PR_LIST_JSON:-[]}"
    exit 0 ;;
  "pr view")
    # gh pr view <N> --json mergeCommit --jq '.mergeCommit.oid // ""'
    [ -f "$_fix/pr-$_num.mergecommit" ] && cat "$_fix/pr-$_num.mergecommit" || printf '%s' ""
    exit 0 ;;
  "api "*|"api -X"*|"api"*)
    # gh api "repos/.../check-runs" --jq '.check_runs'  → check_runs 配列を返す
    if printf '%s' "$_all" | grep -q "check-runs"; then
      printf '%s' "${GH_CHECK_RUNS_JSON:-[]}"
    fi
    # gh api -X PATCH .../comments/<id> → success（body は上で捕捉済み）
    exit 0 ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

# fake git（hermetic 化。既定 success、log のみ）
cat > "$_FAKE_BIN/git" <<'FAKE_GIT'
#!/usr/bin/env bash
set -u
[ -n "${GIT_CALL_LOG:-}" ] && printf 'git %s\n' "$*" >> "$GIT_CALL_LOG"
case "$1" in
  "status") exit 0 ;;                 # clean
  "ls-remote") exit "${GIT_LSREMOTE_RC:-0}" ;;
  *) exit 0 ;;
esac
FAKE_GIT
chmod +x "$_FAKE_BIN/git"
export PATH="$_FAKE_BIN:$PATH"

_reset() {
  : > "$GH_CALL_LOG"; : > "$GIT_CALL_LOG"; : > "$LAST_BODY_FILE"
  unset GH_ISSUE_LIST_JSON GH_PR_LIST_JSON GH_CHECK_RUNS_JSON \
        GH_EDIT_FAIL GH_COMMENT_FAIL GIT_LSREMOTE_RC 2>/dev/null || true
}
_reset

# ─── source under test ───
# shellcheck source=/dev/null
. "$_CORE"
# shellcheck source=/dev/null
. "$_PO"
# shellcheck source=/dev/null
. "$_PP"

# ═════════════════════════════════════════════════════════════════════════════
# Group PO-pure: path-overlap 純粋関数（gh 非依存）
# ═════════════════════════════════════════════════════════════════════════════
echo "== Group PO-pure: path-overlap pure functions =="

# P1: po_parse_triage_edit_paths — valid / malformed / missing
_tri="$_TMP_ROOT/triage.json"
printf '%s' '{"status":"design","edit_paths":["local-watcher/bin/x.sh","README.md",123]}' > "$_tri"
_assert_eq "P1 valid array (non-string dropped)" '["local-watcher/bin/x.sh","README.md"]' "$(po_parse_triage_edit_paths "$_tri")"
printf '%s' '{"status":"design","edit_paths":"not-an-array"}' > "$_tri"
_assert_eq "P1 non-array → []" '[]' "$(po_parse_triage_edit_paths "$_tri")"
printf '%s' '{"status":"design"}' > "$_tri"
_assert_eq "P1 key missing → []" '[]' "$(po_parse_triage_edit_paths "$_tri")"
_assert_eq "P1 file missing → []" '[]' "$(po_parse_triage_edit_paths /nonexistent)"

# P2: po_compute_overlap — top-level 正規化 + 交差
_assert_eq "P2 overlap top-level dir" '["local-watcher/"]' \
  "$(po_compute_overlap '["local-watcher/bin/x.sh"]' '["local-watcher/bin/y.sh","docs/z.md"]')"
_assert_eq "P2 no overlap" '[]' \
  "$(po_compute_overlap '["docs/a.md"]' '["local-watcher/b.sh"]')"
_assert_eq "P2 root file overlap" '["README.md"]' \
  "$(po_compute_overlap '["README.md"]' '["./README.md","src/x"]')"
_assert_eq "P2 empty candidate → no overlap (Req 5.5)" '[]' \
  "$(po_compute_overlap '[]' '["local-watcher/x.sh"]')"

# P3: po_resolve_holder_labels — dispatch×multi-branch は staged-for-release 除外
_hl_multi() { local BASE_BRANCH="main" PROMOTION_TARGET_BRANCH="develop"; po_resolve_holder_labels "$1"; }
_assert_not_contains "P3 dispatch multi-branch excludes staged-for-release" \
  "$(_hl_multi dispatch)" "staged-for-release"
_assert_contains "P3 dispatch multi-branch keeps qwen-claimed" \
  "$(_hl_multi dispatch)" "qwen-claimed"
_assert_contains "P3 promote keeps staged-for-release (full)" \
  "$(_hl_multi promote)" "staged-for-release"
# single-branch（BASE==TARGET）は full 集合（staged-for-release 含む / NFR 1.1）
_assert_contains "P3 single-branch dispatch → full set" \
  "$(BASE_BRANCH=main PROMOTION_TARGET_BRANCH=main po_resolve_holder_labels dispatch)" "staged-for-release"

# P4: po_build_label_or_clause — CSV → OR clause / 空 / 前後空白
_assert_eq "P4 OR clause" 'label:"a" OR label:"b"' "$(po_build_label_or_clause 'a,b')"
_assert_eq "P4 empty CSV → empty" "" "$(po_build_label_or_clause '')"
_assert_eq "P4 whitespace trim" 'label:"a" OR label:"b"' "$(po_build_label_or_clause ' a , b ')"

# P5: holders map ヘルパー（純粋）
_ovl='["local-watcher/","README.md"]'
_hold='{"local-watcher/bin/x.sh":[39,40],"README.md":[40]}'
_map="$(po_resolve_overlap_holders "$_ovl" "$_hold")"
_assert_eq "P5 resolve overlap holders (local-watcher/)" '[39,40]' "$(printf '%s' "$_map" | jq -c '.["local-watcher/"]')"
_assert_eq "P5 format holders for log" '#39,#40' "$(po_format_holders_for_log "$_map")"
_assert_contains "P5 holders table md header" "$(po_format_holders_table_md "$_map")" '| 重複 path | 保持中の Issue |'

# P6: comment-id helper
_assert_eq "P6 extract comment id from url" "1234" "$(po_extract_comment_id_from_url 'https://x/y#issuecomment-1234')"
_assert_eq "P6 no id → empty" "" "$(po_extract_comment_id_from_url 'https://x/y')"

# ═════════════════════════════════════════════════════════════════════════════
# Group PO-gh: path-overlap gh 依存（永続化 / 競合検出 / 直列化 / 解消）
# ═════════════════════════════════════════════════════════════════════════════
echo "== Group PO-gh: persistence / conflict / awaiting-slot =="

# G1: po_persist_edit_paths — idd-qwen marker で sticky comment を新規作成
_reset
_set_comments 500 '{"comments":[]}'
po_persist_edit_paths 500 '["local-watcher/","README.md"]' >/dev/null 2>&1 || true
_assert_contains "G1 idd-qwen edit-paths marker in body" "$(cat "$LAST_BODY_FILE")" '<!-- idd-qwen:edit-paths:v1 -->'
_assert_contains "G1 idd-qwen json marker in body" "$(cat "$LAST_BODY_FILE")" '<!-- idd-qwen:edit-paths-json:["local-watcher/","README.md"] -->'
if _log_has "$GH_CALL_LOG" "issue comment 500"; then _ok "G1 new sticky created (issue comment)"; else _bad "G1 comment create"; fi

# G1b: 既存 marker あり → PATCH で上書き（重複防止 / Req 3.3）
_reset
_set_edit_paths 500 '["old/"]'
po_persist_edit_paths 500 '["new/"]' >/dev/null 2>&1 || true
if _log_has "$GH_CALL_LOG" "api -X PATCH"; then _ok "G1b existing sticky PATCHed"; else _bad "G1b patch"; fi

# G2: po_load_edit_paths — idd-qwen marker の読み出し
_reset
_set_edit_paths 501 '["local-watcher/bin/x.sh"]'
_assert_eq "G2 load edit_paths (idd-qwen marker)" '["local-watcher/bin/x.sh"]' "$(po_load_edit_paths 501)"
_set_comments 502 '{"comments":[{"body":"no marker here","url":"u"}]}'
_assert_eq "G2 no marker → []" '[]' "$(po_load_edit_paths 502)"

# G3: po_check_dispatch_gate — opt-in OFF は完全 no-op（従来挙動 / return 0, gh 副作用ゼロ）
_reset
export PATH_OVERLAP_CHECK="off"
rc=0; po_check_dispatch_gate 500 '[]' >/dev/null 2>&1 || rc=$?
_assert_eq "G3 opt-in off → claim 続行 (0)" "0" "$rc"
_assert_eq "G3 opt-in off → gh 副作用ゼロ" "0" "$(wc -l < "$GH_CALL_LOG" | tr -d ' ')"

# G4: overlap 検出 → awaiting-slot 付与 + dispatch skip(1)
_reset
export PATH_OVERLAP_CHECK="true"
_set_edit_paths 500 '["local-watcher/","README.md"]'   # candidate
_set_edit_paths 601 '["local-watcher/bin/y.sh"]'       # in-flight holder → local-watcher/ 競合
export GH_ISSUE_LIST_JSON='[{"number":601}]'
rc=0; po_check_dispatch_gate 500 '[{"name":"auto-dev"}]' >/dev/null 2>&1 || rc=$?
_assert_eq "G4 overlap → dispatch skip (1)" "1" "$rc"
if grep -qE "issue edit 500 .*add-label awaiting-slot" "$GH_CALL_LOG"; then _ok "G4 awaiting-slot added to candidate"; else _bad "G4 awaiting-slot add"; fi

# G5: 競合しないパス → 並列 pass（awaiting-slot 付与なし / return 0）
_reset
_set_edit_paths 502 '["docs/"]'                        # candidate（非競合）
_set_edit_paths 601 '["local-watcher/bin/y.sh"]'       # in-flight holder
export GH_ISSUE_LIST_JSON='[{"number":601}]'
rc=0; po_check_dispatch_gate 502 '[{"name":"auto-dev"}]' >/dev/null 2>&1 || rc=$?
_assert_eq "G5 non-conflicting → claim 続行 (0)" "0" "$rc"
if grep -qE "add-label awaiting-slot" "$GH_CALL_LOG"; then _bad "G5 must NOT add awaiting-slot"; else _ok "G5 no awaiting-slot (parallel pass)"; fi

# G6: 先行 Issue close/merge で in-flight 空 → overlap 解消 → awaiting-slot 自動解除
_reset
_set_edit_paths 500 '["local-watcher/","README.md"]'
export GH_ISSUE_LIST_JSON='[]'                          # 先行 Issue が merge され in-flight から外れた
# candidate は前サイクルで awaiting-slot が付いている
rc=0; po_check_dispatch_gate 500 '[{"name":"awaiting-slot"}]' >/dev/null 2>&1 || rc=$?
_assert_eq "G6 overlap 解消 → claim 続行 (0)" "0" "$rc"
if grep -qE "issue edit 500 .*remove-label awaiting-slot" "$GH_CALL_LOG"; then _ok "G6 awaiting-slot auto-cleared"; else _bad "G6 awaiting-slot clear"; fi

# G7: busy-wait — opt-in / 閾値
_reset
export PATH_OVERLAP_CHECK="off"
po_check_busy_wait 700 "空き slot 不足" >/dev/null 2>&1 || true
_assert_eq "G7 busy-wait opt-in off → no-op (gh ゼロ)" "0" "$(wc -l < "$GH_CALL_LOG" | tr -d ' ')"
export PATH_OVERLAP_CHECK="true"
export PATH_OVERLAP_BUSY_WAIT_THRESHOLD="3"
po_busy_wait_reset 700 >/dev/null 2>&1 || true
_reset
po_check_busy_wait 700 "空き slot 不足" >/dev/null 2>&1 || true   # tick=1 < 3
if grep -qE "add-label awaiting-slot" "$GH_CALL_LOG"; then _bad "G7 below threshold must NOT signal"; else _ok "G7 tick<threshold → no signal (transient)"; fi
po_check_busy_wait 700 "x" >/dev/null 2>&1 || true               # tick=2
_reset
po_check_busy_wait 700 "x" >/dev/null 2>&1 || true               # tick=3 == threshold
if grep -qE "add-label awaiting-slot" "$GH_CALL_LOG"; then _ok "G7 tick>=threshold → busy-wait signal"; else _bad "G7 threshold signal"; fi
# reset → tick を 0 に戻す
po_busy_wait_reset 700 >/dev/null 2>&1 || true
_assert_eq "G7 busy-wait tick after reset = 1" "1" "$(po_busy_wait_tick 700)"

# G8: po_run_flock_skip_visibility opt-in gate off → 即 no-op
_reset
export PATH_OVERLAP_CHECK="off"
rc=0; po_run_flock_skip_visibility >/dev/null 2>&1 || rc=$?
_assert_eq "G8 flock-skip visibility off → return 0" "0" "$rc"
_assert_eq "G8 flock-skip off → gh ゼロ" "0" "$(wc -l < "$GH_CALL_LOG" | tr -d ' ')"

# ═════════════════════════════════════════════════════════════════════════════
# Group PP: promote-pipeline（opt-in / linked issue / ST 状態 / st-failed 遷移 / cron）
# ═════════════════════════════════════════════════════════════════════════════
echo "== Group PP: promote-pipeline =="

# PP1: PROMOTE_PIPELINE_ENABLED opt-in — 既定 off で process_promote_pipeline は no-op
_reset
export PROMOTE_PIPELINE_ENABLED="false"
rc=0; process_promote_pipeline >/dev/null 2>&1 || rc=$?
_assert_eq "PP1 opt-in off → return 0" "0" "$rc"
_assert_eq "PP1 opt-in off → gh 副作用ゼロ" "0" "$(wc -l < "$GH_CALL_LOG" | tr -d ' ')"
_assert_eq "PP1 opt-in off → git 副作用ゼロ" "0" "$(wc -l < "$GIT_CALL_LOG" | tr -d ' ')"

# PP2: pp_extract_linked_issues — closingIssuesReferences + qwen head 経路の和集合 / fork 除外
_prs='[
  {"headRefName":"qwen/issue-11-impl-foo","headRepositoryOwner":{"login":"octo"},"closingIssuesReferences":[{"number":10}]},
  {"headRefName":"qwen/issue-12-design-bar","headRepositoryOwner":{"login":"octo"},"closingIssuesReferences":[]},
  {"headRefName":"human-branch","headRepositoryOwner":{"login":"octo"},"closingIssuesReferences":[{"number":13}]},
  {"headRefName":"qwen/issue-99-impl-x","headRepositoryOwner":{"login":"attacker"},"closingIssuesReferences":[{"number":98}]}
]'
_linked="$(pp_extract_linked_issues "$_prs" "octo")"
_assert_eq "PP2 union(closing+qwen head), fork excluded" $'10\n11\n13' "$_linked"
_assert_not_contains "PP2 fork PR issue excluded" "$_linked" "98"
_assert_not_contains "PP2 design head not impl-extracted" "$_linked" "12"

# PP3: pp_match_cron_field — 各サブパターン
_assert_eq "PP3 * matches" "0" "$(pp_match_cron_field '*' 15 && echo 0 || echo 1)"
_assert_eq "PP3 */5 matches 10" "0" "$(pp_match_cron_field '*/5' 10 && echo 0 || echo 1)"
_assert_eq "PP3 */5 no-match 12" "1" "$(pp_match_cron_field '*/5' 12 && echo 0 || echo 1)"
_assert_eq "PP3 range 10-20 matches 15" "0" "$(pp_match_cron_field '10-20' 15 && echo 0 || echo 1)"
_assert_eq "PP3 list 1,5,9 matches 5" "0" "$(pp_match_cron_field '1,5,9' 5 && echo 0 || echo 1)"
_assert_eq "PP3 exact 7 no-match 8" "1" "$(pp_match_cron_field '7' 8 && echo 0 || echo 1)"

# PP4: pp_match_cron — 5-field 妥当性
# 注: pp_match_cron 内の `fields=( $cron )` は `*` を含む式を cwd 内容で glob 展開しうる
#     （idd-claude と同一挙動 / 環境依存の quirk）。cron マッチ論理の parity 検証は
#     noglob（set -f）下で行い、環境非依存に固定する。
_assert_eq "PP4 all-star always matches" "0" "$(set -f; pp_match_cron '* * * * *' && echo 0 || echo 1)"
# 現在時刻から生成した具体 cron（数値のみ = glob 非展開）で match すること
_cur_cron="$(date '+%M %H %d %m %u')"
_assert_eq "PP4 exact current-time cron matches" "0" "$(pp_match_cron "$_cur_cron" && echo 0 || echo 1)"
# 分フィールドを現在値から必ずずらした具体 cron は不一致
_cur_min="$(date '+%M')"; _off_min=$(( (10#$_cur_min + 1) % 60 ))
_assert_eq "PP4 non-matching minute → 1" "1" "$(pp_match_cron "$_off_min $(date '+%H %d %m %u')" && echo 0 || echo 1)"
_assert_eq "PP4 wrong field count → 1" "1" "$(set -f; pp_match_cron '* * *' && echo 0 || echo 1)"
_assert_eq "PP4 empty → 1" "1" "$(pp_match_cron '' && echo 0 || echo 1)"

# PP5: pp_get_st_state — 状態判定 5 種
_reset
# skip-warn: ST_CHECK_RUN_NAME 未設定
_assert_eq "PP5 skip-warn (name unset)" "skip-warn" "$(ST_CHECK_RUN_NAME='' pp_get_st_state 800)"
export ST_CHECK_RUN_NAME="ST"
# merge sha 解決用 fixture（Issue 800 → PR 900 → oid）
_valid_sha="abcdef0123456789abcdef0123456789abcdef01"
_set_closedby 800 '{"closedByPullRequestsReferences":[{"number":900,"state":"MERGED"}]}'
_set_prmerge 900 "$_valid_sha"
export GH_CHECK_RUNS_JSON='[{"name":"ST","status":"completed","conclusion":"success","completed_at":"2026-01-01T00:00:00Z"}]'
_assert_eq "PP5 success" "success" "$(pp_get_st_state 800)"
export GH_CHECK_RUNS_JSON='[{"name":"ST","status":"completed","conclusion":"failure","completed_at":"2026-01-01T00:00:00Z"}]'
_assert_eq "PP5 failure" "failure" "$(pp_get_st_state 800)"
export GH_CHECK_RUNS_JSON='[{"name":"ST","status":"in_progress","conclusion":null}]'
_assert_eq "PP5 pending" "pending" "$(pp_get_st_state 800)"
export GH_CHECK_RUNS_JSON='[{"name":"OTHER","status":"completed","conclusion":"success"}]'
_assert_eq "PP5 missing (name mismatch)" "missing" "$(pp_get_st_state 800)"
# merge sha 未解決（PR なし）→ missing
_set_closedby 801 '{"closedByPullRequestsReferences":[]}'
_assert_eq "PP5 missing (no merge sha)" "missing" "$(pp_get_st_state 801)"

# PP6: pp_resolve_merge_sha — MERGED PR の 40-hex oid を解決
_assert_eq "PP6 resolve merge sha" "$_valid_sha" "$(pp_resolve_merge_sha 800)"
_set_prmerge 900 "not-a-sha"
_assert_eq "PP6 invalid sha rejected → fail (empty)" "" "$(pp_resolve_merge_sha 800 || echo "")"
_set_prmerge 900 "$_valid_sha"

# PP7: st-failed 遷移 — ST failure → revert + st-failed 付与 + reopen + comment
_reset
export ST_CHECK_RUN_NAME="ST"
export GH_CHECK_RUNS_JSON='[{"name":"ST","status":"completed","conclusion":"failure","details_url":"https://ci/log/1"}]'
# pp_do_revert は git/remote 依存のため成功を stub（label 状態機械のパリティを検証）
pp_do_revert() { return 0; }
rc=0; pp_handle_st_failure 800 >/dev/null 2>&1 || rc=$?
_assert_eq "PP7 handle_st_failure success" "0" "$rc"
if grep -qE "issue edit 800 .*add-label st-failed" "$GH_CALL_LOG"; then _ok "PP7 st-failed label added"; else _bad "PP7 st-failed label"; fi
if grep -qE "issue edit 800 .*remove-label staged-for-release" "$GH_CALL_LOG"; then _ok "PP7 staged-for-release removed"; else _bad "PP7 staged remove"; fi
if _log_has "$GH_CALL_LOG" "issue reopen 800"; then _ok "PP7 issue reopened"; else _bad "PP7 reopen"; fi
if _log_has "$GH_CALL_LOG" "issue comment 800"; then _ok "PP7 status comment posted"; else _bad "PP7 comment"; fi
_assert_contains "PP7 comment mentions ST log url" "$(cat "$LAST_BODY_FILE")" "https://ci/log/1"

# PP8: pp_handle_st_success — on-demand は label 保持（人間トリガー待ち）
_reset
export PROMOTE_MODE="on-demand"
rc=0; pp_handle_st_success 800 >/dev/null 2>&1 || rc=$?
_assert_eq "PP8 on-demand success → 0" "0" "$rc"
if grep -qE "remove-label staged-for-release" "$GH_CALL_LOG"; then _bad "PP8 on-demand must hold label"; else _ok "PP8 on-demand holds staged-for-release"; fi

# ═════════════════════════════════════════════════════════════════════════════
# Group SH: slot-worker po_* pass-through shim 自動解除
# ═════════════════════════════════════════════════════════════════════════════
echo "== Group SH: slot-worker shim auto-release =="

# path-overlap.sh は既に source 済み → slot-worker.sh を source 後 slot_worker_init を実行しても
# po_* shim は設置されないこと（実 module 関数が優先されること）を検証する。
# 副次的検証: 実 module のみが提供する po_compute_overlap が存在すること。
if declare -F po_compute_overlap >/dev/null 2>&1; then _ok "SH real po_compute_overlap present (module loaded)"; else _bad "SH module not loaded"; fi
# shellcheck source=/dev/null
. "$_SLOT"
_sh_log="$_TMP_ROOT/slot-init.log"
slot_worker_init > "$_sh_log" 2>&1 || true
_sh_out="$(cat "$_sh_log")"
_assert_not_contains "SH slot_worker_init does NOT shim path-overlap" "$_sh_out" "path-overlap("
# 実挙動確認: PATH_OVERLAP_CHECK=true + overlap ありで gate が 1（skip）を返す = shim(常に0)ではない
_reset
export PATH_OVERLAP_CHECK="true"
_set_edit_paths 500 '["local-watcher/","README.md"]'
_set_edit_paths 601 '["local-watcher/bin/z.sh"]'
export GH_ISSUE_LIST_JSON='[{"number":601}]'
rc=0; po_check_dispatch_gate 500 '[{"name":"auto-dev"}]' >/dev/null 2>&1 || rc=$?
_assert_eq "SH real gate returns 1 on overlap (not shim)" "1" "$rc"

# ─── summary ───
echo ""
echo "════════════════════════════════════════"
printf 'path-overlap-promote driver: %d passed, %d failed\n' "$_pass" "$_fail"
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED:\n'
  for f in "${_failed[@]}"; do printf '  - %s\n' "$f"; done
  exit 1
fi
echo "ALL PASS"
exit 0
