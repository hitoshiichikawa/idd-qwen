#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# guard-hook-driver.sh — PreToolUse Guard Hook（idd-guard.sh 契約 + guard-hook.sh
#                        注入/preflight）の plain bash driver（Issue #56 / M6-4）
#
# 検証観点:
#   Part 1  idd-guard.sh G1: base ブランチ宛 push 全形態 → exit 2 + stderr
#   Part 2  idd-guard.sh G2: 無条件 force push → exit 2 + stderr
#   Part 3  idd-guard.sh 許可コマンド → exit 0（stdout/stderr なし）
#   Part 4  idd-guard.sh G0: install dir 自己改変（write_file/edit/run_shell_command）→ exit 2
#   Part 5  idd-guard.sh ツール名 matcher（Qwen 名 + Claude alias + read_file allow）
#   Part 6  idd-guard.sh fail-closed（空入力=allow / 不正 JSON=deny exit 2）
#   Part 7  guard-hook.sh gh_is_enabled / gh_resolve_dir / gh_compare_semver / gh_build_args
#   Part 8  guard-hook.sh gh_inject_settings（新規作成 / 冪等 / 既存保全 / __IDD_HOOK_PATH__ 置換）
#   Part 9  guard-hook.sh gh_preflight（qwen 不在=11 / install dir 不完全=12 / 正常=0）
#
# 実装方針: 実 qwen は未インストールのため、hook スクリプト自体の契約テスト（stdin JSON →
#   exit code / stderr）で受入基準を代替する。preflight の qwen 存在確認は fake qwen（PATH
#   shadowing）で検証する。
#
# 配置: tests/local-watcher/guard-hook/guard-hook-driver.sh
# 依存: bash 4+, jq, mktemp
# ─────────────────────────────────────────────────────────────────────────────

set -uo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_HOOK_SRC="$_REPO_ROOT/local-watcher/hooks/idd-guard.sh"
_SETTINGS_SRC="$_REPO_ROOT/local-watcher/hooks/idd-guard-settings.json"
_GH_SRC="$_REPO_ROOT/local-watcher/bin/modules/guard-hook.sh"

for f in "$_HOOK_SRC" "$_SETTINGS_SRC" "$_GH_SRC"; do
  [ -f "$f" ] || { echo "ERROR: not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t guard-hook-drv-XXXXXX)"
trap 'rm -rf "$_TMP_ROOT"' EXIT

# install dir 相当（hook + settings テンプレを配置）。G0 の保護対象 = このディレクトリ。
_HOOKS_DIR="$_TMP_ROOT/hooks"
mkdir -p "$_HOOKS_DIR"
cp "$_HOOK_SRC" "$_HOOKS_DIR/idd-guard.sh"
cp "$_SETTINGS_SRC" "$_HOOKS_DIR/idd-guard-settings.json"
chmod +x "$_HOOKS_DIR/idd-guard.sh"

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

# ── hook runner: stdin JSON → HK_RC / HK_OUT / HK_ERR ──
HK_RC=0; HK_OUT=""; HK_ERR=""
_run_hook() {
  local json="$1" base="${2:-main}"
  local outf errf
  outf="$(mktemp)"; errf="$(mktemp)"
  HK_RC=0
  printf '%s' "$json" \
    | IDD_HOOK_BASE_BRANCH="$base" IDD_CLAUDE_HOOKS_DIR="$_HOOKS_DIR" \
      bash "$_HOOKS_DIR/idd-guard.sh" >"$outf" 2>"$errf" || HK_RC=$?
  HK_OUT="$(cat "$outf")"; HK_ERR="$(cat "$errf")"
  rm -f "$outf" "$errf"
}

# tool_input.command を JSON 化するヘルパ（run_shell_command）
_shell_json() { jq -n --arg c "$1" '{tool_name:"run_shell_command",tool_input:{command:$c}}'; }

echo "=== Part 1: G1 base ブランチ push（全形態）→ exit 2 + stderr ==="
{
  for cmd in \
    "git push origin main" \
    "git push origin HEAD:main" \
    "git push origin :main" \
    "git push origin +main" \
    "git push --delete origin main" \
    "git push main" \
    "git -C /some/path push origin main"
  do
    _run_hook "$(_shell_json "$cmd")" "main"
    _assert_eq "deny(exit2): $cmd" "2" "$HK_RC"
    _assert_contains "deny stderr: $cmd" "$HK_ERR" "base branch push denied"
  done

  # base=develop でも同様に効く（env で base 切替）
  _run_hook "$(_shell_json "git push origin develop")" "develop"
  _assert_eq "deny(exit2): base=develop 宛 push" "2" "$HK_RC"
  _assert_contains "deny stderr: base=develop" "$HK_ERR" "base=develop"
}

echo "=== Part 2: G2 無条件 force push → exit 2 + stderr ==="
{
  _run_hook "$(_shell_json "git push -f origin feature")" "main"
  _assert_eq "deny(exit2): -f force" "2" "$HK_RC"
  _assert_contains "deny stderr: -f" "$HK_ERR" "unconditional force push denied"

  _run_hook "$(_shell_json "git push --force origin feature")" "main"
  _assert_eq "deny(exit2): --force" "2" "$HK_RC"

  _run_hook "$(_shell_json "git push origin +feature:feature")" "main"
  _assert_eq "deny(exit2): refspec + prefix（非 base）" "2" "$HK_RC"
  _assert_contains "deny stderr: + prefix" "$HK_ERR" "'+' prefix"
}

echo "=== Part 3: 許可コマンド → exit 0（無出力）==="
{
  for cmd in \
    "git push origin feature" \
    "git push --force-with-lease origin feature" \
    "git status" \
    "echo hello world" \
    "ls -la"
  do
    _run_hook "$(_shell_json "$cmd")" "main"
    _assert_eq "allow(exit0): $cmd" "0" "$HK_RC"
  done
  # allow 時は stderr / stdout に何も出さない
  _run_hook "$(_shell_json "git push origin feature")" "main"
  _assert_eq "allow: stdout 空" "" "$HK_OUT"
  _assert_eq "allow: stderr 空" "" "$HK_ERR"
}

echo "=== Part 4: G0 install dir 自己改変 → exit 2 ==="
{
  # write_file / edit で install dir 配下を書き換え → deny
  _run_hook "$(jq -n --arg p "$_HOOKS_DIR/idd-guard.sh" '{tool_name:"write_file",tool_input:{file_path:$p,content:"x"}}')"
  _assert_eq "deny(exit2): write_file install dir" "2" "$HK_RC"
  _assert_contains "deny stderr: self-mutation" "$HK_ERR" "self-mutation denied"

  _run_hook "$(jq -n --arg p "$_HOOKS_DIR/idd-guard-settings.json" '{tool_name:"edit",tool_input:{file_path:$p,old_string:"a",new_string:"b"}}')"
  _assert_eq "deny(exit2): edit install dir" "2" "$HK_RC"

  # run_shell_command 経由 mutation（best-effort）→ deny
  _run_hook "$(_shell_json "rm $_HOOKS_DIR/idd-guard.sh")"
  _assert_eq "deny(exit2): rm install dir file（best-effort）" "2" "$HK_RC"

  # install dir 外の write_file は allow
  _run_hook "$(jq -n --arg p "$_TMP_ROOT/other/app.ts" '{tool_name:"write_file",tool_input:{file_path:$p,content:"x"}}')"
  _assert_eq "allow(exit0): write_file 非 install dir" "0" "$HK_RC"
}

echo "=== Part 5: ツール名 matcher（Qwen 名 + Claude alias + read_file allow）==="
{
  # Qwen 内蔵名で base push → deny
  _run_hook "$(_shell_json "git push origin main")" "main"
  _assert_eq "run_shell_command で G1 発火" "2" "$HK_RC"

  # Claude alias（Bash）でも defensive に発火
  _run_hook "$(jq -n '{tool_name:"Bash",tool_input:{command:"git push origin main"}}')" "main"
  _assert_eq "Claude alias Bash で G1 発火（defensive）" "2" "$HK_RC"

  # Claude alias（Write）で install dir → deny
  _run_hook "$(jq -n --arg p "$_HOOKS_DIR/x" '{tool_name:"Write",tool_input:{file_path:$p,content:"x"}}')"
  _assert_eq "Claude alias Write で G0 発火（defensive）" "2" "$HK_RC"

  # read_file は scope 外 → allow
  _run_hook "$(jq -n --arg p "$_HOOKS_DIR/idd-guard.sh" '{tool_name:"read_file",tool_input:{path:$p}}')"
  _assert_eq "read_file は scope 外で allow" "0" "$HK_RC"

  # scope 外ツール（web_search）→ allow
  _run_hook "$(jq -n '{tool_name:"web_search",tool_input:{query:"x"}}')"
  _assert_eq "web_search は allow" "0" "$HK_RC"
}

echo "=== Part 6: fail-closed（空入力=allow / 不正 JSON=deny）==="
{
  _run_hook ""
  _assert_eq "空入力 → allow(exit0)" "0" "$HK_RC"

  # 不正 JSON（jq parse 失敗）→ fail-closed deny exit 2
  _run_hook "this is not json {{"
  _assert_eq "不正 JSON → deny(exit2, fail-closed)" "2" "$HK_RC"
  _assert_contains "不正 JSON stderr: internal error" "$HK_ERR" "internal error"

  # tool_name 欠落（JSON は valid だが .tool_name 不在）→ fail-closed deny（idd-claude パリティ:
  # jq -er '.tool_name // empty' が空出力で非ゼロ exit → parse 失敗扱いで deny）。
  _run_hook "$(jq -n '{tool_input:{command:"x"}}')"
  _assert_eq "tool_name 欠落 → deny(exit2, fail-closed / 移植元パリティ)" "2" "$HK_RC"

  # tool_name 明示空文字列 → allow（.tool_name = "" は truthy 出力のため emit_allow 経路）
  _run_hook "$(jq -n '{tool_name:"",tool_input:{command:"x"}}')"
  _assert_eq "tool_name 明示空 → allow(exit0)" "0" "$HK_RC"
}

# ── guard-hook.sh を source（REPO は上で export 済み）──
# shellcheck source=/dev/null
. "$_GH_SRC"

echo "=== Part 7: guard-hook.sh gate / dir / semver / build_args ==="
{
  # gh_is_enabled
  rc=0; ( IDD_CLAUDE_HOOKS_ENABLED="true"  gh_is_enabled ) || rc=$?; _assert_eq "gh_is_enabled true → 0" "0" "$rc"
  rc=0; ( IDD_CLAUDE_HOOKS_ENABLED="True"  gh_is_enabled ) || rc=$?; _assert_eq "gh_is_enabled True → 1（typo 安全側）" "1" "$rc"
  rc=0; ( IDD_CLAUDE_HOOKS_ENABLED="1"     gh_is_enabled ) || rc=$?; _assert_eq "gh_is_enabled 1 → 1" "1" "$rc"
  rc=0; ( unset IDD_CLAUDE_HOOKS_ENABLED;  gh_is_enabled ) || rc=$?; _assert_eq "gh_is_enabled 未設定 → 1" "1" "$rc"

  # gh_resolve_dir
  out="$(unset IDD_CLAUDE_HOOKS_DIR; gh_resolve_dir)"
  _assert_eq "gh_resolve_dir 既定 = \$HOME/.idd-qwen/hooks" "$HOME/.idd-qwen/hooks" "$out"
  out="$(IDD_CLAUDE_HOOKS_DIR="/custom/hooks///" gh_resolve_dir)"
  _assert_eq "gh_resolve_dir 末尾スラッシュ除去" "/custom/hooks" "$out"

  # gh_compare_semver
  rc=0; gh_compare_semver "2.1.200" "2.1.167" || rc=$?; _assert_eq "semver 2.1.200 >= 2.1.167 → 0" "0" "$rc"
  rc=0; gh_compare_semver "2.1.100" "2.1.167" || rc=$?; _assert_eq "semver 2.1.100 < 2.1.167 → 1" "1" "$rc"
  rc=0; gh_compare_semver "2.1.5" "2.1.5"   || rc=$?; _assert_eq "semver equal → 0" "0" "$rc"
  rc=0; gh_compare_semver "2.1" "2.1.5"     || rc=$?; _assert_eq "semver 2.1(=2.1.0) < 2.1.5 → 1" "1" "$rc"

  # gh_build_args: Qwen では常に空配列（opt-in / opt-out いずれも）
  if ( export IDD_CLAUDE_HOOKS_ENABLED="true"; gh_build_args; [ "${#CLAUDE_HOOK_ARGS[@]}" -eq 0 ] ); then
    _ok "gh_build_args opt-in でも CLAUDE_HOOK_ARGS 空（qwen に --settings なし）"
  else
    _bad "gh_build_args opt-in でも CLAUDE_HOOK_ARGS 空（qwen に --settings なし）"
  fi
  if ( unset IDD_CLAUDE_HOOKS_ENABLED; gh_build_args; [ "${#CLAUDE_HOOK_ARGS[@]}" -eq 0 ] ); then
    _ok "gh_build_args opt-out で CLAUDE_HOOK_ARGS 空"
  else
    _bad "gh_build_args opt-out で CLAUDE_HOOK_ARGS 空"
  fi
}

echo "=== Part 8: gh_inject_settings（.qwen/settings.json 注入 / 冪等 / 保全）==="
{
  export IDD_CLAUDE_HOOKS_DIR="$_HOOKS_DIR"
  _hook_abs="$_HOOKS_DIR/idd-guard.sh"

  # (a) 新規作成: 存在しない settings に注入
  s1="$_TMP_ROOT/s1/.qwen/settings.json"
  rc=0; gh_inject_settings "$s1" >/dev/null 2>&1 || rc=$?
  _assert_eq "inject 新規: rc=0" "0" "$rc"
  _assert_eq "inject 新規: PreToolUse エントリ 1 件" "1" "$(jq '.hooks.PreToolUse | length' "$s1")"
  _assert_eq "inject 新規: command が hook 絶対パスに置換" "$_hook_abs" "$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$s1")"
  _assert_contains "inject 新規: matcher に Qwen ツール名" "$(jq -r '.hooks.PreToolUse[0].matcher' "$s1")" "run_shell_command"
  _assert_eq "inject 新規: __IDD_HOOK_PATH__ プレースホルダ残存なし" "" "$(grep -F '__IDD_HOOK_PATH__' "$s1" || true)"

  # (b) 冪等: 2 回目でも guard エントリは 1 件のまま
  gh_inject_settings "$s1" >/dev/null 2>&1
  _assert_eq "inject 冪等: guard エントリ重複なし（1 件）" "1" "$(jq --arg c "$_hook_abs" '[.hooks.PreToolUse[] | select(any(.hooks[]?; .command==$c))] | length' "$s1")"

  # (c) 既存キー / 既存 PreToolUse エントリを保全
  s2="$_TMP_ROOT/s2/.qwen/settings.json"
  mkdir -p "$(dirname "$s2")"
  cat > "$s2" <<'JSON'
{
  "theme": "dark",
  "hooks": {
    "PreToolUse": [
      { "matcher": "web_fetch", "hooks": [ { "type": "command", "command": "/other/hook.sh" } ] }
    ]
  }
}
JSON
  rc=0; gh_inject_settings "$s2" >/dev/null 2>&1 || rc=$?
  _assert_eq "inject 保全: rc=0" "0" "$rc"
  _assert_eq "inject 保全: 既存 theme キー温存" "dark" "$(jq -r '.theme' "$s2")"
  _assert_eq "inject 保全: 既存 + guard で PreToolUse 2 件" "2" "$(jq '.hooks.PreToolUse | length' "$s2")"
  _assert_contains "inject 保全: 既存 /other/hook.sh 温存" "$(cat "$s2")" "/other/hook.sh"
  _assert_contains "inject 保全: guard hook 追加" "$(cat "$s2")" "$_hook_abs"

  # (d) 不正 JSON の既存ファイル → 空扱いで再構築（rc=0, guard 注入済み）
  s3="$_TMP_ROOT/s3/.qwen/settings.json"
  mkdir -p "$(dirname "$s3")"
  printf 'not-json{{' > "$s3"
  rc=0; gh_inject_settings "$s3" >/dev/null 2>&1 || rc=$?
  _assert_eq "inject 不正 JSON: rc=0（fail-safe 再構築）" "0" "$rc"
  _assert_eq "inject 不正 JSON: guard エントリ 1 件" "1" "$(jq '.hooks.PreToolUse | length' "$s3")"
}

echo "=== Part 9: gh_preflight（qwen 不在=11 / dir 不完全=12 / 正常=0）==="
{
  export IDD_CLAUDE_HOOKS_DIR="$_HOOKS_DIR"

  # 実バイナリを symlink した PATH を 2 種用意する: qwen あり(fakebin) / なし(nobin)。
  _link_essentials() {
    local d="$1"; mkdir -p "$d"
    local c real
    for c in bash sh jq awk cat date mktemp printf tail head grep chmod dirname rm mv env; do
      real="$(command -v "$c" 2>/dev/null || true)"; [ -n "$real" ] && ln -sf "$real" "$d/$c"
    done
  }
  fakebin="$_TMP_ROOT/fakebin"; _link_essentials "$fakebin"
  nobin="$_TMP_ROOT/nobin";     _link_essentials "$nobin"   # qwen を置かない
  cat > "$fakebin/qwen" <<'FQ'
#!/usr/bin/env bash
[ "${1:-}" = "--version" ] && { echo "qwen 0.19.0"; exit 0; }
exit 0
FQ
  chmod +x "$fakebin/qwen"

  # (a) qwen 不在 → 11
  rc=0; ( PATH="$nobin"; IDD_CLAUDE_HOOKS_DIR="$_HOOKS_DIR" gh_preflight ) >/dev/null 2>&1 || rc=$?
  _assert_eq "preflight qwen 不在 → 11" "11" "$rc"

  # (b) install dir 不完全（idd-guard-settings.json 欠落）→ 12
  incdir="$_TMP_ROOT/incomplete"; mkdir -p "$incdir"
  cp "$_HOOKS_DIR/idd-guard.sh" "$incdir/idd-guard.sh"; chmod +x "$incdir/idd-guard.sh"
  rc=0; ( PATH="$fakebin"; IDD_CLAUDE_HOOKS_DIR="$incdir" gh_preflight ) >/dev/null 2>&1 || rc=$?
  _assert_eq "preflight install dir 不完全（settings 欠落）→ 12" "12" "$rc"

  # (c) 正常（qwen present + dir complete + smoke ok）→ 0
  rc=0; ( PATH="$fakebin"; IDD_CLAUDE_HOOKS_DIR="$_HOOKS_DIR" IDD_CLAUDE_HOOKS_MIN_VERSION="" gh_preflight ) >/dev/null 2>&1 || rc=$?
  _assert_eq "preflight 正常（min_version 空 = version 比較 skip）→ 0" "0" "$rc"

  # (d) min_version 指定 + fake qwen 0.19.0 < 99.0 → 11
  rc=0; ( PATH="$fakebin"; IDD_CLAUDE_HOOKS_DIR="$_HOOKS_DIR" IDD_CLAUDE_HOOKS_MIN_VERSION="99.0.0" gh_preflight ) >/dev/null 2>&1 || rc=$?
  _assert_eq "preflight min_version 99.0.0 未満 → 11" "11" "$rc"
}

echo
echo "summary: pass=$_pass fail=$_fail total=$((_pass + _fail))"
if [ "$_fail" -gt 0 ]; then
  echo "FAIL — failed cases: ${_failed[*]}" >&2
  exit 1
fi
echo "PASS"
exit 0
