#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# auto-merge-driver.sh — auto-merge ファミリ 4 モジュールの plain bash driver（M5-2 / #52）
#
#   対象モジュール:
#     - modules/auto-merge.sh         : 実装 PR の native auto-merge アーム（#352）
#     - modules/auto-merge-design.sh  : 設計 PR の native auto-merge アーム（#354）
#     - modules/auto-merge-disarm.sh  : terminal ラベル遷移時の disarm（#434）
#     - modules/auto-merge-merged.sh  : armed PR の実 merge 完了検知 + 後処理（#388）
#
#   検証観点（Issue #52 受入基準）:
#     1. AND 二重 opt-in ゲート（FULL_AUTO_ENABLED × AUTO_MERGE_ENABLED の 4 通り。
#        gate OFF は gh API ゼロ呼び出しで no-op）
#     2. 実装 PR / 設計 PR のアーム（head パターン分岐 / impl↔design の相互非干渉）
#     3. terminal ラベル（qwen-failed / needs-decisions）で arm 済み PR を disarm
#     4. merged 検出 → 後処理（pending state file の生成・削除・保持 / merged 通知）
#     5. Qwen 適応の配線（qwen-failed / needs-decisions ラベル値 / ^qwen/issue-*-impl・
#        ^qwen/issue-*-design head パターン / sn_notify・amm_save_pending の declare -F guard）
#
#   実装方針（既存 17 driver パターンの踏襲）:
#     - 実 gh API を叩かないよう PATH shadowing（fake gh）を使う。fake gh は全呼び出しを
#       $GH_CALL_LOG に記録し、subcommand / フラグごとに fixture を返す。
#     - auto-merge は本体側で直接 git を触らない（native auto-merge を GitHub に委譲）ため、
#       使い捨て git repo は不要。pending state は使い捨て tmp ディレクトリで検証する。
#     - `full_auto_enabled`（本体 qwen-issue-watcher.sh 常駐 helper）は driver 内で本体と
#       同一定義を供給する。`sn_notify`（slack-notify.sh / M6-4 未移植）はテスト時のみ
#       fake を差し込み、guard 経由の通知経路を検証する。
#
#   配置: tests/local-watcher/auto-merge/auto-merge-driver.sh
#   依存: bash 4+, jq, timeout, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN_SRC="$_REPO_ROOT/local-watcher/bin"
_AM_SRC="$_BIN_SRC/modules/auto-merge.sh"
_AMD_SRC="$_BIN_SRC/modules/auto-merge-design.sh"
_AMX_SRC="$_BIN_SRC/modules/auto-merge-disarm.sh"
_AMM_SRC="$_BIN_SRC/modules/auto-merge-merged.sh"

for f in "$_AM_SRC" "$_AMD_SRC" "$_AMX_SRC" "$_AMM_SRC"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-am-XXXXXX)"
cleanup() { rm -rf "$_TMP_ROOT"; }
trap cleanup EXIT
mkdir -p "$_TMP_ROOT/logs"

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
_assert_file_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then _ok "$label"; else
    _bad "$label"; printf '    expected file %s to contain: %q\n' "$file" "$needle" >&2
    [ -f "$file" ] && sed 's/^/      /' "$file" | head -40 >&2; fi
}
_assert_file_not_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then
    _bad "$label"; printf '    expected file %s NOT to contain: %q\n' "$file" "$needle" >&2
  else _ok "$label"; fi
}
_assert_empty_file() {
  local label="$1" file="$2"
  if [ ! -s "$file" ]; then _ok "$label"; else
    _bad "$label"; printf '    expected empty file %s but got:\n' "$file" >&2
    sed 's/^/      /' "$file" | head -20 >&2; fi
}
_assert_exists() {
  local label="$1" path="$2"
  if [ -e "$path" ]; then _ok "$label"; else
    _bad "$label"; printf '    expected path to exist: %q\n' "$path" >&2; fi
}
_assert_absent() {
  local label="$1" path="$2"
  if [ ! -e "$path" ]; then _ok "$label"; else
    _bad "$label"; printf '    expected path to be absent: %q\n' "$path" >&2; fi
}

# ─── fake gh（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"

# fake gh: 全呼び出しを $GH_CALL_LOG に記録し、subcommand ごとに fixture を返す。
#   - pr list  → $GH_PR_LIST_FILE（無ければ []）。$GH_LIST_FAIL=1 で取得失敗（exit 1）を再現
#   - pr view <N> --json ... → $GH_PR_VIEW_DIR/pr-<N>.json（無ければ OPEN 既定）。
#       $GH_VIEW_FAIL に N が含まれれば gh pr view 失敗（exit 1）
#   - pr merge --auto ...     → log-only。$GH_MERGE_FAIL に N が含まれれば exit 1、
#       $GH_MERGE_PROTECT に N が含まれれば branch protection 拒否メッセージ + exit 1
#   - pr merge --disable-auto → log-only。$GH_DISARM_FAIL に N が含まれれば exit 1
#   - pr edit / comment       → log-only
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"; fi
_readf() { if [ -n "${1:-}" ] && [ -f "${1:-}" ]; then cat "$1"; else printf '%s' "$2"; fi; }
case "${1:-}" in
  pr)
    case "${2:-}" in
      list)
        if [ "${GH_LIST_FAIL:-0}" = "1" ]; then echo "gh: HTTP 500 list boom" >&2; exit 1; fi
        _readf "${GH_PR_LIST_FILE:-}" '[]'
        ;;
      view)
        num="${3:-}"
        case ",${GH_VIEW_FAIL:-}," in *",${num},"*) echo "gh: HTTP 500 view boom" >&2; exit 1 ;; esac
        if [ -n "${GH_PR_VIEW_DIR:-}" ] && [ -f "${GH_PR_VIEW_DIR}/pr-${num}.json" ]; then
          cat "${GH_PR_VIEW_DIR}/pr-${num}.json"
        else
          printf '%s' '{"state":"OPEN","mergedAt":null,"mergeCommit":null,"url":""}'
        fi
        ;;
      merge)
        is_disarm=0; num=""
        for a in "$@"; do case "$a" in --disable-auto) is_disarm=1 ;; esac; done
        # `--` の後ろの数値のみの引数を PR 番号とみなす
        for a in "$@"; do case "$a" in ''|*[!0-9]*) : ;; *) num="$a" ;; esac; done
        if [ "$is_disarm" -eq 1 ]; then
          case ",${GH_DISARM_FAIL:-}," in *",${num},"*) echo "gh: HTTP 500 disarm boom" >&2; exit 1 ;; esac
        else
          case ",${GH_MERGE_PROTECT:-}," in *",${num},"*) echo "gh: branch protection rule: auto merge is not permitted" >&2; exit 1 ;; esac
          case ",${GH_MERGE_FAIL:-}," in *",${num},"*) echo "gh: HTTP 500 merge boom" >&2; exit 1 ;; esac
        fi
        exit 0
        ;;
      edit|comment) : ;;
    esac ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

export PATH="$_FAKE_BIN:$PATH"

# ─── 共通 source / config ヘルパ ───
# 本体 qwen-issue-watcher.sh 常駐の full_auto_enabled を本体と同一定義で供給し、
# 4 モジュールを現在のサブシェルに source する。
_src() {
  full_auto_enabled() {
    case "${FULL_AUTO_ENABLED:-false}" in
      true) return 0 ;;
      *)    return 1 ;;
    esac
  }
  # shellcheck source=/dev/null
  . "$_AM_SRC"
  # shellcheck source=/dev/null
  . "$_AMD_SRC"
  # shellcheck source=/dev/null
  . "$_AMX_SRC"
  # shellcheck source=/dev/null
  . "$_AMM_SRC"
}

# watcher-config.sh の解決値相当（module 側は同一シェルで遅延束縛参照するため export 不要）。
# shellcheck disable=SC2034
_cfg() {
  REPO="o/r"
  REPO_SLUG="o-r"
  LABEL_READY="ready-for-review"
  LABEL_FAILED="qwen-failed"
  LABEL_NEEDS_DECISIONS="needs-decisions"
  LABEL_NEEDS_ITERATION="needs-iteration"
  AUTO_MERGE_ENABLED="false"
  AUTO_MERGE_MAX_PRS=10
  AUTO_MERGE_GIT_TIMEOUT=30
  AUTO_MERGE_HEAD_PATTERN='^qwen/issue-.*-impl'
  AUTO_MERGE_DESIGN_ENABLED="false"
  AUTO_MERGE_DESIGN_MAX_PRS=10
  AUTO_MERGE_DESIGN_GIT_TIMEOUT=30
  AUTO_MERGE_DESIGN_HEAD_PATTERN='^qwen/issue-.*-design'
  AUTO_MERGE_DISARM_MAX_PRS=10
  FULL_AUTO_ENABLED="false"
  SLACK_NOTIFY_ENABLED="false"
  SLACK_NOTIFY_MERGED_ENABLED="false"
  AUTO_MERGE_MERGED_MAX_CHECKS=50
  AUTO_MERGE_MERGED_GH_TIMEOUT=30
  AUTO_MERGE_MERGED_STATE_DIR="$_TMP_ROOT/state-default"
  LOG_DIR="$_TMP_ROOT/logs"
}

# ─── PR fixture ヘルパ ───
# _mkpr <number> <head> <mergeable> <draft:true|false> <armed:0|1> <state:OPEN|MERGED|CLOSED> [labels_csv]
#   → 1 PR の JSON オブジェクト（1 行）を stdout に出す
_mkpr() {
  local n="$1" head="$2" mergeable="$3" draft="$4" armed="$5" state="$6" labels_csv="${7:-}"
  local labels_json amr
  labels_json=$(printf '%s' "$labels_csv" | tr ',' '\n' | jq -R 'select(length>0)|{name:.}' | jq -s -c '.')
  if [ "$armed" = "1" ]; then amr='{"enabledAt":"2026-01-01T00:00:00Z"}'; else amr='null'; fi
  jq -c -n --argjson n "$n" --arg h "$head" --arg m "$mergeable" \
     --argjson draft "$draft" --argjson labels "$labels_json" --argjson amr "$amr" --arg st "$state" \
    '{number:$n, headRefName:$h, headRefOid:("sha"+($n|tostring)), baseRefName:"main",
      mergeable:$m, labels:$labels, url:("https://github.com/o/r/pull/"+($n|tostring)),
      isDraft:$draft, headRepositoryOwner:{login:"o"}, autoMergeRequest:$amr, state:$st}'
}
# _mklist <pr-json>... → JSON 配列（1 行）を stdout に出す
_mklist() { printf '%s\n' "$@" | jq -s -c '.'; }

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 1: 純粋関数（gate 正規化 / should 判定）==="
# ═════════════════════════════════════════════════════════════════════════════

# am_resolve_gate_enabled: =true 厳密一致のみ ON
for v in true True TRUE 1 on yes false "" 0 nope; do
  rc=0; ( _src; _cfg; AUTO_MERGE_ENABLED="$v" am_resolve_gate_enabled ) >/dev/null 2>&1 || rc=$?
  if [ "$v" = "true" ]; then _assert_eq "am_resolve_gate_enabled: '$v' → ON(rc0)" "0" "$rc"; \
  else _assert_eq "am_resolve_gate_enabled: '$v' → OFF(rc1)" "1" "$rc"; fi
done
# amd_resolve_gate_enabled: 同様に =true のみ ON
rc=0; ( _src; _cfg; AUTO_MERGE_DESIGN_ENABLED="true" amd_resolve_gate_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "amd_resolve_gate_enabled: 'true' → ON(rc0)" "0" "$rc"
rc=0; ( _src; _cfg; AUTO_MERGE_DESIGN_ENABLED="1" amd_resolve_gate_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "amd_resolve_gate_enabled: '1' → OFF(rc1)" "1" "$rc"

# amm_resolve_gate_enabled: SLACK_NOTIFY_ENABLED AND SLACK_NOTIFY_MERGED_ENABLED の AND
rc=0; ( _src; _cfg; SLACK_NOTIFY_ENABLED="true" SLACK_NOTIFY_MERGED_ENABLED="true" amm_resolve_gate_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "amm_resolve_gate_enabled: 両 true → ON(rc0)" "0" "$rc"
rc=0; ( _src; _cfg; SLACK_NOTIFY_ENABLED="true" SLACK_NOTIFY_MERGED_ENABLED="false" amm_resolve_gate_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "amm_resolve_gate_enabled: merged=false → OFF(rc1)" "1" "$rc"
rc=0; ( _src; _cfg; SLACK_NOTIFY_ENABLED="false" SLACK_NOTIFY_MERGED_ENABLED="true" amm_resolve_gate_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "amm_resolve_gate_enabled: notify=false → OFF(rc1)" "1" "$rc"

# am_should_enable_for_pr の rc 分岐
_impl_ok=$(_mkpr 100 "qwen/issue-100-impl-x" "MERGEABLE" false 0 OPEN "ready-for-review")
rc=0; ( _src; _cfg; am_should_enable_for_pr "$_impl_ok" ) >/dev/null 2>&1 || rc=$?
_assert_eq "am_should_enable_for_pr: 適格 impl PR → rc0" "0" "$rc"
_impl_armed=$(_mkpr 101 "qwen/issue-101-impl-x" "MERGEABLE" false 1 OPEN "ready-for-review")
rc=0; ( _src; _cfg; am_should_enable_for_pr "$_impl_armed" ) >/dev/null 2>&1 || rc=$?
_assert_eq "am_should_enable_for_pr: 既 arm 済み → rc2(冪等 skip)" "2" "$rc"
_impl_conflict=$(_mkpr 102 "qwen/issue-102-impl-x" "CONFLICTING" false 0 OPEN "ready-for-review")
rc=0; ( _src; _cfg; am_should_enable_for_pr "$_impl_conflict" ) >/dev/null 2>&1 || rc=$?
_assert_eq "am_should_enable_for_pr: CONFLICTING → rc1(対象外)" "1" "$rc"
_impl_failed=$(_mkpr 103 "qwen/issue-103-impl-x" "MERGEABLE" false 0 OPEN "ready-for-review,qwen-failed")
rc=0; ( _src; _cfg; am_should_enable_for_pr "$_impl_failed" ) >/dev/null 2>&1 || rc=$?
_assert_eq "am_should_enable_for_pr: qwen-failed 付き → rc1(除外)" "1" "$rc"
_impl_noready=$(_mkpr 104 "qwen/issue-104-impl-x" "MERGEABLE" false 0 OPEN "bug")
rc=0; ( _src; _cfg; am_should_enable_for_pr "$_impl_noready" ) >/dev/null 2>&1 || rc=$?
_assert_eq "am_should_enable_for_pr: ready-for-review 無し → rc1" "1" "$rc"
_design_as_impl=$(_mkpr 105 "qwen/issue-105-design-x" "MERGEABLE" false 0 OPEN "ready-for-review")
rc=0; ( _src; _cfg; am_should_enable_for_pr "$_design_as_impl" ) >/dev/null 2>&1 || rc=$?
_assert_eq "am_should_enable_for_pr: design head → rc1(pattern mismatch)" "1" "$rc"

# amx_should_disarm_for_pr の rc 分岐
_dis_target=$(_mkpr 200 "qwen/issue-200-impl-x" "MERGEABLE" false 1 OPEN "qwen-failed")
rc=0; ( _src; _cfg; amx_should_disarm_for_pr "$_dis_target" ) >/dev/null 2>&1 || rc=$?
_assert_eq "amx_should_disarm_for_pr: arm済+qwen-failed+open → rc0(対象)" "0" "$rc"
_dis_noterm=$(_mkpr 201 "qwen/issue-201-impl-x" "MERGEABLE" false 1 OPEN "ready-for-review")
rc=0; ( _src; _cfg; amx_should_disarm_for_pr "$_dis_noterm" ) >/dev/null 2>&1 || rc=$?
_assert_eq "amx_should_disarm_for_pr: arm済だが terminal ラベル無し → rc1" "1" "$rc"
_dis_unarmed=$(_mkpr 202 "qwen/issue-202-impl-x" "MERGEABLE" false 0 OPEN "qwen-failed")
rc=0; ( _src; _cfg; amx_should_disarm_for_pr "$_dis_unarmed" ) >/dev/null 2>&1 || rc=$?
_assert_eq "amx_should_disarm_for_pr: 未 arm → rc1(no-op 前提)" "1" "$rc"
_dis_merged=$(_mkpr 203 "qwen/issue-203-impl-x" "MERGEABLE" false 1 MERGED "qwen-failed")
rc=0; ( _src; _cfg; amx_should_disarm_for_pr "$_dis_merged" ) >/dev/null 2>&1 || rc=$?
_assert_eq "amx_should_disarm_for_pr: 既に MERGED → rc1(open でない)" "1" "$rc"
_dis_needs=$(_mkpr 204 "qwen/issue-204-design-x" "MERGEABLE" false 1 OPEN "needs-decisions")
rc=0; ( _src; _cfg; amx_should_disarm_for_pr "$_dis_needs" ) >/dev/null 2>&1 || rc=$?
_assert_eq "amx_should_disarm_for_pr: arm済+needs-decisions → rc0(対象)" "0" "$rc"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 2: process_auto_merge AND 二重 opt-in ゲート（4 通り）==="
# ═════════════════════════════════════════════════════════════════════════════
_run_am() { # $1=dir $2=full $3=enabled ; PR fixture=$4
  local d="$1"; mkdir -p "$d"; : > "$d/gh.log"
  _mklist "$4" > "$d/prlist.json"
  ( _src; _cfg
    FULL_AUTO_ENABLED="$2" AUTO_MERGE_ENABLED="$3" \
    GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
      process_auto_merge ) >"$d/out.log" 2>&1 || true
}
_pr_impl=$(_mkpr 300 "qwen/issue-300-impl-x" "MERGEABLE" false 0 OPEN "ready-for-review")

_run_am "$_TMP_ROOT/g1" false false "$_pr_impl"
_assert_empty_file "gate(F=off,E=off): gh 呼び出しゼロ(no-op)" "$_TMP_ROOT/g1/gh.log"
_run_am "$_TMP_ROOT/g2" false true "$_pr_impl"
_assert_empty_file "gate(F=off,E=on): kill switch で gh 呼び出しゼロ" "$_TMP_ROOT/g2/gh.log"
_run_am "$_TMP_ROOT/g3" true false "$_pr_impl"
_assert_empty_file "gate(F=on,E=off): gh 呼び出しゼロ" "$_TMP_ROOT/g3/gh.log"
_assert_file_contains "gate(F=on,E=off): suppression ログ" "$_TMP_ROOT/g3/out.log" "suppressed by AUTO_MERGE_ENABLED gate"
_run_am "$_TMP_ROOT/g4" true true "$_pr_impl"
_assert_file_contains "gate(F=on,E=on): gh pr list 実行" "$_TMP_ROOT/g4/gh.log" "gh pr list"
_assert_file_contains "gate(F=on,E=on): PR #300 を arm(--auto --squash --delete-branch)" \
  "$_TMP_ROOT/g4/gh.log" "gh pr merge --repo o/r --auto --squash --delete-branch -- 300"
_assert_file_contains "gate(F=on,E=on): サマリ enabled=1" "$_TMP_ROOT/g4/out.log" "enabled=1,"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 3: process_auto_merge_design AND ゲート + head 分岐 ==="
# ═════════════════════════════════════════════════════════════════════════════
_run_amd() { # $1=dir $2=full $3=enabled ; PR fixture=$4
  local d="$1"; mkdir -p "$d"; : > "$d/gh.log"
  _mklist "$4" > "$d/prlist.json"
  ( _src; _cfg
    FULL_AUTO_ENABLED="$2" AUTO_MERGE_DESIGN_ENABLED="$3" \
    GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
      process_auto_merge_design ) >"$d/out.log" 2>&1 || true
}
_pr_design=$(_mkpr 400 "qwen/issue-400-design-x" "MERGEABLE" false 0 OPEN "")

_run_amd "$_TMP_ROOT/d1" false true "$_pr_design"
_assert_empty_file "design gate(F=off,E=on): kill switch で no-op" "$_TMP_ROOT/d1/gh.log"
_run_amd "$_TMP_ROOT/d2" true false "$_pr_design"
_assert_file_contains "design gate(F=on,E=off): suppression ログ" "$_TMP_ROOT/d2/out.log" "suppressed by AUTO_MERGE_DESIGN_ENABLED gate"
_assert_empty_file "design gate(F=on,E=off): gh 呼び出しゼロ" "$_TMP_ROOT/d2/gh.log"
_run_amd "$_TMP_ROOT/d3" true true "$_pr_design"
_assert_file_contains "design gate(F=on,E=on): 設計 PR #400 を arm" \
  "$_TMP_ROOT/d3/gh.log" "gh pr merge --repo o/r --auto --squash --delete-branch -- 400"
_assert_file_contains "design gate(F=on,E=on): サマリ enabled=1" "$_TMP_ROOT/d3/out.log" "enabled=1,"

# head 分岐: 実装 PR を design processor に流しても arm されない（client-side jq で除外）
_run_amd "$_TMP_ROOT/d4" true true "$_pr_impl"
_assert_file_not_contains "design processor: impl PR(#300) は arm されない" \
  "$_TMP_ROOT/d4/gh.log" "--auto --squash"
_assert_file_contains "design processor: impl PR 混入時 enabled=0" "$_TMP_ROOT/d4/out.log" "enabled=0,"

# head 分岐: 設計 PR を impl processor に流しても arm されない
_run_am "$_TMP_ROOT/d5" true true "$_pr_design"
_assert_file_not_contains "impl processor: design PR(#400) は arm されない" \
  "$_TMP_ROOT/d5/gh.log" "--auto --squash"

# needs-iteration 付き設計 PR は除外（server-side + client 側判定）
_pr_design_iter=$(_mkpr 401 "qwen/issue-401-design-x" "MERGEABLE" false 0 OPEN "needs-iteration")
_run_amd "$_TMP_ROOT/d6" true true "$_pr_design_iter"
_assert_file_not_contains "design processor: needs-iteration 付きは arm しない" \
  "$_TMP_ROOT/d6/gh.log" "--auto --squash"

# arm 失敗（branch protection 拒否）→ repo-config-rejected WARN + failed=1
_run_am_fail() {
  local d="$_TMP_ROOT/amfail"; mkdir -p "$d"; : > "$d/gh.log"
  _mklist "$_pr_impl" > "$d/prlist.json"
  ( _src; _cfg
    FULL_AUTO_ENABLED=true AUTO_MERGE_ENABLED=true \
    GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" GH_MERGE_PROTECT="300" \
      process_auto_merge ) >"$d/out.log" 2>&1 || true
  _assert_file_contains "arm 失敗(branch protection): repo-config-rejected WARN" \
    "$d/out.log" "repo-config-rejected"
  _assert_file_contains "arm 失敗: サマリ failed=1" "$d/out.log" "failed=1,"
}
_run_am_fail

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 4: process_auto_merge_disarm（terminal ラベルで disarm）==="
# ═════════════════════════════════════════════════════════════════════════════
_run_amx() { # $1=dir $2=full $3=am_enabled $4=amd_enabled ; PR list fixture=$5
  local d="$1"; mkdir -p "$d"; : > "$d/gh.log"
  printf '%s' "$5" > "$d/prlist.json"
  ( _src; _cfg
    FULL_AUTO_ENABLED="$2" AUTO_MERGE_ENABLED="$3" AUTO_MERGE_DESIGN_ENABLED="$4" \
    GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
      process_auto_merge_disarm ) >"$d/out.log" 2>&1 || true
}
# 混在 fixture: 500=arm済+qwen-failed(対象) / 501=arm済+ラベル無し(非対象) /
#               502=未arm+needs-decisions(非対象) / 503=arm済+needs-decisions+design(対象)
_dx_list=$(_mklist \
  "$(_mkpr 500 "qwen/issue-500-impl-x"   "MERGEABLE" false 1 OPEN "qwen-failed")" \
  "$(_mkpr 501 "qwen/issue-501-impl-x"   "MERGEABLE" false 1 OPEN "ready-for-review")" \
  "$(_mkpr 502 "qwen/issue-502-impl-x"   "MERGEABLE" false 0 OPEN "needs-decisions")" \
  "$(_mkpr 503 "qwen/issue-503-design-x" "MERGEABLE" false 1 OPEN "needs-decisions")" )

_run_amx "$_TMP_ROOT/x_off" false true true "$_dx_list"
_assert_empty_file "disarm gate OFF(kill switch): gh 呼び出しゼロ" "$_TMP_ROOT/x_off/gh.log"

_run_amx "$_TMP_ROOT/x_noarm" true false false "$_dx_list"
_assert_empty_file "disarm gate OFF(両 arm 源 OFF): gh 呼び出しゼロ" "$_TMP_ROOT/x_noarm/gh.log"

_run_amx "$_TMP_ROOT/x_on" true true true "$_dx_list"
_assert_file_contains "disarm: #500(arm済+qwen-failed) を disable-auto" \
  "$_TMP_ROOT/x_on/gh.log" "gh pr merge --repo o/r --disable-auto -- 500"
_assert_file_contains "disarm: #503(arm済+needs-decisions,design) を disable-auto" \
  "$_TMP_ROOT/x_on/gh.log" "gh pr merge --repo o/r --disable-auto -- 503"
_assert_file_not_contains "disarm: #501(ラベル無し) は disarm しない" \
  "$_TMP_ROOT/x_on/gh.log" "disable-auto -- 501"
_assert_file_not_contains "disarm: #502(未 arm) は disarm しない" \
  "$_TMP_ROOT/x_on/gh.log" "disable-auto -- 502"
_assert_file_contains "disarm: サマリ disarmed=2" "$_TMP_ROOT/x_on/out.log" "disarmed=2,"

# disarm 失敗は fail-open（1 件失敗しても残りを継続）
_run_amx_fail() {
  local d="$_TMP_ROOT/x_fail"; mkdir -p "$d"; : > "$d/gh.log"
  printf '%s' "$_dx_list" > "$d/prlist.json"
  ( _src; _cfg
    FULL_AUTO_ENABLED=true AUTO_MERGE_ENABLED=true AUTO_MERGE_DESIGN_ENABLED=true \
    GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" GH_DISARM_FAIL="500" \
      process_auto_merge_disarm ) >"$d/out.log" 2>&1 || true
  _assert_file_contains "disarm 失敗(#500): WARN 出力" "$d/out.log" "auto-merge disarm failed"
  _assert_file_contains "disarm 失敗後も #503 は継続処理" "$d/gh.log" "disable-auto -- 503"
  _assert_file_contains "disarm 失敗: サマリ disarmed=1, failed=1" "$d/out.log" "disarmed=1, failed=1"
}
_run_amx_fail

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 5: process_auto_merge_merged（merged 検出 + 後処理）==="
# ═════════════════════════════════════════════════════════════════════════════

# (a) merged gate OFF では amm_save_pending が state file を書かない（後方互換）
d="$_TMP_ROOT/m_gateoff"; mkdir -p "$d"
_state_off="$d/state"
( _src; _cfg
  SLACK_NOTIFY_ENABLED=false SLACK_NOTIFY_MERGED_ENABLED=false \
  AUTO_MERGE_MERGED_STATE_DIR="$_state_off" \
    amm_save_pending 600 "auto-merge-merged" "qwen/issue-600-impl-x" "sha600" "https://github.com/o/r/pull/600" ) >/dev/null 2>&1 || true
_assert_absent "merged gate OFF: state file を書かない(NFR 4.1)" "$_state_off/pr-600.json"

# (b) merged gate ON: amm_save_pending が pending state を生成
d="$_TMP_ROOT/m_save"; mkdir -p "$d"
_state_on="$d/state"
( _src; _cfg
  SLACK_NOTIFY_ENABLED=true SLACK_NOTIFY_MERGED_ENABLED=true \
  AUTO_MERGE_MERGED_STATE_DIR="$_state_on" \
    amm_save_pending 601 "auto-merge-merged" "qwen/issue-601-impl-x" "sha601" "https://github.com/o/r/pull/601" ) >/dev/null 2>&1 || true
_assert_exists "merged gate ON: pending state file を生成" "$_state_on/pr-601.json"

# (c) MERGED 検出 → sn_notify(merged) + state file 削除
d="$_TMP_ROOT/m_merged"; mkdir -p "$d/state" "$d/view"
: > "$d/gh.log"; : > "$d/sn.log"
printf '%s\n' '{"pr":602,"event_type":"auto-merge-merged","head_ref":"qwen/issue-602-impl-x","head_sha":"sha602","url":"https://github.com/o/r/pull/602","armed_at":"2026-01-01T00:00:00Z"}' > "$d/state/pr-602.json"
printf '%s' '{"state":"MERGED","mergedAt":"2026-07-06T10:00:00Z","mergeCommit":{"oid":"abc"},"url":"https://github.com/o/r/pull/602"}' > "$d/view/pr-602.json"
( _src; _cfg
  sn_notify() { printf 'sn_notify %s\n' "$*" >> "$SN_LOG"; }
  SLACK_NOTIFY_ENABLED=true SLACK_NOTIFY_MERGED_ENABLED=true \
  AUTO_MERGE_MERGED_STATE_DIR="$d/state" \
  GH_CALL_LOG="$d/gh.log" GH_PR_VIEW_DIR="$d/view" SN_LOG="$d/sn.log" \
    process_auto_merge_merged ) >"$d/out.log" 2>&1 || true
_assert_file_contains "merged 検出: gh pr view で観測" "$d/gh.log" "gh pr view 602"
_assert_file_contains "merged 検出: merged detected ログ" "$d/out.log" "merged detected"
_assert_file_contains "merged 検出: sn_notify に result=merged を通知" "$d/sn.log" "auto-merge-merged 602"
_assert_file_contains "merged 検出: sn_notify に merged token" "$d/sn.log" "merged"
_assert_absent "merged 検出: 後処理で pending state file を削除" "$d/state/pr-602.json"

# (d) CLOSED(未 merge) → 通知せず state 削除
d="$_TMP_ROOT/m_closed"; mkdir -p "$d/state" "$d/view"
: > "$d/sn.log"
printf '%s\n' '{"pr":603,"event_type":"auto-merge-design-merged","head_ref":"qwen/issue-603-design-x","head_sha":"sha603","url":"https://github.com/o/r/pull/603","armed_at":"2026-01-01T00:00:00Z"}' > "$d/state/pr-603.json"
printf '%s' '{"state":"CLOSED","mergedAt":null,"mergeCommit":null,"url":"https://github.com/o/r/pull/603"}' > "$d/view/pr-603.json"
( _src; _cfg
  sn_notify() { printf 'sn_notify %s\n' "$*" >> "$SN_LOG"; }
  SLACK_NOTIFY_ENABLED=true SLACK_NOTIFY_MERGED_ENABLED=true \
  AUTO_MERGE_MERGED_STATE_DIR="$d/state" GH_PR_VIEW_DIR="$d/view" SN_LOG="$d/sn.log" \
    process_auto_merge_merged ) >"$d/out.log" 2>&1 || true
_assert_absent "CLOSED: pending state を削除" "$d/state/pr-603.json"
_assert_empty_file "CLOSED: merged 通知は送らない" "$d/sn.log"
_assert_file_contains "CLOSED: closed without merge ログ" "$d/out.log" "closed without merge"

# (e) OPEN(未 merge) → state 維持（次サイクル）
d="$_TMP_ROOT/m_open"; mkdir -p "$d/state" "$d/view"
printf '%s\n' '{"pr":604,"event_type":"auto-merge-merged","head_ref":"qwen/issue-604-impl-x","head_sha":"sha604","url":"https://github.com/o/r/pull/604","armed_at":"2026-01-01T00:00:00Z"}' > "$d/state/pr-604.json"
printf '%s' '{"state":"OPEN","mergedAt":null,"mergeCommit":null,"url":"https://github.com/o/r/pull/604"}' > "$d/view/pr-604.json"
( _src; _cfg
  SLACK_NOTIFY_ENABLED=true SLACK_NOTIFY_MERGED_ENABLED=true \
  AUTO_MERGE_MERGED_STATE_DIR="$d/state" GH_PR_VIEW_DIR="$d/view" \
    process_auto_merge_merged ) >"$d/out.log" 2>&1 || true
_assert_exists "OPEN: pending state を維持(次サイクル再試行)" "$d/state/pr-604.json"

# (f) 統合: process_auto_merge が arm 成功時に amm_save_pending で pending を積む
d="$_TMP_ROOT/m_integration"; mkdir -p "$d/state"; : > "$d/gh.log"
_mklist "$(_mkpr 605 "qwen/issue-605-impl-x" "MERGEABLE" false 0 OPEN "ready-for-review")" > "$d/prlist.json"
( _src; _cfg
  FULL_AUTO_ENABLED=true AUTO_MERGE_ENABLED=true \
  SLACK_NOTIFY_ENABLED=true SLACK_NOTIFY_MERGED_ENABLED=true \
  AUTO_MERGE_MERGED_STATE_DIR="$d/state" \
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
    process_auto_merge ) >"$d/out.log" 2>&1 || true
_assert_exists "統合: arm 成功で pending state を保存(auto-merge → auto-merge-merged 連携)" "$d/state/pr-605.json"
_assert_file_contains "統合: pending registered ログ" "$d/out.log" "pending registered"

# (g) process_auto_merge_merged gate OFF → gh 呼び出しゼロ（pending があっても観測しない）
d="$_TMP_ROOT/m_procoff"; mkdir -p "$d/state"; : > "$d/gh.log"
printf '%s\n' '{"pr":606,"event_type":"auto-merge-merged","url":"u","armed_at":"x"}' > "$d/state/pr-606.json"
( _src; _cfg
  SLACK_NOTIFY_ENABLED=false SLACK_NOTIFY_MERGED_ENABLED=false \
  AUTO_MERGE_MERGED_STATE_DIR="$d/state" GH_CALL_LOG="$d/gh.log" \
    process_auto_merge_merged ) >"$d/out.log" 2>&1 || true
_assert_empty_file "merged processor gate OFF: gh pr view ゼロ呼び出し" "$d/gh.log"

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
