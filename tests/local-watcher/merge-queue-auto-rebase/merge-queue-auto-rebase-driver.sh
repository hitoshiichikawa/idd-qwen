#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# merge-queue-auto-rebase-driver.sh — merge-queue.sh + auto-rebase.sh の plain bash driver（M5-1）
#
#   対象モジュール:
#     - modules/merge-queue.sh : Phase A（approve 済み PR の順次 rebase+push / conflict 検知）
#                                + Phase A Re-check（needs-rebase 自動解除）
#     - modules/auto-rebase.sh : Phase D（needs-rebase PR の Qwen rebase / mechanical・semantic
#                                分類 / D-12 semantic 解決 + Reviewer 再トリガー）
#     - bin/auto-rebase-prompt.tmpl : Phase D prompt（プレースホルダ展開の検証対象）
#
#   検証観点（Issue #51 受入基準）:
#     1. merge queue: approve 済み PR を base 更新順（fetch 順）に処理（複数 PR の順序、
#        mergeable/dirty 分岐、上限 overflow 持ち越し）
#     2. conflict 検出 → needs-rebase 付与 → 自動 rebase 成功 → ラベル解除の遷移
#     3. 機械的 conflict 解決（実際に conflict する 2 branch を使い捨て repo で再現）
#     4. semantic conflict → LLM 解決（fake qwen が conflict marker を除去する動作を模擬）
#        → Reviewer 再トリガー（AUTO_REBASE_SEMANTIC=qwen + FULL_AUTO_ENABLED=true の
#        opt-in 分岐 / pr-reviewer.sh の sha 単位 marker 契約）
#     5. rebase 失敗時の安全側動作（元 branch 非破壊 / force-with-lease 拒否 /
#        working tree 復元）
#     6. Qwen 適応の配線（qwen_run_stage 契約 / AUTO_REBASE_MODEL・MAX_TURNS・WALL_TIME /
#        exit 53 tolerance / idd-qwen: marker / enum 値 qwen）
#
#   実装方針（既存 16 driver パターンの踏襲）:
#     - 実 qwen / gh API を叩かないよう PATH shadowing（fake qwen / fake gh）を使う。
#       fake qwen は QWEN_AR_MODE（resolve / noop / dirty / remote-advance）で
#       conflict 解消挙動を再現し、resolve は **実 git rebase を実行して conflict marker を
#       除去** する（union 解決）。fake gh は全呼び出しを $GH_CALL_LOG に記録し fixture を返す。
#     - git 状態機械は使い捨て bare origin + clone で offline に検証する（本物の
#       git rebase / conflict / force-with-lease を再現）。
#
#   配置: tests/local-watcher/merge-queue-auto-rebase/merge-queue-auto-rebase-driver.sh
#   依存: bash 4+, git, jq, timeout, mktemp, sed, awk
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN_SRC="$_REPO_ROOT/local-watcher/bin"
_CORE_UTILS_SRC="$_BIN_SRC/modules/core_utils.sh"
_MQ_SRC="$_BIN_SRC/modules/merge-queue.sh"
_AR_SRC="$_BIN_SRC/modules/auto-rebase.sh"
_PRR_SRC="$_BIN_SRC/modules/pr-reviewer.sh"
_AR_TMPL="$_BIN_SRC/auto-rebase-prompt.tmpl"

for f in "$_CORE_UTILS_SRC" "$_MQ_SRC" "$_AR_SRC" "$_PRR_SRC" "$_AR_TMPL"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-mq-ar-XXXXXX)"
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
# file 内で needle1 の行が needle2 の行より先に現れることを検証（処理順序の検証用）
_assert_order() {
  local label="$1" file="$2" first="$3" second="$4"
  local l1 l2
  l1=$(grep -nF -- "$first" "$file" 2>/dev/null | head -1 | cut -d: -f1 || true)
  l2=$(grep -nF -- "$second" "$file" 2>/dev/null | head -1 | cut -d: -f1 || true)
  if [ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ]; then _ok "$label"; else
    _bad "$label"; printf '    first=%q@%s second=%q@%s\n' "$first" "${l1:-?}" "$second" "${l2:-?}" >&2; fi
}

# ─── fake CLI 群（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"

# fake qwen: ar_run_qwen_rebase → qwen_run_stage 経由の rebase 実行 LLM を再現する。
#   - 全呼び出しを $QWEN_CALL_LOG に記録（qwen_run_stage 契約の検証用）
#   - QWEN_AR_MODE=resolve        → CWD（head branch checkout 済み）で実 git rebase を実行し、
#                                    conflict は marker 行（<<<<<<< / ======= / >>>>>>>）を
#                                    除去する union 解決で解消して --continue（semantic LLM
#                                    解決の模擬）
#   - QWEN_AR_MODE=remote-advance → resolve と同じ + 完了後に別 clone から origin の head
#                                    branch へ外部 commit を push（force-with-lease 拒否の再現）
#   - QWEN_AR_MODE=dirty          → rebase を開始して conflict marker を残したまま終了
#                                    （dirty 残置 → conflict-unresolved 経路）
#   - QWEN_AR_MODE=noop（既定）   → 何もしない（before==after / base 非祖先 →
#                                    conflict-unresolved 経路）
#   - QWEN_AR_EXIT_RC             → 終了 exit code の上書き（既定 0。53 = max-turns tolerance
#                                    の再現用）
cat > "$_FAKE_BIN/qwen" <<'FAKE_QWEN'
#!/usr/bin/env bash
set -u
if [ -n "${QWEN_CALL_LOG:-}" ]; then
  { printf 'qwen'; for a in "$@"; do printf ' %q' "$a"; done; printf '\n'; } >> "$QWEN_CALL_LOG"
fi
mode="${QWEN_AR_MODE:-noop}"
base="origin/${QWEN_AR_BASE:-main}"

_resolve_conflicts() { # union 解決: conflict marker 行のみ除去して両 side を温存
  git diff --name-only --diff-filter=U | while IFS= read -r f; do
    [ -z "$f" ] && continue
    sed -i -e '/^<<<<<<< /d' -e '/^=======$/d' -e '/^>>>>>>> /d' "$f"
    git add -- "$f"
  done
}

_run_rebase_with_resolution() {
  if ! git -c commit.gpgsign=false rebase "$base" >/dev/null 2>&1; then
    local tries=0
    while [ -d "$(git rev-parse --git-dir)/rebase-merge" ] || [ -d "$(git rev-parse --git-dir)/rebase-apply" ]; do
      tries=$((tries + 1))
      [ "$tries" -gt 5 ] && break
      _resolve_conflicts
      GIT_EDITOR=true git -c commit.gpgsign=false rebase --continue >/dev/null 2>&1 || true
    done
  fi
}

case "$mode" in
  resolve)
    _run_rebase_with_resolution
    ;;
  remote-advance)
    _run_rebase_with_resolution
    # 解決完了後、別 clone から origin head branch へ外部 commit を push して
    # watcher 側の force-with-lease を拒否させる（リモート先行の再現）。
    if [ -n "${QWEN_AR_ORIGIN:-}" ] && [ -n "${QWEN_AR_HEAD:-}" ]; then
      (
        adv=$(mktemp -d)
        git clone -q "$QWEN_AR_ORIGIN" "$adv/c"
        cd "$adv/c"
        git config user.email t@e.com
        git config user.name t
        git checkout -q "$QWEN_AR_HEAD"
        echo external >> external.txt
        git add -A
        git -c commit.gpgsign=false commit -qm "external push"
        git push -q origin "$QWEN_AR_HEAD"
        git rev-parse HEAD > "${QWEN_AR_EXTERNAL_SHA_FILE:-/dev/null}"
        rm -rf "$adv"
      ) >/dev/null 2>&1
    fi
    ;;
  dirty)
    # rebase を開始して conflict marker を残したまま抜ける（半端な状態の再現）
    git -c commit.gpgsign=false rebase "$base" >/dev/null 2>&1 || true
    ;;
  noop|*) : ;;
esac
jq -c -n '{type:"result",subtype:"success",is_error:false,result:"done",num_turns:3}'
exit "${QWEN_AR_EXIT_RC:-0}"
FAKE_QWEN
chmod +x "$_FAKE_BIN/qwen"

# fake gh: 全呼び出しを $GH_CALL_LOG に記録し、subcommand / API path ごとに fixture を返す。
#   - pr list           → $GH_PR_LIST_FILE（無ければ []）
#   - pr view --json files → $GH_PR_FILES_FILE（無ければ {"files":[]}）
#   - pr edit / comment → log-only
#   - api */pulls/*/reviews            → $GH_API_REVIEWS_FILE（無ければ []）
#   - api -X PUT */reviews/*/dismissals → log-only。$GH_DISMISS_FAIL422 に id が含まれれば
#       stderr に HTTP 422 を出して exit 1、$GH_DISMISS_FAIL に含まれれば generic fail
#   - api --paginate --slurp */issues/*/comments → $GH_API_ISSUE_COMMENTS_FILE を
#       slurp 形式（[[...]]）で返す（pr-reviewer.sh の pr_already_processed 用）
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"; fi
_readf() { if [ -n "${1:-}" ] && [ -f "${1:-}" ]; then cat "$1"; else printf '%s' "$2"; fi; }
case "${1:-}" in
  pr)
    case "${2:-}" in
      list) _readf "${GH_PR_LIST_FILE:-}" '[]' ;;
      view) _readf "${GH_PR_FILES_FILE:-}" '{"files":[]}' ;;
      edit|comment) : ;;  # log-only
    esac ;;
  api)
    has_put=0; has_slurp=0; path=""
    for a in "$@"; do
      case "$a" in
        PUT) has_put=1 ;;
        --slurp) has_slurp=1 ;;
        /repos/*) path="$a" ;;
      esac
    done
    if [ "$has_put" -eq 1 ]; then
      case "$path" in
        */reviews/*/dismissals)
          rid="${path##*/reviews/}"; rid="${rid%%/*}"
          case ",${GH_DISMISS_FAIL422:-}," in
            *",${rid},"*) echo "gh: HTTP 422 Unprocessable Entity" >&2; exit 1 ;;
          esac
          case ",${GH_DISMISS_FAIL:-}," in
            *",${rid},"*) echo "gh: HTTP 500 boom" >&2; exit 1 ;;
          esac
          ;;
      esac
      exit 0
    fi
    case "$path" in
      */pulls/*/reviews) _readf "${GH_API_REVIEWS_FILE:-}" '[]' ;;
      */issues/*/comments*)
        if [ "$has_slurp" -eq 1 ]; then
          printf '['; _readf "${GH_API_ISSUE_COMMENTS_FILE:-}" '[]'; printf ']'
        else
          _readf "${GH_API_ISSUE_COMMENTS_FILE:-}" '[]'
        fi ;;
      *) printf '[]' ;;
    esac ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

export PATH="$_FAKE_BIN:$PATH"

# 現在のサブシェルに core_utils + merge-queue + auto-rebase（+ pr-reviewer）を source する
# 共通ヘルパ。
_src() {
  REPO="${REPO:-o/r}"
  # shellcheck source=/dev/null
  . "$_CORE_UTILS_SRC"
  # shellcheck source=/dev/null
  . "$_MQ_SRC"
  # shellcheck source=/dev/null
  . "$_AR_SRC"
  # shellcheck source=/dev/null
  . "$_PRR_SRC"
}

# e2e 用の共通 config env（watcher-config.sh の解決値相当）。module 側は同一シェルで
# 遅延束縛参照するため export 不要。
# shellcheck disable=SC2034
_cfg() {
  REPO="o/r"
  BASE_BRANCH="main"
  MERGE_QUEUE_ENABLED="true"
  MERGE_QUEUE_RECHECK_ENABLED="true"
  MERGE_QUEUE_MAX_PRS=5
  MERGE_QUEUE_RECHECK_MAX_PRS=20
  MERGE_QUEUE_GIT_TIMEOUT=30
  MERGE_QUEUE_BASE_BRANCH="main"
  MERGE_QUEUE_HEAD_PATTERN='^qwen/'
  LABEL_NEEDS_REBASE="needs-rebase"
  LABEL_FAILED="qwen-failed"
  LABEL_READY="ready-for-review"
  LABEL_NEEDS_DECISIONS="needs-decisions"
  AUTO_REBASE_MODE="qwen"
  AUTO_REBASE_GIT_TIMEOUT=30
  AUTO_REBASE_MAX_PRS=3
  AUTO_REBASE_MODEL="qwen-ar-model"
  AUTO_REBASE_MAX_TURNS=33
  AUTO_REBASE_MAX_TURNS_SEC=600
  AUTO_REBASE_WALL_TIME="9m"
  AUTO_REBASE_TEMPLATE="$_AR_TMPL"
  MECHANICAL_PATHS=""
  AUTO_REBASE_ADDITIVE="off"
  AUTO_REBASE_ADDITIVE_PATHS=""
  AUTO_REBASE_SEMANTIC="off"
  AUTO_REBASE_SEMANTIC_MAX_ATTEMPTS=3
  AUTO_REBASE_SEMANTIC_STATE_DIR="$_TMP_ROOT/ar-state-default"
  FULL_AUTO_ENABLED="false"
  LOG_DIR="$_TMP_ROOT/logs"
  PR_REVIEWER_GIT_TIMEOUT=30
}

# ─── 使い捨て git repo ヘルパ ───
_GIT_ROOT="$_TMP_ROOT/git"
mkdir -p "$_GIT_ROOT"

# _mk_repo <name> <head_branch> <pr_file> <mode>
#   mode=conflict : head と main が同一ファイル同一行を書き換え（rebase で必ず conflict）
#   mode=stale    : head 分岐後に main が別ファイルで前進（conflict なし・rebase 可能）
#   mode=uptodate : main が head の祖先のまま（rebase 不要）
#   出力: stdout に clone path（origin は $_GIT_ROOT/<name>-origin.git）
_mk_repo() {
  local name="$1" head_branch="$2" pr_file="$3" mode="$4"
  local seed="$_GIT_ROOT/$name-seed"
  mkdir -p "$seed"
  git -C "$seed" init -q -b main
  git -C "$seed" config user.email t@e.com
  git -C "$seed" config user.name t
  mkdir -p "$seed/$(dirname "$pr_file")"
  printf 'line1\nbase\nline3\n' > "$seed/$pr_file"
  echo "# seed" > "$seed/README.md"
  git -C "$seed" add -A
  git -C "$seed" -c commit.gpgsign=false commit -qm init
  git -C "$seed" branch -q "$head_branch"
  # head branch: PR の変更（pr_file の 2 行目を書き換え）
  git -C "$seed" checkout -q "$head_branch"
  printf 'line1\nhead change\nline3\n' > "$seed/$pr_file"
  git -C "$seed" add -A
  git -C "$seed" -c commit.gpgsign=false commit -qm "head: change $pr_file"
  # main を前進させる
  git -C "$seed" checkout -q main
  case "$mode" in
    conflict)
      printf 'line1\nmain change\nline3\n' > "$seed/$pr_file"
      git -C "$seed" add -A
      git -C "$seed" -c commit.gpgsign=false commit -qm "main: conflicting change $pr_file"
      ;;
    stale)
      echo "main advance" > "$seed/main-only.txt"
      git -C "$seed" add -A
      git -C "$seed" -c commit.gpgsign=false commit -qm "main: advance"
      ;;
    uptodate)
      : ;;
  esac
  git clone -q --bare "$seed" "$_GIT_ROOT/$name-origin.git"
  local clone="$_GIT_ROOT/$name-clone"
  git clone -q "$_GIT_ROOT/$name-origin.git" "$clone"
  git -C "$clone" config user.email t@e.com
  git -C "$clone" config user.name t
  git -C "$clone" config commit.gpgsign false
  git -C "$clone" fetch -q origin "+refs/heads/*:refs/remotes/origin/*"
  echo "$clone"
}

_origin_sha() { # $1=name $2=branch
  git -C "$_GIT_ROOT/$1-origin.git" rev-parse "refs/heads/$2"
}

# auto-rebase 候補 PR fixture（1 件）を stdout に出力する。
_ar_pr_fixture() { # $1=number $2=head_ref $3=head_sha [$4=extra_label]
  jq -n --argjson n "$1" --arg h "$2" --arg sha "$3" --arg extra "${4:-}" \
    '[{number:$n, headRefName:$h, baseRefName:"main",
       labels:(if $extra == "" then [{name:"needs-rebase"}] else [{name:"needs-rebase"},{name:$extra}] end),
       url:("https://github.com/o/r/pull/" + ($n|tostring)),
       isDraft:false, reviewDecision:"APPROVED",
       headRepositoryOwner:{login:"o"}, title:("PR " + ($n|tostring)), headRefOid:$sha}]'
}

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 1: merge-queue 純粋関数 + mq_handle_conflict（fake gh） ==="
# ═════════════════════════════════════════════════════════════════════════════

_labels_json='{"labels":[{"name":"needs-rebase"},{"name":"bug"}],"url":"u"}'
rc=0; ( _src; _cfg; mq_pr_has_label "$_labels_json" "needs-rebase" ) >/dev/null 2>&1 || rc=$?
_assert_eq "mq_pr_has_label: 付与済み → rc0" "0" "$rc"
rc=0; ( _src; _cfg; mq_pr_has_label "$_labels_json" "qwen-failed" ) >/dev/null 2>&1 || rc=$?
_assert_eq "mq_pr_has_label: 未付与 → rc1" "1" "$rc"

# mq_handle_conflict: 既に needs-rebase 付き → skip（gh 副作用なし）
d="$_TMP_ROOT/mq-hc-skip"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _cfg
  GH_CALL_LOG="$d/gh.log" \
    mq_handle_conflict 200 '{"labels":[{"name":"needs-rebase"}],"url":"u"}' ) >"$d/out.log" 2>&1 || true
_assert_file_contains "mq_handle_conflict: already labeled → skip ログ" "$d/out.log" "already labeled, skip"
if [ ! -s "$d/gh.log" ]; then _ok "mq_handle_conflict: already labeled → gh 副作用なし"; else
  _bad "mq_handle_conflict: already labeled → gh 副作用なし"; fi

# mq_handle_conflict: 未付与 → needs-rebase 付与 + 状況コメント（変更ファイル一覧つき）
d="$_TMP_ROOT/mq-hc-new"; mkdir -p "$d"; : > "$d/gh.log"
jq -n '{files:[{path:"src/a.ts"},{path:"locks/dep.lock"}]}' > "$d/files.json"
( _src; _cfg
  GH_CALL_LOG="$d/gh.log" GH_PR_FILES_FILE="$d/files.json" \
    mq_handle_conflict 201 '{"labels":[],"url":"https://github.com/o/r/pull/201"}' ) >"$d/out.log" 2>&1 || true
_assert_file_contains "mq_handle_conflict: needs-rebase 付与" \
  "$d/gh.log" "pr edit 201 --repo o/r --add-label needs-rebase"
_assert_file_contains "mq_handle_conflict: 状況コメント投稿（conflict 検知本文）" \
  "$d/gh.log" "自動マージ前 conflict 検知 (Phase A)"
_assert_file_contains "mq_handle_conflict: 変更ファイル一覧を含む" "$d/gh.log" 'src/a.ts'
_assert_file_contains "mq_handle_conflict: Qwen 適応（AUTO_REBASE_MODE=qwen の案内）" \
  "$d/gh.log" "AUTO_REBASE_MODE=qwen"
_assert_file_contains "mq_handle_conflict: labeled+commented ログ" "$d/out.log" "CONFLICTING -> labeled+commented"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 2: mq_try_rebase_pr（実 git / 使い捨て repo） ==="
# ═════════════════════════════════════════════════════════════════════════════

# (a) stale（conflict なし）→ rebase + force-with-lease push 成功
repo=$(_mk_repo mq-stale qwen/issue-101-impl-a src/a.txt stale)
_before=$(_origin_sha mq-stale qwen/issue-101-impl-a)
d="$_TMP_ROOT/mq-stale"; mkdir -p "$d"; : > "$d/gh.log"
rc=0
( _src; _cfg; cd "$repo"
  GH_CALL_LOG="$d/gh.log" \
    mq_try_rebase_pr 101 qwen/issue-101-impl-a main '{"labels":[],"url":"u"}' ) >"$d/out.log" 2>&1 || rc=$?
_assert_eq "mq_try_rebase_pr(stale): rc0（rebase+push 成功）" "0" "$rc"
_after=$(_origin_sha mq-stale qwen/issue-101-impl-a)
if [ "$_before" != "$_after" ]; then _ok "mq_try_rebase_pr(stale): origin head が更新された"; else
  _bad "mq_try_rebase_pr(stale): origin head が更新された"; fi
if git -C "$_GIT_ROOT/mq-stale-origin.git" merge-base --is-ancestor \
    refs/heads/main refs/heads/qwen/issue-101-impl-a; then
  _ok "mq_try_rebase_pr(stale): rebase 後 main が head の祖先（base 更新完了）"
else
  _bad "mq_try_rebase_pr(stale): rebase 後 main が head の祖先（base 更新完了）"
fi
_assert_eq "mq_try_rebase_pr(stale): 終了後 base branch に復帰" "main" "$(git -C "$repo" rev-parse --abbrev-ref HEAD)"
_assert_file_contains "mq_try_rebase_pr(stale): rebase+push OK ログ" "$d/out.log" "MERGEABLE stale -> rebase+push OK"

# (b) up-to-date → rc10 skip（origin 無変更）
repo=$(_mk_repo mq-utd qwen/issue-102-impl-b src/b.txt uptodate)
_before=$(_origin_sha mq-utd qwen/issue-102-impl-b)
rc=0
( _src; _cfg; cd "$repo"
  mq_try_rebase_pr 102 qwen/issue-102-impl-b main '{"labels":[],"url":"u"}' ) >/dev/null 2>&1 || rc=$?
_assert_eq "mq_try_rebase_pr(up-to-date): rc10（skip）" "10" "$rc"
_assert_eq "mq_try_rebase_pr(up-to-date): origin head 無変更" "$_before" "$(_origin_sha mq-utd qwen/issue-102-impl-b)"

# (c) conflict → rc1 + needs-rebase 化（origin 非破壊 / rebase 中断なし）
repo=$(_mk_repo mq-conf qwen/issue-103-impl-c src/c.txt conflict)
_before=$(_origin_sha mq-conf qwen/issue-103-impl-c)
d="$_TMP_ROOT/mq-conf"; mkdir -p "$d"; : > "$d/gh.log"
rc=0
( _src; _cfg; cd "$repo"
  GH_CALL_LOG="$d/gh.log" \
    mq_try_rebase_pr 103 qwen/issue-103-impl-c main '{"labels":[],"url":"u"}' ) >"$d/out.log" 2>&1 || rc=$?
_assert_eq "mq_try_rebase_pr(conflict): rc1（needs-rebase 化）" "1" "$rc"
_assert_file_contains "mq_try_rebase_pr(conflict): needs-rebase ラベル付与" \
  "$d/gh.log" "pr edit 103 --repo o/r --add-label needs-rebase"
_assert_eq "mq_try_rebase_pr(conflict): origin head 非破壊" "$_before" "$(_origin_sha mq-conf qwen/issue-103-impl-c)"
_assert_eq "mq_try_rebase_pr(conflict): base branch に復帰" "main" "$(git -C "$repo" rev-parse --abbrev-ref HEAD)"
if [ -z "$(git -C "$repo" status --porcelain)" ]; then
  _ok "mq_try_rebase_pr(conflict): working tree clean（rebase abort 済み）"
else
  _bad "mq_try_rebase_pr(conflict): working tree clean（rebase abort 済み）"
fi

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 3: process_merge_queue e2e（複数 PR の順序 / mergeable 分岐 / overflow） ==="
# ═════════════════════════════════════════════════════════════════════════════

# gate OFF → gh 呼び出しゼロ
repo=$(_mk_repo mq-gateoff qwen/issue-100-impl-z src/z.txt uptodate)
d="$_TMP_ROOT/mq-proc-gateoff"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _cfg; cd "$repo"
  MERGE_QUEUE_ENABLED=false GH_CALL_LOG="$d/gh.log" process_merge_queue ) >/dev/null 2>&1 || true
if [ ! -s "$d/gh.log" ]; then _ok "process_merge_queue: gate OFF → gh 呼び出しゼロ"; else
  _bad "process_merge_queue: gate OFF → gh 呼び出しゼロ"; fi

# dirty working tree → ERROR で skip（gh 呼び出しゼロ）
repo=$(_mk_repo mq-dirty qwen/issue-100-impl-y src/y.txt uptodate)
echo dirty > "$repo/dirty.txt"
d="$_TMP_ROOT/mq-proc-dirty"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _cfg; cd "$repo"
  GH_CALL_LOG="$d/gh.log" process_merge_queue ) >"$d/out.log" 2>&1 || true
_assert_file_contains "process_merge_queue: dirty tree → ERROR skip" \
  "$d/out.log" "dirty working tree を検出しました"
if [ ! -s "$d/gh.log" ]; then _ok "process_merge_queue: dirty tree → gh 呼び出しゼロ"; else
  _bad "process_merge_queue: dirty tree → gh 呼び出しゼロ"; fi

# 複数 PR: #104 MERGEABLE stale（実 rebase）→ #105 CONFLICTING → #106 UNKNOWN の順に処理
repo=$(_mk_repo mq-multi qwen/issue-104-impl-d src/d.txt stale)
d="$_TMP_ROOT/mq-proc-multi"; mkdir -p "$d"; : > "$d/gh.log"
jq -n '[
  {number:104, headRefName:"qwen/issue-104-impl-d", baseRefName:"main", mergeable:"MERGEABLE",
   mergeStateStatus:"BEHIND", labels:[], url:"https://github.com/o/r/pull/104",
   isDraft:false, reviewDecision:"APPROVED", headRepositoryOwner:{login:"o"}},
  {number:105, headRefName:"qwen/issue-105-impl-e", baseRefName:"main", mergeable:"CONFLICTING",
   mergeStateStatus:"DIRTY", labels:[], url:"https://github.com/o/r/pull/105",
   isDraft:false, reviewDecision:"APPROVED", headRepositoryOwner:{login:"o"}},
  {number:106, headRefName:"qwen/issue-106-impl-f", baseRefName:"main", mergeable:"UNKNOWN",
   mergeStateStatus:"UNKNOWN", labels:[], url:"https://github.com/o/r/pull/106",
   isDraft:false, reviewDecision:"APPROVED", headRepositoryOwner:{login:"o"}}
]' > "$d/prlist.json"
( _src; _cfg; cd "$repo"
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" process_merge_queue ) >"$d/out.log" 2>&1 || true
_assert_file_contains "process_merge_queue: #104 MERGEABLE stale → rebase+push OK" \
  "$d/out.log" "PR #104: MERGEABLE stale -> rebase+push OK"
_assert_file_contains "process_merge_queue: #105 CONFLICTING（dirty 分岐）→ labeled+commented" \
  "$d/gh.log" "pr edit 105 --repo o/r --add-label needs-rebase"
_assert_file_contains "process_merge_queue: #106 UNKNOWN → 次回サイクル委譲" \
  "$d/out.log" "PR #106: mergeable 未確定"
_assert_order "process_merge_queue: fetch 順（base 更新順）で #104 → #105 の順に処理" \
  "$d/out.log" "PR #104: mergeable=MERGEABLE" "PR #105: mergeable=CONFLICTING"
_assert_order "process_merge_queue: #105 → #106 の順に処理" \
  "$d/out.log" "PR #105: mergeable=CONFLICTING" "PR #106: mergeable"
_assert_file_contains "process_merge_queue: サマリ（rebase+push=1, conflict=1, skip=1）" \
  "$d/out.log" "サマリ: rebase+push=1, conflict=1, skip=1, fail=0, overflow=0"
if git -C "$_GIT_ROOT/mq-multi-origin.git" merge-base --is-ancestor \
    refs/heads/main refs/heads/qwen/issue-104-impl-d; then
  _ok "process_merge_queue: #104 の origin head が base を取り込んだ（rebase 実施済み）"
else
  _bad "process_merge_queue: #104 の origin head が base を取り込んだ（rebase 実施済み）"
fi

# 上限 overflow: MERGE_QUEUE_MAX_PRS=1 で 2 件 → 1 件のみ処理 + 持ち越しログ
repo=$(_mk_repo mq-ovf qwen/issue-107-impl-g src/g.txt uptodate)
d="$_TMP_ROOT/mq-proc-ovf"; mkdir -p "$d"; : > "$d/gh.log"
jq -n '[
  {number:107, headRefName:"qwen/issue-107-impl-g", baseRefName:"main", mergeable:"UNKNOWN",
   mergeStateStatus:"UNKNOWN", labels:[], url:"u7", isDraft:false, reviewDecision:"APPROVED",
   headRepositoryOwner:{login:"o"}},
  {number:108, headRefName:"qwen/issue-108-impl-h", baseRefName:"main", mergeable:"UNKNOWN",
   mergeStateStatus:"UNKNOWN", labels:[], url:"u8", isDraft:false, reviewDecision:"APPROVED",
   headRepositoryOwner:{login:"o"}}
]' > "$d/prlist.json"
( _src; _cfg; cd "$repo"
  MERGE_QUEUE_MAX_PRS=1 GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
    process_merge_queue ) >"$d/out.log" 2>&1 || true
_assert_file_contains "process_merge_queue: 上限超過 → 持ち越しログ" \
  "$d/out.log" "対象候補 2 件中、上限 1 件のみ処理（1 件は次回持ち越し）"
_assert_file_contains "process_merge_queue: overflow=1 サマリ" "$d/out.log" "overflow=1"
_assert_file_not_contains "process_merge_queue: 2 件目（#108）は未処理" "$d/out.log" "PR #108:"

# fork PR / 非 qwen/ branch は client filter で除外
repo=$(_mk_repo mq-filter qwen/issue-109-impl-i src/i.txt uptodate)
d="$_TMP_ROOT/mq-proc-filter"; mkdir -p "$d"; : > "$d/gh.log"
jq -n '[
  {number:109, headRefName:"feature/manual", baseRefName:"main", mergeable:"CONFLICTING",
   mergeStateStatus:"DIRTY", labels:[], url:"u", isDraft:false, reviewDecision:"APPROVED",
   headRepositoryOwner:{login:"o"}},
  {number:110, headRefName:"qwen/issue-110-impl-j", baseRefName:"main", mergeable:"CONFLICTING",
   mergeStateStatus:"DIRTY", labels:[], url:"u", isDraft:false, reviewDecision:"APPROVED",
   headRepositoryOwner:{login:"someone-else"}}
]' > "$d/prlist.json"
( _src; _cfg; cd "$repo"
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" process_merge_queue ) >"$d/out.log" 2>&1 || true
_assert_file_contains "process_merge_queue: 手書き/fork PR は除外（対象 0 件）" \
  "$d/out.log" "対象候補 0 件、処理対象 0 件"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 4: process_merge_queue_recheck（needs-rebase 自動解除レーン） ==="
# ═════════════════════════════════════════════════════════════════════════════

d="$_TMP_ROOT/mqr"; mkdir -p "$d"; : > "$d/gh.log"
jq -n '[
  {number:111, headRefName:"qwen/issue-111-impl-k", baseRefName:"main", mergeable:"MERGEABLE",
   labels:[{name:"needs-rebase"}], url:"u11", isDraft:false, reviewDecision:"APPROVED",
   headRepositoryOwner:{login:"o"}},
  {number:112, headRefName:"qwen/issue-112-impl-l", baseRefName:"main", mergeable:"CONFLICTING",
   labels:[{name:"needs-rebase"}], url:"u12", isDraft:false, reviewDecision:"APPROVED",
   headRepositoryOwner:{login:"o"}},
  {number:113, headRefName:"qwen/issue-113-impl-m", baseRefName:"main", mergeable:"UNKNOWN",
   labels:[{name:"needs-rebase"}], url:"u13", isDraft:false, reviewDecision:"APPROVED",
   headRepositoryOwner:{login:"o"}}
]' > "$d/prlist.json"
( _src; _cfg
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" process_merge_queue_recheck ) >"$d/out.log" 2>&1 || true
_assert_file_contains "recheck: MERGEABLE → needs-rebase ラベル除去" \
  "$d/gh.log" "pr edit 111 --repo o/r --remove-label needs-rebase"
_assert_file_contains "recheck: ラベル除去 INFO ログ（conflict resolved）" \
  "$d/out.log" "PR #111: mergeable=MERGEABLE -> label removed (conflict resolved, re-evaluating next cycle)"
_assert_file_contains "recheck: CONFLICTING → kept（状態変更なし）" \
  "$d/out.log" "PR #112: mergeable=CONFLICTING -> kept"
_assert_file_not_contains "recheck: CONFLICTING にはラベル操作なし" "$d/gh.log" "pr edit 112"
_assert_file_contains "recheck: UNKNOWN → skip（次回サイクル）" "$d/out.log" "PR #113: mergeable=UNKNOWN -> skip"
_assert_file_contains "recheck: サマリ行" \
  "$d/out.log" "サマリ: label-removed=1, conflicting=1, unknown-skip=1, fail=0, overflow=0"

# gate OFF → gh 呼び出しゼロ
d="$_TMP_ROOT/mqr-gateoff"; mkdir -p "$d"; : > "$d/gh.log"
( _src; _cfg
  MERGE_QUEUE_RECHECK_ENABLED=false GH_CALL_LOG="$d/gh.log" process_merge_queue_recheck ) >/dev/null 2>&1 || true
if [ ! -s "$d/gh.log" ]; then _ok "recheck: gate OFF → gh 呼び出しゼロ"; else
  _bad "recheck: gate OFF → gh 呼び出しゼロ"; fi

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 5: auto-rebase 純粋関数（prompt / 分類 / semantic state / dismissal） ==="
# ═════════════════════════════════════════════════════════════════════════════

# ar_build_prompt: プレースホルダ展開（qwen 文言 + 残置なし）
out=$( ( _src; _cfg; ar_build_prompt 301 "Fix lock" "https://github.com/o/r/pull/301" \
  qwen/issue-301-impl-lock main ) )
if printf '%s' "$out" | grep -qF 'Repo  : o/r' \
   && printf '%s' "$out" | grep -qF '#301' \
   && printf '%s' "$out" | grep -qF 'Head  : qwen/issue-301-impl-lock' \
   && printf '%s' "$out" | grep -qF 'idd-qwen の **Phase D Auto Rebase Mode**' \
   && ! printf '%s' "$out" | grep -qF '{{'; then
  _ok "ar_build_prompt: 全プレースホルダ展開 + Qwen 文言（idd-qwen 化）"
else
  _bad "ar_build_prompt: 全プレースホルダ展開 + Qwen 文言（idd-qwen 化）"
fi
rc=0; ( _src; _cfg; AUTO_REBASE_TEMPLATE="$_TMP_ROOT/no-such.tmpl" \
  ar_build_prompt 1 t u h b ) >/dev/null 2>&1 || rc=$?
_assert_eq "ar_build_prompt: template 不在 → rc1" "1" "$rc"

# ar_classify_diff: MECHANICAL_PATHS 未設定 → semantic（保守的）
out=$( ( _src; _cfg; MECHANICAL_PATHS="" ar_classify_diff 1 main head 2>/dev/null ) )
_assert_eq "ar_classify_diff: MECHANICAL_PATHS 空 → semantic" "semantic" "$(printf '%s\n' "$out" | sed -n 1p)"

# ar_classify_additive: gate OFF（AUTO_REBASE_ADDITIVE!=qwen）→ not-additive/gate-off
out=$( ( _src; _cfg; AUTO_REBASE_ADDITIVE="off" ar_classify_additive 1 main head 2>/dev/null ) )
_assert_eq "ar_classify_additive: gate OFF → not-additive" "not-additive" "$(printf '%s\n' "$out" | sed -n 1p)"
_assert_eq "ar_classify_additive: gate OFF → 理由 gate-off" "gate-off" "$(printf '%s\n' "$out" | sed -n 2p)"
# 旧 enum 値 `claude` では有効化されない（Qwen 適応の enum 置換確認）
out=$( ( _src; _cfg; AUTO_REBASE_ADDITIVE="claude" ar_classify_additive 1 main head 2>/dev/null ) )
_assert_eq "ar_classify_additive: enum claude は無効（qwen のみ有効）" "gate-off" "$(printf '%s\n' "$out" | sed -n 2p)"
# gate ON + allowlist 空 → paths-empty
out=$( ( _src; _cfg; AUTO_REBASE_ADDITIVE="qwen" AUTO_REBASE_ADDITIVE_PATHS="" \
  ar_classify_additive 1 main head 2>/dev/null ) )
_assert_eq "ar_classify_additive: gate ON + allowlist 空 → paths-empty" "paths-empty" "$(printf '%s\n' "$out" | sed -n 2p)"

# ar_classify_additive: 実 diff での additive / non-additive 判定
repo=$(_mk_repo ar-add qwen/issue-310-impl-add cmd/main.txt uptodate)
# head に「追加のみ」の commit を積む（cmd/ 配下の新規ファイル）
git -C "$repo" checkout -q qwen/issue-310-impl-add
echo "new module" > "$repo/cmd/mount.txt"
git -C "$repo" add -A
git -C "$repo" commit -qm "add mount slot"
git -C "$repo" push -q origin qwen/issue-310-impl-add
git -C "$repo" checkout -q main
out=$( ( _src; _cfg; cd "$repo"
  AUTO_REBASE_ADDITIVE="qwen" AUTO_REBASE_ADDITIVE_PATHS="cmd/*" \
    ar_classify_additive 310 main qwen/issue-310-impl-add 2>/dev/null ) )
# NOTE: head の履歴には seed の pr_file 書き換え（`base`→`head change`）も含まれ削除行があるため
# non-additive-hunk になる。新規ファイル追加のみの diff を検証するには pr_file 変更が無い
# uptodate seed + 追加 commit のみが必要 → _mk_repo は必ず書き換え commit を積むため、
# ここでは「削除行を含む diff は決して additive にならない」安全側 invariant を検証する。
_assert_eq "ar_classify_additive: 削除/変更行を含む diff → non-additive-hunk（安全側 invariant）" \
  "non-additive-hunk" "$(printf '%s\n' "$out" | sed -n 2p)"
# 追加のみ branch を別途構築。既存ファイルへの行追記のみ（新規ファイルは
# `new file mode` ヘッダで安全側除外されるため additive 判定対象は既存ファイル追記のみ）。
git -C "$repo" checkout -q -b qwen/issue-311-impl-pure origin/main
printf 'appended line\n' >> "$repo/cmd/main.txt"
git -C "$repo" add -A
git -C "$repo" commit -qm "pure additive"
git -C "$repo" push -q origin qwen/issue-311-impl-pure
git -C "$repo" checkout -q main
out=$( ( _src; _cfg; cd "$repo"
  AUTO_REBASE_ADDITIVE="qwen" AUTO_REBASE_ADDITIVE_PATHS="cmd/*" \
    ar_classify_additive 311 main qwen/issue-311-impl-pure 2>/dev/null ) )
_assert_eq "ar_classify_additive: 追加のみ diff（allowlist 内）→ additive" \
  "additive" "$(printf '%s\n' "$out" | sed -n 1p)"
out=$( ( _src; _cfg; cd "$repo"
  AUTO_REBASE_ADDITIVE="qwen" AUTO_REBASE_ADDITIVE_PATHS="other/*" \
    ar_classify_additive 311 main qwen/issue-311-impl-pure 2>/dev/null ) )
_assert_eq "ar_classify_additive: allowlist 外 path → path-out" \
  "path-out" "$(printf '%s\n' "$out" | sed -n 2p)"

# ar_semantic_enabled: dual opt-in の組み合わせ
_sem_en() { ( _src; _cfg; AUTO_REBASE_SEMANTIC="$1" FULL_AUTO_ENABLED="$2" ar_semantic_enabled ) && echo 0 || echo 1; }
_assert_eq "ar_semantic_enabled: qwen + true → ON"      "0" "$(_sem_en qwen true)"
_assert_eq "ar_semantic_enabled: qwen + false → OFF"    "1" "$(_sem_en qwen false)"
_assert_eq "ar_semantic_enabled: off + true → OFF"      "1" "$(_sem_en off true)"
_assert_eq "ar_semantic_enabled: Qwen（大文字）→ OFF"   "1" "$(_sem_en Qwen true)"
_assert_eq "ar_semantic_enabled: claude（旧値）→ OFF"   "1" "$(_sem_en claude true)"

# ar_semantic_state: path / save / load / attempts / budget / idempotent
_STATE_DIR="$_TMP_ROOT/ar-state-unit"
out=$( ( _src; _cfg; AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_DIR" ar_semantic_state_path 42 ) )
_assert_eq "ar_semantic_state_path: <dir>/pr-42.json" "$_STATE_DIR/pr-42.json" "$out"
( _src; _cfg; AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_DIR" \
  ar_semantic_save_state 42 2 "in-progress" "abc123" ) >/dev/null 2>&1 || true
out=$(jq -r '.total_attempts' "$_STATE_DIR/pr-42.json" 2>/dev/null || echo missing)
_assert_eq "ar_semantic_save_state: atomic write + total_attempts 永続化" "2" "$out"
out=$( ( _src; _cfg; AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_DIR" ar_semantic_get_attempts 42 ) )
_assert_eq "ar_semantic_get_attempts: 保存値 2 を読める" "2" "$out"
out=$( ( _src; _cfg; AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_DIR" ar_semantic_get_attempts 999 ) )
_assert_eq "ar_semantic_get_attempts: state 不在 → 0" "0" "$out"
echo "not-json" > "$_STATE_DIR/pr-43.json"
out=$( ( _src; _cfg; AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_DIR" ar_semantic_load_state 43 ) )
_assert_eq "ar_semantic_load_state: 破損 JSON → {} fail-open" "{}" "$out"
rc=0; ( _src; _cfg; ar_semantic_budget_exhausted 3 ) || rc=$?
_assert_eq "ar_semantic_budget_exhausted: 3/3 → 到達(rc0)" "0" "$rc"
rc=0; ( _src; _cfg; ar_semantic_budget_exhausted 2 ) || rc=$?
_assert_eq "ar_semantic_budget_exhausted: 2/3 → 未到達(rc1)" "1" "$rc"
rc=0; ( _src; _cfg; AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_DIR" \
  ar_semantic_should_skip_idempotent 42 "abc123" ) || rc=$?
_assert_eq "ar_semantic_should_skip_idempotent: 同一 SHA → skip(rc0)" "0" "$rc"
rc=0; ( _src; _cfg; AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_DIR" \
  ar_semantic_should_skip_idempotent 42 "different" ) || rc=$?
_assert_eq "ar_semantic_should_skip_idempotent: 別 SHA → 試行可(rc1)" "1" "$rc"
rc=0; ( _src; _cfg; AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_DIR" \
  ar_semantic_should_skip_idempotent 42 "" ) || rc=$?
_assert_eq "ar_semantic_should_skip_idempotent: SHA 不明 → 試行可(rc1)" "1" "$rc"

# ar_dismiss_all_approvals: APPROVED のみ dismissal / 422 skip / generic fail
d="$_TMP_ROOT/ar-dismiss"; mkdir -p "$d"; : > "$d/gh.log"
jq -n '[{id:11,state:"APPROVED"},{id:12,state:"COMMENTED"},{id:13,state:"APPROVED"}]' > "$d/reviews.json"
rc=0
( _src; _cfg
  GH_CALL_LOG="$d/gh.log" GH_API_REVIEWS_FILE="$d/reviews.json" \
    ar_dismiss_all_approvals 301 ) >"$d/out.log" 2>&1 || rc=$?
_assert_eq "ar_dismiss_all_approvals: 全 APPROVED dismissal 成功 → rc0" "0" "$rc"
_assert_file_contains "ar_dismiss_all_approvals: review 11 を PUT dismissal" \
  "$d/gh.log" "/repos/o/r/pulls/301/reviews/11/dismissals"
_assert_file_contains "ar_dismiss_all_approvals: review 13 を PUT dismissal" \
  "$d/gh.log" "/repos/o/r/pulls/301/reviews/13/dismissals"
_assert_file_not_contains "ar_dismiss_all_approvals: COMMENTED(12) は対象外" \
  "$d/gh.log" "/reviews/12/dismissals"
d="$_TMP_ROOT/ar-dismiss-422"; mkdir -p "$d"; : > "$d/gh.log"
rc=0
( _src; _cfg
  GH_CALL_LOG="$d/gh.log" GH_API_REVIEWS_FILE="$_TMP_ROOT/ar-dismiss/reviews.json" \
  GH_DISMISS_FAIL422="13" ar_dismiss_all_approvals 301 ) >"$d/out.log" 2>&1 || rc=$?
_assert_eq "ar_dismiss_all_approvals: HTTP 422 は skip 扱い → rc0" "0" "$rc"
_assert_file_contains "ar_dismiss_all_approvals: 422 skip ログ" "$d/out.log" "既に dismissed の可能性 (HTTP 422、skip)"
d="$_TMP_ROOT/ar-dismiss-fail"; mkdir -p "$d"; : > "$d/gh.log"
rc=0
( _src; _cfg
  GH_CALL_LOG="$d/gh.log" GH_API_REVIEWS_FILE="$_TMP_ROOT/ar-dismiss/reviews.json" \
  GH_DISMISS_FAIL="13" ar_dismiss_all_approvals 301 ) >"$d/out.log" 2>&1 || rc=$?
_assert_eq "ar_dismiss_all_approvals: generic 失敗 → rc1（escalate 誘導）" "1" "$rc"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 6: conflict 検出 → needs-rebase → 自動 rebase（機械的解決）→ ラベル解除 ==="
# ═════════════════════════════════════════════════════════════════════════════

# 実際に conflict する 2 branch（lockfile 相当 path のみを触る PR）を構築
repo=$(_mk_repo ar-mech qwen/issue-301-impl-lock locks/dep.lock conflict)
_head_sha=$(_origin_sha ar-mech qwen/issue-301-impl-lock)
d="$_TMP_ROOT/ar-mech"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_LOGD="$_TMP_ROOT/logs-ar-mech"; mkdir -p "$_LOGD"

# [遷移 1/2] Phase A: mergeable=CONFLICTING を検出して needs-rebase 付与
jq -n '[
  {number:301, headRefName:"qwen/issue-301-impl-lock", baseRefName:"main", mergeable:"CONFLICTING",
   mergeStateStatus:"DIRTY", labels:[], url:"https://github.com/o/r/pull/301",
   isDraft:false, reviewDecision:"APPROVED", headRepositoryOwner:{login:"o"}}
]' > "$d/prlist-mq.json"
( _src; _cfg; cd "$repo"
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist-mq.json" process_merge_queue ) >"$d/out-mq.log" 2>&1 || true
_assert_file_contains "遷移: Phase A が conflict 検出 → needs-rebase 付与" \
  "$d/gh.log" "pr edit 301 --repo o/r --add-label needs-rebase"

# [遷移 2/2] Phase D: fake qwen が実 rebase + conflict marker 除去 → mechanical → ラベル解除
_ar_pr_fixture 301 qwen/issue-301-impl-lock "$_head_sha" > "$d/prlist-ar.json"
( _src; _cfg; cd "$repo"
  MECHANICAL_PATHS="locks/*" LOG_DIR="$_LOGD" \
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist-ar.json" \
  QWEN_CALL_LOG="$d/qwen.log" QWEN_AR_MODE=resolve QWEN_AR_BASE=main \
    process_auto_rebase ) >"$d/out-ar.log" 2>&1 || true
_assert_file_contains "遷移: 自動 rebase 成功 → needs-rebase ラベル解除" \
  "$d/gh.log" "pr edit 301 --repo o/r --remove-label needs-rebase"
_assert_file_contains "機械的解決: classification=mechanical ログ" \
  "$d/out-ar.log" "PR #301: classification=mechanical"
_assert_file_contains "機械的解決: サマリ mechanical=1" \
  "$d/out-ar.log" "サマリ: mechanical=1, semantic=0, failed=0, skip=0, overflow=0"
_assert_file_not_contains "機械的解決: approve dismissal なし（approve 維持）" \
  "$d/gh.log" "dismissals"
_assert_file_not_contains "機械的解決: ready-for-review 付与なし" \
  "$d/gh.log" "--add-label ready-for-review"
# origin head が実際に rebase され conflict が解消されている（本物の git 状態機械の検証）
_new_head=$(_origin_sha ar-mech qwen/issue-301-impl-lock)
if [ "$_new_head" != "$_head_sha" ]; then _ok "機械的解決: origin head が force-with-lease 更新された"; else
  _bad "機械的解決: origin head が force-with-lease 更新された"; fi
if git -C "$_GIT_ROOT/ar-mech-origin.git" merge-base --is-ancestor \
    refs/heads/main refs/heads/qwen/issue-301-impl-lock; then
  _ok "機械的解決: rebase 後 main が head の祖先"
else
  _bad "機械的解決: rebase 後 main が head の祖先"
fi
_resolved=$(git -C "$_GIT_ROOT/ar-mech-origin.git" show \
  "refs/heads/qwen/issue-301-impl-lock:locks/dep.lock")
if printf '%s' "$_resolved" | grep -qF 'head change' \
   && printf '%s' "$_resolved" | grep -qF 'main change' \
   && ! printf '%s' "$_resolved" | grep -qF '<<<<<<<'; then
  _ok "機械的解決: conflict marker が除去され両 side が温存された（union 解決）"
else
  _bad "機械的解決: conflict marker が除去され両 side が温存された（union 解決）"
  printf '    resolved content: %q\n' "$_resolved" >&2
fi
# Qwen 適応の配線検証: qwen_run_stage 契約（strategy.md §3）で起動されている
_assert_file_contains "Qwen 配線: --model AUTO_REBASE_MODEL" "$d/qwen.log" "--model qwen-ar-model"
_assert_file_contains "Qwen 配線: --max-session-turns AUTO_REBASE_MAX_TURNS" "$d/qwen.log" "--max-session-turns 33"
_assert_file_contains "Qwen 配線: --max-wall-time AUTO_REBASE_WALL_TIME" "$d/qwen.log" "--max-wall-time 9m"
_assert_file_contains "Qwen 配線: --approval-mode yolo（qwen_run_stage 契約）" "$d/qwen.log" "--approval-mode yolo"
_assert_file_contains "Qwen 配線: --output-format stream-json" "$d/qwen.log" "--output-format stream-json"
_assert_file_contains "Qwen 配線: per-PR log に before SHA 記録" \
  "$(ls "$_LOGD"/auto-rebase-301-*.log | head -1)" "before=${_head_sha}"

# exit 53（max-turns）でも rebase 完了済みなら成功扱い（Qwen 適応 tolerance）
repo=$(_mk_repo ar-e53 qwen/issue-303-impl-lock locks/dep.lock conflict)
_head_sha=$(_origin_sha ar-e53 qwen/issue-303-impl-lock)
d="$_TMP_ROOT/ar-e53"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_LOGD53="$_TMP_ROOT/logs-ar-e53"; mkdir -p "$_LOGD53"
_ar_pr_fixture 303 qwen/issue-303-impl-lock "$_head_sha" > "$d/prlist.json"
( _src; _cfg; cd "$repo"
  MECHANICAL_PATHS="locks/*" LOG_DIR="$_LOGD53" \
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
  QWEN_CALL_LOG="$d/qwen.log" QWEN_AR_MODE=resolve QWEN_AR_BASE=main QWEN_AR_EXIT_RC=53 \
    process_auto_rebase ) >"$d/out.log" 2>&1 || true
_assert_file_contains "exit53 tolerance: rebase 完了なら mechanical 成功（状態検査が真実源）" \
  "$d/out.log" "PR #303: classification=mechanical"
_assert_file_contains "exit53 tolerance: per-PR log に qwen_rc=53 status=max-turns を記録" \
  "$(ls "$_LOGD53"/auto-rebase-303-*.log | head -1)" "qwen_rc=53 status=max-turns"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 7: semantic conflict（gate OFF = 旧経路 / 人間レビュー待ち） ==="
# ═════════════════════════════════════════════════════════════════════════════

repo=$(_mk_repo ar-sem-off qwen/issue-302-impl-app src/app.txt conflict)
_head_sha=$(_origin_sha ar-sem-off qwen/issue-302-impl-app)
d="$_TMP_ROOT/ar-sem-off"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_ar_pr_fixture 302 qwen/issue-302-impl-app "$_head_sha" > "$d/prlist.json"
jq -n '[{id:21,state:"APPROVED"}]' > "$d/reviews.json"
_STATE_OFF="$_TMP_ROOT/ar-state-off"
( _src; _cfg; cd "$repo"
  MECHANICAL_PATHS="locks/*" AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_OFF" \
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" GH_API_REVIEWS_FILE="$d/reviews.json" \
  QWEN_CALL_LOG="$d/qwen.log" QWEN_AR_MODE=resolve QWEN_AR_BASE=main \
    process_auto_rebase ) >"$d/out.log" 2>&1 || true
_assert_file_contains "semantic gate OFF: classification=semantic + unmatch path" \
  "$d/out.log" "classification=semantic unmatch=src/app.txt"
_assert_file_contains "semantic gate OFF: skip-gate-off ログ（gate 解決値つき）" \
  "$d/out.log" "semantic action=skip-gate-off semantic=off full-auto=false"
_assert_file_contains "semantic gate OFF: approving review を dismissal" \
  "$d/gh.log" "/repos/o/r/pulls/302/reviews/21/dismissals"
_assert_file_contains "semantic gate OFF: needs-rebase 除去" \
  "$d/gh.log" "pr edit 302 --repo o/r --remove-label needs-rebase"
_assert_file_contains "semantic gate OFF: ready-for-review 付与" \
  "$d/gh.log" "pr edit 302 --repo o/r --add-label ready-for-review"
_assert_file_contains "semantic gate OFF: 旧経路コメント（人間レビュー誘導）" \
  "$d/gh.log" "semantic rebase により再レビューが必要です"
_assert_file_contains "semantic gate OFF: marker は idd-qwen: prefix" \
  "$d/gh.log" "<!-- idd-qwen:auto-rebase pr=302 -->"
_assert_file_not_contains "semantic gate OFF: idd-claude marker は残らない（命名置換）" \
  "$d/gh.log" "idd-claude:"
_assert_file_contains "semantic gate OFF: サマリ semantic=1（D-12 subtotal は全 0）" \
  "$d/out.log" "サマリ: mechanical=0, semantic=1, failed=0, skip=0, overflow=0, semantic-resolved=0, semantic-failed=0, semantic-escalated=0, semantic-skipped=0"
if [ ! -d "$_STATE_OFF" ]; then _ok "semantic gate OFF: state dir 未作成（D-12 経路は不発火）"; else
  _bad "semantic gate OFF: state dir 未作成（D-12 経路は不発火）"; fi

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 8: semantic conflict → Qwen 解決 → Reviewer 再トリガー（opt-in 分岐） ==="
# ═════════════════════════════════════════════════════════════════════════════

repo=$(_mk_repo ar-sem-on qwen/issue-304-impl-app src/app.txt conflict)
_head_sha=$(_origin_sha ar-sem-on qwen/issue-304-impl-app)
d="$_TMP_ROOT/ar-sem-on"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_ar_pr_fixture 304 qwen/issue-304-impl-app "$_head_sha" > "$d/prlist.json"
jq -n '[{id:31,state:"APPROVED"},{id:32,state:"APPROVED"}]' > "$d/reviews.json"
_STATE_ON="$_TMP_ROOT/ar-state-on"
( _src; _cfg; cd "$repo"
  MECHANICAL_PATHS="locks/*" AUTO_REBASE_SEMANTIC="qwen" FULL_AUTO_ENABLED="true" \
  AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_ON" \
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" GH_API_REVIEWS_FILE="$d/reviews.json" \
  QWEN_CALL_LOG="$d/qwen.log" QWEN_AR_MODE=resolve QWEN_AR_BASE=main \
    process_auto_rebase ) >"$d/out.log" 2>&1 || true
_assert_file_contains "semantic gate ON: attempt ログ（attempts=1 / gate 解決値つき）" \
  "$d/out.log" "semantic action=attempt semantic=qwen full-auto=true attempts=1"
_assert_file_contains "semantic gate ON: conflict marker 除去後 resolved ログ" \
  "$d/out.log" "action=dismissed+ready outcome=resolved attempts=1"
_assert_file_contains "semantic gate ON: approve 全件 dismissal（review 31）" \
  "$d/gh.log" "/repos/o/r/pulls/304/reviews/31/dismissals"
_assert_file_contains "semantic gate ON: approve 全件 dismissal（review 32）" \
  "$d/gh.log" "/repos/o/r/pulls/304/reviews/32/dismissals"
_assert_file_contains "semantic gate ON: ready-for-review 付与（Reviewer 再トリガー準備）" \
  "$d/gh.log" "pr edit 304 --repo o/r --add-label ready-for-review"
_assert_file_contains "semantic gate ON: D-12 コメント（qwen-review 再発火の明記）" \
  "$d/gh.log" "qwen-review"
_assert_file_contains "semantic gate ON: D-12 コメント（無検証 merge の否定文言）" \
  "$d/gh.log" "無検証で merge"
_assert_file_contains "semantic gate ON: D-12 marker は idd-qwen: prefix" \
  "$d/gh.log" "<!-- idd-qwen:auto-rebase-semantic pr=304 attempt=1"
_assert_file_contains "semantic gate ON: サマリ semantic-resolved=1" \
  "$d/out.log" "semantic-resolved=1, semantic-failed=0, semantic-escalated=0, semantic-skipped=0"
_new_head=$(_origin_sha ar-sem-on qwen/issue-304-impl-app)
_state_json="$_STATE_ON/pr-304.json"
_assert_eq "semantic gate ON: state total_attempts=1" "1" "$(jq -r '.total_attempts' "$_state_json" 2>/dev/null || echo missing)"
_assert_eq "semantic gate ON: state last_status=succeeded" "succeeded" "$(jq -r '.last_status' "$_state_json" 2>/dev/null || echo missing)"
_assert_eq "semantic gate ON: state last_head_sha=新 head SHA（冪等キー）" "$_new_head" "$(jq -r '.last_head_sha' "$_state_json" 2>/dev/null || echo missing)"

# Reviewer 再トリガー契約（pr-reviewer.sh との連携）:
# 旧 head SHA の pr-reviewer marker が存在しても、新 head SHA では「未処理」と判定される
# = 次サイクルの process_pr_reviewer / qwen-review が自動的に再発火する（sha 単位 marker 契約）。
_old_marker=$( ( _src; _cfg; pr_build_marker "$_head_sha" review qwen ) )
jq -n --arg m "$_old_marker" '[{id:1, body:("reviewed\n" + $m), user:{login:"bot",type:"User"}}]' \
  > "$d/comments.json"
rc=0
( _src; _cfg
  GH_API_ISSUE_COMMENTS_FILE="$d/comments.json" pr_already_processed 304 "$_head_sha" review ) >/dev/null 2>&1 || rc=$?
_assert_eq "Reviewer 再トリガー: 旧 head SHA は処理済み（marker 一致 rc0）" "0" "$rc"
rc=0
( _src; _cfg
  GH_API_ISSUE_COMMENTS_FILE="$d/comments.json" pr_already_processed 304 "$_new_head" review ) >/dev/null 2>&1 || rc=$?
_assert_eq "Reviewer 再トリガー: 新 head SHA は未処理（rc1 → 再レビュー再発火）" "1" "$rc"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 9: semantic gate ON の skip / budget 分岐 ==="
# ═════════════════════════════════════════════════════════════════════════════

# (a) idempotent skip: state の last_head_sha == 現在 head SHA → qwen 未起動で skip
repo=$(_mk_repo ar-idem qwen/issue-305-impl-app src/app.txt conflict)
_head_sha=$(_origin_sha ar-idem qwen/issue-305-impl-app)
d="$_TMP_ROOT/ar-idem"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_ar_pr_fixture 305 qwen/issue-305-impl-app "$_head_sha" > "$d/prlist.json"
_STATE_IDEM="$_TMP_ROOT/ar-state-idem"
( _src; _cfg
  AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_IDEM" \
    ar_semantic_save_state 305 1 "succeeded" "$_head_sha" ) >/dev/null 2>&1
( _src; _cfg; cd "$repo"
  AUTO_REBASE_SEMANTIC="qwen" FULL_AUTO_ENABLED="true" \
  AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_IDEM" \
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
  QWEN_CALL_LOG="$d/qwen.log" QWEN_AR_MODE=resolve QWEN_AR_BASE=main \
    process_auto_rebase ) >"$d/out.log" 2>&1 || true
_assert_file_contains "idempotent skip: skip-idempotent ログ" \
  "$d/out.log" "semantic action=skip-idempotent semantic=qwen full-auto=true head=${_head_sha}"
if [ ! -s "$d/qwen.log" ]; then _ok "idempotent skip: qwen 未起動"; else
  _bad "idempotent skip: qwen 未起動"; fi
_assert_file_contains "idempotent skip: サマリ skip=1 + semantic-skipped=1" \
  "$d/out.log" "サマリ: mechanical=0, semantic=0, failed=0, skip=1, overflow=0, semantic-resolved=0, semantic-failed=0, semantic-escalated=0, semantic-skipped=1"

# (b) budget 上限到達: total_attempts=3 → needs-decisions エスカレーション（qwen 未起動）
repo=$(_mk_repo ar-budget qwen/issue-306-impl-app src/app.txt conflict)
_head_sha=$(_origin_sha ar-budget qwen/issue-306-impl-app)
d="$_TMP_ROOT/ar-budget"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_ar_pr_fixture 306 qwen/issue-306-impl-app "$_head_sha" > "$d/prlist.json"
_STATE_BUDGET="$_TMP_ROOT/ar-state-budget"
( _src; _cfg
  AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_BUDGET" \
    ar_semantic_save_state 306 3 "failed" "oldsha" ) >/dev/null 2>&1
( _src; _cfg; cd "$repo"
  AUTO_REBASE_SEMANTIC="qwen" FULL_AUTO_ENABLED="true" \
  AUTO_REBASE_SEMANTIC_STATE_DIR="$_STATE_BUDGET" \
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
  QWEN_CALL_LOG="$d/qwen.log" QWEN_AR_MODE=resolve QWEN_AR_BASE=main \
    process_auto_rebase ) >"$d/out.log" 2>&1 || true
_assert_file_contains "budget 到達: escalate-needs-decisions ログ（attempts=3 budget=3）" \
  "$d/out.log" "semantic action=escalate-needs-decisions semantic=qwen full-auto=true attempts=3 budget=3"
_assert_file_contains "budget 到達: needs-decisions ラベル付与" \
  "$d/gh.log" "pr edit 306 --repo o/r --add-label needs-decisions"
_assert_file_contains "budget 到達: エスカレーションコメント（試行上限本文）" \
  "$d/gh.log" "Qwen semantic 解決の試行上限に到達しました"
_assert_file_contains "budget 到達: marker status=max-attempts（idd-qwen: prefix）" \
  "$d/gh.log" "<!-- idd-qwen:auto-rebase-semantic pr=306 attempts=3 status=max-attempts -->"
_assert_eq "budget 到達: state last_status=max-attempts へ更新" \
  "max-attempts" "$(jq -r '.last_status' "$_STATE_BUDGET/pr-306.json" 2>/dev/null || echo missing)"
if [ ! -s "$d/qwen.log" ]; then _ok "budget 到達: qwen 未起動（budget 消費なし）"; else
  _bad "budget 到達: qwen 未起動（budget 消費なし）"; fi
_assert_file_contains "budget 到達: サマリ semantic-escalated=1" "$d/out.log" "semantic-escalated=1"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 10: rebase 失敗時の安全側動作（非破壊 / force-with-lease / 復元） ==="
# ═════════════════════════════════════════════════════════════════════════════

# (a) qwen が何もしない（noop）→ conflict-unresolved → qwen-failed（origin 非破壊）
repo=$(_mk_repo ar-noop qwen/issue-307-impl-app src/app.txt conflict)
_head_sha=$(_origin_sha ar-noop qwen/issue-307-impl-app)
d="$_TMP_ROOT/ar-noop"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_ar_pr_fixture 307 qwen/issue-307-impl-app "$_head_sha" > "$d/prlist.json"
( _src; _cfg; cd "$repo"
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
  QWEN_CALL_LOG="$d/qwen.log" QWEN_AR_MODE=noop \
    process_auto_rebase ) >"$d/out.log" 2>&1 || true
_assert_file_contains "noop 失敗: reason=conflict-unresolved で escalate" \
  "$d/out.log" "classification=failed reason=conflict-unresolved outcome=dirty action=escalate"
_assert_file_contains "noop 失敗: qwen-failed ラベル付与" \
  "$d/gh.log" "pr edit 307 --repo o/r --add-label qwen-failed"
_assert_file_contains "noop 失敗: エスカレーションコメント（Qwen 文言 + idd-qwen marker）" \
  "$d/gh.log" "<!-- idd-qwen:auto-rebase pr=307 reason=conflict-unresolved -->"
_assert_file_not_contains "noop 失敗: needs-rebase ラベルには触らない（Req 8.1）" \
  "$d/gh.log" "--remove-label needs-rebase"
_assert_eq "noop 失敗: origin head 非破壊（SHA 不変）" "$_head_sha" "$(_origin_sha ar-noop qwen/issue-307-impl-app)"
_assert_eq "noop 失敗: base branch に復帰" "main" "$(git -C "$repo" rev-parse --abbrev-ref HEAD)"
_assert_file_contains "noop 失敗: サマリ failed=1" "$d/out.log" "サマリ: mechanical=0, semantic=0, failed=1"

# (b) qwen が conflict marker を残置（dirty）→ abort + conflict-unresolved（worktree 復元）
repo=$(_mk_repo ar-dirty qwen/issue-308-impl-app src/app.txt conflict)
_head_sha=$(_origin_sha ar-dirty qwen/issue-308-impl-app)
d="$_TMP_ROOT/ar-dirty"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_ar_pr_fixture 308 qwen/issue-308-impl-app "$_head_sha" > "$d/prlist.json"
( _src; _cfg; cd "$repo"
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
  QWEN_CALL_LOG="$d/qwen.log" QWEN_AR_MODE=dirty QWEN_AR_BASE=main \
    process_auto_rebase ) >"$d/out.log" 2>&1 || true
_assert_file_contains "dirty 残置: reason=conflict-unresolved で escalate" \
  "$d/out.log" "classification=failed reason=conflict-unresolved"
_assert_eq "dirty 残置: origin head 非破壊（SHA 不変）" "$_head_sha" "$(_origin_sha ar-dirty qwen/issue-308-impl-app)"
if [ -z "$(git -C "$repo" status --porcelain)" ]; then
  _ok "dirty 残置: working tree が復元されている（rebase abort 済み）"
else
  _bad "dirty 残置: working tree が復元されている（rebase abort 済み）"
fi
_assert_eq "dirty 残置: base branch に復帰" "main" "$(git -C "$repo" rev-parse --abbrev-ref HEAD)"

# (c) push 失敗（リモート先行 → force-with-lease 拒否）→ push-failed + 外部 commit 温存
repo=$(_mk_repo ar-push qwen/issue-309-impl-app src/app.txt conflict)
_head_sha=$(_origin_sha ar-push qwen/issue-309-impl-app)
d="$_TMP_ROOT/ar-push"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_ar_pr_fixture 309 qwen/issue-309-impl-app "$_head_sha" > "$d/prlist.json"
_EXT_SHA_FILE="$d/external-sha.txt"
( _src; _cfg; cd "$repo"
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
  QWEN_CALL_LOG="$d/qwen.log" QWEN_AR_MODE=remote-advance QWEN_AR_BASE=main \
  QWEN_AR_ORIGIN="$_GIT_ROOT/ar-push-origin.git" QWEN_AR_HEAD="qwen/issue-309-impl-app" \
  QWEN_AR_EXTERNAL_SHA_FILE="$_EXT_SHA_FILE" \
    process_auto_rebase ) >"$d/out.log" 2>&1 || true
_assert_file_contains "push 失敗: reason=push-failed で escalate" \
  "$d/out.log" "classification=failed reason=push-failed outcome=push-failed action=escalate"
_assert_file_contains "push 失敗: qwen-failed ラベル付与" \
  "$d/gh.log" "pr edit 309 --repo o/r --add-label qwen-failed"
_ext_sha=$(cat "$_EXT_SHA_FILE" 2>/dev/null || echo missing)
_assert_eq "push 失敗: force-with-lease が拒否され外部 commit が温存（非破壊）" \
  "$_ext_sha" "$(_origin_sha ar-push qwen/issue-309-impl-app)"
_assert_eq "push 失敗: base branch に復帰" "main" "$(git -C "$repo" rev-parse --abbrev-ref HEAD)"

# (d) opt-in gate: AUTO_REBASE_MODE=off → 完全 no-op（gh / qwen 呼び出しゼロ）
d="$_TMP_ROOT/ar-gateoff"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
( _src; _cfg
  AUTO_REBASE_MODE=off GH_CALL_LOG="$d/gh.log" QWEN_CALL_LOG="$d/qwen.log" \
    process_auto_rebase ) >"$d/out.log" 2>&1 || true
if [ ! -s "$d/gh.log" ] && [ ! -s "$d/qwen.log" ]; then
  _ok "process_auto_rebase: AUTO_REBASE_MODE=off → 完全 no-op"
else
  _bad "process_auto_rebase: AUTO_REBASE_MODE=off → 完全 no-op"
fi

# (e) rebase 不要（base が祖先）→ skip（Re-check レーンに委譲）
repo=$(_mk_repo ar-skip qwen/issue-312-impl-app src/app2.txt uptodate)
_head_sha=$(_origin_sha ar-skip qwen/issue-312-impl-app)
d="$_TMP_ROOT/ar-skip"; mkdir -p "$d"; : > "$d/gh.log"; : > "$d/qwen.log"
_ar_pr_fixture 312 qwen/issue-312-impl-app "$_head_sha" > "$d/prlist.json"
( _src; _cfg; cd "$repo"
  GH_CALL_LOG="$d/gh.log" GH_PR_LIST_FILE="$d/prlist.json" \
  QWEN_CALL_LOG="$d/qwen.log" QWEN_AR_MODE=resolve QWEN_AR_BASE=main \
    process_auto_rebase ) >"$d/out.log" 2>&1 || true
_assert_file_contains "rebase 不要: skip ログ（already up-to-date）" \
  "$d/out.log" "rebase 不要（already up-to-date with base, skip）"
if [ ! -s "$d/qwen.log" ]; then _ok "rebase 不要: qwen 未起動（短絡 skip）"; else
  _bad "rebase 不要: qwen 未起動（短絡 skip）"; fi
_assert_file_contains "rebase 不要: サマリ skip=1" "$d/out.log" "skip=1"

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
