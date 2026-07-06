#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# context-map-debugger-gate-driver.sh — context-map + debugger-gate の plain bash driver（M3-2）
#
#   対象モジュール:
#     - modules/context-map.sh  : per-task 実装前のファイル索引（決定論的 bash 生成 / LLM 非使用）
#     - modules/debugger-gate.sh: テスト失敗継続時の Debugger エージェント挿入ゲート
#
#   検証観点（Issue #48 受入基準 / テスト節）:
#     1. context-map 純粋関数（cm_enabled / boundary / candidate files/tests/docs /
#        compose / truncate / task-name / generate）— cm_generate が qwen を **一切起動しない**
#        （決定論的 bash 生成 = 索引の read-only 安全性はここで担保される）
#     2. per-task プロンプトへの context map ブロック注入（cm_enabled true/false 分岐）
#     3. debugger-gate 検出/検証関数（blocked marker / partial status / already-invoked /
#        validate_debugger_notes）
#     4. build_debugger_prompt の Qwen 命名 + read-only 二重防御（禁止事項 + .qwen/agents 参照）
#     5. run_debugger_stage e2e（qwen_run_stage 起動 params / 正常 verify / 非0 exit /
#        必須セクション欠落）
#     6. DEBUGGER_ENABLED opt-in 統合（run_per_task_loop の BLOCKED ゲート:
#        既定 false で Debugger 非起動 / =true でのみ起動）
#
#   実装方針（既存 design-pr-flow / per-task-loop driver の踏襲）:
#     - 実 qwen / gh API を叩かないよう PATH shadowing（fake qwen / fake gh）を使う。
#       fake qwen は prompt 本文で stage を判別（"Debugger Gate" → debugger / それ以外 →
#       implementer）し、implementer は tasks.md の checkbox を flip、debugger は
#       debugger-notes.md を append する。
#     - read-only 安全策の判断（Issue #48）: context-map は LLM 非使用の決定論 bash のため
#       索引に read-only guard は不要（cm_generate が qwen を起動しないことを検証）。
#       debugger は debugger-notes.md を正当に Write するため git-status 破棄は行わず、
#       read-only invariant は prompt 禁止事項 + validate_debugger_notes で担保する
#       （本 driver でその二重防御を検証）。
#
#   配置: tests/local-watcher/context-map-debugger-gate/context-map-debugger-gate-driver.sh
#   依存: bash 4+, git, jq, sed, awk, mktemp
# ─────────────────────────────────────────────────────────────────────────────

# 静的解析ノート: 本 driver は source 先モジュール（context-map / debugger-gate / per-task-loop
# family）が参照する config 系グローバル（REPO_SLUG / TITLE / BODY / BRANCH / REPO_DIR /
# PER_TASK_LOOP_ENABLED / DEBUGGER_ENABLED / LABEL_* 等）を代入するが、cross-file の使用が
# 静的解析からは見えず SC2034 を誤検知する（watcher-config.sh と同種の file-level 抑止）。
# また fake CLI（qwen/gh）へ env を渡すためのサブシェル内 export は SC2030/SC2031 を誘発するが、
# 子プロセスへの env 伝播が目的であり意図どおり（親へ戻す必要はない）。
# file-wide 抑止のため最初のコマンド（set -euo pipefail）より前に置く。
# shellcheck disable=SC2034,SC2030,SC2031
set -euo pipefail

_DRV_DIR="$(cd "$(dirname "$0")" && pwd)"
_REPO_ROOT="$(cd "$_DRV_DIR/../../.." && pwd)"
_BIN_SRC="$_REPO_ROOT/local-watcher/bin"
_MODS="$_BIN_SRC/modules"
_CORE_UTILS_SRC="$_MODS/core_utils.sh"
_CM_SRC="$_MODS/context-map.sh"
_DBG_SRC="$_MODS/debugger-gate.sh"
_PT_DIFFRANGE_SRC="$_MODS/per-task-loop-diffrange.sh"
_PT_EXEC_SRC="$_MODS/per-task-loop-exec.sh"
_PT_PROMPT_SRC="$_MODS/per-task-loop-prompt.sh"
_PT_LOOP_SRC="$_MODS/per-task-loop.sh"

for f in "$_CORE_UTILS_SRC" "$_CM_SRC" "$_DBG_SRC" "$_PT_DIFFRANGE_SRC" \
         "$_PT_EXEC_SRC" "$_PT_PROMPT_SRC" "$_PT_LOOP_SRC"; do
  [ -f "$f" ] || { echo "ERROR: source not found: $f" >&2; exit 2; }
done

_TMP_ROOT="$(mktemp -d -t qwen-cm-dbg-XXXXXX)"
cleanup() { rm -rf "$_TMP_ROOT"; }
trap cleanup EXIT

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
  local label="$1" hay="$2" needle="$3"
  if printf '%s' "$hay" | grep -qF -- "$needle"; then _ok "$label"; else
    _bad "$label"; printf '    expected output to contain: %q\n' "$needle" >&2
    printf '    got: %q\n' "$hay" >&2; fi
}
_assert_not_contains() {
  local label="$1" hay="$2" needle="$3"
  if printf '%s' "$hay" | grep -qF -- "$needle"; then
    _bad "$label"; printf '    expected output NOT to contain: %q\n' "$needle" >&2
  else _ok "$label"; fi
}
_assert_file_contains() {
  local label="$1" file="$2" needle="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then _ok "$label"; else
    _bad "$label"; printf '    expected file %s to contain: %q\n' "$file" "$needle" >&2
    [ -f "$file" ] && sed 's/^/      /' "$file" | head -30 >&2; fi
}
_assert_file_absent_or_missing_marker() {
  local label="$1" file="$2" needle="$3"
  if [ ! -f "$file" ] || ! grep -qF -- "$needle" "$file"; then _ok "$label"; else
    _bad "$label"; printf '    expected file %s NOT to contain: %q\n' "$file" "$needle" >&2; fi
}

# ─── fake CLI 群（PATH shadowing）───
_FAKE_BIN="$_TMP_ROOT/fakebin"
mkdir -p "$_FAKE_BIN"

# fake qwen: stage を prompt 本文で判別する。
#   - 全呼び出しを $QWEN_CALL_LOG に記録（--model 等 params 検証用）
#   - prompt に "Debugger Gate" を含む → Debugger stage:
#       * $QWEN_DBG_CALL_MARKER に "DEBUGGER_INVOKED" を追記（opt-in ゲート検証用）
#       * QWEN_DBG_FAIL=1 → exit $QWEN_DBG_FAIL_RC（qwen 非0 exit の再現）
#       * QWEN_DBG_MODE=valid-task|valid-issue|invalid|none → debugger-notes.md を append
#   - それ以外 → Implementer stage: QWEN_FAKE_TASKS_MD の checkbox を flip
cat > "$_FAKE_BIN/qwen" <<'FAKE_QWEN'
#!/usr/bin/env bash
set -u
if [ -n "${QWEN_CALL_LOG:-}" ]; then
  { printf 'qwen'; for a in "$@"; do printf ' %q' "$a"; done; printf '\n'; } >> "$QWEN_CALL_LOG"
fi
# extract prompt value (arg after -p)
prompt=""; prev=""
for a in "$@"; do
  [ "$prev" = "-p" ] && prompt="$a"
  prev="$a"
done
case "$prompt" in
  *"Debugger Gate"*)
    [ -n "${QWEN_DBG_CALL_MARKER:-}" ] && echo "DEBUGGER_INVOKED" >> "$QWEN_DBG_CALL_MARKER"
    if [ "${QWEN_DBG_FAIL:-0}" = "1" ]; then echo "debugger boom" >&2; exit "${QWEN_DBG_FAIL_RC:-1}"; fi
    if [ -n "${QWEN_DBG_TARGET:-}" ]; then
      case "${QWEN_DBG_MODE:-none}" in
        valid-task)
          printf '## Task %s\n\n### 根本原因\nx\n\n### 修正手順\nx\n\n### 検証方法\nx\n\n### 関連参考資料\nx\n' \
            "${QWEN_DBG_TASK:-1}" >> "$QWEN_DBG_TARGET" ;;
        valid-issue)
          printf '# Debugger Notes\n\n## 根本原因\nx\n\n## 修正手順\nx\n\n## 検証方法\nx\n\n## 関連参考資料\nx\n' \
            >> "$QWEN_DBG_TARGET" ;;
        invalid)
          printf '## 根本原因\nonly one section present\n' >> "$QWEN_DBG_TARGET" ;;
        none) : ;;
      esac
    fi
    exit 0
    ;;
  *)
    if [ -n "${QWEN_FAKE_TASKS_MD:-}" ] && [ -f "${QWEN_FAKE_TASKS_MD:-/nonexistent}" ]; then
      sed -i -E "s/^- \[ \] (${QWEN_FAKE_FLIP_ID:-1})\. /- [x] \1. /" "$QWEN_FAKE_TASKS_MD"
    fi
    exit 0
    ;;
esac
FAKE_QWEN
chmod +x "$_FAKE_BIN/qwen"

# fake gh: 全呼び出しを $GH_CALL_LOG に記録し、fixture JSON を返す（log-only の edit/comment 含む）。
cat > "$_FAKE_BIN/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -u
if [ -n "${GH_CALL_LOG:-}" ]; then printf 'gh %s\n' "$*" >> "$GH_CALL_LOG"; fi
case "${1:-}" in
  issue)
    case "${2:-}" in
      view) printf '%s' '{"comments":[]}' ;;
      *) : ;;
    esac ;;
  *) : ;;
esac
exit 0
FAKE_GH
chmod +x "$_FAKE_BIN/gh"

export PATH="$_FAKE_BIN:$PATH"

# ─── 共通 source ヘルパ ───
# context-map + debugger-gate + core_utils を現在のサブシェルに source する（純粋関数用）。
_src_cm_dbg() {
  REPO="${REPO:-o/r}"
  # 実 module は $LOG を非ガード参照する（idd-claude 移植元と同一 / 本番は main loop が常時設定）。
  # テストハーネスでは既定を与えて set -u の unbound を避ける。
  LOG="${LOG:-$_TMP_ROOT/harness.log}"
  # shellcheck source=/dev/null
  . "$_CORE_UTILS_SRC"
  # shellcheck source=/dev/null
  . "$_CM_SRC"
  # shellcheck source=/dev/null
  . "$_DBG_SRC"
}

# per-task-loop family + context-map + debugger-gate を source（統合テスト用）。
# context-map / debugger-gate を per-task-loop.sh より前に source することで、
# per_task_loop_init の shim（declare -F guard）は設置されず実 module が使われる。
_src_full() {
  # shellcheck disable=SC2034
  REPO="o/r"; REPO_SLUG="o-r"; NUMBER="${NUMBER:-9}"; TITLE="Add Foo"
  # shellcheck disable=SC2034
  URL="https://github.com/o/r/issues/9"; BODY="fixture body"; BRANCH="qwen/issue-9-impl-add-foo"
  BASE_BRANCH="${BASE_BRANCH:-main}"; MODE="impl"; SPEC_DIR_REL="${SPEC_DIR_REL:-docs/specs/9-add-foo}"
  # shellcheck disable=SC2034
  CLAUDE_HOOK_ARGS=(); DEV_MODEL="${DEV_MODEL:-dev-model-x}"; DEV_MAX_TURNS="${DEV_MAX_TURNS:-60}"
  DEV_WALL_TIME="${DEV_WALL_TIME:-45m}"; REVIEWER_MODEL="${REVIEWER_MODEL:-rev-model-x}"
  REVIEWER_MAX_TURNS="${REVIEWER_MAX_TURNS:-7}"; REVIEWER_MAX_TURNS_EXTENDED="${REVIEWER_MAX_TURNS_EXTENDED:-14}"
  REVIEWER_WALL_TIME="${REVIEWER_WALL_TIME:-9m}"
  DEBUGGER_MODEL="${DEBUGGER_MODEL:-debug-model-x}"; DEBUGGER_MAX_TURNS="${DEBUGGER_MAX_TURNS:-40}"
  DEBUGGER_WALL_TIME="${DEBUGGER_WALL_TIME:-20m}"
  LABEL_CLAIMED="qwen-claimed"; LABEL_PICKED="qwen-picked-up"; LABEL_FAILED="qwen-failed"
  # 実 module は $LOG を非ガード参照する（本番は main loop が常時設定）。既定を与える。
  LOG="${LOG:-$_TMP_ROOT/harness.log}"
  # shellcheck source=/dev/null
  . "$_CORE_UTILS_SRC"
  # shellcheck source=/dev/null
  . "$_CM_SRC"
  # shellcheck source=/dev/null
  . "$_DBG_SRC"
  # shellcheck source=/dev/null
  . "$_PT_DIFFRANGE_SRC"
  # shellcheck source=/dev/null
  . "$_PT_EXEC_SRC"
  # shellcheck source=/dev/null
  . "$_PT_PROMPT_SRC"
  # shellcheck source=/dev/null
  . "$_PT_LOOP_SRC"
  per_task_loop_init >/dev/null 2>&1 || true
}

# ─── fixtures（inline） ───
_FX="$_TMP_ROOT/fx"
mkdir -p "$_FX"
cat > "$_FX/tasks.md" <<'EOF'
# Tasks

- [ ] 1. モジュール移植
  - _Requirements: 1.1_
  - _Boundary: context-map.sh, debugger-gate.sh_
- [ ] 2. テスト追加 (P)
  - _Requirements: 2.1_
  - _Boundary: context-map-driver.sh_
EOF
cat > "$_FX/design.md" <<'EOF'
# Design

## File Structure Plan

```
local-watcher/bin/modules/
├── context-map.sh          # deterministic generator
├── debugger-gate.sh        # debugger gate helpers
└── core_utils.sh           # qwen wrapper
tests/local-watcher/context-map-driver.sh   # unit tests
```
EOF

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 1: context-map 純粋関数（enabled / boundary / candidates / compose / truncate） ==="
# ═════════════════════════════════════════════════════════════════════════════

# cm_enabled: PER_TASK_LOOP_ENABLED 厳密一致
rc=0; ( _src_cm_dbg; PER_TASK_LOOP_ENABLED=true  cm_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "cm_enabled: PER_TASK_LOOP_ENABLED=true → rc0" "0" "$rc"
rc=0; ( _src_cm_dbg; PER_TASK_LOOP_ENABLED=false cm_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "cm_enabled: false → rc1" "1" "$rc"
rc=0; ( _src_cm_dbg; PER_TASK_LOOP_ENABLED=True  cm_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "cm_enabled: True（大文字）→ rc1" "1" "$rc"
rc=0; ( _src_cm_dbg; unset PER_TASK_LOOP_ENABLED; cm_enabled ) >/dev/null 2>&1 || rc=$?
_assert_eq "cm_enabled: 未設定 → rc1" "1" "$rc"

# cm_resolve_boundary
out=$( ( _src_cm_dbg; cm_resolve_boundary "$_FX/tasks.md" "1" ) )
_assert_eq "cm_resolve_boundary: task 1 → 2 コンポーネント" "context-map.sh, debugger-gate.sh" "$out"
out=$( ( _src_cm_dbg; cm_resolve_boundary "$_FX/tasks.md" "2" ) )
_assert_eq "cm_resolve_boundary: task 2 → context-map-driver.sh" "context-map-driver.sh" "$out"
rc=0; ( _src_cm_dbg; cm_resolve_boundary "$_FX/tasks.md" "9" ) >/dev/null 2>&1 || rc=$?
_assert_eq "cm_resolve_boundary: 不在 task → rc1" "1" "$rc"
rc=0; ( _src_cm_dbg; cm_resolve_boundary "$_TMP_ROOT/no-such.md" "1" ) >/dev/null 2>&1 || rc=$?
_assert_eq "cm_resolve_boundary: tasks.md 不在 → rc1" "1" "$rc"

# _cm_resolve_task_name
out=$( ( _src_cm_dbg; _cm_resolve_task_name "$_FX/tasks.md" "1" ) )
_assert_eq "_cm_resolve_task_name: task 1 → タスク名" "モジュール移植" "$out"

# cm_resolve_candidate_files（design.md File Structure Plan の boundary substring match）
out=$( ( _src_cm_dbg; cm_resolve_candidate_files "$_FX/design.md" "context-map.sh, debugger-gate.sh" ) )
_assert_contains "cm_resolve_candidate_files: context-map.sh を抽出" "$out" "context-map.sh"
_assert_contains "cm_resolve_candidate_files: debugger-gate.sh を抽出" "$out" "debugger-gate.sh"
_assert_not_contains "cm_resolve_candidate_files: 非 boundary の core_utils.sh は除外" "$out" "core_utils.sh"

# cm_resolve_candidate_tests（test keyword post-filter）
out=$( ( _src_cm_dbg; cm_resolve_candidate_tests "$_FX/design.md" "context-map.sh" ) )
_assert_contains "cm_resolve_candidate_tests: tests/ 配下パスを抽出" "$out" "tests/local-watcher/context-map-driver.sh"

# cm_resolve_candidate_docs（spec dir 直下の *.md 列挙）
out=$( ( _src_cm_dbg; cm_resolve_candidate_docs "$_FX" ) )
_assert_contains "cm_resolve_candidate_docs: tasks.md を列挙" "$out" "tasks.md"
_assert_contains "cm_resolve_candidate_docs: design.md を列挙" "$out" "design.md"

# cm_compose（boundary あり / なし）
out=$( ( _src_cm_dbg; cm_compose "1" "モジュール移植" "context-map.sh, debugger-gate.sh" "context-map.sh" "" "tasks.md" ) )
_assert_contains "cm_compose: task 見出し" "$out" "# Context Map for task 1"
_assert_contains "cm_compose: Name 反映" "$out" "Name: モジュール移植"
_assert_contains "cm_compose: Boundary 展開" "$out" "- context-map.sh"
_assert_contains "cm_compose: Candidate tests 空 → (none)" "$out" "## Candidate tests"
out=$( ( _src_cm_dbg; cm_compose "1" "" "" "" "" "" ) )
_assert_contains "cm_compose: boundary 空 → 解決不能明示" "$out" "resolution: none"

# cm_truncate_if_oversize（>200 行 → 切詰 + marker / 小ファイル → 不変）
_big="$_TMP_ROOT/big.md"; : > "$_big"
for i in $(seq 1 260); do echo "line $i"; done > "$_big"
( _src_cm_dbg; cm_truncate_if_oversize "$_big" ) || true
_n=$(wc -l < "$_big" | tr -d '[:space:]')
# head -n200（200 行）+ 空行 + marker 行 = 202 行（module 仕様: marker 前に空行を挟む）
_assert_eq "cm_truncate_if_oversize: 260 行 → 202 行（200 + 空行 + marker）" "202" "$_n"
_assert_file_contains "cm_truncate_if_oversize: 末尾に truncate marker" "$_big" "truncated by cm_truncate_if_oversize"
_small="$_TMP_ROOT/small.md"; printf 'a\nb\nc\n' > "$_small"
( _src_cm_dbg; cm_truncate_if_oversize "$_small" ) || true
_assert_eq "cm_truncate_if_oversize: 3 行小ファイルは不変（冪等）" "3" "$(wc -l < "$_small" | tr -d '[:space:]')"

# cm_generate（entry point）: qwen を **一切起動しない** ことを検証（決定論 bash / 索引 read-only 安全性）
_gen="$_TMP_ROOT/gen"; mkdir -p "$_gen/docs/specs/1-foo"
cp "$_FX/tasks.md" "$_gen/docs/specs/1-foo/tasks.md"
cp "$_FX/design.md" "$_gen/docs/specs/1-foo/design.md"
: > "$_TMP_ROOT/qwen-cm.log"
( _src_cm_dbg; REPO_DIR="$_gen" SPEC_DIR_REL="docs/specs/1-foo" \
  QWEN_CALL_LOG="$_TMP_ROOT/qwen-cm.log" cm_generate "1" ) >/dev/null 2>&1 || true
_assert_file_contains "cm_generate: context-map.md を生成" "$_gen/docs/specs/1-foo/context-map.md" "# Context Map for task 1"
_assert_file_contains "cm_generate: Boundary を反映" "$_gen/docs/specs/1-foo/context-map.md" "context-map.sh"
if [ ! -s "$_TMP_ROOT/qwen-cm.log" ]; then
  _ok "cm_generate: qwen を一切起動しない（決定論 bash 生成 / 索引 read-only 安全性）"
else
  _bad "cm_generate: qwen を一切起動しない（決定論 bash 生成 / 索引 read-only 安全性）"
  sed 's/^/    /' "$_TMP_ROOT/qwen-cm.log" >&2
fi

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 2: context-map prompt 注入（cm_render_prompt_section / per-task prompt） ==="
# ═════════════════════════════════════════════════════════════════════════════

# cm_render_prompt_section: cm_enabled 分岐
( _src_cm_dbg; REPO_DIR="$_gen" SPEC_DIR_REL="docs/specs/1-foo" PER_TASK_LOOP_ENABLED=true cm_generate "1" ) >/dev/null 2>&1 || true
out=$( ( _src_cm_dbg; REPO_DIR="$_gen" SPEC_DIR_REL="docs/specs/1-foo" PER_TASK_LOOP_ENABLED=true cm_render_prompt_section "1" ) )
_assert_contains "cm_render_prompt_section: enabled → Context Map 見出しを出力" "$out" "## Context Map"
_assert_contains "cm_render_prompt_section: enabled → 本文 embed（Boundary）" "$out" "context-map.sh"
out=$( ( _src_cm_dbg; REPO_DIR="$_gen" SPEC_DIR_REL="docs/specs/1-foo" PER_TASK_LOOP_ENABLED=false cm_render_prompt_section "1" ) )
_assert_eq "cm_render_prompt_section: disabled → 空文字（byte 等価）" "" "$out"
out=$( ( _src_cm_dbg; REPO_DIR="$_gen" SPEC_DIR_REL="docs/specs/missing" PER_TASK_LOOP_ENABLED=true cm_render_prompt_section "1" ) )
_assert_eq "cm_render_prompt_section: context-map.md 不在 → 空文字" "" "$out"

# per-task Implementer prompt への注入（cm_enabled true/false 分岐）
_pfx="$_TMP_ROOT/prompt-inj"; mkdir -p "$_pfx/docs/specs/9-add-foo"
cp "$_FX/tasks.md" "$_pfx/docs/specs/9-add-foo/tasks.md"
cp "$_FX/design.md" "$_pfx/docs/specs/9-add-foo/design.md"
# enabled: 事前に context-map.md を生成してから prompt を組む
( _src_full; REPO_DIR="$_pfx" SPEC_DIR_REL="docs/specs/9-add-foo" PER_TASK_LOOP_ENABLED=true cm_generate "1" ) >/dev/null 2>&1 || true
out=$( ( _src_full; REPO_DIR="$_pfx" SPEC_DIR_REL="docs/specs/9-add-foo" PER_TASK_LOOP_ENABLED=true \
  build_per_task_implementer_prompt "1" ) )
_assert_contains "per-task Implementer prompt: PER_TASK_LOOP_ENABLED=true → Context Map ブロック注入" "$out" "## Context Map"
_assert_contains "per-task Implementer prompt: 注入本文に候補ファイル" "$out" "context-map.sh"
out=$( ( _src_full; REPO_DIR="$_pfx" SPEC_DIR_REL="docs/specs/9-add-foo" PER_TASK_LOOP_ENABLED=false \
  build_per_task_implementer_prompt "1" ) )
_assert_not_contains "per-task Implementer prompt: PER_TASK_LOOP_ENABLED=false → Context Map 非注入" "$out" "## Context Map"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 3: debugger-gate 検出/検証関数 ==="
# ═════════════════════════════════════════════════════════════════════════════

# detect_blocked_marker
_imn="$_TMP_ROOT/impl-notes-blocked.md"
printf '## Implementation Notes\n\nBLOCKED: 外部ライブラリの ABI が不明: 要 web search\n' > "$_imn"
out=$( ( _src_cm_dbg; detect_blocked_marker "$_imn" ) )
_assert_eq "detect_blocked_marker: 行頭 BLOCKED → reason（: 保持）" "外部ライブラリの ABI が不明: 要 web search" "$out"
_imn2="$_TMP_ROOT/impl-notes-indented.md"
printf '## Notes\n\n- BLOCKED: これは list 項目なので非検出\n' > "$_imn2"
rc=0; ( _src_cm_dbg; detect_blocked_marker "$_imn2" ) >/dev/null 2>&1 || rc=$?
_assert_eq "detect_blocked_marker: インデント/list marker 付きは非検出 → rc1" "1" "$rc"
rc=0; ( _src_cm_dbg; detect_blocked_marker "$_TMP_ROOT/no-such.md" ) >/dev/null 2>&1 || rc=$?
_assert_eq "detect_blocked_marker: ファイル不在 → rc1" "1" "$rc"

# detect_partial_status（最終行採用 / ファイル不在 rc2）
_ps="$_TMP_ROOT/impl-notes-status.md"
printf 'STATUS: partial_overrun\n(...)\nSTATUS: partial_blocked\n' > "$_ps"
out=$( ( _src_cm_dbg; detect_partial_status "$_ps" ) )
_assert_eq "detect_partial_status: 複数行 → 最終行採用" "partial_blocked" "$out"
rc=0; ( _src_cm_dbg; detect_partial_status "$_TMP_ROOT/impl-notes-blocked.md" ) >/dev/null 2>&1 || rc=$?
_assert_eq "detect_partial_status: STATUS 行不在 → rc1" "1" "$rc"
rc=0; ( _src_cm_dbg; detect_partial_status "$_TMP_ROOT/no-such.md" ) >/dev/null 2>&1 || rc=$?
_assert_eq "detect_partial_status: ファイル不在 → rc2" "2" "$rc"

# detect_debugger_already_invoked（Issue 単位 / task 単位）
_dbgnv="$_TMP_ROOT/dbg-sentinel"; mkdir -p "$_dbgnv/docs/specs/9-add-foo"
printf '# Debugger Notes\n\n## Task 1.2\n\n### 根本原因\nx\n' > "$_dbgnv/docs/specs/9-add-foo/debugger-notes.md"
rc=0; ( _src_cm_dbg; REPO_DIR="$_dbgnv" SPEC_DIR_REL="docs/specs/9-add-foo" detect_debugger_already_invoked ) >/dev/null 2>&1 || rc=$?
_assert_eq "detect_debugger_already_invoked: Issue 単位 + sentinel あり → rc0（起動済み）" "0" "$rc"
rc=0; ( _src_cm_dbg; REPO_DIR="$_dbgnv" SPEC_DIR_REL="docs/specs/9-add-foo" detect_debugger_already_invoked "1.2" ) >/dev/null 2>&1 || rc=$?
_assert_eq "detect_debugger_already_invoked: task 1.2 見出しあり → rc0" "0" "$rc"
rc=0; ( _src_cm_dbg; REPO_DIR="$_dbgnv" SPEC_DIR_REL="docs/specs/9-add-foo" detect_debugger_already_invoked "3" ) >/dev/null 2>&1 || rc=$?
_assert_eq "detect_debugger_already_invoked: task 3 見出しなし → rc1（未起動）" "1" "$rc"
_dbgnv2="$_TMP_ROOT/dbg-nosentinel"; mkdir -p "$_dbgnv2/docs/specs/9-add-foo"
rc=0; ( _src_cm_dbg; REPO_DIR="$_dbgnv2" SPEC_DIR_REL="docs/specs/9-add-foo" detect_debugger_already_invoked "1" ) >/dev/null 2>&1 || rc=$?
_assert_eq "detect_debugger_already_invoked: sentinel 不在 → rc1（未起動）" "1" "$rc"

# validate_debugger_notes（Issue 単位 4 h2 / task 単位 4 h3 / 欠落 / 不在）
_dn_issue="$_TMP_ROOT/dn-issue.md"
printf '# Debugger Notes\n\n## 根本原因\nx\n## 修正手順\nx\n## 検証方法\nx\n## 関連参考資料\nx\n' > "$_dn_issue"
rc=0; ( _src_cm_dbg; validate_debugger_notes "$_dn_issue" ) >/dev/null 2>&1 || rc=$?
_assert_eq "validate_debugger_notes: Issue 単位 4 セクション揃い → rc0" "0" "$rc"
_dn_miss="$_TMP_ROOT/dn-miss.md"
printf '# Debugger Notes\n\n## 根本原因\nx\n## 修正手順\nx\n## 検証方法\nx\n' > "$_dn_miss"
rc=0; ( _src_cm_dbg; validate_debugger_notes "$_dn_miss" ) >/dev/null 2>&1 || rc=$?
_assert_eq "validate_debugger_notes: 関連参考資料 欠落 → rc1" "1" "$rc"
_dn_task="$_TMP_ROOT/dn-task.md"
printf '# Debugger Notes\n\n## Task 1.2\n\n### 根本原因\nx\n### 修正手順\nx\n### 検証方法\nx\n### 関連参考資料\nx\n' > "$_dn_task"
rc=0; ( _src_cm_dbg; validate_debugger_notes "$_dn_task" "1.2" ) >/dev/null 2>&1 || rc=$?
_assert_eq "validate_debugger_notes: task 1.2 単位 4 h3 揃い → rc0" "0" "$rc"
rc=0; ( _src_cm_dbg; validate_debugger_notes "$_dn_task" "9" ) >/dev/null 2>&1 || rc=$?
_assert_eq "validate_debugger_notes: task 9 見出し不在 → rc1" "1" "$rc"
rc=0; ( _src_cm_dbg; validate_debugger_notes "$_TMP_ROOT/no-such.md" ) >/dev/null 2>&1 || rc=$?
_assert_eq "validate_debugger_notes: ファイル不在 → rc1" "1" "$rc"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 4: build_debugger_prompt（Qwen 命名 + read-only 二重防御） ==="
# ═════════════════════════════════════════════════════════════════════════════

_bp() { ( _src_full; NUMBER=9 SPEC_DIR_REL="docs/specs/9-add-foo" BASE_BRANCH=main \
  build_debugger_prompt "$1" "${2:-}" "${3:-}" ); }

out=$(_bp "blocked" "")
_assert_contains "build_debugger_prompt: Qwen Code オーケストレーター（命名置換）" "$out" "Qwen Code オーケストレーター"
_assert_contains "build_debugger_prompt: QWEN.md 参照（CLAUDE.md 置換）" "$out" "QWEN.md"
_assert_contains "build_debugger_prompt: .qwen/agents/debugger.md 役割定義参照" "$out" ".qwen/agents/debugger.md"
_assert_not_contains "build_debugger_prompt: Claude 文言なし" "$out" "Claude"
_assert_not_contains "build_debugger_prompt: CLAUDE.md なし" "$out" "CLAUDE.md"
_assert_contains "build_debugger_prompt: read-only 禁止事項（コード改変禁止）" "$out" "コードファイル（実装 / テスト）を Edit / Write しない"
_assert_contains "build_debugger_prompt: read-only 禁止事項（commit 禁止）" "$out" "commit / push"
_assert_contains "build_debugger_prompt: 必須セクション欠落は qwen-failed（claude-failed 置換）" "$out" "qwen-failed"
_assert_not_contains "build_debugger_prompt: claude-failed 文言なし" "$out" "claude-failed"
_assert_contains "build_debugger_prompt: blocked trigger → impl-notes BLOCKED 手がかり" "$out" "BLOCKED"
_assert_contains "build_debugger_prompt: Issue 単位 → 新規 h1 見出し指示" "$out" "# Debugger Notes (Issue #9)"

out=$(_bp "round2-reject" "1.2")
_assert_contains "build_debugger_prompt: task 単位 → 対象 task ID 伝播" "$out" "TASK_ID      : 1.2"
_assert_contains "build_debugger_prompt: task 単位 → ## Task append 指示" "$out" "## Task 1.2"

# round2-reject + review-notes → 本文 embed
_rn="$_TMP_ROOT/review-notes.md"
printf '## Findings\n\n- Target: 1.1 / Category: missing-test\n' > "$_rn"
out=$(_bp "round2-reject" "" "$_rn")
_assert_contains "build_debugger_prompt: round2-reject → review-notes 本文 embed" "$out" "Category: missing-test"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 5: run_debugger_stage e2e（qwen_run_stage params / verify / 非0 exit / 欠落） ==="
# ═════════════════════════════════════════════════════════════════════════════

# 共通 harness: stub mark_issue_failed / publish_terminal_failure_artifacts + fresh spec dir。
_run_dbg() { # env: QWEN_DBG_MODE/QWEN_DBG_FAIL...; $1=trigger $2=task_id ; echo "<dir>"
  local scen="$1" trigger="$2" task_id="${3:-}"
  local d="$_TMP_ROOT/rundbg-$scen"; mkdir -p "$d/docs/specs/9-add-foo"
  : > "$d/log"; : > "$d/fail.log"; : > "$d/qwen.log"
  (
    _src_full
    REPO_DIR="$d"; SPEC_DIR_REL="docs/specs/9-add-foo"; NUMBER=9; LOG="$d/log"
    DEBUGGER_MODEL="debug-model-x"; DEBUGGER_MAX_TURNS=40; DEBUGGER_WALL_TIME="20m"
    # stub 外部依存（impl-pipeline-review.sh の failure ヘルパ）を記録用に差し替え
    mark_issue_failed() { echo "mark_issue_failed:$1" >> "$d/fail.log"; }
    publish_terminal_failure_artifacts() { echo "publish_terminal_failure_artifacts:$1" >> "$d/fail.log"; }
    export QWEN_CALL_LOG="$d/qwen.log"
    export QWEN_DBG_TARGET="$d/docs/specs/9-add-foo/debugger-notes.md"
    export QWEN_DBG_MODE="${QWEN_DBG_MODE:-none}"
    export QWEN_DBG_TASK="${task_id:-1}"
    run_debugger_stage "$trigger" "$task_id" "" >>"$d/log" 2>&1
    echo "RC=$?" >> "$d/log"
  ) || true
  echo "$d"
}

# 正常: valid task-scope notes → rc0 + verified ログ
d=$(QWEN_DBG_MODE=valid-task _run_dbg ok round2-reject 1)
_assert_file_contains "run_debugger_stage(正常): qwen は DEBUGGER_MODEL で起動" "$d/qwen.log" "--model debug-model-x"
_assert_file_contains "run_debugger_stage(正常): --max-wall-time は DEBUGGER_WALL_TIME" "$d/qwen.log" "--max-wall-time 20m"
_assert_file_contains "run_debugger_stage(正常): --max-session-turns は DEBUGGER_MAX_TURNS" "$d/qwen.log" "--max-session-turns 40"
_assert_file_contains "run_debugger_stage(正常): stream-json 出力形式" "$d/qwen.log" "--output-format stream-json"
_assert_file_contains "run_debugger_stage(正常): debugger-notes.md verified ログ" "$d/log" "debugger-notes.md verified"
_assert_file_contains "run_debugger_stage(正常): rc0" "$d/log" "RC=0"
_assert_eq "run_debugger_stage(正常): mark_issue_failed 未発火" "" "$(cat "$d/fail.log")"

# qwen 非0 exit → rc1 + mark_issue_failed debugger-failed
d=$(QWEN_DBG_MODE=none QWEN_DBG_FAIL=1 QWEN_DBG_FAIL_RC=1 _run_dbg fail blocked 1)
_assert_file_contains "run_debugger_stage(qwen 非0): rc1" "$d/log" "RC=1"
_assert_file_contains "run_debugger_stage(qwen 非0): mark_issue_failed debugger-failed" "$d/fail.log" "mark_issue_failed:debugger-failed"

# exit 53（max-turns）も debugger-failed 扱い
d=$(QWEN_DBG_MODE=none QWEN_DBG_FAIL=1 QWEN_DBG_FAIL_RC=53 _run_dbg exit53 blocked 1)
_assert_file_contains "run_debugger_stage(exit 53=max-turns): status=max-turns ログ" "$d/log" "status=max-turns"
_assert_file_contains "run_debugger_stage(exit 53=max-turns): mark_issue_failed debugger-failed" "$d/fail.log" "mark_issue_failed:debugger-failed"

# 必須セクション欠落 → rc1 + publish_terminal_failure_artifacts debugger-notes-invalid
d=$(QWEN_DBG_MODE=invalid _run_dbg invalid round2-reject 1)
_assert_file_contains "run_debugger_stage(欠落): rc1" "$d/log" "RC=1"
_assert_file_contains "run_debugger_stage(欠落): publish_terminal_failure_artifacts debugger-notes-invalid" \
  "$d/fail.log" "publish_terminal_failure_artifacts:debugger-notes-invalid"

# ═════════════════════════════════════════════════════════════════════════════
echo "=== Section 6: DEBUGGER_ENABLED opt-in 統合（run_per_task_loop BLOCKED ゲート） ==="
# ═════════════════════════════════════════════════════════════════════════════

# 実 git repo（未 marker）を作り、BLOCKED 入り impl-notes を仕込む。
# Implementer は fake qwen が checkbox を flip。Reviewer は marker 不在で rc3 終端。
# → 終端は同一だが、Debugger（"Debugger Gate" prompt）が起動されたか否かで opt-in を検証。
_mk_loop_repo() { # $1 = enabled(true/false) ; echo "<repo>"
  local flag="$1"
  local repo="$_TMP_ROOT/loop-$flag"
  rm -rf "$repo"; mkdir -p "$repo/docs/specs/9-add-foo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email t@e.com; git -C "$repo" config user.name t
  printf '# Tasks\n\n- [ ] 1. モジュール移植\n  - _Requirements: 1.1_\n  - _Boundary: context-map.sh_\n' \
    > "$repo/docs/specs/9-add-foo/tasks.md"
  cp "$_FX/design.md" "$repo/docs/specs/9-add-foo/design.md"
  printf '## Implementation Notes\n\nBLOCKED: 外部 ABI 不明で行き詰まり\n' \
    > "$repo/docs/specs/9-add-foo/impl-notes.md"
  echo "# seed" > "$repo/README.md"
  git -C "$repo" add -A; git -C "$repo" -c commit.gpgsign=false commit -qm init
  echo "$repo"
}

_run_loop() { # $1 = enabled(true/false) ; echo "<dir>"
  local flag="$1"
  local repo; repo=$(_mk_loop_repo "$flag")
  local dbgmarker="$_TMP_ROOT/dbgcall-$flag.marker"; : > "$dbgmarker"
  local qlog="$_TMP_ROOT/qwenloop-$flag.log"; : > "$qlog"
  (
    _src_full
    cd "$repo"
    REPO=o/r; REPO_DIR="$repo"; SPEC_DIR_REL="docs/specs/9-add-foo"; NUMBER=9; BASE_BRANCH=main
    LOG="$repo/watcher.log"; PER_TASK_LOOP_ENABLED=true; MODE=impl
    DEBUGGER_ENABLED="$flag"; DEBUGGER_MODEL="debug-model-x"; DEBUGGER_MAX_TURNS=40; DEBUGGER_WALL_TIME="20m"
    LABEL_CLAIMED="qwen-claimed"; LABEL_PICKED="qwen-picked-up"; LABEL_FAILED="qwen-failed"
    # gh 副作用の記録用（pt_mark_diff_range_resolve_failed 等）
    export GH_CALL_LOG="$repo/gh.log"
    # fake qwen driver 変数
    export QWEN_CALL_LOG="$qlog"
    export QWEN_DBG_CALL_MARKER="$dbgmarker"
    export QWEN_DBG_TARGET="$repo/docs/specs/9-add-foo/debugger-notes.md"
    export QWEN_DBG_MODE="valid-task"; export QWEN_DBG_TASK="1"
    export QWEN_FAKE_TASKS_MD="$repo/docs/specs/9-add-foo/tasks.md"; export QWEN_FAKE_FLIP_ID="1"
    # 終端で呼ばれ得る failure ヘルパを no-op stub（gh 直叩きの pt_mark_* は本物のまま）
    publish_qwen_review_status() { return 0; }
    run_per_task_loop >>"$repo/watcher.log" 2>&1
    echo "LOOP_RC=$?" >> "$repo/watcher.log"
  ) || true
  echo "$_TMP_ROOT/dbgcall-$flag.marker"
}

marker=$(_run_loop false)
_assert_file_absent_or_missing_marker "run_per_task_loop: DEBUGGER_ENABLED=false → Debugger 非起動（既定 OFF）" \
  "$marker" "DEBUGGER_INVOKED"
marker=$(_run_loop true)
_assert_file_contains "run_per_task_loop: DEBUGGER_ENABLED=true → BLOCKED 検出で Debugger 起動" \
  "$marker" "DEBUGGER_INVOKED"

echo ""
echo "=== 結果: PASS=${_pass} FAIL=${_fail} ==="
if [ "$_fail" -gt 0 ]; then
  printf 'FAILED: %s\n' "${_failed[@]}" >&2
  exit 1
fi
echo "ALL PASS"
exit 0
