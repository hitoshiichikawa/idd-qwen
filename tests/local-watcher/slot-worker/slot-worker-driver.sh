#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# slot-worker-driver.sh — modules/slot-worker.sh（Phase C Slot Runner / Triage +
#                         dispatch + mode 分岐）の plain bash driver（Issue #42 / M2-1）
#
# 検証観点（Issue #42 受入基準）:
#   1. Triage JSON パース: 正常（file 経路 / stream 経路）・schema 逸脱・空出力 →
#      フォールバックの各経路（_triage_validate_json / _triage_ingest_result）
#   2. claim → slot 起動 → モード分岐（design / impl / impl-resume / needs-decisions）の
#      分岐ロジック（gh / qwen は PATH shadowing で fake 化、git は実ローカル bare origin）
#   3. PARALLEL_SLOTS 排他（_slot_acquire の per-slot flock / _parallel_validate_slots 検証）
#   4. --json-schema 経路失敗時のフォールバック（schema なし再試行 → 成功 / 全滅 → qwen-failed）
#   5. 未移植モジュール向け fallback shim（slot_worker_init）と qwen/ 命名置換の pre-claim 判定
#
# 実装方針: 実 qwen / gh API を叩かないよう PATH shadowing（fake qwen / fake gh）を使う。
#   - fake qwen は stream-json の result イベント（.result = Triage 判定 JSON 文字列）を emit
#     し、--json-schema 構造化出力経路を再現する（env でエラー動作を切替）
#   - fake gh は全呼び出しを $GH_CALL_LOG に記録し、pr list / api graphql は fixture を返す
#   - _slot_run_issue の e2e は実 git ローカル repo（bare origin + clone + worktree）で
#     offline に branch push まで通す
#
# 配置: tests/local-watcher/slot-worker/slot-worker-driver.sh
# 依存: bash 4+, git, jq, flock, timeout（システム）/ mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN_SRC="$_REPO_ROOT/local-watcher/bin"
_CORE_UTILS_SRC="$_BIN_SRC/modules/core_utils.sh"
_SLOT_WORKER_SRC="$_BIN_SRC/modules/slot-worker.sh"
_TRIAGE_TMPL_SRC="$_BIN_SRC/triage-prompt.tmpl"
_FIXTURES="$_DRV_DIR/fixtures"

for f in "$_CORE_UTILS_SRC" "$_SLOT_WORKER_SRC" "$_TRIAGE_TMPL_SRC"; do
  [ -f "$f" ] || { echo "ERROR: fixture source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-slot-worker-drv-XXXXXX)"
_HOLDER_PID=""
cleanup() {
  if [ -n "$_HOLDER_PID" ]; then
    # holder は FIFO read 待ち。書き込みで解除してから回収する（失敗時は kill fallback）。
    if [ -p "$_TMP_ROOT/holder.fifo" ]; then
      timeout 2 bash -c "echo release > '$_TMP_ROOT/holder.fifo'" 2>/dev/null || true
    fi
    kill "$_HOLDER_PID" 2>/dev/null || true
    wait "$_HOLDER_PID" 2>/dev/null || true
  fi
  rm -rf "$_TMP_ROOT"
}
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

_assert_file_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then
    _ok "$label"
  else
    _bad "$label"
    printf '    expected file %s to contain: %q\n' "$file" "$needle" >&2
    # head を先に置き通常ファイルから読ませる（`sed | head -40` は head の早期クローズで
    # sed が SIGPIPE を受け、pipefail 下で診断出力パス自体が rc=141 abort しうる / #76 と同種）。
    if [ -f "$file" ]; then head -40 "$file" | sed 's/^/      /' >&2; fi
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

# ─── fake CLI 群（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"

# fake qwen:
#   - 全呼び出しの引数列を 1 行で $QWEN_CALL_LOG に記録
#   - QWEN_FAIL_ON_SCHEMA=1 かつ --json-schema あり → exit 2（フラグ未対応 CLI の再現）
#   - --model が $TRIAGE_MODEL_ID（既定 triage-model-x）→ Triage 応答:
#       QWEN_TRIAGE_EMPTY=1 なら result イベントなし（空出力ケース）、
#       それ以外は $QWEN_FAKE_TRIAGE_JSON の内容を .result に持つ result イベントを emit
#   - それ以外の --model（design 等）→ 汎用の成功 result イベントを emit
cat > "$_FAKE_BIN/qwen" <<'FAKE_QWEN'
#!/usr/bin/env bash
set -u
has_schema=0
model=""
prev=""
for a in "$@"; do
  if [ "$prev" = "--model" ]; then model="$a"; fi
  if [ "$a" = "--json-schema" ]; then has_schema=1; fi
  prev="$a"
done
# schema=0|1 marker を明示記録する（プロンプト本文に `--json-schema` の字面が含まれるため、
# 引数列の grep ではフラグ有無を判別できない）。
if [ -n "${QWEN_CALL_LOG:-}" ]; then
  { printf 'qwen schema=%d' "$has_schema"; for a in "$@"; do printf ' %q' "$a"; done; printf '\n'; } >> "$QWEN_CALL_LOG"
fi
if [ "${QWEN_FAIL_ON_SCHEMA:-0}" = "1" ] && [ "$has_schema" = "1" ]; then
  echo "error: unknown flag --json-schema" >&2
  exit 2
fi
if [ "$model" = "${QWEN_TRIAGE_MODEL_ID:-triage-model-x}" ]; then
  if [ "${QWEN_TRIAGE_EMPTY:-0}" = "1" ]; then
    printf '%s\n' '{"type":"system","subtype":"init"}'
    exit 0
  fi
  jq -c -n --rawfile j "${QWEN_FAKE_TRIAGE_JSON:?}" \
    '{type:"result",subtype:"success",is_error:false,result:$j,num_turns:3}'
  exit 0
fi
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"done","num_turns":3}'
exit 0
FAKE_QWEN
chmod +x "$_FAKE_BIN/qwen"

# fake gh: 全呼び出しを $GH_CALL_LOG へ記録。pr list / api graphql は fixture ファイルを返す。
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then
  printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"
fi
case "${1:-} ${2:-}" in
  "issue list")
    if [ -n "${GH_ISSUE_LIST_FILE:-}" ] && [ -f "$GH_ISSUE_LIST_FILE" ]; then
      cat "$GH_ISSUE_LIST_FILE"
    else
      echo "[]"
    fi
    ;;
  "pr list")
    if [ -n "${GH_PR_LIST_FILE:-}" ] && [ -f "$GH_PR_LIST_FILE" ]; then
      cat "$GH_PR_LIST_FILE"
    else
      echo "[]"
    fi
    ;;
  "api graphql")
    if [ -n "${GH_GRAPHQL_FILE:-}" ] && [ -f "$GH_GRAPHQL_FILE" ]; then
      cat "$GH_GRAPHQL_FILE"
    else
      echo '{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[]}}}}}'
    fi
    ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

export PATH="$_FAKE_BIN:$PATH"

# 現在のシェル（またはサブシェル）に core_utils + slot-worker を source する。
# slot_worker_init は module loader の `<mod>_init` フック相当として明示的に呼ぶ。
_src_modules() {
  # shellcheck disable=SC2034  # REPO は source される core_utils / slot-worker の関数群が参照する
  REPO="o/r"
  NUMBER="${NUMBER:-1}"
  IDD_SLOT_NUMBER="${IDD_SLOT_NUMBER:-1}"
  # shellcheck source=/dev/null
  . "$_CORE_UTILS_SRC"
  # shellcheck source=/dev/null
  . "$_SLOT_WORKER_SRC"
  slot_worker_init >/dev/null
}

echo "=== Section 1: Triage JSON パース（schema 検証 / ingest フォールバック） ==="

rc=0; ( _src_modules; _triage_validate_json "$_FIXTURES/triage-valid-ready.json" ) >/dev/null 2>&1 || rc=$?
_assert_eq "validate: 正常 (ready) → pass" "0" "$rc"

rc=0; ( _src_modules; _triage_validate_json "$_FIXTURES/triage-valid-needs-decisions.json" ) >/dev/null 2>&1 || rc=$?
_assert_eq "validate: 正常 (needs-decisions + classification) → pass" "0" "$rc"

rc=0; ( _src_modules; _triage_validate_json "$_FIXTURES/triage-invalid-status.json" ) >/dev/null 2>&1 || rc=$?
_assert_eq "validate: schema 逸脱 (status enum 外) → fail" "1" "$rc"

rc=0; ( _src_modules; _triage_validate_json "$_FIXTURES/triage-missing-keys.json" ) >/dev/null 2>&1 || rc=$?
_assert_eq "validate: schema 逸脱 (必須 key 欠落) → fail" "1" "$rc"

rc=0; ( _src_modules; _triage_validate_json "$_TMP_ROOT/no-such-file.json" ) >/dev/null 2>&1 || rc=$?
_assert_eq "validate: ファイル不在 → fail" "1" "$rc"

# ingest 経路 1: エージェント書き込みファイルが valid → そのまま採用（Claude parity）
t="$_TMP_ROOT/ingest-file"; mkdir -p "$t"
cp "$_FIXTURES/triage-valid-ready.json" "$t/triage.json"
rc=0; ( _src_modules; _triage_ingest_result "$t/triage.json" "$_FIXTURES/stream-empty.ndjson" 0 ) >/dev/null 2>&1 || rc=$?
_assert_eq "ingest: file 経路 valid → rc0" "0" "$rc"
_assert_eq "ingest: file 経路 valid → 内容保持" "ready" "$(jq -r '.status' "$t/triage.json")"

# ingest 経路 2: ファイル不在 + stream(plain JSON) → 抽出して file 化
t="$_TMP_ROOT/ingest-plain"; mkdir -p "$t"
rc=0; ( _src_modules; TMPDIR="$t" _triage_ingest_result "$t/triage.json" "$_FIXTURES/stream-result-plain.ndjson" 0 ) >/dev/null 2>&1 || rc=$?
_assert_eq "ingest: stream 経路 (plain) → rc0" "0" "$rc"
_assert_eq "ingest: stream 経路 (plain) → file 生成 + status" "ready" "$(jq -r '.status' "$t/triage.json" 2>/dev/null || echo MISSING)"

# ingest 経路 2: コードフェンス + 前後プローズ混在の最終応答から抽出
t="$_TMP_ROOT/ingest-fenced"; mkdir -p "$t"
rc=0; ( _src_modules; TMPDIR="$t" _triage_ingest_result "$t/triage.json" "$_FIXTURES/stream-result-fenced.ndjson" 0 ) >/dev/null 2>&1 || rc=$?
_assert_eq "ingest: stream 経路 (fenced) → rc0" "0" "$rc"
_assert_eq "ingest: stream 経路 (fenced) → status" "ready" "$(jq -r '.status' "$t/triage.json" 2>/dev/null || echo MISSING)"

# ingest フォールバック: file が schema 逸脱 → stream 経路で上書き確定
t="$_TMP_ROOT/ingest-fallback"; mkdir -p "$t"
cp "$_FIXTURES/triage-invalid-status.json" "$t/triage.json"
rc=0; ( _src_modules; TMPDIR="$t" _triage_ingest_result "$t/triage.json" "$_FIXTURES/stream-result-plain.ndjson" 0 ) >/dev/null 2>&1 || rc=$?
_assert_eq "ingest: file 逸脱 → stream フォールバック → rc0" "0" "$rc"
_assert_eq "ingest: file 逸脱 → stream フォールバック → status 置換" "ready" "$(jq -r '.status' "$t/triage.json")"

# ingest 全滅: file 不在 + result イベントなし（空出力）
t="$_TMP_ROOT/ingest-empty"; mkdir -p "$t"
rc=0; ( _src_modules; TMPDIR="$t" _triage_ingest_result "$t/triage.json" "$_FIXTURES/stream-empty.ndjson" 0 ) >/dev/null 2>&1 || rc=$?
_assert_eq "ingest: 空出力 → rc1（フォールバック失敗を通知）" "1" "$rc"

# ingest 全滅: result はあるが JSON でないテキスト
t="$_TMP_ROOT/ingest-nonjson"; mkdir -p "$t"
rc=0; ( _src_modules; TMPDIR="$t" _triage_ingest_result "$t/triage.json" "$_FIXTURES/stream-result-nonjson.ndjson" 0 ) >/dev/null 2>&1 || rc=$?
_assert_eq "ingest: 非 JSON 応答 → rc1" "1" "$rc"

# _normalize_slug（純粋関数）
out=$( ( _src_modules; _normalize_slug "Add Foo" ) )
_assert_eq "normalize_slug: 'Add Foo' → add-foo" "add-foo" "$out"
out=$( ( _src_modules; _normalize_slug "feat(watcher): ポート #42!!" ) )
_assert_eq "normalize_slug: 記号・和文の縮約" "feat-watcher-42" "$out"

echo "=== Section 2: pre-claim 判定（qwen/ 命名置換）+ PARALLEL_SLOTS 検証 + shim ==="

t="$_TMP_ROOT/preclaim"; mkdir -p "$t"

# check_open_design_pr: open design PR あり → skip (rc1)
printf '%s' '[{"number":12,"headRefName":"qwen/issue-7-design-foo"}]' > "$t/prlist-hit.json"
rc=0; ( _src_modules; GH_CALL_LOG="$t/gh1.log" GH_PR_LIST_FILE="$t/prlist-hit.json" check_open_design_pr 7 ) >/dev/null 2>&1 || rc=$?
_assert_eq "check_open_design_pr: qwen/issue-7-design-* OPEN → skip" "1" "$rc"

# check_open_design_pr: 番号違い（トークン分解ノイズ）→ continue (rc0)
printf '%s' '[{"number":12,"headRefName":"qwen/issue-77-design-foo"}]' > "$t/prlist-noise.json"
rc=0; ( _src_modules; GH_CALL_LOG="$t/gh2.log" GH_PR_LIST_FILE="$t/prlist-noise.json" check_open_design_pr 7 ) >/dev/null 2>&1 || rc=$?
_assert_eq "check_open_design_pr: strict prefix 不一致 → continue" "0" "$rc"

# check_existing_impl_pr: OPEN impl PR → skip (rc1)
printf '%s' '{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[{"number":5,"state":"OPEN","headRefName":"qwen/issue-7-impl-foo"}]}}}}}' > "$t/gql-open.json"
rc=0; ( _src_modules; GH_CALL_LOG="$t/gh3.log" GH_GRAPHQL_FILE="$t/gql-open.json" check_existing_impl_pr 7 ) >/dev/null 2>&1 || rc=$?
_assert_eq "check_existing_impl_pr: OPEN impl PR → skip" "1" "$rc"

# check_existing_impl_pr: CLOSED のみ → continue (rc0)
printf '%s' '{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[{"number":5,"state":"CLOSED","headRefName":"qwen/issue-7-impl-foo"}]}}}}}' > "$t/gql-closed.json"
rc=0; ( _src_modules; GH_CALL_LOG="$t/gh4.log" GH_GRAPHQL_FILE="$t/gql-closed.json" check_existing_impl_pr 7 ) >/dev/null 2>&1 || rc=$?
_assert_eq "check_existing_impl_pr: CLOSED のみ → continue" "0" "$rc"

# check_existing_impl_pr: design head は ignore → continue (rc0)
printf '%s' '{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[{"number":6,"state":"OPEN","headRefName":"qwen/issue-7-design-foo"}]}}}}}' > "$t/gql-design.json"
rc=0; ( _src_modules; GH_CALL_LOG="$t/gh5.log" GH_GRAPHQL_FILE="$t/gql-design.json" check_existing_impl_pr 7 ) >/dev/null 2>&1 || rc=$?
_assert_eq "check_existing_impl_pr: design PR は ignore → continue" "0" "$rc"

# _parallel_validate_slots
rc=0; ( _src_modules; PARALLEL_SLOTS=3 _parallel_validate_slots ) >/dev/null 2>&1 || rc=$?
_assert_eq "parallel_validate_slots: 3 → ok" "0" "$rc"
rc=0; ( _src_modules; PARALLEL_SLOTS=0 _parallel_validate_slots ) >/dev/null 2>&1 || rc=$?
_assert_eq "parallel_validate_slots: 0 → invalid" "1" "$rc"
rc=0; ( _src_modules; PARALLEL_SLOTS=abc _parallel_validate_slots ) >/dev/null 2>&1 || rc=$?
_assert_eq "parallel_validate_slots: 非数値 → invalid" "1" "$rc"

# slot_worker_init の fallback shim（未移植モジュール向け）
rc=0; ( _src_modules; po_check_dispatch_gate 1 '[]' && po_check_busy_wait 1 "reason" && po_busy_wait_reset 1 ) >/dev/null 2>&1 || rc=$?
_assert_eq "shim: po_* pass-through（Dispatcher unguarded 呼び出し対応）" "0" "$rc"
rc=0; ( _src_modules; BASE_BRANCH=main _assert_base_branch_resolved ) >/dev/null 2>&1 || rc=$?
_assert_eq "shim: _assert_base_branch_resolved 非空 → ok" "0" "$rc"
rc=0; ( _src_modules; BASE_BRANCH="" _assert_base_branch_resolved ) >/dev/null 2>&1 || rc=$?
_assert_eq "shim: _assert_base_branch_resolved 空 → fail" "1" "$rc"
rc=0; ( _src_modules; rs_init && rs_set_issue 1 && rs_set_mode impl && rs_set_result ok && rs_emit && tu_emit_issue_summary ) >/dev/null 2>&1 || rc=$?
_assert_eq "shim: rs_* / tu_* no-op" "0" "$rc"

echo "=== Section 3: PARALLEL_SLOTS 排他（per-slot flock） ==="

_LOCK_DIR="$_TMP_ROOT/locks"
mkdir -p "$_LOCK_DIR"
_lock1="$_LOCK_DIR/o-r-slot-1.lock"
touch "$_lock1"
# FIFO 制御の holder: `flock -c 'sleep N'` は kill してもインライン子プロセスが lock fd を
# 継承したまま残るため、read の解除（FIFO への書き込み）で決定論的に解放する。
_HOLDER_FIFO="$_TMP_ROOT/holder.fifo"
mkfifo "$_HOLDER_FIFO"
flock -x "$_lock1" -c "read -r _ < '$_HOLDER_FIFO'" &
_HOLDER_PID=$!
_held=0
for _ in $(seq 1 100); do
  if ! flock -n "$_lock1" -c true 2>/dev/null; then _held=1; break; fi
  sleep 0.1
done
_assert_eq "slot lock: holder が slot-1 lock を保持" "1" "$_held"

rc=0; ( _src_modules; SLOT_LOCK_DIR="$_LOCK_DIR" REPO_SLUG="o-r" _slot_acquire 1 ) >/dev/null 2>&1 || rc=$?
_assert_eq "slot lock: 保持中の slot-1 は取得失敗（排他）" "1" "$rc"

rc=0; ( _src_modules; SLOT_LOCK_DIR="$_LOCK_DIR" REPO_SLUG="o-r" _slot_acquire 2 ) >/dev/null 2>&1 || rc=$?
_assert_eq "slot lock: 別 slot-2 は独立に取得成功（非ブロッキング）" "0" "$rc"

echo release > "$_HOLDER_FIFO"
wait "$_HOLDER_PID" 2>/dev/null || true
_HOLDER_PID=""

rc=0; ( _src_modules; SLOT_LOCK_DIR="$_LOCK_DIR" REPO_SLUG="o-r" _slot_acquire 1 ) >/dev/null 2>&1 || rc=$?
_assert_eq "slot lock: holder 解放後は slot-1 取得成功" "0" "$rc"

echo "=== Section 4: _slot_run_issue e2e（fake qwen/gh + 実ローカル git） ==="

# 共通 runner（scenario ごとに env を差し替えて起動）
cat > "$_TMP_ROOT/runner.sh" <<'RUNNER'
#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=/dev/null
. "$CORE_UTILS_SRC"
# shellcheck source=/dev/null
. "$SLOT_WORKER_SRC"
slot_worker_init
if [ "${SCENARIO_FAKE_PIPELINE:-0}" = "1" ]; then
  run_impl_pipeline() {
    echo "invoked mode=$MODE branch=$BRANCH" >> "$PIPELINE_LOG"
    return 0
  }
fi
rc=0
( _slot_run_issue "${SCENARIO_SLOT:-1}" "$ISSUE_JSON" ) || rc=$?
echo "$rc" > "$SCENARIO_RC_FILE"
exit 0
RUNNER

_ISSUE_JSON='{"number":9,"title":"Add Foo","body":"","url":"https://github.com/o/r/issues/9","labels":[{"name":"auto-dev"}]}'

# scenario 用サンドボックス（bare origin + clone + 各種 log dir）を構築する。
#   $1 = scenario 名 / $2 = 1 なら docs/specs/9-add-foo/requirements.md を origin main に commit
_setup_scenario() {
  local name="$1" with_spec="${2:-0}"
  SCEN_DIR="$_TMP_ROOT/scen-$name"
  local seed="$SCEN_DIR/seed"
  mkdir -p "$seed"
  git -C "$seed" init -q -b main
  git -C "$seed" config user.email "test@example.com"
  git -C "$seed" config user.name "tester"
  echo "# seed" > "$seed/README.md"
  if [ "$with_spec" = "1" ]; then
    mkdir -p "$seed/docs/specs/9-add-foo"
    echo "# requirements" > "$seed/docs/specs/9-add-foo/requirements.md"
  fi
  git -C "$seed" add -A
  git -C "$seed" -c commit.gpgsign=false commit -qm "init"
  git clone -q --bare "$seed" "$SCEN_DIR/origin.git"
  git clone -q "$SCEN_DIR/origin.git" "$SCEN_DIR/repo"
  git -C "$SCEN_DIR/repo" config user.email "test@example.com"
  git -C "$SCEN_DIR/repo" config user.name "tester"
  mkdir -p "$SCEN_DIR/logs" "$SCEN_DIR/worktrees" "$SCEN_DIR/locks" "$SCEN_DIR/tmp"
  : > "$SCEN_DIR/gh.log"
  : > "$SCEN_DIR/qwen.log"
  : > "$SCEN_DIR/pipeline.log"
}

# scenario runner を隔離環境で起動し、_slot_run_issue の rc を echo する。
#   $1 = Triage 判定 JSON（fake qwen が .result に埋める） / 空 = 未使用
#   $2 = 1 なら fake run_impl_pipeline を定義
#   $3 = QWEN_FAIL_ON_SCHEMA / $4 = QWEN_TRIAGE_EMPTY
_run_scenario() {
  local triage_json="${1:-}" fake_pipeline="${2:-0}" fail_on_schema="${3:-0}" triage_empty="${4:-0}"
  rm -f "$SCEN_DIR/rc"
  env \
    PATH="$_FAKE_BIN:$PATH" \
    CORE_UTILS_SRC="$_CORE_UTILS_SRC" \
    SLOT_WORKER_SRC="$_SLOT_WORKER_SRC" \
    REPO="o/r" REPO_SLUG="o-r" \
    REPO_DIR="$SCEN_DIR/repo" \
    BASE_BRANCH="main" \
    LOG_DIR="$SCEN_DIR/logs" \
    WORKTREE_BASE_DIR="$SCEN_DIR/worktrees" \
    SLOT_LOCK_DIR="$SCEN_DIR/locks" \
    PARALLEL_SLOTS="2" \
    SLOT_INIT_HOOK="" \
    TMPDIR="$SCEN_DIR/tmp" \
    LABEL_CLAIMED="qwen-claimed" LABEL_PICKED="qwen-picked-up" \
    LABEL_NEEDS_DECISIONS="needs-decisions" LABEL_AWAITING_DESIGN="awaiting-design-review" \
    LABEL_READY="ready-for-review" LABEL_FAILED="qwen-failed" LABEL_SKIP_TRIAGE="skip-triage" \
    TRIAGE_MODEL="triage-model-x" TRIAGE_MAX_TURNS="15" TRIAGE_WALL_TIME="7m" \
    DEV_MODEL="dev-model-x" DEV_MAX_TURNS="60" DEV_WALL_TIME="45m" \
    TRIAGE_TEMPLATE="$_TRIAGE_TMPL_SRC" \
    TRIAGE_BARE="false" PATH_OVERLAP_CHECK="off" \
    IMPL_RESUME_PRESERVE_COMMITS="true" IMPL_RESUME_PROGRESS_TRACKING="true" \
    GH_CALL_LOG="$SCEN_DIR/gh.log" \
    QWEN_CALL_LOG="$SCEN_DIR/qwen.log" \
    QWEN_FAKE_TRIAGE_JSON="$triage_json" \
    QWEN_FAIL_ON_SCHEMA="$fail_on_schema" \
    QWEN_TRIAGE_EMPTY="$triage_empty" \
    PIPELINE_LOG="$SCEN_DIR/pipeline.log" \
    SCENARIO_RC_FILE="$SCEN_DIR/rc" \
    SCENARIO_FAKE_PIPELINE="$fake_pipeline" \
    ISSUE_JSON="$_ISSUE_JSON" \
    bash "$_TMP_ROOT/runner.sh" >/dev/null 2>&1 || true
  cat "$SCEN_DIR/rc" 2>/dev/null || echo "no-rc"
}

_origin_has_ref() { # $1 = ref（refs/heads/...）
  git -C "$SCEN_DIR/origin.git" show-ref --verify -q "$1"
}

# ── Scenario A: Triage → needs_architect=true → design モード ──
_setup_scenario design 0
jq '.needs_architect = true | .architect_reason = "新規 API 追加のため"' \
  "$_FIXTURES/triage-valid-ready.json" > "$_TMP_ROOT/triage-design.json"
rc=$(_run_scenario "$_TMP_ROOT/triage-design.json" 0)
_assert_eq "design: _slot_run_issue rc=0" "0" "$rc"
_assert_file_contains "design: Triage は TRIAGE_MODEL + --json-schema + --max-wall-time 7m で起動" \
  "$SCEN_DIR/qwen.log" "--model triage-model-x"
_assert_file_contains "design: Triage 呼び出しに --json-schema（schema=1 marker）" "$SCEN_DIR/qwen.log" "qwen schema=1"
_assert_file_contains "design: Triage の壁時間は TRIAGE_WALL_TIME" "$SCEN_DIR/qwen.log" "--max-wall-time 7m"
_assert_file_contains "design: design 実行は DEV_MODEL で起動" "$SCEN_DIR/qwen.log" "--model dev-model-x"
_assert_file_contains "design: design の壁時間は DEV_WALL_TIME" "$SCEN_DIR/qwen.log" "--max-wall-time 45m"
if _origin_has_ref "refs/heads/qwen/issue-9-design-add-foo"; then
  _ok "design: origin に qwen/issue-9-design-add-foo が push 済み（命名置換）"
else
  _bad "design: origin に qwen/issue-9-design-add-foo が push 済み（命名置換）"
fi
_assert_file_not_contains "design: qwen-picked-up への handover なし（design ルート）" \
  "$SCEN_DIR/gh.log" "--add-label qwen-picked-up"
_assert_file_contains "design: ピックアップ表明コメント（モード: design）" "$SCEN_DIR/gh.log" "モード: design"

# ── Scenario B: Triage → needs_architect=false → impl モード（fake pipeline） ──
_setup_scenario impl 0
rc=$(_run_scenario "$_FIXTURES/triage-valid-ready.json" 1)
_assert_eq "impl: _slot_run_issue rc=0" "0" "$rc"
_assert_file_contains "impl: qwen-claimed → qwen-picked-up handover" \
  "$SCEN_DIR/gh.log" "--remove-label qwen-claimed --add-label qwen-picked-up"
_assert_file_contains "impl: run_impl_pipeline へ mode=impl でディスパッチ" \
  "$SCEN_DIR/pipeline.log" "invoked mode=impl branch=qwen/issue-9-impl-add-foo"
if _origin_has_ref "refs/heads/qwen/issue-9-impl-add-foo"; then
  _ok "impl: origin に qwen/issue-9-impl-add-foo が push 済み"
else
  _bad "impl: origin に qwen/issue-9-impl-add-foo が push 済み"
fi

# ── Scenario C: 既存 spec dir あり → Triage スキップ → impl-resume モード ──
_setup_scenario resume 1
rc=$(_run_scenario "" 1)
_assert_eq "impl-resume: _slot_run_issue rc=0" "0" "$rc"
if [ ! -s "$SCEN_DIR/qwen.log" ]; then
  _ok "impl-resume: Triage 未実行（spec dir 検出でモード確定）"
else
  _bad "impl-resume: Triage 未実行（spec dir 検出でモード確定）"
fi
_assert_file_contains "impl-resume: run_impl_pipeline へ mode=impl-resume でディスパッチ" \
  "$SCEN_DIR/pipeline.log" "invoked mode=impl-resume branch=qwen/issue-9-impl-add-foo"
_assert_file_contains "impl-resume: handover 実施" \
  "$SCEN_DIR/gh.log" "--remove-label qwen-claimed --add-label qwen-picked-up"
if _origin_has_ref "refs/heads/qwen/issue-9-impl-add-foo"; then
  _ok "impl-resume: origin に impl branch が push 済み（fast-forward 経路）"
else
  _bad "impl-resume: origin に impl branch が push 済み（fast-forward 経路）"
fi

# ── Scenario D: Triage → needs-decisions → ラベル付け替えのみで正常終了 ──
_setup_scenario decisions 0
rc=$(_run_scenario "$_FIXTURES/triage-valid-needs-decisions.json" 0)
_assert_eq "needs-decisions: _slot_run_issue rc=0" "0" "$rc"
_assert_file_contains "needs-decisions: qwen-claimed 除去 + needs-decisions 付与" \
  "$SCEN_DIR/gh.log" "--remove-label qwen-claimed --add-label needs-decisions"
if [ -z "$(git -C "$SCEN_DIR/origin.git" for-each-ref 'refs/heads/qwen/*')" ]; then
  _ok "needs-decisions: branch push なし（実装フェーズ未着手）"
else
  _bad "needs-decisions: branch push なし（実装フェーズ未着手）"
fi
if [ ! -s "$SCEN_DIR/pipeline.log" ]; then
  _ok "needs-decisions: run_impl_pipeline 未呼び出し"
else
  _bad "needs-decisions: run_impl_pipeline 未呼び出し"
fi

# ── Scenario E: --json-schema 実行失敗 → schema なし再試行フォールバックで成功 ──
_setup_scenario schema-fallback 0
rc=$(_run_scenario "$_FIXTURES/triage-valid-ready.json" 1 1)
_assert_eq "schema-fallback: フォールバック後 rc=0" "0" "$rc"
_triage_calls=$(grep -c -- "--model triage-model-x" "$SCEN_DIR/qwen.log" || true)
_assert_eq "schema-fallback: Triage は 2 回起動（schema → plain）" "2" "$_triage_calls"
# NOTE(#76): `grep ... | head -1` は SIGPIPE flake の温床。head -1 が最初の 1 行を読んだ
# 時点でパイプ read 端を閉じるため、複数マッチ（ここでは Triage 2 回分の ~10KB 行）を書き込む
# grep が 2 行目の write でパイプ切断 → SIGPIPE(rc=141) を受ける。driver 全体が `set -euo
# pipefail` 下のため pipefail が 141 を伝播し、代入失敗 → set -e で driver が rc=141 で abort する。
# 早期クローズするパイプを避けるため `grep -m1`（最初のマッチで grep 自身が停止）を使う。
# 出力・rc とも `grep | head -1` と等価（マッチなし時は両者とも rc1）。
_first_call=$(grep -m1 -- "--model triage-model-x" "$SCEN_DIR/qwen.log")
# `grep | tail -1` は tail が EOF まで読み切るため grep は閉じたパイプへ write せず SIGPIPE 安全。
_second_call=$(grep -- "--model triage-model-x" "$SCEN_DIR/qwen.log" | tail -1)
# `printf | grep -qF` も grep -q の早期クローズで書き込み側が SIGPIPE を受けうる（#76 同種）。
# 固定文字列の部分一致は bash の `[[ == *lit* ]]` と等価（grep -qF と同じ検証能力）なので
# サブプロセス・パイプを介さず判定し、SIGPIPE 面を排除する。
if [[ "$_first_call" == *"qwen schema=1"* ]]; then
  _ok "schema-fallback: 1 回目は --json-schema 付き（schema=1）"
else
  _bad "schema-fallback: 1 回目は --json-schema 付き（schema=1）"
fi
if [[ "$_second_call" == *"qwen schema=0"* ]]; then
  _ok "schema-fallback: 2 回目は --json-schema なし（schema=0）"
else
  _bad "schema-fallback: 2 回目は --json-schema なし（schema=0）"
fi
_assert_file_contains "schema-fallback: 最終的に impl へディスパッチ" \
  "$SCEN_DIR/pipeline.log" "invoked mode=impl"

# ── Scenario F: Triage 空出力（両 attempt とも JSON 取得失敗）→ qwen-failed ──
_setup_scenario triage-empty 0
rc=$(_run_scenario "$_FIXTURES/triage-valid-ready.json" 0 0 1)
_assert_eq "triage 空出力: rc=1（失敗）" "1" "$rc"
_assert_file_contains "triage 空出力: qwen-failed 付与" "$SCEN_DIR/gh.log" "--add-label qwen-failed"
_assert_file_contains "triage 空出力: 失敗 stage は triage-json" "$SCEN_DIR/gh.log" "triage-json"

# ── Scenario G: impl モードだが run_impl_pipeline 未移植 → 明示 qwen-failed ──
_setup_scenario pipeline-missing 0
rc=$(_run_scenario "$_FIXTURES/triage-valid-ready.json" 0)
_assert_eq "pipeline 未移植: rc=1（失敗）" "1" "$rc"
_assert_file_contains "pipeline 未移植: qwen-failed 付与" "$SCEN_DIR/gh.log" "--add-label qwen-failed"
_assert_file_contains "pipeline 未移植: 失敗 stage は impl-pipeline-missing" \
  "$SCEN_DIR/gh.log" "impl-pipeline-missing"

echo "=== Section 5: Phase C Dispatcher 統合（auto-dev → claim → slot → Triage → mode） ==="

# 実 qwen-issue-watcher.sh を slot-worker.sh 込みで起動し、Dispatcher の claim
# （qwen-claimed 付与）→ slot fork → Triage → design モードまでの一連を検証する。
_WATCHER_SRC="$_BIN_SRC/qwen-issue-watcher.sh"
_CONFIG_SRC="$_BIN_SRC/watcher-config.sh"
_ENV_LOADER_SRC="$_BIN_SRC/modules/env-loader.sh"
if [ -f "$_WATCHER_SRC" ] && [ -f "$_CONFIG_SRC" ] && [ -f "$_ENV_LOADER_SRC" ]; then
  _setup_scenario dispatcher 0
  _S5_BIN="$SCEN_DIR/bin"
  _S5_HOME="$SCEN_DIR/home"
  mkdir -p "$_S5_BIN/modules" "$_S5_HOME"
  cp "$_WATCHER_SRC" "$_S5_BIN/qwen-issue-watcher.sh"
  cp "$_CONFIG_SRC" "$_S5_BIN/watcher-config.sh"
  cp "$_ENV_LOADER_SRC" "$_S5_BIN/modules/env-loader.sh"
  cp "$_CORE_UTILS_SRC" "$_S5_BIN/modules/core_utils.sh"
  cp "$_SLOT_WORKER_SRC" "$_S5_BIN/modules/slot-worker.sh"
  printf '[%s]' "$_ISSUE_JSON" > "$SCEN_DIR/issues.json"
  jq '.needs_architect = true | .architect_reason = "新規 API 追加のため"' \
    "$_FIXTURES/triage-valid-ready.json" > "$SCEN_DIR/triage-design.json"

  rc=0
  _s5_out="$(env -i \
    HOME="$_S5_HOME" \
    PATH="$_FAKE_BIN:/usr/bin:/bin" \
    TMPDIR="$SCEN_DIR/tmp" \
    REPO="o/r" \
    REPO_DIR="$SCEN_DIR/repo" \
    BASE_BRANCH="main" \
    LOG_DIR="$SCEN_DIR/logs" \
    LOCK_FILE="$SCEN_DIR/watcher.lock" \
    SLOT_LOCK_DIR="$SCEN_DIR/locks" \
    WORKTREE_BASE_DIR="$SCEN_DIR/worktrees" \
    PARALLEL_SLOTS="2" \
    TRIAGE_TEMPLATE="$_TRIAGE_TMPL_SRC" \
    TRIAGE_MODEL="triage-model-x" \
    DEV_MODEL="dev-model-x" \
    GH_CALL_LOG="$SCEN_DIR/gh.log" \
    GH_ISSUE_LIST_FILE="$SCEN_DIR/issues.json" \
    QWEN_CALL_LOG="$SCEN_DIR/qwen.log" \
    QWEN_FAKE_TRIAGE_JSON="$SCEN_DIR/triage-design.json" \
    bash "$_S5_BIN/qwen-issue-watcher.sh" 2>&1)" || rc=$?
  _assert_eq "dispatcher 統合: watcher exit 0" "0" "$rc"
  # 固定文字列部分一致は `[[ == *lit* ]]` で判定（SIGPIPE 面を排除 / #76 同種）。
  if [[ "$_s5_out" == *"dispatched #9 -> slot-"* ]]; then
    _ok "dispatcher 統合: dispatched #9 -> slot-N ログ"
  else
    _bad "dispatcher 統合: dispatched #9 -> slot-N ログ"
    printf '%s\n' "$_s5_out" | tail -30 | sed 's/^/      /' >&2
  fi
  if [[ "$_s5_out" == *"サイクル完了"* ]]; then
    _ok "dispatcher 統合: サイクル完了ログ"
  else
    _bad "dispatcher 統合: サイクル完了ログ"
  fi
  _assert_file_contains "dispatcher 統合: claim（qwen-claimed 付与）" \
    "$SCEN_DIR/gh.log" "issue edit 9 --repo o/r --add-label qwen-claimed"
  _assert_file_contains "dispatcher 統合: Triage 起動（--json-schema 経路）" \
    "$SCEN_DIR/qwen.log" "qwen schema=1"
  _assert_file_contains "dispatcher 統合: design モード表明コメント" \
    "$SCEN_DIR/gh.log" "モード: design"
  if _origin_has_ref "refs/heads/qwen/issue-9-design-add-foo"; then
    _ok "dispatcher 統合: origin に design branch push 済み"
  else
    _bad "dispatcher 統合: origin に design branch push 済み"
  fi
else
  _bad "dispatcher 統合: watcher 本体 / config / env-loader が見つからない"
fi

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
