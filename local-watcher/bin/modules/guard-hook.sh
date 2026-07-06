#!/usr/bin/env bash
# shellcheck shell=bash
# guard-hook.sh — watcher の PreToolUse Guard Hook 注入モジュール (idd-claude #294 / Issue #56)
#
# 用途:
#   Qwen Code の PreToolUse フック機構を利用して base ブランチ宛 push / 無条件 force
#   push / guard install dir の自己改変を機械 deny する初版（G0 + G1 + G2）を、watcher
#   の qwen CLI 起動経路に opt-in で配線するためのヘルパ関数を集約する。本モジュールは
#   hook 本体（local-watcher/hooks/idd-guard.sh）と settings テンプレを user-scope の
#   $IDD_CLAUDE_HOOKS_DIR（既定 $HOME/.idd-qwen/hooks）に install.sh が配置している
#   前提のもとで、watcher 側の preflight ゲートと settings 注入を担う。
#   - gh_log / gh_warn / gh_error : `guard-hook:` 3 段 prefix logger
#   - gh_is_enabled               : IDD_CLAUDE_HOOKS_ENABLED の厳密 `true` 一致判定
#   - gh_resolve_dir              : install dir 絶対パス解決（末尾スラッシュ除去）
#   - gh_compare_semver           : 数値ベース semver 比較（`a -ge b` の bash 戻り値）
#   - gh_preflight                : qwen version → install dir 完全性 → smoke test の
#                                   fail-closed 連鎖（戻り値 0=pass / 11/12/13=fail）
#   - gh_build_args               : CLAUDE_HOOK_ARGS グローバル配列を構築（Qwen では常に空）
#   - gh_inject_settings          : idd-guard-settings.json を対象 .qwen/settings.json の
#                                   `.hooks.PreToolUse` へ冪等マージ（Qwen の注入経路）
#
# Qwen 適応（移植戦略 §2 / Issue #56）:
#   - 変数名 IDD_CLAUDE_HOOKS_* / CLAUDE_HOOK_ARGS は idd-claude パリティのため据置
#     （Issue #56 リネーム判断: 据置。CLAUDE_HOOK_ARGS は下流 12 callsite + 3 driver が
#     同名参照するため一貫リネームは M6-4 スコープ外 + 21 driver 回帰リスク。理由は
#     報告と本ヘッダに記録）。デフォルトパスのみ `.idd-claude` → `.idd-qwen` に置換。
#   - **注入経路の再設計**: Claude Code は `claude --settings <file>` で追加 settings を
#     注入できたが、Qwen Code には `--settings` 相当の CLI フラグが存在しない（settings は
#     system / `~/.qwen/settings.json` / project `.qwen/settings.json` の固定階層からのみ
#     ロードされる / 公式 docs 確認済み）。したがって gh_build_args は CLI 引数を積まず
#     （CLAUDE_HOOK_ARGS は空配列）、gh_inject_settings が対象 settings.json の `"hooks"`
#     キーへ冪等マージする方式に変更する。watcher は opt-in 時に user-scope
#     `~/.qwen/settings.json` へ注入する（qwen-issue-watcher.sh 配線）。
#   - preflight は `qwen --version` を対象とし、IDD_CLAUDE_HOOKS_MIN_VERSION が空（既定）の
#     場合は version 比較を skip（qwen CLI 存在確認のみ）。smoke test は Qwen decision 契約
#     （allow = exit 0）に合わせて「benign コマンドで exit 0」を期待する。
#
# 配置先:
#   $HOME/bin/modules/guard-hook.sh（install.sh が local-watcher/bin/modules/ から配置する）
#
# 依存:
#   - 本モジュールは qwen-issue-watcher.sh 本体から `source` される前提（単体起動しない）。
#   - `set -euo pipefail` は本体側で宣言済みのため、本モジュールでは宣言せず関数定義のみを持つ。
#   - グローバル変数（$REPO / $IDD_CLAUDE_HOOKS_ENABLED / $IDD_CLAUDE_HOOKS_DIR /
#     $IDD_CLAUDE_HOOKS_MIN_VERSION）は watcher-config.sh の Config ブロックで定義済み。bash の
#     遅延束縛により呼び出し時に解決される。$REPO 未定義時は ${REPO:-?} で防御する。
#   - 外部 CLI: qwen（version 取得）/ bash（smoke test 起動）/ jq（settings マージ）。

# guard-hook 専用ロガー（既存 sav_log / sh_log と同形式 / idd-claude #119 規約）。
# 行頭 `[YYYY-MM-DD HH:MM:SS] [$REPO] guard-hook:` の 3 段 prefix を維持し、
# `grep '\[.*\] guard-hook:'` で全件抽出可能。$REPO は本体側グローバルの遅延束縛。
gh_log() {
  echo "[$(date '+%F %T')] [${REPO:-?}] guard-hook: $*"
}
gh_warn() {
  echo "[$(date '+%F %T')] [${REPO:-?}] guard-hook: WARN: $*" >&2
}
gh_error() {
  echo "[$(date '+%F %T')] [${REPO:-?}] guard-hook: ERROR: $*" >&2
}

# ─── gh_is_enabled ───
#
# IDD_CLAUDE_HOOKS_ENABLED の値が文字列 `true` と **完全一致** する場合のみ opt-in 有効と判定する。
# Req 1.1 の typo 安全側設計（`True` / `1` / `yes` 等はすべて opt-out 扱い）。
# 戻り値: 0 = opt-in 有効 / 1 = opt-out（既定）
gh_is_enabled() {
  [ "${IDD_CLAUDE_HOOKS_ENABLED:-}" = "true" ]
}

# ─── gh_resolve_dir ───
#
# guard hook の install dir を絶対パスで stdout に返す（末尾スラッシュ除去）。
# 既定 `$HOME/.idd-qwen/hooks`、IDD_CLAUDE_HOOKS_DIR env で override 可（Req 1.4 / NFR 1.3）。
# 物理存在は問わない（呼び出し側 gh_preflight で判定する）。
gh_resolve_dir() {
  local dir="${IDD_CLAUDE_HOOKS_DIR:-$HOME/.idd-qwen/hooks}"
  while [ ${#dir} -gt 1 ] && [ "${dir: -1}" = "/" ]; do
    dir="${dir%/}"
  done
  printf '%s' "$dir"
}

# ─── gh_compare_semver ───
#
# 数値ベースの semver 比較（`major.minor.patch` 3 セグメント前提）。辞書順比較を避けるため
# `.` で split して数値比較する。比較対象に prefix（`v` 等）や suffix（`-beta` 等）が
# 紛れている場合はセグメントごとに leading int を読む（保守的）。CLI 非依存の純粋関数のため
# Qwen 移植でも無変更で踏襲する。
#
# 入力: $1 = 比較される version / $2 = 最小要求 version
# 戻り値: 0 = $1 >= $2 / 1 = $1 < $2 / 2 = parse 失敗（呼び出し側で fail-closed 扱い）
gh_compare_semver() {
  local a="$1"
  local b="$2"
  local a_major a_minor a_patch
  local b_major b_minor b_patch
  local IFS='.'
  # shellcheck disable=SC2206
  local -a aa=($a)
  # shellcheck disable=SC2206
  local -a bb=($b)
  IFS=' '

  # セグメントごとに先頭の整数だけ取り出す（例: `2.1.167-beta` → `2` / `1` / `167`）
  _gh_seg() {
    local s="${1:-0}"
    # 先頭の整数部だけ残す（非数字以降は捨てる）
    local out=""
    local i=0
    while [ "$i" -lt "${#s}" ]; do
      local c="${s:$i:1}"
      case "$c" in
        [0-9]) out+="$c" ;;
        *) break ;;
      esac
      i=$((i + 1))
    done
    [ -z "$out" ] && out=0
    printf '%s' "$out"
  }

  a_major="$(_gh_seg "${aa[0]:-0}")"
  a_minor="$(_gh_seg "${aa[1]:-0}")"
  a_patch="$(_gh_seg "${aa[2]:-0}")"
  b_major="$(_gh_seg "${bb[0]:-0}")"
  b_minor="$(_gh_seg "${bb[1]:-0}")"
  b_patch="$(_gh_seg "${bb[2]:-0}")"

  # 一切数値が拾えなければ parse 失敗（保守的に rc=2）
  case "$a_major$a_minor$a_patch$b_major$b_minor$b_patch" in
    *[!0-9]*) return 2 ;;
  esac

  if [ "$a_major" -gt "$b_major" ]; then return 0; fi
  if [ "$a_major" -lt "$b_major" ]; then return 1; fi
  if [ "$a_minor" -gt "$b_minor" ]; then return 0; fi
  if [ "$a_minor" -lt "$b_minor" ]; then return 1; fi
  if [ "$a_patch" -ge "$b_patch" ]; then return 0; fi
  return 1
}

# ─── gh_preflight ───
#
# opt-in 時の fail-closed ゲート。決定論的に以下の順で評価する（Req 5.1〜5.5）:
#   1. qwen --version を取得。IDD_CLAUDE_HOOKS_MIN_VERSION が非空なら比較（不足なら return 11）。
#      空（既定）なら version 比較を skip し、qwen CLI の PATH 存在のみ必須とする
#      （Qwen 適応: 検証済み最小バージョンが未確定のため / watcher-config.sh 既定は空）。
#   2. install dir 配下に idd-guard.sh / idd-guard-settings.json の両方が存在するかを確認
#      → 不在なら return 12
#   3. smoke test: 固定 fixture JSON を stdin に流して idd-guard.sh を起動し、exit 0
#      （= allow）を確認 → 非ゼロ（想定外 deny / crash）なら return 13
# すべて通れば return 0。副作用は stderr / stdout ログ出力のみ。
gh_preflight() {
  local hooks_dir
  hooks_dir="$(gh_resolve_dir)"
  local min_version="${IDD_CLAUDE_HOOKS_MIN_VERSION:-}"

  # 1. qwen CLI 存在 + （min_version 指定時のみ）version check
  if ! command -v qwen >/dev/null 2>&1; then
    gh_error "qwen CLI が PATH 上に見つかりません（IDD_CLAUDE_HOOKS_ENABLED=true 時は必須）"
    gh_error "Qwen Code を install するか、PATH を見直してください"
    return 11
  fi
  if [ -n "$min_version" ]; then
    local raw_version
    raw_version="$(qwen --version 2>/dev/null || true)"
    # `qwen --version` の出力例: `0.19.0` / `qwen 0.19.0` 等を許容。先頭の数値部を抽出。
    local detected
    detected="$(printf '%s' "$raw_version" | awk '{ for (i=1; i<=NF; i++) if ($i ~ /^[0-9]+\.[0-9]+/) { print $i; exit } }')"
    if [ -z "$detected" ]; then
      gh_error "qwen --version の出力から version を抽出できませんでした（raw='$raw_version'）"
      gh_error "qwen CLI が正常か確認し、IDD_CLAUDE_HOOKS_MIN_VERSION の前提を見直してください"
      return 11
    fi
    if ! gh_compare_semver "$detected" "$min_version"; then
      gh_error "qwen version $detected は最小要件 $min_version を満たしません"
      gh_error "Qwen Code を $min_version 以上に更新するか、IDD_CLAUDE_HOOKS_MIN_VERSION を緩めてください"
      return 11
    fi
    gh_log "preflight version ok detected=$detected min=$min_version"
  else
    gh_log "preflight version check skipped (IDD_CLAUDE_HOOKS_MIN_VERSION 未設定)"
  fi

  # 2. install dir completeness
  local hook_script="$hooks_dir/idd-guard.sh"
  local hook_settings="$hooks_dir/idd-guard-settings.json"
  if [ ! -f "$hook_script" ] || [ ! -f "$hook_settings" ]; then
    gh_error "guard hook install dir が不完全です: dir=$hooks_dir"
    [ ! -f "$hook_script" ] && gh_error "  missing: $hook_script"
    [ ! -f "$hook_settings" ] && gh_error "  missing: $hook_settings"
    gh_error "install.sh --local を再実行して hook 一式を配置してください"
    return 12
  fi
  if [ ! -x "$hook_script" ]; then
    gh_error "guard hook script に実行権限がありません: $hook_script"
    gh_error "install.sh --local を再実行するか chmod +x で実行権限を付与してください"
    return 12
  fi
  gh_log "preflight install dir ok dir=$hooks_dir"

  # 3. smoke test（Qwen decision 契約: allow = exit 0）
  local smoke_input='{"tool_name":"run_shell_command","tool_input":{"command":"echo idd-guard-smoke-ok"}}'
  local smoke_out smoke_rc
  smoke_out="$(printf '%s' "$smoke_input" | bash "$hook_script" 2>&1)" && smoke_rc=0 || smoke_rc=$?
  if [ "$smoke_rc" -ne 0 ]; then
    gh_error "guard hook smoke test が非ゼロ exit しました（rc=$smoke_rc, 期待 0=allow）"
    gh_error "  hook stdout/stderr 末尾: $(printf '%s' "$smoke_out" | tail -n 3)"
    gh_error "  IDD_HOOK_BASE_BRANCH / IDD_CLAUDE_HOOKS_DIR の設定を確認してください"
    return 13
  fi
  gh_log "preflight smoke test ok"

  return 0
}

# ─── gh_build_args ───
#
# Qwen 適応: Qwen Code には `claude --settings <file>` 相当の CLI フラグが存在しないため、
# guard hook を CLI 引数で注入する経路は取れない（注入は gh_inject_settings による
# .qwen/settings.json への `"hooks"` キーマージで行う）。したがって opt-in / opt-out いずれ
# でも CLAUDE_HOOK_ARGS は空配列とする（下流 qwen 起動 callsite に不正な --settings を
# 渡さないためにも空が正しい挙動）。
#
# 変数名 CLAUDE_HOOK_ARGS は idd-claude パリティで温存（Issue #56 リネーム判断: 据置。
# qwen-issue-watcher.sh + 8 モジュール + 3 driver が同名参照）。呼び出し側は
# `qwen ... ${CLAUDE_HOOK_ARGS[@]+"${CLAUDE_HOOK_ARGS[@]}"}` の形で安全展開する。
gh_build_args() {
  # shellcheck disable=SC2034  # CLAUDE_HOOK_ARGS is consumed by qwen-issue-watcher.sh call sites
  CLAUDE_HOOK_ARGS=()
}

# ─── gh_inject_settings <settings_json_path> ───
#
# Qwen の注入経路。idd-guard-settings.json テンプレの `__IDD_HOOK_PATH__` を hook 本体
# 絶対パスに置換し、対象 `.qwen/settings.json` の `.hooks.PreToolUse` へ冪等マージする。
#   - 既存 settings の他キー / 他 PreToolUse エントリは保全する。
#   - 同一 command（= 本 guard hook 絶対パス）の既存エントリは除去してから追加するため、
#     複数回実行しても重複しない（冪等）。
#   - 対象ファイル不在時は親ディレクトリ作成 + 新規作成。既存が不正 JSON の場合は空扱いで
#     再構築し WARN を出す（fail-safe）。
#   - 書き出しは一時ファイル + mv で原子的に行う。
#
# 入力: $1 = 注入先 settings.json のパス（例: $HOME/.qwen/settings.json）
# 戻り値: 0 = 注入成功 / 1 = 失敗（jq 不在 / テンプレ不在 / マージ・書き出し失敗）
# 副作用: gh_log 1 行（成功時）/ gh_warn（失敗時）+ settings ファイル書き換え
gh_inject_settings() {
  local settings_path="${1:-}"
  if [ -z "$settings_path" ]; then
    gh_warn "gh_inject_settings: 引数（settings.json パス）が未指定"
    return 1
  fi

  if ! command -v jq >/dev/null 2>&1; then
    gh_warn "gh_inject_settings: jq が PATH にないため settings 注入を skip"
    return 1
  fi

  local hooks_dir template hook_script
  hooks_dir="$(gh_resolve_dir)"
  template="$hooks_dir/idd-guard-settings.json"
  hook_script="$hooks_dir/idd-guard.sh"

  if [ ! -f "$template" ]; then
    gh_warn "gh_inject_settings: settings テンプレが見つかりません: $template"
    return 1
  fi

  # テンプレの __IDD_HOOK_PATH__ を hook 本体絶対パスに置換して guard フラグメントを得る。
  local fragment
  if ! fragment="$(jq --arg cmd "$hook_script" \
      '.hooks.PreToolUse |= map(.hooks |= map(if .command == "__IDD_HOOK_PATH__" then .command = $cmd else . end))' \
      "$template" 2>/dev/null)"; then
    gh_warn "gh_inject_settings: テンプレ JSON の解析に失敗: $template"
    return 1
  fi

  # 既存 settings（無ければ {}）。壊れた JSON は {} 扱いで WARN（fail-safe 再構築）。
  local existing='{}'
  if [ -f "$settings_path" ]; then
    if jq -e . "$settings_path" >/dev/null 2>&1; then
      existing="$(cat "$settings_path")"
    else
      gh_warn "gh_inject_settings: 既存 settings が不正 JSON のため空扱いで再構築: $settings_path"
    fi
  fi

  # 冪等マージ: 既存 PreToolUse から同一 command のエントリを除去してから guard を追加。
  local merged
  if ! merged="$(jq -n \
      --argjson base "$existing" \
      --argjson frag "$fragment" \
      --arg cmd "$hook_script" \
      '
        $base
        | .hooks = (.hooks // {})
        | .hooks.PreToolUse = (
            ((.hooks.PreToolUse // []) | map(select((any(.hooks[]?; .command == $cmd)) | not)))
            + $frag.hooks.PreToolUse
          )
      ' 2>/dev/null)"; then
    gh_warn "gh_inject_settings: settings マージ（jq）に失敗: $settings_path"
    return 1
  fi

  # 原子的書き出し（一時ファイル + mv）。
  local dir tmp
  dir="$(dirname "$settings_path")"
  if ! mkdir -p "$dir" 2>/dev/null; then
    gh_warn "gh_inject_settings: ディレクトリ作成に失敗: $dir"
    return 1
  fi
  if ! tmp="$(mktemp "${dir}/.idd-guard-settings.XXXXXX" 2>/dev/null)"; then
    gh_warn "gh_inject_settings: 一時ファイル作成に失敗: dir=$dir"
    return 1
  fi
  if ! printf '%s\n' "$merged" > "$tmp"; then
    rm -f "$tmp" 2>/dev/null || true
    gh_warn "gh_inject_settings: 一時ファイル書き出しに失敗"
    return 1
  fi
  if ! mv "$tmp" "$settings_path" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    gh_warn "gh_inject_settings: settings への mv に失敗: $settings_path"
    return 1
  fi

  gh_log "guard hooks を settings に注入: path=$settings_path hook=$hook_script"
  return 0
}
