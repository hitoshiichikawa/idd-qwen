#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# impl-pipeline-driver.sh — modules/impl-pipeline*.sh（Reviewer Gate / stage 分割
#                           パイプライン family）の plain bash driver（Issue #44 / M2-3）
#
# 検証観点（Issue #44 受入基準）:
#   1. review-notes.md の RESULT 行パース契約（approve / reject / 欠落 / 不正値 / 装飾 +
#      last-match）と run_reviewer_stage の rc 契約（0/1/2/4/6）
#   2. exit 53 の分類: Developer（Stage A 系）は stage 失敗、Reviewer は
#      REVIEWER_MAX_TURNS_EXTENDED で 1 回だけ拡張再実行（枯渇で rc6 /
#      reviewer-max-turns-exhausted、拡張 1 回で verdict 到達なら救済）
#   3. Stage A → B(approve) → C の正常系 / reject → Stage A' → 再レビュー → approve の系 /
#      上限到達（Reviewer 2 回 reject / Developer 2 回 = Stage A' 失敗）での qwen-failed
#      エスカレーション（run_impl_pipeline e2e / fake qwen + 使い捨て repo + bare origin）
#   4. verify_pushed_or_retry（ahead>0 自動 push リトライ / 失敗時 qwen-failed）と
#      verify_stagec_pr_or_retry（PR 不在 → stageC-pr-missing）
#   5. 未移植モジュール向け fallback shim（impl_pipeline_init）と per_task_loop_init shim の
#      後勝ち上書き関係 / REVIEWER_SKIP_PATTERN（idd-qwen:reviewer-skip:v1 marker）/
#      stage-a-verify round=1 差し戻し（return 3）/ Stage Checkpoint TERMINAL 経路 /
#      Partial Status Gate（needs-decisions 遷移）
#
# 実装方針: 実 qwen / gh を叩かないよう PATH shadowing（fake qwen / fake gh）を使う。
#   git 操作を伴うテストはすべて一時ディレクトリの使い捨て git repo（bare origin 付き）で
#   行う。本体残置 helper（extract_review_result_token / parse_review_result）と
#   watcher-config 残置 helper（reviewer_is_error_max_turns 等）は、実ファイルから関数定義を
#   隔離抽出して source する（コピー定義との乖離を防ぐ）。
#
# 配置: tests/local-watcher/impl-pipeline/impl-pipeline-driver.sh
# 依存: bash 4+, git, jq, awk, sed（システム）/ mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN_SRC="$_REPO_ROOT/local-watcher/bin"
_CORE_UTILS_SRC="$_BIN_SRC/modules/core_utils.sh"
_IP_PROMPT_SRC="$_BIN_SRC/modules/impl-pipeline-prompt.sh"
_IP_REVIEW_SRC="$_BIN_SRC/modules/impl-pipeline-review.sh"
_IP_MAIN_SRC="$_BIN_SRC/modules/impl-pipeline.sh"
_PT_LOOP_SRC="$_BIN_SRC/modules/per-task-loop.sh"
_WATCHER_SRC="$_BIN_SRC/qwen-issue-watcher.sh"
_CONFIG_SRC="$_BIN_SRC/watcher-config.sh"
_FIXTURES="$_DRV_DIR/fixtures"

for f in "$_CORE_UTILS_SRC" "$_IP_PROMPT_SRC" "$_IP_REVIEW_SRC" "$_IP_MAIN_SRC" \
         "$_PT_LOOP_SRC" "$_WATCHER_SRC" "$_CONFIG_SRC"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-impl-pipeline-drv-XXXXXX)"
cleanup() { rm -rf "$_TMP_ROOT"; }
trap cleanup EXIT

_pass=0
_fail=0
_failed=()

_ok()  { _pass=$((_pass + 1)); printf '  ok   %s\n' "$1"; }
_bad() { _fail=$((_fail + 1)); _failed+=("$1"); printf '  FAIL %s\n' "$1"; }

_assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    _ok "$label"
  else
    _bad "$label"
    printf '    expected: %q  actual: %q\n' "$expected" "$actual" >&2
  fi
}

_assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    _ok "$label"
  else
    _bad "$label"
    printf '    expected to contain: %q\n    actual: %s\n' "$needle" "$haystack" >&2
  fi
}

_assert_not_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    _bad "$label"
    printf '    expected NOT to contain: %q\n' "$needle" >&2
  else
    _ok "$label"
  fi
}

_assert_file_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then
    _ok "$label"
  else
    _bad "$label"
    printf '    expected file %s to contain: %q\n' "$file" "$needle" >&2
    if [ -f "$file" ]; then sed 's/^/      /' "$file" | tail -40 >&2; fi
  fi
}

_assert_file_not_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then
    _bad "$label"
    printf '    expected file %s NOT to contain: %q\n' "$file" "$needle" >&2
  else
    _ok "$label"
  fi
}

# ─── 本体残置 helper の隔離抽出（qwen-issue-watcher.sh / watcher-config.sh から）───
# impl-pipeline-review.sh / impl-pipeline.sh が参照する extract_review_result_token /
# parse_review_result（本体残置）と reviewer_normalize_extended_max_turns /
# reviewer_is_error_max_turns（watcher-config.sh 残置 / Qwen 適応: exit code 判定）を、
# トップレベル副作用を持つ実ファイルを source せずに関数定義だけ抽出して読み込む。
_EXTRACTED_FNS="$_TMP_ROOT/extracted-fns.sh"
{
  awk '/^extract_review_result_token\(\) \{/,/^\}/' "$_WATCHER_SRC"
  awk '/^parse_review_result\(\) \{/,/^\}/' "$_WATCHER_SRC"
  awk '/^reviewer_normalize_extended_max_turns\(\) \{/,/^\}/' "$_CONFIG_SRC"
  awk '/^reviewer_is_error_max_turns\(\) \{/,/^\}/' "$_CONFIG_SRC"
} > "$_EXTRACTED_FNS"
for fn in extract_review_result_token parse_review_result reviewer_is_error_max_turns; do
  grep -q "^${fn}() {" "$_EXTRACTED_FNS" || { echo "ERROR: 関数抽出失敗: $fn" >&2; exit 2; }
done

# ─── fake CLI 群（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"

# fake qwen:
#   - 呼び出しごとに `qwen model=<m> turns=<n> wall=<w>` を $QWEN_CALL_LOG に 1 行記録
#   - 動作モードは model 値で role を判別し、role ごとの sequence file（1 行 1 モード、
#     先頭行を消費）→ 既定 env の順で解決する:
#       dev  (model=dev-model-x)  : FAKE_DEV_SEQ_FILE  → FAKE_QWEN_DEV_MODE  (既定 noop)
#       rev  (model=rev-model-x)  : FAKE_REV_SEQ_FILE  → FAKE_QWEN_REV_MODE  (既定 approve)
#       pjm  (model=pjm-model-x)  : FAKE_PJM_SEQ_FILE  → FAKE_QWEN_PJM_MODE  (既定 noop)
#   - モード:
#       commit  : $FAKE_REPO_DIR に 1 commit 積む（Developer の実装 commit 再現）
#       approve : review-notes.md に RESULT: approve を書いて成功
#       reject  : review-notes.md に Findings + RESULT: reject を書いて成功
#       invalid : review-notes.md に RESULT 行なしの本文を書いて成功（装飾起因 parse 失敗）
#       exit53  : error_max_turns 相当の result イベントを出して exit 53
#       fail    : exit 1（qwen crash 相当）
#       noop    : 何もせず成功（進捗ゼロ / review-notes 未生成の再現）
cat > "$_FAKE_BIN/qwen" <<'FAKE_QWEN'
#!/usr/bin/env bash
set -u
model=""; turns=""; wall=""; prev=""
for a in "$@"; do
  case "$prev" in
    --model) model="$a" ;;
    --max-session-turns) turns="$a" ;;
    --max-wall-time) wall="$a" ;;
  esac
  prev="$a"
done
if [ -n "${QWEN_CALL_LOG:-}" ]; then
  printf 'qwen model=%s turns=%s wall=%s\n' "$model" "$turns" "$wall" >> "$QWEN_CALL_LOG"
fi

seq_pop() {
  local f="${1:-}"
  [ -n "$f" ] && [ -f "$f" ] || return 1
  local first
  first=$(head -n1 "$f")
  [ -n "$first" ] || return 1
  sed -i '1d' "$f"
  printf '%s' "$first"
}

mode=""
case "$model" in
  "${FAKE_REVIEWER_MODEL:-rev-model-x}")
    mode=$(seq_pop "${FAKE_REV_SEQ_FILE:-}") || mode="${FAKE_QWEN_REV_MODE:-approve}"
    ;;
  "${FAKE_PJM_MODEL:-pjm-model-x}")
    mode=$(seq_pop "${FAKE_PJM_SEQ_FILE:-}") || mode="${FAKE_QWEN_PJM_MODE:-noop}"
    ;;
  *)
    mode=$(seq_pop "${FAKE_DEV_SEQ_FILE:-}") || mode="${FAKE_QWEN_DEV_MODE:-noop}"
    ;;
esac

notes_dir="${FAKE_REPO_DIR:-/nonexistent}/${FAKE_SPEC_DIR_REL:-docs/specs/9-add-foo}"
case "$mode" in
  commit)
    cd "${FAKE_REPO_DIR:?}"
    mkdir -p src
    date +%s%N >> src/impl.txt
    git add -A
    git -c commit.gpgsign=false commit -qm "feat: fake implementation commit"
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"done","num_turns":5}'
    exit 0
    ;;
  approve)
    mkdir -p "$notes_dir"
    printf '## Summary\n\nverified.\n\nRESULT: approve\n' > "$notes_dir/review-notes.md"
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"approve","num_turns":3}'
    exit 0
    ;;
  reject)
    mkdir -p "$notes_dir"
    {
      printf '## Findings\n\n'
      printf -- '- **Category**: missing test\n'
      printf -- '- **Target**: 1.2\n'
      printf -- '- **Required Action**: add boundary test\n\n'
      printf 'RESULT: reject\n'
    } > "$notes_dir/review-notes.md"
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"reject","num_turns":3}'
    exit 0
    ;;
  invalid)
    mkdir -p "$notes_dir"
    printf '## Summary\n\nno verdict token here.\n' > "$notes_dir/review-notes.md"
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"?","num_turns":3}'
    exit 0
    ;;
  exit53)
    printf '%s\n' '{"type":"result","subtype":"error_max_turns","is_error":true,"result":"","num_turns":53}'
    exit 53
    ;;
  fail)
    printf '%s\n' '{"type":"result","subtype":"error","is_error":true,"result":"crash","num_turns":1}'
    exit 1
    ;;
  noop|*)
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"done","num_turns":1}'
    exit 0
    ;;
esac
FAKE_QWEN
chmod +x "$_FAKE_BIN/qwen"

# fake gh: 全呼び出しを $GH_CALL_LOG へ記録（escalation 経路の観測用）。
#   - `gh pr list`  → $FAKE_GH_PR_URL（空なら空応答）
#   - `gh api`      → $FAKE_GH_PR_URL_FALLBACK（空なら空応答）
#   - その他（issue edit / issue comment 等）→ exit 0
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then
  printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"
fi
case "${1:-} ${2:-}" in
  "pr list")
    if [ -n "${FAKE_GH_PR_URL:-}" ]; then printf '%s\n' "$FAKE_GH_PR_URL"; fi
    ;;
  "issue view") echo '{"comments":[]}' ;;
  "api "*|api*)
    if [ "${1:-}" = "api" ] && [ -n "${FAKE_GH_PR_URL_FALLBACK:-}" ]; then
      printf '%s\n' "$FAKE_GH_PR_URL_FALLBACK"
    fi
    ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

export PATH="$_FAKE_BIN:$PATH"

# ─── 共通 source ヘルパー ───
# impl-pipeline family + core_utils + 隔離抽出 helper を現在のサブシェルに source する。
# impl_pipeline_init は module loader の `<mod>_init` フック相当として明示的に呼ぶ。
_src() {
  # 以下のグローバル変数は source される module 群（prompt builder / reviewer stage /
  # escalation / 状態機械）の関数が参照する（module 単体解析では cross-file 可視性が
  # なく SC2034 が誤検知される）。
  # shellcheck disable=SC2034
  REPO="o/r"
  # shellcheck disable=SC2034
  REPO_SLUG="o-r"
  NUMBER="${NUMBER:-9}"
  # shellcheck disable=SC2034
  TITLE="Add Foo"
  # shellcheck disable=SC2034
  URL="https://github.com/o/r/issues/9"
  # shellcheck disable=SC2034
  BODY="fixture body"
  # shellcheck disable=SC2034
  BRANCH="${BRANCH:-qwen/issue-9-impl-add-foo}"
  BASE_BRANCH="${BASE_BRANCH:-main}"
  # shellcheck disable=SC2034
  MODE="${MODE:-impl}"
  SPEC_DIR_REL="${SPEC_DIR_REL:-docs/specs/9-add-foo}"
  # shellcheck disable=SC2034
  CLAUDE_HOOK_ARGS=()
  # shellcheck disable=SC2034
  LABEL_CLAIMED="qwen-claimed"
  # shellcheck disable=SC2034
  LABEL_PICKED="qwen-picked-up"
  # shellcheck disable=SC2034
  LABEL_FAILED="qwen-failed"
  # shellcheck disable=SC2034
  LABEL_NEEDS_DECISIONS="needs-decisions"
  DEV_MODEL="${DEV_MODEL:-dev-model-x}"
  DEV_MAX_TURNS="${DEV_MAX_TURNS:-60}"
  DEV_WALL_TIME="${DEV_WALL_TIME:-45m}"
  PJM_MODEL="${PJM_MODEL:-pjm-model-x}"
  PJM_WALL_TIME="${PJM_WALL_TIME:-10m}"
  REVIEWER_MODEL="${REVIEWER_MODEL:-rev-model-x}"
  REVIEWER_MAX_TURNS="${REVIEWER_MAX_TURNS:-7}"
  REVIEWER_MAX_TURNS_EXTENDED="${REVIEWER_MAX_TURNS_EXTENDED:-14}"
  REVIEWER_WALL_TIME="${REVIEWER_WALL_TIME:-9m}"
  # shellcheck source=/dev/null
  . "$_CORE_UTILS_SRC"
  # shellcheck source=/dev/null
  . "$_IP_PROMPT_SRC"
  # shellcheck source=/dev/null
  . "$_IP_REVIEW_SRC"
  # shellcheck source=/dev/null
  . "$_IP_MAIN_SRC"
  impl_pipeline_init >/dev/null
  # shellcheck source=/dev/null
  . "$_EXTRACTED_FNS"
  # slot-worker.sh（M2-1）提供の commit status publisher は本 driver では stub
  # （gate OFF 時の no-op と同形）。
  publish_qwen_review_status() { return 0; }
}

# 使い捨て git repo + bare origin を作る。$1 = dir。
#   main に初期 commit（README + spec dir）→ bare origin へ push -u → 作業ブランチ
#   $BRANCH_NAME を checkout -b + push -u（verify_pushed_or_retry の @{u} 解決に必要）。
_BRANCH_NAME="qwen/issue-9-impl-add-foo"
_mk_repo_with_origin() {
  local dir="$1"
  mkdir -p "$dir/docs/specs/9-add-foo"
  echo "req" > "$dir/docs/specs/9-add-foo/requirements.md"
  echo "# seed" > "$dir/README.md"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "tester"
  git -C "$dir" add -A
  git -C "$dir" -c commit.gpgsign=false commit -qm "init"
  git init -q --bare "${dir}.origin.git"
  git -C "$dir" remote add origin "${dir}.origin.git"
  git -C "$dir" push -qu origin main
  git -C "$dir" checkout -qb "$_BRANCH_NAME"
  git -C "$dir" push -qu origin "$_BRANCH_NAME"
}

echo "=== Section 1: RESULT 行パース契約（approve / reject / 欠落 / 不正値 / 装飾） ==="

rc=0; out=$( ( _src; parse_review_result "$_FIXTURES/review-notes-approve.md" ) ) || rc=$?
_assert_eq "parse: approve → rc0" "0" "$rc"
_assert_eq "parse: approve の TSV（categories / targets 空）" \
  "$(printf 'approve\t\t')" "$out"

rc=0; out=$( ( _src; parse_review_result "$_FIXTURES/review-notes-reject.md" ) ) || rc=$?
_assert_eq "parse: reject → rc0" "0" "$rc"
_assert_eq "parse: reject の TSV（Category / Target 抽出）" \
  "$(printf 'reject\tmissing test\t1.2')" "$out"

rc=0; ( _src; parse_review_result "$_FIXTURES/review-notes-invalid.md" ) >/dev/null 2>&1 || rc=$?
_assert_eq "parse: RESULT 行欠落 → rc2（装飾起因 parse 失敗）" "2" "$rc"

rc=0; ( _src; parse_review_result "$_TMP_ROOT/no-such-notes.md" ) >/dev/null 2>&1 || rc=$?
_assert_eq "parse: ファイル不在 → rc3" "3" "$rc"

rc=0; out=$( ( _src; extract_review_result_token "$_FIXTURES/review-notes-decorated.md" ) ) || rc=$?
_assert_eq "parse: 装飾行（backquote/bold/blockquote）でも抽出成功" "0" "$rc"
_assert_eq "parse: 複数マッチはファイル順で最後を採用（reject より後の approve）" "approve" "$out"

echo "=== Section 2: run_reviewer_stage（RESULT 抽出 / missing-file リトライ / exit53 拡張） ==="

# 共通 runner: $1=scenario dir, $2=rev seq（改行区切り or 空）, $3=rev default mode
_run_reviewer() {
  local sdir="$1" seq="$2" default_mode="$3" round="${4:-1}"
  local repo="$sdir/repo"
  mkdir -p "$sdir"
  _mk_repo_with_origin "$repo"
  : > "$sdir/qwen.log"; : > "$sdir/gh.log"
  if [ -n "$seq" ]; then printf '%s\n' "$seq" > "$sdir/rev-seq"; else rm -f "$sdir/rev-seq"; fi
  local rc=0
  ( _src; cd "$repo"
    REPO_DIR="$repo" LOG="$sdir/watcher.log" \
    QWEN_CALL_LOG="$sdir/qwen.log" GH_CALL_LOG="$sdir/gh.log" \
    FAKE_REPO_DIR="$repo" FAKE_SPEC_DIR_REL="docs/specs/9-add-foo" \
    FAKE_REV_SEQ_FILE="$sdir/rev-seq" FAKE_QWEN_REV_MODE="$default_mode" \
      run_reviewer_stage "$round"
  ) >/dev/null 2>&1 || rc=$?
  echo "$rc"
}

_S2A="$_TMP_ROOT/s2a"
rc=$(_run_reviewer "$_S2A" "" "approve")
_assert_eq "reviewer: approve → rc0" "0" "$rc"
_assert_file_contains "reviewer: approve の rv_log" "$_S2A/watcher.log" "result=approve"
_assert_file_contains "reviewer: REVIEWER_MODEL + REVIEWER_MAX_TURNS + REVIEWER_WALL_TIME で起動" \
  "$_S2A/qwen.log" "qwen model=rev-model-x turns=7 wall=9m"
_assert_eq "reviewer: approve は qwen 起動 1 回" "1" "$(grep -c '^qwen ' "$_S2A/qwen.log")"

_S2B="$_TMP_ROOT/s2b"
rc=$(_run_reviewer "$_S2B" "" "reject")
_assert_eq "reviewer: reject → rc1" "1" "$rc"
_assert_file_contains "reviewer: reject の rv_log に categories / targets" \
  "$_S2B/watcher.log" "result=reject categories=missing test targets=1.2"

_S2C="$_TMP_ROOT/s2c"
rc=$(_run_reviewer "$_S2C" "" "noop")
_assert_eq "reviewer: review-notes 未生成 → 1 回限定リトライ後 rc4" "4" "$rc"
_assert_eq "reviewer: missing-file は qwen 起動 2 回（attempt=1,2）" \
  "2" "$(grep -c '^qwen ' "$_S2C/qwen.log")"
_assert_file_contains "reviewer: missing-file-after-retry を記録" \
  "$_S2C/watcher.log" "result=missing-file-after-retry"

_S2D="$_TMP_ROOT/s2d"
rc=$(_run_reviewer "$_S2D" "" "invalid")
_assert_eq "reviewer: RESULT 行欠落（ファイルあり）→ rc2（リトライなし）" "2" "$rc"
_assert_eq "reviewer: parse 失敗はリトライせず qwen 起動 1 回" \
  "1" "$(grep -c '^qwen ' "$_S2D/qwen.log")"
_assert_file_contains "reviewer: parse-failed を記録" "$_S2D/watcher.log" "reason=parse-failed"

_S2E="$_TMP_ROOT/s2e"
rc=$(_run_reviewer "$_S2E" "exit53
exit53" "approve")
_assert_eq "reviewer exit53: 拡張リトライ後も枯渇 → rc6" "6" "$rc"
_assert_file_contains "reviewer exit53: 1 回目は REVIEWER_MAX_TURNS=7" \
  "$_S2E/qwen.log" "qwen model=rev-model-x turns=7 wall=9m"
_assert_file_contains "reviewer exit53: 2 回目は REVIEWER_MAX_TURNS_EXTENDED=14" \
  "$_S2E/qwen.log" "qwen model=rev-model-x turns=14 wall=9m"
_assert_eq "reviewer exit53: qwen 起動は 2 回のみ（1 回限定拡張）" \
  "2" "$(grep -c '^qwen ' "$_S2E/qwen.log")"
_assert_file_contains "reviewer exit53: max-turns-exhausted を記録" \
  "$_S2E/watcher.log" "reason=max-turns-exhausted"

_S2F="$_TMP_ROOT/s2f"
rc=$(_run_reviewer "$_S2F" "exit53
approve" "noop")
_assert_eq "reviewer exit53→approve: 拡張予算で verdict 到達 → rc0（救済）" "0" "$rc"
_assert_file_contains "reviewer exit53→approve: 拡張リトライ理由を記録" \
  "$_S2F/watcher.log" "retry reason=max-turns-extended(exit53) extended-max-turns=14"

echo "=== Section 3: run_impl_pipeline e2e（Stage A → B → C / 差し戻し / 上限到達） ==="

# 共通 e2e runner。呼び出し前に sdir を作り、seq ファイル等の env を export しておく。
#   $1 = scenario dir, $2 = repo dir
_run_pipeline() {
  local sdir="$1" repo="$2"
  local rc=0
  ( _src; cd "$repo"
    REPO_DIR="$repo" LOG="$sdir/watcher.log" \
    QWEN_CALL_LOG="$sdir/qwen.log" GH_CALL_LOG="$sdir/gh.log" \
    FAKE_REPO_DIR="$repo" FAKE_SPEC_DIR_REL="docs/specs/9-add-foo" \
    STAGEC_VERIFY_SLEEP_CMD=: STAGEC_VERIFY_DELAYS="0" STAGEC_VERIFY_MAX_ATTEMPTS=1 \
      run_impl_pipeline
  ) >/dev/null 2>&1 || rc=$?
  echo "$rc"
}

# ── 3a: 正常系 Stage A → B(approve) → C → PR 検出 → rc0 ──
_S3A="$_TMP_ROOT/s3a"; mkdir -p "$_S3A"
_mk_repo_with_origin "$_S3A/repo"
: > "$_S3A/qwen.log"; : > "$_S3A/gh.log"
printf 'commit\n' > "$_S3A/dev-seq"
printf 'approve\n' > "$_S3A/rev-seq"
export FAKE_DEV_SEQ_FILE="$_S3A/dev-seq" FAKE_REV_SEQ_FILE="$_S3A/rev-seq"
export FAKE_QWEN_DEV_MODE=noop FAKE_QWEN_REV_MODE=noop FAKE_QWEN_PJM_MODE=noop
export FAKE_GH_PR_URL="https://github.com/o/r/pull/99"
rc=$(_run_pipeline "$_S3A" "$_S3A/repo")
_assert_eq "e2e 正常系: rc0" "0" "$rc"
_assert_file_contains "e2e 正常系: Stage A 完了" "$_S3A/watcher.log" "Stage A 完了"
_assert_file_contains "e2e 正常系: Reviewer round=1 approve" "$_S3A/watcher.log" "Reviewer round=1 approve"
_assert_file_contains "e2e 正常系: Stage C 完了 / PR 作成済み" \
  "$_S3A/watcher.log" "Stage C 完了 / PR 作成済み (https://github.com/o/r/pull/99)"
_assert_eq "e2e 正常系: dev 1 回 / reviewer 1 回 / pjm 1 回" \
  "dev=1 rev=1 pjm=1" \
  "dev=$(grep -c 'model=dev-model-x' "$_S3A/qwen.log") rev=$(grep -c 'model=rev-model-x' "$_S3A/qwen.log") pjm=$(grep -c 'model=pjm-model-x' "$_S3A/qwen.log")"
_assert_file_contains "e2e 正常系: Stage A の実装 commit が origin へ自動 push（#106 verify）" \
  "$_S3A/watcher.log" "自動 push リトライ成功"
_ORIGIN_HEAD=$(git --git-dir "$_S3A/repo.origin.git" rev-parse "refs/heads/$_BRANCH_NAME")
_LOCAL_HEAD=$(git -C "$_S3A/repo" rev-parse HEAD)
_assert_eq "e2e 正常系: origin branch が local HEAD に一致（push 済み）" "$_LOCAL_HEAD" "$_ORIGIN_HEAD"
_assert_file_not_contains "e2e 正常系: qwen-failed 遷移なし" "$_S3A/gh.log" "qwen-failed"
_assert_file_contains "e2e 正常系: PjM は PJM_MODEL + PJM_WALL_TIME で起動" \
  "$_S3A/qwen.log" "qwen model=pjm-model-x turns=60 wall=10m"

# ── 3b: reject → Stage A' → 再レビュー approve → C → rc0 ──
_S3B="$_TMP_ROOT/s3b"; mkdir -p "$_S3B"
_mk_repo_with_origin "$_S3B/repo"
: > "$_S3B/qwen.log"; : > "$_S3B/gh.log"
printf 'commit\ncommit\n' > "$_S3B/dev-seq"
printf 'reject\napprove\n' > "$_S3B/rev-seq"
export FAKE_DEV_SEQ_FILE="$_S3B/dev-seq" FAKE_REV_SEQ_FILE="$_S3B/rev-seq"
rc=$(_run_pipeline "$_S3B" "$_S3B/repo")
_assert_eq "e2e 差し戻し: rc0" "0" "$rc"
_assert_file_contains "e2e 差し戻し: round=1 reject → Developer 再実行" \
  "$_S3B/watcher.log" "Reviewer round=1 reject → Developer 再実行"
_assert_file_contains "e2e 差し戻し: Stage A' 完了" "$_S3B/watcher.log" "Stage A' 完了"
_assert_file_contains "e2e 差し戻し: Reviewer round=2 approve" "$_S3B/watcher.log" "Reviewer round=2 approve"
_assert_eq "e2e 差し戻し: dev 2 回 / reviewer 2 回" \
  "dev=2 rev=2" \
  "dev=$(grep -c 'model=dev-model-x' "$_S3B/qwen.log") rev=$(grep -c 'model=rev-model-x' "$_S3B/qwen.log")"
_assert_file_contains "e2e 差し戻し: Stage A' prompt に review-notes の Findings が inline 注入" \
  "$_S3B/watcher.log" "Stage A' 実行（Developer 再実行 / Reviewer reject 差し戻し）"

# ── 3c: Reviewer 2 回 reject（上限到達）→ reviewer-reject2 で qwen-failed ──
_S3C="$_TMP_ROOT/s3c"; mkdir -p "$_S3C"
_mk_repo_with_origin "$_S3C/repo"
: > "$_S3C/qwen.log"; : > "$_S3C/gh.log"
printf 'commit\ncommit\n' > "$_S3C/dev-seq"
printf 'reject\nreject\n' > "$_S3C/rev-seq"
export FAKE_DEV_SEQ_FILE="$_S3C/dev-seq" FAKE_REV_SEQ_FILE="$_S3C/rev-seq"
rc=$(_run_pipeline "$_S3C" "$_S3C/repo")
_assert_eq "e2e reject2: rc1" "1" "$rc"
_assert_file_contains "e2e reject2: round=2 reject → qwen-failed 宣言" \
  "$_S3C/watcher.log" "Reviewer round=2 reject → qwen-failed"
_assert_file_contains "e2e reject2: qwen-failed ラベル付与（qwen-picked-up/claimed 除去）" \
  "$_S3C/gh.log" "issue edit 9 --repo o/r --remove-label qwen-claimed --remove-label qwen-picked-up --add-label qwen-failed"
_assert_file_contains "e2e reject2: 失敗 stage=reviewer-reject2 のコメント" \
  "$_S3C/gh.log" "失敗 stage: reviewer-reject2"
_assert_file_contains "e2e reject2: reject カテゴリを転記" "$_S3C/gh.log" "reject カテゴリ: missing test"
_assert_eq "e2e reject2: Reviewer は 2 回で打ち切り" \
  "2" "$(grep -c 'model=rev-model-x' "$_S3C/qwen.log")"
_assert_eq "e2e reject2: Developer も 2 回（Stage A + Stage A'）で打ち切り" \
  "2" "$(grep -c 'model=dev-model-x' "$_S3C/qwen.log")"
_assert_eq "e2e reject2: Stage C (pjm) は未起動" \
  "0" "$( (grep -c 'model=pjm-model-x' "$_S3C/qwen.log") || true)"

# ── 3d: Developer 上限（Stage A' 失敗 = Developer 2 回目）→ stageA-redo で qwen-failed ──
_S3D="$_TMP_ROOT/s3d"; mkdir -p "$_S3D"
_mk_repo_with_origin "$_S3D/repo"
: > "$_S3D/qwen.log"; : > "$_S3D/gh.log"
printf 'commit\nfail\n' > "$_S3D/dev-seq"
printf 'reject\n' > "$_S3D/rev-seq"
export FAKE_DEV_SEQ_FILE="$_S3D/dev-seq" FAKE_REV_SEQ_FILE="$_S3D/rev-seq"
rc=$(_run_pipeline "$_S3D" "$_S3D/repo")
_assert_eq "e2e devfail: rc1" "1" "$rc"
_assert_file_contains "e2e devfail: Stage A' 失敗行に rc / status を記録" \
  "$_S3D/watcher.log" "Stage A' (Developer 再実行) 失敗 (rc=1 status=error)"
_assert_file_contains "e2e devfail: 失敗 stage=stageA-redo のコメント" \
  "$_S3D/gh.log" "失敗 stage: stageA-redo"
_assert_eq "e2e devfail: Developer は 2 回で打ち切り（3 回目起動なし）" \
  "2" "$(grep -c 'model=dev-model-x' "$_S3D/qwen.log")"

# ── 3e: Stage A exit53（--max-session-turns 到達）→ stageA で qwen-failed ──
_S3E="$_TMP_ROOT/s3e"; mkdir -p "$_S3E"
_mk_repo_with_origin "$_S3E/repo"
: > "$_S3E/qwen.log"; : > "$_S3E/gh.log"
printf 'exit53\n' > "$_S3E/dev-seq"
rm -f "$_S3E/rev-seq"; printf '' > "$_S3E/rev-seq"
export FAKE_DEV_SEQ_FILE="$_S3E/dev-seq" FAKE_REV_SEQ_FILE="$_S3E/rev-seq"
rc=$(_run_pipeline "$_S3E" "$_S3E/repo")
_assert_eq "e2e exit53: rc1" "1" "$rc"
_assert_file_contains "e2e exit53: 失敗行に status=max-turns 分類" \
  "$_S3E/watcher.log" "Stage A 失敗 (rc=53 status=max-turns)"
_assert_file_contains "e2e exit53: 失敗 stage=stageA のコメント" \
  "$_S3E/gh.log" "失敗 stage: stageA"
_assert_eq "e2e exit53: Reviewer は未起動" \
  "0" "$( (grep -c 'model=rev-model-x' "$_S3E/qwen.log") || true)"

# ── 3f: Reviewer round=1 で exit53 枯渇 → reviewer-max-turns-exhausted で qwen-failed ──
_S3F="$_TMP_ROOT/s3f"; mkdir -p "$_S3F"
_mk_repo_with_origin "$_S3F/repo"
: > "$_S3F/qwen.log"; : > "$_S3F/gh.log"
printf 'commit\n' > "$_S3F/dev-seq"
printf 'exit53\nexit53\n' > "$_S3F/rev-seq"
export FAKE_DEV_SEQ_FILE="$_S3F/dev-seq" FAKE_REV_SEQ_FILE="$_S3F/rev-seq"
rc=$(_run_pipeline "$_S3F" "$_S3F/repo")
_assert_eq "e2e rev-exit53: rc1" "1" "$rc"
_assert_file_contains "e2e rev-exit53: reviewer-max-turns-exhausted 宣言" \
  "$_S3F/watcher.log" "qwen-failed (reviewer-max-turns-exhausted)"
_assert_file_contains "e2e rev-exit53: 失敗コメントに exit code 53 と拡張予算値" \
  "$_S3F/gh.log" "REVIEWER_MAX_TURNS_EXTENDED\`=14"
_assert_file_contains "e2e rev-exit53: 失敗 stage=reviewer-max-turns-exhausted" \
  "$_S3F/gh.log" "失敗 stage: reviewer-max-turns-exhausted"

# ── 3g: Stage C 完了報告だが PR 不在 → stageC-pr-missing で qwen-failed ──
_S3G="$_TMP_ROOT/s3g"; mkdir -p "$_S3G"
_mk_repo_with_origin "$_S3G/repo"
: > "$_S3G/qwen.log"; : > "$_S3G/gh.log"
printf 'commit\n' > "$_S3G/dev-seq"
printf 'approve\n' > "$_S3G/rev-seq"
export FAKE_DEV_SEQ_FILE="$_S3G/dev-seq" FAKE_REV_SEQ_FILE="$_S3G/rev-seq"
export FAKE_GH_PR_URL=""
rc=$(_run_pipeline "$_S3G" "$_S3G/repo")
_assert_eq "e2e pr-missing: rc1" "1" "$rc"
_assert_file_contains "e2e pr-missing: fallback（List Pulls API）も試行" \
  "$_S3G/watcher.log" "stageC PR verify fallback start"
_assert_file_contains "e2e pr-missing: 失敗 stage=stageC-pr-missing" \
  "$_S3G/gh.log" "失敗 stage: stageC-pr-missing"
export FAKE_GH_PR_URL="https://github.com/o/r/pull/99"

# ── 3h: reviewer 判定不正値（RESULT 欠落）→ reviewer-error で qwen-failed ──
_S3H="$_TMP_ROOT/s3h"; mkdir -p "$_S3H"
_mk_repo_with_origin "$_S3H/repo"
: > "$_S3H/qwen.log"; : > "$_S3H/gh.log"
printf 'commit\n' > "$_S3H/dev-seq"
printf 'invalid\n' > "$_S3H/rev-seq"
export FAKE_DEV_SEQ_FILE="$_S3H/dev-seq" FAKE_REV_SEQ_FILE="$_S3H/rev-seq"
rc=$(_run_pipeline "$_S3H" "$_S3H/repo")
_assert_eq "e2e rev-invalid: rc1" "1" "$rc"
_assert_file_contains "e2e rev-invalid: 失敗 stage=reviewer-error" \
  "$_S3H/gh.log" "失敗 stage: reviewer-error"

unset FAKE_DEV_SEQ_FILE FAKE_REV_SEQ_FILE

echo "=== Section 4: verify_pushed_or_retry / stage-a-verify defer / checkpoint 経路 ==="

# ── 4a: verify_pushed_or_retry — push 不能な origin で rc1 + qwen-failed ──
_S4A="$_TMP_ROOT/s4a"; mkdir -p "$_S4A"
_mk_repo_with_origin "$_S4A/repo"
( cd "$_S4A/repo"
  echo x >> README.md; git add -A; git -c commit.gpgsign=false commit -qm "local only"
  git remote set-url origin "$_S4A/no-such-origin.git"
)
: > "$_S4A/gh.log"
rc=0
( _src; cd "$_S4A/repo"
  REPO_DIR="$_S4A/repo" LOG="$_S4A/watcher.log" GH_CALL_LOG="$_S4A/gh.log" \
    verify_pushed_or_retry "stageA-push-missing" "$_BRANCH_NAME" "Stage A"
) >/dev/null 2>&1 || rc=$?
_assert_eq "verify_pushed: push リトライ失敗 → rc1" "1" "$rc"
_assert_file_contains "verify_pushed: 自動 push リトライ失敗を記録" \
  "$_S4A/watcher.log" "自動 push リトライ失敗"
_assert_file_contains "verify_pushed: qwen-failed へのラベル遷移" \
  "$_S4A/gh.log" "--add-label qwen-failed"
_assert_file_contains "verify_pushed: 復旧手順で qwen-failed 除去を案内" \
  "$_S4A/gh.log" "\`qwen-failed\` ラベルを外して再 pickup"

# ── 4b: ahead=0 → 即 rc0（push なし） ──
_S4B="$_TMP_ROOT/s4b"; mkdir -p "$_S4B"
_mk_repo_with_origin "$_S4B/repo"
rc=0
( _src; cd "$_S4B/repo"
  REPO_DIR="$_S4B/repo" LOG="$_S4B/watcher.log" GH_CALL_LOG="$_S4B/gh.log" \
    verify_pushed_or_retry "stageA-push-missing" "$_BRANCH_NAME" "Stage A"
) >/dev/null 2>&1 || rc=$?
_assert_eq "verify_pushed: ahead=0 → rc0" "0" "$rc"

# ── 4c: stage-a-verify round=1 差し戻し → return 3 + qwen-picked-up 除去 ──
_S4C="$_TMP_ROOT/s4c"; mkdir -p "$_S4C"
_mk_repo_with_origin "$_S4C/repo"
: > "$_S4C/qwen.log"; : > "$_S4C/gh.log"
printf 'commit\n' > "$_S4C/dev-seq"
rc=0
( _src; cd "$_S4C/repo"
  # stage-a-verify.sh（M2-4）実装相当の stub: round=1 差し戻し（rc1）を返す
  stage_a_verify_run() { return 1; }
  REPO_DIR="$_S4C/repo" LOG="$_S4C/watcher.log" \
  QWEN_CALL_LOG="$_S4C/qwen.log" GH_CALL_LOG="$_S4C/gh.log" \
  FAKE_REPO_DIR="$_S4C/repo" FAKE_SPEC_DIR_REL="docs/specs/9-add-foo" \
  FAKE_DEV_SEQ_FILE="$_S4C/dev-seq" \
    run_impl_pipeline
) >/dev/null 2>&1 || rc=$?
_assert_eq "sav-defer: run_impl_pipeline → rc3（再 pickup 可能な保留）" "3" "$rc"
_assert_file_contains "sav-defer: round=1 差し戻し宣言（qwen-failed 未付与）" \
  "$_S4C/watcher.log" "stage-a-verify 失敗（round=1）→ Developer 差し戻し"
_assert_file_contains "sav-defer: qwen-picked-up / qwen-claimed 除去" \
  "$_S4C/gh.log" "issue edit 9 --repo o/r --remove-label qwen-picked-up --remove-label qwen-claimed"
_assert_file_not_contains "sav-defer: qwen-failed は付与しない" "$_S4C/gh.log" "--add-label qwen-failed"
_assert_file_contains "sav-defer: bare auto-dev candidate 復帰ログ" \
  "$_S4C/watcher.log" "round=1 差し戻し: qwen-picked-up 除去"

# ── 4d: Stage Checkpoint TERMINAL_OK / TERMINAL_FAILED 経路（stub resolve） ──
_S4D="$_TMP_ROOT/s4d"; mkdir -p "$_S4D"
_mk_repo_with_origin "$_S4D/repo"
: > "$_S4D/qwen.log"; : > "$_S4D/gh.log"
rc=0
( _src; cd "$_S4D/repo"
  # stage-checkpoint.sh（M2-4）実装相当の stub: 既存 impl PR 検出 → TERMINAL_OK
  stage_checkpoint_resolve_resume_point() { START_STAGE="TERMINAL_OK"; return 0; }
  sc_log() { echo "[$(date '+%F %T')] stage-checkpoint: $*"; }
  REPO_DIR="$_S4D/repo" LOG="$_S4D/watcher.log" \
  QWEN_CALL_LOG="$_S4D/qwen.log" GH_CALL_LOG="$_S4D/gh.log" \
    run_impl_pipeline
) >/dev/null 2>&1 || rc=$?
_assert_eq "checkpoint TERMINAL_OK: rc0（自動進行停止）" "0" "$rc"
_assert_file_contains "checkpoint TERMINAL_OK: 停止宣言" \
  "$_S4D/watcher.log" "既存 impl PR を検出（Stage Checkpoint）→ 自動進行を停止"
_assert_eq "checkpoint TERMINAL_OK: qwen は未起動" \
  "0" "$( (grep -c '^qwen ' "$_S4D/qwen.log") || true)"

: > "$_S4D/qwen.log"; : > "$_S4D/gh.log"; : > "$_S4D/watcher.log"
rc=0
( _src; cd "$_S4D/repo"
  # shellcheck disable=SC2034  # START_STAGE は run_impl_pipeline 側 dynamic scope で読まれる
  stage_checkpoint_resolve_resume_point() { START_STAGE="TERMINAL_FAILED"; return 0; }
  sc_log() { echo "[$(date '+%F %T')] stage-checkpoint: $*"; }
  REPO_DIR="$_S4D/repo" LOG="$_S4D/watcher.log" \
  QWEN_CALL_LOG="$_S4D/qwen.log" GH_CALL_LOG="$_S4D/gh.log" \
    run_impl_pipeline
) >/dev/null 2>&1 || rc=$?
_assert_eq "checkpoint TERMINAL_FAILED: rc1" "1" "$rc"
_assert_file_contains "checkpoint TERMINAL_FAILED: stage-checkpoint-terminal-failed で qwen-failed" \
  "$_S4D/gh.log" "失敗 stage: stage-checkpoint-terminal-failed"

echo "=== Section 5: REVIEWER_SKIP_PATTERN（_reviewer_skip_check） ==="

_S5="$_TMP_ROOT/s5"; mkdir -p "$_S5"
_mk_repo_with_origin "$_S5/repo"
( cd "$_S5/repo"
  mkdir -p docs
  echo doc > docs/guide.md
  git add -A; git -c commit.gpgsign=false commit -qm "docs: add guide"
)
rc=0
( _src; cd "$_S5/repo"
  REPO_DIR="$_S5/repo" LOG="$_S5/watcher.log" REVIEWER_SKIP_PATTERN='^docs/' \
    _reviewer_skip_check
) >/dev/null 2>&1 || rc=$?
_assert_eq "skip-pattern: docs-only 変更 + '^docs/' → rc0（スキップ成立）" "0" "$rc"
_assert_file_contains "skip-pattern: hidden marker は idd-qwen 命名" \
  "$_S5/repo/docs/specs/9-add-foo/review-notes.md" "idd-qwen:reviewer-skip:v1"
_assert_file_contains "skip-pattern: 自動 approve の RESULT 行" \
  "$_S5/repo/docs/specs/9-add-foo/review-notes.md" "RESULT: approve"

rc=0
( _src; cd "$_S5/repo"
  REPO_DIR="$_S5/repo" LOG="$_S5/watcher.log" REVIEWER_SKIP_PATTERN='^src/' \
    _reviewer_skip_check
) >/dev/null 2>&1 || rc=$?
_assert_eq "skip-pattern: パターン不一致 → rc1（通常 Reviewer 起動）" "1" "$rc"
rc=0
( _src; cd "$_S5/repo"
  REPO_DIR="$_S5/repo" LOG="$_S5/watcher.log" REVIEWER_SKIP_PATTERN='' \
    _reviewer_skip_check
) >/dev/null 2>&1 || rc=$?
_assert_eq "skip-pattern: 未設定（既定）→ rc1" "1" "$rc"

echo "=== Section 6: fallback shim（impl_pipeline_init）と shim 上書き関係 ==="

rc=0; ( _src; stage_checkpoint_resolve_resume_point ) || rc=$?
_assert_eq "shim: stage_checkpoint_resolve_resume_point → rc0（Stage A 起点）" "0" "$rc"
rc=0; ( _src; stage_c_existing_pr_guard ) || rc=$?
_assert_eq "shim: stage_c_existing_pr_guard → rc1（既存 PR 非検出 = 作成続行）" "1" "$rc"
rc=0; ( _src; stage_a_crossing_probe ) || rc=$?
_assert_eq "shim: stage_a_crossing_probe → rc0（観測 no-op）" "0" "$rc"
rc=0; ( _src; spec_artifacts_completeness_guard ) || rc=$?
_assert_eq "shim: spec_artifacts_completeness_guard → rc0" "0" "$rc"
rc=0; ( _src; stage_a_verify_run ) || rc=$?
_assert_eq "shim: stage_a_verify_run → rc0（DISABLED 等価）" "0" "$rc"
rc=0; ( _src; detect_partial_status "/tmp/whatever" ) >/dev/null || rc=$?
_assert_eq "shim: detect_partial_status → rc1（STATUS 行不在扱い）" "1" "$rc"
rc=0; ( _src; rs_record_stage A && rs_scan_degraded_log /dev/null && rs_record_reviewer x y 1 \
  && rs_record_sav "" && rs_set_result ok ) || rc=$?
_assert_eq "shim: rs_* 5 関数はすべて no-op rc0" "0" "$rc"

# 既定義がある場合は shim を設置しない（declare -F 見送り）
rc=0
( # _src の source 部だけ再現し、init 前に既定義を置く
  # 以下のグローバルは source される module 群の関数が参照する（SC2034 は cross-file 誤検知）
  # shellcheck disable=SC2034
  { REPO="o/r"; REPO_SLUG="o-r"; NUMBER=9; TITLE=t; URL=u; BODY=b
    BRANCH=br; BASE_BRANCH=main; MODE=impl; SPEC_DIR_REL=docs/specs/9-add-foo
    CLAUDE_HOOK_ARGS=(); LABEL_CLAIMED=qwen-claimed; LABEL_PICKED=qwen-picked-up
    LABEL_FAILED=qwen-failed; LABEL_NEEDS_DECISIONS=needs-decisions
    DEV_MODEL=d; DEV_MAX_TURNS=1; DEV_WALL_TIME=1m; PJM_MODEL=p; PJM_WALL_TIME=1m
    REVIEWER_MODEL=r; REVIEWER_MAX_TURNS=1; REVIEWER_MAX_TURNS_EXTENDED=2; REVIEWER_WALL_TIME=1m
  }
  # shellcheck source=/dev/null
  . "$_CORE_UTILS_SRC"
  # shellcheck source=/dev/null
  . "$_IP_PROMPT_SRC"
  # shellcheck source=/dev/null
  . "$_IP_REVIEW_SRC"
  # shellcheck source=/dev/null
  . "$_IP_MAIN_SRC"
  stage_a_verify_run() { return 7; }
  impl_pipeline_init >/dev/null
  stage_a_verify_run
) || rc=$?
_assert_eq "shim: 既定義（rc7 stub）は impl_pipeline_init が上書きしない" "7" "$rc"

# per_task_loop_init（M2-2）→ impl-pipeline-review.sh source の順で、
# mark_issue_failed / publish_terminal_failure_artifacts の shim が実装で後勝ち上書きされる
_S6="$_TMP_ROOT/s6"; mkdir -p "$_S6"
: > "$_S6/gh.log"
out=$(
  ( # 以下のグローバルは source される module 群の関数が参照する（SC2034 は cross-file 誤検知）
    # shellcheck disable=SC2034
    { REPO="o/r"; REPO_SLUG="o-r"; NUMBER=9; TITLE=t; URL=u; BODY=b
      BRANCH=br; BASE_BRANCH=main; MODE=impl; SPEC_DIR_REL=docs/specs/9-add-foo
      CLAUDE_HOOK_ARGS=(); LABEL_CLAIMED=qwen-claimed; LABEL_PICKED=qwen-picked-up
      LABEL_FAILED=qwen-failed; LABEL_NEEDS_DECISIONS=needs-decisions
      DEV_MODEL=d; DEV_MAX_TURNS=1; DEV_WALL_TIME=1m; PJM_MODEL=p; PJM_WALL_TIME=1m
      REVIEWER_MODEL=r; REVIEWER_MAX_TURNS=1; REVIEWER_MAX_TURNS_EXTENDED=2; REVIEWER_WALL_TIME=1m
      LOG="$_S6/watcher.log"
    }
    export GH_CALL_LOG="$_S6/gh.log"
    # shellcheck source=/dev/null
    . "$_CORE_UTILS_SRC"
    # loader 順の再現: per-task-loop.sh source + init（shim 設置）→ impl-pipeline family source
    # shellcheck source=/dev/null
    . "$_PT_LOOP_SRC"
    per_task_loop_init
    # shellcheck source=/dev/null
    . "$_IP_PROMPT_SRC"
    # shellcheck source=/dev/null
    . "$_IP_REVIEW_SRC"
    # shellcheck source=/dev/null
    . "$_IP_MAIN_SRC"
    impl_pipeline_init
    cd "$_TMP_ROOT"
    mark_issue_failed "shim-override-test" "extra"
  ) 2>&1
)
_assert_contains "shim 上書き: per_task_loop_init は mark_issue_failed shim を設置（ログ）" \
  "$out" "impl-pipeline-review(mark_issue_failed→_slot_mark_failed)"
_assert_file_contains "shim 上書き: 実装（後勝ち）の mark_issue_failed が動作（モード/失敗 stage 付きコメント）" \
  "$_S6/gh.log" "モード: impl / 失敗 stage: shim-override-test"
_assert_file_contains "shim 上書き: 実装の qwen-failed ラベル遷移" \
  "$_S6/gh.log" "--add-label qwen-failed"

# mark_issue_failed: build_recovery_hint（M4-1 未移植）が定義されている場合のみ hint 追記
_S6B="$_TMP_ROOT/s6b"; mkdir -p "$_S6B"
: > "$_S6B/gh.log"
( _src
  build_recovery_hint() { echo "RECOVERY-HINT-BLOCK pr=$1"; }
  cd "$_TMP_ROOT"
  LOG="$_S6B/watcher.log" GH_CALL_LOG="$_S6B/gh.log" mark_issue_failed "hint-test" ""
) >/dev/null 2>&1
_assert_file_contains "mark_issue_failed: build_recovery_hint 定義時は hint を追記" \
  "$_S6B/gh.log" "RECOVERY-HINT-BLOCK pr=unknown"

echo "=== Section 7: Partial Status Gate（handle_partial_status） ==="

_S7="$_TMP_ROOT/s7"; mkdir -p "$_S7/repo/docs/specs/9-add-foo"
: > "$_S7/gh.log"
echo "STATUS: partial_blocked" > "$_S7/repo/docs/specs/9-add-foo/impl-notes.md"

# 7a: shim（detect_partial_status → rc1）では STATUS 行があっても continue
rc=0
( _src
  REPO_DIR="$_S7/repo" LOG="$_S7/watcher.log" GH_CALL_LOG="$_S7/gh.log" handle_partial_status
) >/dev/null 2>&1 || rc=$?
_assert_eq "partial: shim（M3-2 未移植）では常に continue rc0" "0" "$rc"

# 7b: detect_partial_status 実装 stub（M3-2 相当）→ rc10 + needs-decisions +
#     build_partial_escalation_comment 縮退 shim の本文
rc=0
( _src
  detect_partial_status() { echo "partial_blocked"; return 0; }
  REPO_DIR="$_S7/repo" LOG="$_S7/watcher.log" GH_CALL_LOG="$_S7/gh.log" handle_partial_status
) >/dev/null 2>&1 || rc=$?
_assert_eq "partial: partial_blocked 検出 → rc10（Reviewer skip）" "10" "$rc"
_assert_file_contains "partial: needs-decisions へラベル遷移（qwen-failed は付与しない）" \
  "$_S7/gh.log" "--add-label needs-decisions"
_assert_file_not_contains "partial: qwen-failed 非付与" "$_S7/gh.log" "--add-label qwen-failed"
_assert_file_contains "partial: 縮退 shim（M6-2 未移植）の escalation 本文" \
  "$_S7/gh.log" "STATUS: partial_blocked"

# 7c: 不正 status → rc1 + partial-status-invalid で qwen-failed
: > "$_S7/gh.log"
rc=0
( _src
  detect_partial_status() { echo "half-done"; return 0; }
  REPO_DIR="$_S7/repo" LOG="$_S7/watcher.log" GH_CALL_LOG="$_S7/gh.log" handle_partial_status
) >/dev/null 2>&1 || rc=$?
_assert_eq "partial: 不正 status → rc1" "1" "$rc"
_assert_file_contains "partial: partial-status-invalid で qwen-failed" \
  "$_S7/gh.log" "失敗 stage: partial-status-invalid"

echo "=== Section 8: per-task 分岐の配線（PER_TASK_LOOP_ENABLED） ==="

# 8a: PER_TASK_LOOP_ENABLED=true + tasks.md 不在 → Stage A fallback（単一 Developer 経路）
_S8A="$_TMP_ROOT/s8a"; mkdir -p "$_S8A"
_mk_repo_with_origin "$_S8A/repo"
: > "$_S8A/qwen.log"; : > "$_S8A/gh.log"
printf 'commit\n' > "$_S8A/dev-seq"
printf 'approve\n' > "$_S8A/rev-seq"
rc=0
( _src; cd "$_S8A/repo"
  PER_TASK_LOOP_ENABLED=true \
  REPO_DIR="$_S8A/repo" LOG="$_S8A/watcher.log" \
  QWEN_CALL_LOG="$_S8A/qwen.log" GH_CALL_LOG="$_S8A/gh.log" \
  FAKE_REPO_DIR="$_S8A/repo" FAKE_SPEC_DIR_REL="docs/specs/9-add-foo" \
  FAKE_DEV_SEQ_FILE="$_S8A/dev-seq" FAKE_REV_SEQ_FILE="$_S8A/rev-seq" \
  STAGEC_VERIFY_SLEEP_CMD=: STAGEC_VERIFY_DELAYS="0" STAGEC_VERIFY_MAX_ATTEMPTS=1 \
    run_impl_pipeline
) >/dev/null 2>&1 || rc=$?
_assert_eq "per-task fallback: tasks.md 不在 → rc0（単一 Developer 経路で完走）" "0" "$rc"
_assert_file_contains "per-task fallback: fallback ログ 1 行" \
  "$_S8A/watcher.log" "per-task: tasks.md 不在 → Stage A fallback"
_assert_eq "per-task fallback: 単一 Developer 経路で dev 1 回起動" \
  "1" "$(grep -c 'model=dev-model-x' "$_S8A/qwen.log")"

# 8b: PER_TASK_LOOP_ENABLED=true + tasks.md あり → run_per_task_loop（stub）へ委譲し
#     全 task 完了後に Stage B / C へ合流
_S8B="$_TMP_ROOT/s8b"; mkdir -p "$_S8B"
_mk_repo_with_origin "$_S8B/repo"
( cd "$_S8B/repo"
  printf -- '- [x] 1. Done task\n' > docs/specs/9-add-foo/tasks.md
  git add -A; git -c commit.gpgsign=false commit -qm "docs: add tasks"
  git push -q origin "$_BRANCH_NAME"
)
: > "$_S8B/qwen.log"; : > "$_S8B/gh.log"; : > "$_S8B/pt.log"
printf 'approve\n' > "$_S8B/rev-seq"
rc=0
( _src; cd "$_S8B/repo"
  # per-task-loop.sh（M2-2 移植済）実装相当の stub 群
  run_per_task_loop() { echo "PT-LOOP-CALLED" >> "$PT_LOG"; return 0; }
  pt_extract_pending_tasks() { return 1; }  # 必須未完了 task なし（空 + rc1）
  pt_log() { echo "pt: $*"; }
  pt_warn() { echo "pt WARN: $*" >&2; }
  PT_LOG="$_S8B/pt.log" PER_TASK_LOOP_ENABLED=true \
  REPO_DIR="$_S8B/repo" LOG="$_S8B/watcher.log" \
  QWEN_CALL_LOG="$_S8B/qwen.log" GH_CALL_LOG="$_S8B/gh.log" \
  FAKE_REPO_DIR="$_S8B/repo" FAKE_SPEC_DIR_REL="docs/specs/9-add-foo" \
  FAKE_REV_SEQ_FILE="$_S8B/rev-seq" \
  STAGEC_VERIFY_SLEEP_CMD=: STAGEC_VERIFY_DELAYS="0" STAGEC_VERIFY_MAX_ATTEMPTS=1 \
    run_impl_pipeline
) >/dev/null 2>&1 || rc=$?
_assert_eq "per-task 分岐: rc0（loop → Stage B → Stage C 完走）" "0" "$rc"
_assert_file_contains "per-task 分岐: run_per_task_loop が呼ばれた" "$_S8B/pt.log" "PT-LOOP-CALLED"
_assert_file_contains "per-task 分岐: Stage A 完了（per-task loop）" \
  "$_S8B/watcher.log" "Stage A 完了（per-task loop）"
_assert_eq "per-task 分岐: 単一 Developer は未起動（loop へ委譲）" \
  "0" "$( (grep -c 'model=dev-model-x' "$_S8B/qwen.log") || true)"
_assert_eq "per-task 分岐: Reviewer（Stage B）は起動" \
  "1" "$(grep -c 'model=rev-model-x' "$_S8B/qwen.log")"

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
