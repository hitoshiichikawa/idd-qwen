#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# install-driver.sh — install.sh / install-lib.sh / setup.sh /
#                     com.local.qwen-issue-watcher.plist の統合テスト
#                     （Issue #57 / M7-1）
#
# 検証観点（Issue #57 受入基準）:
#   1. install.sh --dry-run       : 副作用ゼロ（FS を一切変更しない）で予定操作を列挙
#   2. install.sh --repo          : repo-template 一式（QWEN.md / .qwen/agents / .qwen/rules /
#                                   ISSUE_TEMPLATE / labels script）を配置
#   3. install.sh --local         : ~/bin（watcher 本体 + 全 tmpl + modules）と
#                                   ~/.idd-qwen/hooks（guard hook）と ~/.qwen-issue-watcher/logs を配置
#   4. install.sh --all           : repo + local の両方を配置
#   5. install.sh --force          : agents/rules は差分時 .bak once-only + 上書き。
#                                   QWEN.md は --force でも上書きしない（.org 並置）。
#                                   --force-qwen-md でのみ QWEN.md を .bak 退避 + 上書き。
#   6. 冪等規則                    : unchanged → SKIP / changed → .bak 一度だけ
#   7. 配布物リストの完全性        : local-watcher/bin の全 tmpl + 全 modules + 全 hooks が配布される
#   8. post-install --doctor       : 配布済み ~/bin/qwen-issue-watcher.sh --doctor が exit 0 で走る
#   9. macOS(launchd)経路          : uname=Darwin shim で plist が ~/Library/LaunchAgents に配置される
#  10. 引数パース / setup.sh ガード : --help / 未知オプション / setup.sh の非対話ノーarg 早期エラー
#
# 実装方針: 実 gh API / 実ネットワークを叩かないよう、repo 配置は常に --no-labels、
#   fake repo は origin 未設定の plain dir（inherited 検出は無音）。--local の doctor
#   検証のみ実 git bare+clone と fake qwen/gh を使う。
#
# 配置: tests/install/install-driver.sh（既存 24 driver パターン踏襲）
# 依存: bash 4+, git, jq, sed, cmp, find, mktemp, python3（plist 検証）
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../.." && pwd)"
_INSTALL="$_REPO_ROOT/install.sh"
_INSTALL_LIB="$_REPO_ROOT/install-lib.sh"
_SETUP="$_REPO_ROOT/setup.sh"
_TEMPLATE="$_REPO_ROOT/repo-template"
_WATCHER_BIN="$_REPO_ROOT/local-watcher/bin"
_HOOKS_SRC="$_REPO_ROOT/local-watcher/hooks"
_PLIST_SRC="$_WATCHER_BIN/LaunchAgents/com.local.qwen-issue-watcher.plist"

for f in "$_INSTALL" "$_INSTALL_LIB" "$_SETUP" "$_PLIST_SRC"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t iddq-install-drv-XXXXXX)"
trap 'rm -rf "$_TMP_ROOT"' EXIT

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
    _bad "$label"; printf '    expected to contain: %q\n' "$needle" >&2
  fi
}
_assert_not_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    _bad "$label"; printf '    expected NOT to contain: %q\n' "$needle" >&2
  else _ok "$label"; fi
}
_assert_file() {
  local label="$1" path="$2"
  if [ -f "$path" ]; then _ok "$label"; else
    _bad "$label"; printf '    expected file to exist: %s\n' "$path" >&2
  fi
}
_assert_no_path() {
  local label="$1" path="$2"
  if [ ! -e "$path" ]; then _ok "$label"; else
    _bad "$label"; printf '    expected path to be ABSENT: %s\n' "$path" >&2
  fi
}
_assert_exec() {
  local label="$1" path="$2"
  if [ -x "$path" ]; then _ok "$label"; else
    _bad "$label"; printf '    expected file to be executable: %s\n' "$path" >&2
  fi
}
_assert_same() {
  local label="$1" a="$2" b="$3"
  if cmp -s "$a" "$b"; then _ok "$label"; else
    _bad "$label"; printf '    expected identical content: %s == %s\n' "$a" "$b" >&2
  fi
}
_assert_differ() {
  local label="$1" a="$2" b="$3"
  if cmp -s "$a" "$b"; then
    _bad "$label"; printf '    expected differing content: %s != %s\n' "$a" "$b" >&2
  else _ok "$label"; fi
}

# fake bin: qwen(--version) + gh(label list=[]) を生成。$2 が "darwin" なら uname→Darwin shim も置く。
_make_fakebin() {
  local dir="$1" os="${2:-}"
  mkdir -p "$dir"
  cat > "$dir/qwen" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = "--version" ] && printf 'qwen 0.19.3\n'
exit 0
EOF
  cat > "$dir/gh" <<'EOF'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "label list") printf '[]' ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$dir/qwen" "$dir/gh"
  if [ "$os" = "darwin" ]; then
    cat > "$dir/uname" <<'EOF'
#!/usr/bin/env bash
printf 'Darwin\n'
EOF
    chmod +x "$dir/uname"
  fi
}

# install.sh を fake HOME / fake bin 付き PATH で起動。
#   引数: <home> <fakebin> -- <install args...>
_run_install() {
  local home="$1" fakebin="$2"; shift 2
  [ "${1:-}" = "--" ] && shift
  mkdir -p "$home"
  local out rc=0
  out="$(HOME="$home" PATH="$fakebin:$PATH" bash "$_INSTALL" "$@" 2>&1)" || rc=$?
  printf '%s' "$out"
  return "$rc"
}

# 実 git bare+clone を offline 構築（--doctor 検証用）。
_make_repo() {
  local repo="$1"
  git init -q -b main --bare "${repo}.git"
  git clone -q "${repo}.git" "$repo" 2>/dev/null
  git -C "$repo" -c user.email=t@example.com -c user.name=tester commit -q --allow-empty -m init
  git -C "$repo" -c user.email=t@example.com -c user.name=tester push -q origin main
}

_FAKEBIN="$_TMP_ROOT/fakebin"; _make_fakebin "$_FAKEBIN"

echo "=== Part 1: --dry-run（副作用ゼロ）==="
{
  home1="$_TMP_ROOT/p1/home"; repo1="$_TMP_ROOT/p1/repo"; mkdir -p "$repo1"
  rc=0
  out="$(_run_install "$home1" "$_FAKEBIN" -- --all --repo "$repo1" --dry-run --no-labels)" || rc=$?
  _assert_eq "--dry-run は exit 0" "0" "$rc"
  _assert_contains "[DRY-RUN] prefix を出す" "$out" "[DRY-RUN]"
  _assert_not_contains "[INSTALL] 実配置 prefix を出さない" "$out" "[INSTALL] NEW"
  _assert_no_path "dry-run: ~/bin を作らない" "$home1/bin"
  _assert_no_path "dry-run: ~/.idd-qwen を作らない" "$home1/.idd-qwen"
  _assert_no_path "dry-run: ~/.qwen-issue-watcher を作らない" "$home1/.qwen-issue-watcher"
  _assert_no_path "dry-run: repo QWEN.md を作らない" "$repo1/QWEN.md"
  _assert_no_path "dry-run: repo .qwen を作らない" "$repo1/.qwen"
}

echo "=== Part 2: --repo（template 配置）==="
{
  home2="$_TMP_ROOT/p2/home"; repo2="$_TMP_ROOT/p2/repo"; mkdir -p "$repo2"
  rc=0
  out="$(_run_install "$home2" "$_FAKEBIN" -- --repo "$repo2" --no-labels)" || rc=$?
  _assert_eq "--repo は exit 0" "0" "$rc"
  _assert_file "QWEN.md 配置" "$repo2/QWEN.md"
  _assert_same "QWEN.md == template" "$repo2/QWEN.md" "$_TEMPLATE/QWEN.md"
  _assert_file "ISSUE_TEMPLATE/feature.yml 配置" "$repo2/.github/ISSUE_TEMPLATE/feature.yml"
  _assert_file "ISSUE_TEMPLATE/config.yml 配置" "$repo2/.github/ISSUE_TEMPLATE/config.yml"
  _assert_file "ISSUE_TEMPLATE/bug-report.yml 配置" "$repo2/.github/ISSUE_TEMPLATE/bug-report.yml"
  _assert_file "labels script 配置" "$repo2/.github/scripts/idd-qwen-labels.sh"
  _assert_exec "labels script は実行可能" "$repo2/.github/scripts/idd-qwen-labels.sh"
  _assert_file "Actions workflow 配置 (#93)" "$repo2/.github/workflows/issue-to-pr.yml"
  _assert_same "Actions workflow == template" "$repo2/.github/workflows/issue-to-pr.yml" "$_TEMPLATE/.github/workflows/issue-to-pr.yml"
  # 配布物完全性: .qwen/agents/*.md と .qwen/rules/*.md がすべて配置される
  for src in "$_TEMPLATE"/.qwen/agents/*.md; do
    [ -e "$src" ] || continue
    base="$(basename "$src")"
    _assert_file "agents 配布: $base" "$repo2/.qwen/agents/$base"
  done
  for src in "$_TEMPLATE"/.qwen/rules/*.md; do
    [ -e "$src" ] || continue
    base="$(basename "$src")"
    _assert_file "rules 配布: $base" "$repo2/.qwen/rules/$base"
  done
  # --repo 単独では local 配置は行われない
  _assert_no_path "--repo 単独では ~/bin を作らない" "$home2/bin"
  # clean repo（origin 未設定 / docs-specs なし）→ inherited 警告なし
  _assert_not_contains "clean repo で inherited 警告なし" "$out" "WARNING:"
}

echo "=== Part 3: --local（~/bin + ~/.idd-qwen + ~/.qwen-issue-watcher 配置 / 完全性）==="
{
  home3="$_TMP_ROOT/p3/home"
  rc=0
  out="$(_run_install "$home3" "$_FAKEBIN" -- --local)" || rc=$?
  _assert_eq "--local は exit 0" "0" "$rc"
  _assert_file "qwen-issue-watcher.sh 配置" "$home3/bin/qwen-issue-watcher.sh"
  _assert_exec "qwen-issue-watcher.sh は実行可能" "$home3/bin/qwen-issue-watcher.sh"
  _assert_file "watcher-config.sh 配置" "$home3/bin/watcher-config.sh"
  if [ -d "$home3/.qwen-issue-watcher/logs" ]; then _ok "\$HOME/.qwen-issue-watcher/logs 作成"; else _bad "\$HOME/.qwen-issue-watcher/logs 作成"; fi

  # 完全性 1: bin/*.tmpl 全配布
  for src in "$_WATCHER_BIN"/*.tmpl; do
    [ -e "$src" ] || continue
    base="$(basename "$src")"
    _assert_file "tmpl 配布: $base" "$home3/bin/$base"
  done
  # 完全性 2: bin/modules/*.sh 全配布（+ 実行可能）
  _mods_total=0; _mods_ok=0
  for src in "$_WATCHER_BIN"/modules/*.sh; do
    [ -e "$src" ] || continue
    _mods_total=$((_mods_total + 1))
    base="$(basename "$src")"
    if [ -f "$home3/bin/modules/$base" ] && [ -x "$home3/bin/modules/$base" ]; then
      _mods_ok=$((_mods_ok + 1))
    fi
  done
  _assert_eq "modules 全配布（配置 == source 件数）" "$_mods_total" "$_mods_ok"

  # 完全性 3: hooks 一式（idd-guard.sh +x / settings 置換 / README）
  _assert_file "hooks: idd-guard.sh 配置" "$home3/.idd-qwen/hooks/idd-guard.sh"
  _assert_exec "hooks: idd-guard.sh は実行可能" "$home3/.idd-qwen/hooks/idd-guard.sh"
  _assert_file "hooks: idd-guard-settings.json 配置" "$home3/.idd-qwen/hooks/idd-guard-settings.json"
  _assert_file "hooks: README.md 配置" "$home3/.idd-qwen/hooks/README.md"
  # settings.json は __IDD_HOOK_PATH__ が絶対パスに置換済み
  settings_body="$(cat "$home3/.idd-qwen/hooks/idd-guard-settings.json")"
  _assert_not_contains "settings: placeholder が残らない" "$settings_body" "__IDD_HOOK_PATH__"
  _assert_contains "settings: 絶対 hook パスに置換済み" "$settings_body" "$home3/.idd-qwen/hooks/idd-guard.sh"

  # 案内文の qwen 化（issue-watcher.sh 系の旧名が混入しないこと）
  _assert_contains "cron 案内が qwen-issue-watcher.sh を参照" "$out" "\$HOME/bin/qwen-issue-watcher.sh"
  _assert_contains "前提ツールに qwen を含む" "$out" "qwen:"
}

echo "=== Part 4: --all（repo + local 両方）==="
{
  home4="$_TMP_ROOT/p4/home"; repo4="$_TMP_ROOT/p4/repo"; mkdir -p "$repo4"
  rc=0
  out="$(_run_install "$home4" "$_FAKEBIN" -- --all --repo "$repo4" --no-labels)" || rc=$?
  _assert_eq "--all は exit 0" "0" "$rc"
  _assert_file "--all: repo QWEN.md 配置" "$repo4/QWEN.md"
  _assert_file "--all: local watcher 配置" "$home4/bin/qwen-issue-watcher.sh"
  _assert_file "--all: guard hook 配置" "$home4/.idd-qwen/hooks/idd-guard.sh"
}

echo "=== Part 5: --force（agents/rules .bak once-only / QWEN.md 保護 / --force-qwen-md）==="
{
  home5="$_TMP_ROOT/p5/home"; repo5="$_TMP_ROOT/p5/repo"; mkdir -p "$repo5"
  # baseline 配置
  _run_install "$home5" "$_FAKEBIN" -- --repo "$repo5" --no-labels >/dev/null 2>&1 || true
  agent_dest="$repo5/.qwen/agents/developer.md"
  _assert_file "baseline: developer.md 配置" "$agent_dest"

  # (a) agents をユーザー編集 → --force で .bak once-only + OVERWRITE
  printf '\n# user local edit v1\n' >> "$agent_dest"
  rc=0
  out="$(_run_install "$home5" "$_FAKEBIN" -- --repo "$repo5" --no-labels --force)" || rc=$?
  _assert_eq "--force は exit 0" "0" "$rc"
  _assert_file "--force: developer.md.bak 作成（初回退避）" "$agent_dest.bak"
  _assert_same "--force: developer.md が template に上書き" "$agent_dest" "$_TEMPLATE/.qwen/agents/developer.md"
  # .bak にはユーザー編集内容が退避されている
  if grep -qF "user local edit v1" "$agent_dest.bak"; then _ok "--force: .bak にユーザー編集を退避"; else _bad "--force: .bak にユーザー編集を退避"; fi
  bak_snapshot="$(cat "$agent_dest.bak")"

  # (b) 再度編集 + 再 --force → .bak は once-only で温存（初回退避内容のまま）
  printf '\n# user local edit v2\n' >> "$agent_dest"
  out="$(_run_install "$home5" "$_FAKEBIN" -- --repo "$repo5" --no-labels --force)" || true
  _assert_eq "--force 再実行: .bak once-only（内容不変）" "$bak_snapshot" "$(cat "$agent_dest.bak")"
  _assert_contains "--force 再実行: 既存 .bak 保護ログ" "$out" "existing .bak preserved even with --force"

  # (c) QWEN.md はユーザー編集後 --force でも上書きしない → .org 並置
  printf '\n# my project rules\n' >> "$repo5/QWEN.md"
  qwen_user_snapshot="$(cat "$repo5/QWEN.md")"
  out="$(_run_install "$home5" "$_FAKEBIN" -- --repo "$repo5" --no-labels --force)" || true
  _assert_eq "--force: QWEN.md は据え置き（上書きしない）" "$qwen_user_snapshot" "$(cat "$repo5/QWEN.md")"
  _assert_file "--force: QWEN.md.org を並置" "$repo5/QWEN.md.org"
  _assert_same "--force: QWEN.md.org == template" "$repo5/QWEN.md.org" "$_TEMPLATE/QWEN.md"
  _assert_no_path "--force: QWEN.md.bak は作らない（--force 単体）" "$repo5/QWEN.md.bak"

  # (d) --force-qwen-md でのみ QWEN.md を .bak 退避 + template 上書き
  out="$(_run_install "$home5" "$_FAKEBIN" -- --repo "$repo5" --no-labels --force-qwen-md)" || true
  _assert_file "--force-qwen-md: QWEN.md.bak 作成" "$repo5/QWEN.md.bak"
  _assert_same "--force-qwen-md: QWEN.md == template に上書き" "$repo5/QWEN.md" "$_TEMPLATE/QWEN.md"
  if [ "$(cat "$repo5/QWEN.md.bak")" = "$qwen_user_snapshot" ]; then _ok "--force-qwen-md: .bak にユーザー版を退避"; else _bad "--force-qwen-md: .bak にユーザー版を退避"; fi
}

echo "=== Part 6: 冪等規則（unchanged → SKIP）==="
{
  home6="$_TMP_ROOT/p6/home"; repo6="$_TMP_ROOT/p6/repo"; mkdir -p "$repo6"
  _run_install "$home6" "$_FAKEBIN" -- --repo "$repo6" --no-labels >/dev/null 2>&1 || true
  # 変更なしで再実行 → QWEN.md / agents は SKIP(identical)
  rc=0
  out="$(_run_install "$home6" "$_FAKEBIN" -- --repo "$repo6" --no-labels)" || rc=$?
  _assert_eq "再 --repo は exit 0" "0" "$rc"
  _assert_contains "冪等: QWEN.md を SKIP(identical)" "$out" "SKIP"
  _assert_contains "冪等: identical to template ログ" "$out" "(identical to template)"
  _assert_not_contains "冪等: .bak を新規作成しない" "$out" "BACKUP"

  # --local 再実行も SKIP
  _run_install "$home6" "$_FAKEBIN" -- --local >/dev/null 2>&1 || true
  out="$(_run_install "$home6" "$_FAKEBIN" -- --local)" || true
  _assert_contains "冪等: --local 再実行で SKIP(identical)" "$out" "(identical to template)"
}

echo "=== Part 7: macOS(launchd) 経路 — uname=Darwin shim で plist 配置 ==="
{
  fakebin_d="$_TMP_ROOT/fakebin-darwin"; _make_fakebin "$fakebin_d" darwin
  home7="$_TMP_ROOT/p7/home"
  rc=0
  out="$(_run_install "$home7" "$fakebin_d" -- --local)" || rc=$?
  _assert_eq "Darwin --local は exit 0" "0" "$rc"
  _assert_file "Darwin: plist を ~/Library/LaunchAgents に配置" "$home7/Library/LaunchAgents/com.local.qwen-issue-watcher.plist"
  _assert_same "Darwin: plist == source" "$home7/Library/LaunchAgents/com.local.qwen-issue-watcher.plist" "$_PLIST_SRC"
  _assert_contains "Darwin: launchctl 案内を出す" "$out" "launchctl load"
}

echo "=== Part 8: post-install --doctor（配布済み watcher が read-only 点検を完走）==="
{
  home8="$_TMP_ROOT/p8/home"
  _run_install "$home8" "$_FAKEBIN" -- --local >/dev/null 2>&1 || true
  _assert_file "doctor 前提: watcher 本体が配布済み" "$home8/bin/qwen-issue-watcher.sh"
  # 実 git repo + .qwen scaffolding を用意
  doctor_repo="$_TMP_ROOT/p8/repo"
  _make_repo "$doctor_repo"
  mkdir -p "$doctor_repo/.qwen/agents" "$doctor_repo/.qwen/rules"
  echo dev > "$doctor_repo/.qwen/agents/developer.md"
  echo ears > "$doctor_repo/.qwen/rules/ears-format.md"
  rc=0
  out="$(env -i \
    HOME="$home8" \
    PATH="$_FAKEBIN:/usr/bin:/bin" \
    REPO="owner/test" \
    REPO_DIR="$doctor_repo" \
    BASE_BRANCH="main" \
    LOG_DIR="$home8/logs" \
    LOCK_FILE="$home8/lock" \
    SLOT_LOCK_DIR="$home8/locks" \
    WORKTREE_BASE_DIR="$home8/worktrees" \
    bash "$home8/bin/qwen-issue-watcher.sh" --doctor 2>&1)" || rc=$?
  _assert_eq "配布済み watcher の --doctor は exit 0" "0" "$rc"
  _assert_contains "--doctor が集約レポートを出す（RESULT:）" "$out" "RESULT:"
  _assert_contains "--doctor が対象 repo を表示" "$out" "owner/test"
}

echo "=== Part 9: 引数パース / setup.sh ガード ==="
{
  home9="$_TMP_ROOT/p9/home"; mkdir -p "$home9"
  # --help は exit 0 + usage を出力
  rc=0
  out="$(_run_install "$home9" "$_FAKEBIN" -- --help)" || rc=$?
  _assert_eq "--help は exit 0" "0" "$rc"
  _assert_contains "--help が usage を出す" "$out" "idd-qwen install helper"

  # 未知オプションは exit 1
  rc=0
  out="$(_run_install "$home9" "$_FAKEBIN" -- --bogus)" || rc=$?
  _assert_eq "未知オプションは exit 1" "1" "$rc"
  _assert_contains "未知オプションのエラー文言" "$out" "未知のオプション"

  # setup.sh: 非対話（stdin 非 tty）+ 引数なし → 早期エラー exit 2（clone 前に停止）
  rc=0
  out="$(HOME="$home9" PATH="$_FAKEBIN:$PATH" bash "$_SETUP" </dev/null 2>&1)" || rc=$?
  _assert_eq "setup.sh no-arg 非対話は exit 2" "2" "$rc"
  _assert_contains "setup.sh が代替手段を案内" "$out" "引数なし実行されました"
  _assert_contains "setup.sh の案内が idd-qwen URL を参照" "$out" "idd-qwen/main/setup.sh"
}

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
