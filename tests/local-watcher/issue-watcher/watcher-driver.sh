#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# watcher-driver.sh — qwen-issue-watcher.sh 本体（メインループ + モジュールローダ +
#                     doctor + flock 排他）の統合テスト（Issue #41 / M1-3）
#
# 検証観点（Issue #41 受入基準）:
#   A. モジュール欠落（REQUIRED core_utils.sh 不在）で明確なエラーを出して exit 1 で停止する
#   B. `--doctor`（scaffolding-health.sh 未移植時の builtin doctor）が read-only レポートを出す:
#      依存バイナリ / qwen version パース / モジュールロード状況（required=loaded / optional=not-ported）
#   C. qwen バージョン下限未満（例 0.1.0）は WARN を出して続行する（exit しない / 安全側）
#   D. qwen バージョン判定不能（version token 抽出不能）も WARN を出して続行する
#   E. flock 排他: 別プロセスがロック保持中に起動すると即「スキップ」して exit 0（dispatch しない）
#   F. 未移植フェーズ skip: OPTIONAL モジュール全不在なら全 Phase を `phase skip:` で skip し、
#      Phase C Dispatcher も slot-worker.sh 不在で skip して `完了` / exit 0（実 git repo で通す）
#   G. OPTIONAL モジュール存在時: 当該 Phase が実行される（skip されない）+ `<mod>_init` が呼ばれる
#
# 実装方針: 実 qwen / gh API を叩かないよう PATH shadowing（fake qwen）+ early-exit を活用する。
#   - fake qwen を PATH 先頭に置き、`command -v qwen` と `qwen --version` を制御する
#   - F/G は実 git ローカル repo（bare origin + clone）で offline に git fetch/checkout/pull を通す
#   - A/B/C/D/E は git 到達前に exit するため repo 不要
#   - 各起動は `env -i` でクリーン環境にし、呼び出しシェルの *_ENABLED 継承を排除する
#
# 配置: tests/local-watcher/issue-watcher/watcher-driver.sh
# 依存: bash 4+, git, jq, flock, timeout（システム）/ mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN_SRC="$_REPO_ROOT/local-watcher/bin"
_WATCHER_SRC="$_BIN_SRC/qwen-issue-watcher.sh"
_CONFIG_SRC="$_BIN_SRC/watcher-config.sh"
_CORE_UTILS_SRC="$_BIN_SRC/modules/core_utils.sh"
_ENV_LOADER_SRC="$_BIN_SRC/modules/env-loader.sh"

for f in "$_WATCHER_SRC" "$_CONFIG_SRC" "$_CORE_UTILS_SRC" "$_ENV_LOADER_SRC"; do
  [ -f "$f" ] || { echo "ERROR: fixture source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-watcher-drv-XXXXXX)"
_HOLDER_PID=""
cleanup() {
  if [ -n "$_HOLDER_PID" ]; then
    kill "$_HOLDER_PID" 2>/dev/null || true
    wait "$_HOLDER_PID" 2>/dev/null || true
  fi
  rm -rf "$_TMP_ROOT"
}
trap cleanup EXIT

_pass=0
_fail=0
_failed=()

_ok()   { _pass=$((_pass + 1)); printf '  ok   %s\n' "$1"; }
_bad()  { _fail=$((_fail + 1)); _failed+=("$1"); printf '  FAIL %s\n' "$1"; }

# 出力に needle が含まれることを assert。
_assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    _ok "$label"
  else
    _bad "$label"
    printf '    expected to contain: %q\n' "$needle" >&2
    printf '    actual output:\n%s\n' "$haystack" | sed 's/^/      /' >&2
  fi
}

# 出力に needle が含まれないことを assert。
_assert_not_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    _bad "$label"
    printf '    expected NOT to contain: %q\n' "$needle" >&2
  else
    _ok "$label"
  fi
}

_assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    _ok "$label"
  else
    _bad "$label"
    printf '    expected: %q  actual: %q\n' "$expected" "$actual" >&2
  fi
}

# fake qwen を生成（`--version` で $2 を出力、その他は no-op、常に exit 0）。
_make_fake_qwen() {
  local dir="$1" ver="$2"
  mkdir -p "$dir"
  cat > "$dir/qwen" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ]; then printf '%s\n' "$ver"; fi
exit 0
EOF
  chmod +x "$dir/qwen"
}

# 個別 bin ツリーを構築する。
#   \$1 = bindir（qwen-issue-watcher.sh / watcher-config.sh / modules/ を配置）
#   \$2 = include_core（1 なら REQUIRED core_utils.sh も配置 / 0 なら欠落させる）
# env-loader.sh は常に配置する（watcher-config.sh が source するため）。
_make_bin() {
  local bindir="$1" include_core="$2"
  mkdir -p "$bindir/modules"
  cp "$_WATCHER_SRC" "$bindir/qwen-issue-watcher.sh"
  cp "$_CONFIG_SRC"  "$bindir/watcher-config.sh"
  cp "$_ENV_LOADER_SRC" "$bindir/modules/env-loader.sh"
  if [ "$include_core" = "1" ]; then
    cp "$_CORE_UTILS_SRC" "$bindir/modules/core_utils.sh"
  fi
}

# 実 git ローカル repo（bare origin + clone）を offline で構築する。
_make_repo() {
  local repo="$1"
  git init -q -b main --bare "${repo}.git"
  git clone -q "${repo}.git" "$repo" 2>/dev/null
  git -C "$repo" -c user.email=t@example.com -c user.name=tester commit -q --allow-empty -m init
  git -C "$repo" -c user.email=t@example.com -c user.name=tester push -q origin main
}

# watcher を env -i のクリーン環境で起動して stdout+stderr / rc を取得する。
#   引数: <bindir> <home> <repo_dir> <lock_file> <fake_dir> [-- extra script args...]
# 追加 env は呼び出し前に `_EXTRA_ENV`（配列）で渡す。
_run_watcher() {
  local bindir="$1" home="$2" repo_dir="$3" lock="$4" fakedir="$5"; shift 5
  local -a args=()
  if [ "${1:-}" = "--" ]; then shift; args=("$@"); fi
  mkdir -p "$home"
  local out rc=0
  out="$(env -i \
    HOME="$home" \
    PATH="$fakedir:/usr/bin:/bin" \
    REPO="owner/test" \
    REPO_DIR="$repo_dir" \
    BASE_BRANCH="main" \
    LOG_DIR="$home/logs" \
    LOCK_FILE="$lock" \
    SLOT_LOCK_DIR="$home/locks" \
    WORKTREE_BASE_DIR="$home/worktrees" \
    bash "$bindir/qwen-issue-watcher.sh" "${args[@]}" 2>&1)" || rc=$?
  printf '%s' "$out"
  return "$rc"
}

echo "=== Test A: REQUIRED モジュール（core_utils.sh）欠落 → 明確なエラーで exit 1 ==="
{
  binA="$_TMP_ROOT/A/bin"; homeA="$_TMP_ROOT/A/home"; fakeA="$_TMP_ROOT/A/fake"
  _make_bin "$binA" 0                 # core_utils.sh を欠落
  _make_fake_qwen "$fakeA" "qwen 0.19.0"
  rc=0
  out="$(_run_watcher "$binA" "$homeA" "$homeA/repo" "$homeA/lock" "$fakeA")" || rc=$?
  _assert_eq "core_utils.sh 欠落で exit 1" "1" "$rc"
  _assert_contains "エラーに『必須モジュールが見つかりません』を含む" "$out" "必須モジュールが見つかりません"
  _assert_contains "エラーに欠落モジュール名 core_utils.sh を含む" "$out" "core_utils.sh"
}

echo "=== Test B: --doctor（builtin）read-only レポート ==="
{
  binB="$_TMP_ROOT/B/bin"; homeB="$_TMP_ROOT/B/home"; fakeB="$_TMP_ROOT/B/fake"
  _make_bin "$binB" 1
  _make_fake_qwen "$fakeB" "qwen version 0.19.3"
  rc=0
  out="$(_run_watcher "$binB" "$homeB" "$homeB/repo" "$homeB/lock" "$fakeB" -- --doctor)" || rc=$?
  _assert_eq "--doctor は exit 0" "0" "$rc"
  _assert_contains "builtin doctor ヘッダ" "$out" "qwen-issue-watcher doctor (builtin"
  _assert_contains "依存バイナリ qwen を ok 表示" "$out" "ok      qwen"
  _assert_contains "qwen version パース結果を表示" "$out" "parsed='0.19.3'"
  _assert_contains "required core_utils.sh を loaded 表示" "$out" "required core_utils.sh: loaded"
  _assert_contains "optional slot-worker.sh を not-ported 表示" "$out" "optional slot-worker.sh: not-ported"
}

echo "=== Test C: qwen バージョン下限未満 → WARN 続行 ==="
{
  binC="$_TMP_ROOT/C/bin"; homeC="$_TMP_ROOT/C/home"; fakeC="$_TMP_ROOT/C/fake"
  _make_bin "$binC" 1
  _make_fake_qwen "$fakeC" "qwen 0.1.0"
  rc=0
  out="$(_run_watcher "$binC" "$homeC" "$homeC/repo" "$homeC/lock" "$fakeC" -- --doctor)" || rc=$?
  _assert_eq "下限未満でも exit 0（続行）" "0" "$rc"
  _assert_contains "下限未満 WARN を出す" "$out" "下限 v0.19+ を満たしません"
}

echo "=== Test D: qwen バージョン判定不能 → WARN 続行 ==="
{
  binD="$_TMP_ROOT/D/bin"; homeD="$_TMP_ROOT/D/home"; fakeD="$_TMP_ROOT/D/fake"
  _make_bin "$binD" 1
  _make_fake_qwen "$fakeD" "no-version-here"
  rc=0
  out="$(_run_watcher "$binD" "$homeD" "$homeD/repo" "$homeD/lock" "$fakeD" -- --doctor)" || rc=$?
  _assert_eq "判定不能でも exit 0（続行）" "0" "$rc"
  _assert_contains "判定不能 WARN を出す" "$out" "バージョンを判定できませんでした"
}

echo "=== Test E: flock 排他（別プロセスがロック保持中は即スキップ exit 0）==="
{
  binE="$_TMP_ROOT/E/bin"; homeE="$_TMP_ROOT/E/home"; fakeE="$_TMP_ROOT/E/fake"
  lockE="$_TMP_ROOT/E/watcher.lock"
  _make_bin "$binE" 1
  _make_fake_qwen "$fakeE" "qwen 0.19.0"
  mkdir -p "$homeE"
  ready="$_TMP_ROOT/E/holder.ready"
  # 別プロセスが lockE を排他保持する（ready を touch 後、上限 5 秒保持）。
  ( exec 9>"$lockE"; if flock -n 9; then : > "$ready"; sleep 5; fi ) &
  _HOLDER_PID=$!
  # holder が実際にロックを取得するまで bounded に待つ。
  for _ in $(seq 1 50); do [ -f "$ready" ] && break; sleep 0.1; done
  _assert_eq "holder がロックを取得済み" "yes" "$([ -f "$ready" ] && echo yes || echo no)"
  rc=0
  out="$(_run_watcher "$binE" "$homeE" "$homeE/repo" "$lockE" "$fakeE")" || rc=$?
  _assert_eq "ロック保持中の起動は exit 0" "0" "$rc"
  _assert_contains "『他のインスタンスが実行中のためスキップ』を出す" "$out" "他のインスタンスが実行中のためスキップ"
  _assert_not_contains "dispatch に到達していない（完了ログなし）" "$out" "サイクル完了"
  kill "$_HOLDER_PID" 2>/dev/null || true
  wait "$_HOLDER_PID" 2>/dev/null || true
  _HOLDER_PID=""
}

echo "=== Test F: 未移植フェーズ全 skip（OPTIONAL 全不在）→ 完了 exit 0 ==="
{
  binF="$_TMP_ROOT/F/bin"; homeF="$_TMP_ROOT/F/home"; fakeF="$_TMP_ROOT/F/fake"
  repoF="$_TMP_ROOT/F/repo"; lockF="$_TMP_ROOT/F/watcher.lock"
  _make_bin "$binF" 1
  _make_fake_qwen "$fakeF" "qwen 0.19.0"
  _make_repo "$repoF"
  rc=0
  out="$(_run_watcher "$binF" "$homeF" "$repoF" "$lockF" "$fakeF")" || rc=$?
  _assert_eq "全 skip でも正常完了 exit 0" "0" "$rc"
  _assert_contains "最終『完了』ログ" "$out" "完了"
  _assert_contains "先頭 Phase（quota-aware）が skip される" "$out" "phase skip: process_quota_resume"
  _assert_contains "merge-queue Phase が skip される" "$out" "phase skip: process_merge_queue"
  _assert_contains "security-review Phase が skip される" "$out" "phase skip: process_security_review"
  _assert_contains "Phase C Dispatcher が slot-worker 不在で skip" "$out" "Phase C Dispatcher（モジュール slot-worker.sh 未配置"
}

echo "=== Test G: OPTIONAL モジュール存在 → 当該 Phase 実行 + <mod>_init 呼び出し ==="
{
  binG="$_TMP_ROOT/G/bin"; homeG="$_TMP_ROOT/G/home"; fakeG="$_TMP_ROOT/G/fake"
  repoG="$_TMP_ROOT/G/repo"; lockG="$_TMP_ROOT/G/watcher.lock"
  _make_bin "$binG" 1
  _make_fake_qwen "$fakeG" "qwen 0.19.0"
  _make_repo "$repoG"
  # ダミー OPTIONAL モジュール quota-aware.sh: `quota_aware_init`（init フック）と
  # `process_quota_resume`（Phase 本体）を定義する。ロード時に init が呼ばれ、
  # main loop で process_quota_resume が skip されず実行されることを検証する。
  cat > "$binG/modules/quota-aware.sh" <<'DUMMY'
#!/usr/bin/env bash
quota_aware_init() { echo "DUMMY_INIT_CALLED_quota_aware"; }
process_quota_resume() { echo "DUMMY_PHASE_RAN_quota_resume"; return 0; }
DUMMY
  rc=0
  out="$(_run_watcher "$binG" "$homeG" "$repoG" "$lockG" "$fakeG")" || rc=$?
  _assert_eq "OPTIONAL 存在時も exit 0" "0" "$rc"
  _assert_contains "<mod>_init（quota_aware_init）が source 時に呼ばれる" "$out" "DUMMY_INIT_CALLED_quota_aware"
  _assert_contains "ロード済み Phase（quota_resume）が実行される" "$out" "DUMMY_PHASE_RAN_quota_resume"
  _assert_not_contains "ロード済み Phase は skip されない" "$out" "phase skip: process_quota_resume"
  _assert_contains "未ロード Phase（merge-queue）は依然 skip される" "$out" "phase skip: process_merge_queue"
}

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
