#!/usr/bin/env bash
# shellcheck shell=bash
# adjudicator.sh — watcher の PR Reviewer Adjudicator モジュール (#404)
#
# 移植元: idd-claude local-watcher/bin/modules/adjudicator.sh（M4-2 参照移植）
# Qwen 適応（docs/porting/strategy.md §2, §3）:
#   1. 分類 LLM を claude → qwen に置換。adj_classify_findings は core_utils.sh の
#      `qwen_run_stage` 経由で qwen を起動する（STAGE_MODEL=PR_REVIEWER_ADJUDICATOR_MODEL /
#      既定 qwen3-coder-flash / STAGE_WALL_TIME=PR_REVIEWER_ADJUDICATOR_WALL_TIME）。
#      idd-claude の `claude --output-format json --permission-mode plan` は
#      qwen_run_stage（`--output-format stream-json` 固定）+ `qwen_stream_result_text` 抽出に
#      置換。read-only 保証は `--permission-mode plan` 相当が Qwen Code に無いため起動後の
#      `git status --porcelain` 検査に一本化（pr-design-reviewer.sh と同方針）。
#   2. commit status context `claude-review` → `qwen-review`（adj_apply_status_decision は
#      pr_publish_qwen_status を呼ぶ）。
#   3. HTML hidden marker `idd-claude:pr-adjudicator*` → `idd-qwen:pr-adjudicator*`
#      （pr-iteration.sh / pr-iteration-comments.sh の filter / 再構成 regex と整合）。
#   4. head_ref regex `^claude/issue-` → `^qwen/issue-`。mktemp prefix `idd-claude` →
#      `idd-qwen`。
#   分類ロジック（legitimate / excessive / out-of-scope 3 値 / fallback / OOS 還流）は
#   idd-claude と 1:1。
#
# 用途:
#   qwen-issue-watcher.sh から分離した PR Reviewer Adjudicator (#404) の関数定義を集約する。
#   `PR_REVIEWER_ADJUDICATOR_ENABLED=true`（既定 ON / #412）のとき PR Reviewer
#   （`pr-reviewer.sh` の `pr_run_review_for_pr` が PR コメントに投稿したレビュー本文）を入力に
#   各指摘を **legitimate（実害）** / **excessive（過剰）** に分類する Qwen adjudicator
#   ステップを提供し、`needs-iteration` ラベル + `qwen-review` commit status の最終確定権を
#   adjudicator 側に移譲する。
#
#   - opt-in gate 判定: adj_gate_enabled（既定 ON / #412 で反転）
#   - 指摘 parse: adj_extract_findings（`## 指摘事項` 配下 bullet 行を JSON 配列化）
#   - 分類: adj_classify_findings（qwen_run_stage 経由）/ adj_validate_decisions（schema 検証）
#   - 適用: adj_apply_label_decision / adj_read_reviewer_verdict / adj_apply_status_decision /
#           adj_post_decision_comment（label / status publish + Reviewer 先行優先 + 観測 comment）
#   - out-of-scope（#437）: adj_oos_enabled / adj_oos_prompt_block / adj_route_out_of_scope /
#           adj_extract_out_of_scope_count（`legitimate + excessive + out_of_scope == total`）
#   - オーケストレーション: adj_run_for_pr（1 PR 分のフロー / fallback モード適用）
#
# 配置先:
#   $HOME/bin/modules/adjudicator.sh（install.sh が local-watcher/bin/modules/ から配置する）
#
# 依存:
#   - 本モジュールは qwen-issue-watcher.sh 本体から `source` される前提（単体起動しない）。
#   - `set -euo pipefail` は本体側で宣言済みのため、本モジュールでは宣言せず関数定義のみを持つ。
#   - 関数 prefix `adj_` で namespace する。
#   - ロガー adj_log / adj_warn / adj_error は core_utils.sh に定義済み。
#   - Qwen 実行ラッパー qwen_run_stage / qwen_classify_exit_code / qwen_stream_result_text は
#     core_utils.sh（strategy.md §3）。
#   - commit status publish は pr-reviewer-publish.sh の pr_publish_qwen_status を遅延束縛で呼ぶ。
#   - out-of-scope 還流は pr-iteration-oos.sh の pi_route_out_of_scope_escalate を遅延束縛で呼ぶ。
#   - グローバル変数（$REPO / $PR_REVIEWER_ADJUDICATOR_* 他 / $BASE_BRANCH / $PR_ITERATION_OOS_* /
#     $LABEL_NEEDS_ITERATION 等）は watcher-config.sh。
#   - 外部 CLI: jq / git / gh / qwen（qwen_run_stage 経由）。
#
# セットアップ参照先:
#   - プロンプト: $HOME/bin/adjudicator-prompt.tmpl（PR_REVIEWER_ADJUDICATOR_PROMPT で override 可）

# ─────────────────────────────────────────────────────────────────────────────
# adj_gate_enabled: opt-in gate 評価（既に正規化済みの env を厳密一致で判定）
#   入力: なし（env のみ参照）
#   出力: なし
#   戻り値: 0 = ON / 1 = OFF
#
#   watcher-config.sh の Config ブロックで `PR_REVIEWER_ADJUDICATOR_ENABLED` は
#   `case false) :;; *) true`（#412 で既定反転）で `true` / `false` の 2 値に正規化済み。
#   本関数は厳密 `=true` 判定のみ行う（`=false` 明示のみ OFF、それ以外は ON / #412 既定反転）。
# ─────────────────────────────────────────────────────────────────────────────
adj_gate_enabled() {
  if [ "${PR_REVIEWER_ADJUDICATOR_ENABLED:-false}" = "true" ]; then
    return 0
  fi
  return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_oos_enabled: out-of-scope（第 3 判定）機能の opt-in gate 評価 (#437)
#   入力: なし（env のみ参照）
#   出力: なし
#   戻り値: 0 = ON / 1 = OFF
#
#   watcher-config.sh の Config ブロックで `PR_ITERATION_OOS_ENABLED` は `case true) :;; *) false`
#   で `true` / `false` の 2 値に正規化済み。本関数は厳密 `=true` 判定のみ行う（既定 OFF /
#   opt-in / #437 NFR 1.1, 1.2 安全側 / adj_gate_enabled と同方針）。
#
#   gate OFF（既定）のとき本機能は完全 no-op:
#     - adj_validate_decisions は既存 2 値（legitimate|excessive）厳密検証をバイト等価で維持
#     - out-of-scope verdict は schema 違反として fail-safe（全件 legitimate）に倒れる
#     - 還流ルーティング（adj_route_out_of_scope）は早期 return
# ─────────────────────────────────────────────────────────────────────────────
adj_oos_enabled() {
  if [ "${PR_ITERATION_OOS_ENABLED:-false}" = "true" ]; then
    return 0
  fi
  return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_oos_prompt_block: out-of-scope（第 3 判定）gate ON 時に prompt へ注入する分類規約 (#437)
#   入力: なし
#   出力: stdout に注入用 markdown ブロック（末尾改行なし）
#   返り値: 0 固定
#   Req: 1.1 / 1.2 / 1.3 / 1.4 / 6.1
#
#   adj_classify_findings が adjudicator-prompt.tmpl の {OOS_INSTRUCTIONS} placeholder へ
#   gate ON のとき本文字列を代入する。OFF では placeholder 行ごと除去する（byte 等価）。
# ─────────────────────────────────────────────────────────────────────────────
adj_oos_prompt_block() {
  cat <<'OOS_BLOCK'

## out-of-scope（第 3 判定）の分類規約（本機能が有効です）

本起動では out-of-scope 第 3 判定が有効化されています。各指摘は
`legitimate` / `excessive` に加えて **`out-of-scope`** の 3 値のいずれか 1 つに
分類してください。

### out-of-scope と分類する条件

指摘内容が **requirements.md / design.md の確定事項と矛盾し、かつ当該 impl PR の
権限では是正できない**とき、`out-of-scope` と分類します。典型例:

- 確定済みの AC / Components and Interfaces をより強くする「強化要件」で、満たすには
  requirements.md / design.md / tasks.md の改訂が必要なもの（impl PR は規約上これらを
  書き換えられない）
- spec が古く（spec-stale）、現行 impl は確定 spec を正しく満たしているが、指摘は spec 改訂を
  前提にしているもの

これらは「正当な指摘ではあるが当該 impl PR のスコープ外（設計フェーズ / 別 Issue で扱うべき）」
であり、impl iteration の round を消費させない分類です。

### 判定根拠の出力（必須）

`out-of-scope` と分類した指摘の `reason` には、**どの確定事項（どの AC / どの
Component / どの spec ファイル / どの境界）と矛盾し、なぜ当該 PR で是正不能か**を 200 文字以内で
明記してください。

### 「迷ったら legitimate」原則（最優先 / 安全側）

out-of-scope か legitimate か確信が持てない場合は、`out-of-scope` ではなく **`legitimate`**
を選んでください。out-of-scope への誤分類は「実害指摘を round 消費対象から外す」最悪シナリオに
つながるため、確信が持てなければ通常の `legitimate` に倒します（実害を握り潰さない）。

### 出力契約の拡張（本機能有効時）

上記「出力契約」セクションの `verdict` 列挙に **`"out-of-scope"`** を加え、
`summary` に **`out_of_scope`**（整数）フィールドを追加してください:

```json
{
  "decisions": [
    { "id": 1, "severity": "high|medium|low", "file": "path", "line": 42,
      "verdict": "legitimate" | "excessive" | "out-of-scope",
      "reason": "<日本語 200 文字以内>" }
  ],
  "summary": {
    "total": <整数>,
    "legitimate": <整数>,
    "excessive": <整数>,
    "out_of_scope": <整数>
  }
}
```

不変条件は `legitimate + excessive + out_of_scope == total` です。
`summary.out_of_scope` は `verdict == "out-of-scope"` の件数と一致させて
ください。
OOS_BLOCK
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_extract_findings: レビュー本文から `## 指摘事項` 配下の bullet 行を抽出し JSON 配列化
#   入力: $1 = review_text（レビュアー stdout の全文 / qwen or codex or antigravity）
#   出力: stdout に [{"severity":"high|medium|low","file":"...","line":N,"message":"..."}, ...]
#         （指摘ゼロ / `## 指摘事項` 不在 / 「指摘なし」のみの場合は `[]` を出力）
#   戻り値: 0 = ok / 4 = reconciliation mismatch（呼び出し元で fail-safe へ倒す）
#
#   アルゴリズム:
#     1. awk で `## 指摘事項` 見出しを探し、その下から次の `## ` 始まり見出し（または EOF）
#        までを抽出範囲とする。
#     2. 抽出範囲内で行頭が `- ` で始まる bullet 行をすべて数える（reconciliation 用 total）。
#     3. うち書式 `- [high|medium|low] <file>:<line> — <内容>` に厳密一致するもののみ
#        parse して TSV を吐く。`—` は em dash (U+2014) で pr_default_prompt と整合。
#     4. TSV 各行を jq で JSON object 化し、`jq -s '.'` で配列化（未信頼入力は --arg でリテラル渡し）。
#     5. bullet 総数 != parse 件数を検出した場合は WARN を stderr に出し戻り値 4 を返す。
#        ただし「指摘なし」のみ（bullet 総数 0）は reconcile 対象外として `[]` rc=0 で返す。
# ─────────────────────────────────────────────────────────────────────────────
adj_extract_findings() {
  local review_text="${1:-}"

  local awk_out
  awk_out=$(awk '
    BEGIN {
      in_section = 0
      bullet_total = 0
    }
    {
      line = $0
      sub(/[[:space:]]+$/, "", line)
    }
    /^## 指摘事項[[:space:]]*$/ {
      in_section = 1
      next
    }
    in_section && /^## / {
      in_section = 0
      next
    }
    in_section {
      if (line ~ /^- /) {
        bullet_total++
        if (match(line, /^- \[(high|medium|low)\] [^[:space:]:]+:[0-9]+ — /)) {
          sev = line
          sub(/^- \[/, "", sev)
          sub(/\].*$/, "", sev)
          rest = line
          sub(/^- \[(high|medium|low)\] /, "", rest)
          pos = index(rest, " — ")
          if (pos > 0) {
            head = substr(rest, 1, pos - 1)
            msg  = substr(rest, pos + length(" — "))
            colon = 0
            for (i = length(head); i >= 1; i--) {
              if (substr(head, i, 1) == ":") { colon = i; break }
            }
            if (colon > 0) {
              fil = substr(head, 1, colon - 1)
              lin = substr(head, colon + 1)
              if (lin ~ /^[0-9]+$/) {
                printf "PARSED\t%s\t%s\t%s\t%s\n", sev, fil, lin, msg
              }
            }
          }
        }
      }
    }
    END {
      printf "BULLET_TOTAL=%d\n", bullet_total
    }
  ' <<<"$review_text")

  local bullet_total parsed_lines
  bullet_total=$(printf '%s\n' "$awk_out" | grep -E '^BULLET_TOTAL=[0-9]+$' | tail -n 1 | sed 's/^BULLET_TOTAL=//')
  parsed_lines=$(printf '%s\n' "$awk_out" | grep -E '^PARSED\b' || true)

  if [ -z "$bullet_total" ]; then
    bullet_total=0
  fi

  local parsed_count=0
  if [ -n "$parsed_lines" ]; then
    parsed_count=$(printf '%s\n' "$parsed_lines" | wc -l | tr -d '[:space:]')
  fi

  local json_out
  if [ "$parsed_count" -eq 0 ]; then
    json_out="[]"
  else
    json_out=$(printf '%s\n' "$parsed_lines" | while IFS=$'\t' read -r _marker sev fil lin msg; do
      jq -nc \
        --arg severity "$sev" \
        --arg file "$fil" \
        --argjson line "$lin" \
        --arg message "$msg" \
        '{severity: $severity, file: $file, line: $line, message: $message}'
    done | jq -sc '.')
  fi

  printf '%s\n' "$json_out"

  if [ "$bullet_total" -gt 0 ] && [ "$bullet_total" -ne "$parsed_count" ]; then
    adj_warn "reconciliation mismatch: bullets=${bullet_total} parsed=${parsed_count}"
    return 4
  fi

  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_classify_findings: qwen adjudicator を 1 回呼び出し、各指摘に分類を付与
#   入力: $1 = pr_number
#         $2 = sha (head sha; 7〜40 桁 hex)
#         $3 = findings_json (adj_extract_findings 出力。JSON 配列文字列)
#         $4 = spec_dir_hint (絶対パス。空 / 不在なら `(none)` 埋め込み)
#         $5 = base_ref (省略時 `(none)`)
#         $6 = head_ref (省略時 `(none)`)
#   出力: stdout に `{"decisions":[...],"summary":{...}}` を含む decisions JSON object
#   戻り値: 0 = ok / 1 = qwen exec 失敗 (rc!=0 / prompt 解決失敗)
#           2 = JSON parse 失敗（qwen 出力本文から JSON 抽出不能 / valid でない）
#           3 = workspace-modified 検出（read-only invariant 違反）
#
#   Qwen 適応:
#     - idd-claude の `claude -p ... --output-format json --permission-mode plan --model`
#       を qwen_run_stage（`--output-format stream-json` 固定）に置換。stream-json（NDJSON）
#       からの最終応答テキスト抽出は `qwen_stream_result_text`（core_utils.sh）に委譲する
#       （idd-claude の `jq '.result'` envelope 抽出は不要）。
#     - read-only 保証: `--permission-mode plan` 相当が Qwen Code に無く qwen_run_stage は
#       `--approval-mode yolo` 実行のため、起動後の `git status --porcelain` 検査が主経路。
#       tracked 変更検出時は破棄して rc=3。プロンプト本文の read-only 制約指示と二重防御。
#     - 壁時間は Qwen Code ネイティブ `--max-wall-time`（=PR_REVIEWER_ADJUDICATOR_WALL_TIME）で
#       管理する（idd-claude の外側 `timeout` ラッパーは付けない / config の Qwen 適応方針）。
#
#   注意: fallback モード（`PR_REVIEWER_ADJUDICATOR_FALLBACK_ON_FAIL`）の適用は **呼び出し元
#         adj_run_for_pr の責務**。本関数は rc を返すだけ。
# ─────────────────────────────────────────────────────────────────────────────
adj_classify_findings() {
  local pr_number="${1:-}"
  local sha="${2:-}"
  local findings_json="${3:-}"
  local spec_dir_hint="${4:-}"
  local base_ref="${5:-}"
  local head_ref="${6:-}"

  # PR 番号 / SHA strict 検証
  case "$pr_number" in
    ''|*[!0-9]*)
      adj_warn "adj_classify_findings: PR 番号が不正 (pr='${pr_number}')"
      return 1
      ;;
  esac
  if ! [[ "$sha" =~ ^[0-9a-f]{7,40}$ ]]; then
    adj_warn "adj_classify_findings: SHA が不正 (sha='${sha}')"
    return 1
  fi

  # shell metacharacter 検査（pr_number / sha / base / head に対し / review_text は対象外）
  local v
  for v in "$pr_number" "$sha" "$base_ref" "$head_ref"; do
    # shellcheck disable=SC2016  # 単一引用符内の $( は意図した「リテラル文字列の検出パターン」
    case "$v" in
      *';'* | *'|'* | *'&'* | *'`'* | *'$('* )
        adj_warn "adj_classify_findings: shell metacharacter 検出 (pr='${pr_number}' sha='${sha}' base='${base_ref}' head='${head_ref}')"
        return 1
        ;;
    esac
  done

  # findings_json 早期 return（空配列 / 空文字なら qwen を起動しない）
  if [ -z "$findings_json" ] || [ "$findings_json" = "[]" ]; then
    printf '%s\n' '{"decisions":[],"summary":{"total":0,"legitimate":0,"excessive":0}}'
    return 0
  fi

  # findings_json valid JSON 配列か検証
  local findings_count
  if ! findings_count=$(printf '%s' "$findings_json" | jq -e 'if type=="array" then length else error("not-array") end' 2>/dev/null); then
    adj_warn "adj_classify_findings: findings_json が valid JSON 配列ではない"
    return 1
  fi
  if [ "$findings_count" -eq 0 ]; then
    printf '%s\n' '{"decisions":[],"summary":{"total":0,"legitimate":0,"excessive":0}}'
    return 0
  fi

  # prompt 本文の解決（env override → tmpl ファイル）
  local prompt_body=""
  if [ -n "${PR_REVIEWER_ADJUDICATOR_PROMPT:-}" ]; then
    prompt_body="${PR_REVIEWER_ADJUDICATOR_PROMPT}"
  else
    local home_dir="${HOME:-}"
    if [ -z "$home_dir" ]; then
      adj_warn "adj_classify_findings: HOME 解決不能のため adjudicator-prompt.tmpl を読めません"
      return 1
    fi
    local tmpl_path="${home_dir}/bin/adjudicator-prompt.tmpl"
    if [ ! -f "$tmpl_path" ]; then
      adj_warn "adj_classify_findings: ${tmpl_path} が存在しません"
      return 1
    fi
    if ! prompt_body=$(cat "$tmpl_path" 2>/dev/null); then
      adj_warn "adj_classify_findings: ${tmpl_path} の読み込みに失敗"
      return 1
    fi
  fi

  # {REVIEW_TEXT} 用に findings_json から `## 指摘事項` 形式の bullet 行を再構成。
  local review_text_body
  review_text_body=$(printf '%s' "$findings_json" | jq -r '
    "## 指摘事項\n" +
    ([.[] | "- [\(.severity)] \(.file):\(.line) — \(.message)"] | join("\n"))
  ' 2>/dev/null) || {
    adj_warn "adj_classify_findings: findings_json から REVIEW_TEXT 再構成に失敗"
    return 1
  }

  # {SPEC_DIR} / {REQUIREMENTS_MD} 解決
  local spec_dir_val="(none)"
  local requirements_md_val="(none)"
  if [ -n "$spec_dir_hint" ] && [ -d "$spec_dir_hint" ]; then
    spec_dir_val="$spec_dir_hint"
    local req_path="${spec_dir_hint}/requirements.md"
    if [ -f "$req_path" ]; then
      requirements_md_val=$(cat "$req_path" 2>/dev/null) || requirements_md_val="(none)"
    fi
  fi

  # base / head の `(none)` 既定値
  local base_val="${base_ref:-(none)}"
  local head_val="${head_ref:-(none)}"
  [ -z "$base_val" ] && base_val="(none)"
  [ -z "$head_val" ] && head_val="(none)"

  # プレースホルダ置換（bash パラメータ展開）
  local rendered="$prompt_body"
  rendered="${rendered//\{PR\}/$pr_number}"
  rendered="${rendered//\{SHA\}/$sha}"
  rendered="${rendered//\{BASE\}/$base_val}"
  rendered="${rendered//\{HEAD\}/$head_val}"
  rendered="${rendered//\{REVIEW_TEXT\}/$review_text_body}"
  rendered="${rendered//\{SPEC_DIR\}/$spec_dir_val}"
  rendered="${rendered//\{REQUIREMENTS_MD\}/$requirements_md_val}"

  # #437: out-of-scope（第 3 判定）gate ON のときだけ {OOS_INSTRUCTIONS} を注入。
  # gate OFF（既定）では placeholder 行ごと除去して既存 prompt と byte 等価にする。
  if adj_oos_enabled; then
    local oos_instructions
    oos_instructions=$(adj_oos_prompt_block)
    rendered="${rendered//\{OOS_INSTRUCTIONS\}/$oos_instructions}"
  else
    rendered="${rendered//\{OOS_INSTRUCTIONS\}$'\n'/}"
  fi

  # mktemp で prompt 一時ファイル / 出力 tempfile を作成し、trap で削除
  local prompt_file out_file err_file
  if ! prompt_file=$(mktemp -t idd-qwen-adjudicator-prompt.XXXXXX 2>/dev/null); then
    adj_warn "adj_classify_findings: prompt 一時ファイル作成に失敗"
    return 1
  fi
  if ! out_file=$(mktemp -t idd-qwen-adjudicator-out.XXXXXX 2>/dev/null); then
    rm -f "$prompt_file" 2>/dev/null || true
    adj_warn "adj_classify_findings: out tempfile 作成に失敗"
    return 1
  fi
  if ! err_file=$(mktemp -t idd-qwen-adjudicator-err.XXXXXX 2>/dev/null); then
    rm -f "$prompt_file" "$out_file" 2>/dev/null || true
    adj_warn "adj_classify_findings: err tempfile 作成に失敗"
    return 1
  fi
  # shellcheck disable=SC2064
  trap "rm -f '$prompt_file' '$out_file' '$err_file' 2>/dev/null || true" RETURN

  printf '%s' "$rendered" > "$prompt_file"

  # qwen CLI 起動（Qwen 適応 / strategy.md §3: core_utils.sh の qwen_run_stage 経由）。
  # LOG="" を明示上書きして tee 経路を無効化し、stream-json を out_file へ直接キャプチャする。
  local exec_rc=0
  local model="${PR_REVIEWER_ADJUDICATOR_MODEL:-qwen3-coder-flash}"
  # adjudicator は単発判定で完結するため turn 予算は控えめ（config は本 env を定義しないため
  # 使用箇所で ${VAR:-default} にフォールバック / pr-design-reviewer.sh と同方針）。
  local max_turns="${PR_REVIEWER_ADJUDICATOR_MAX_TURNS:-30}"
  # 壁時間は Qwen Code ネイティブ `--max-wall-time`（=PR_REVIEWER_ADJUDICATOR_WALL_TIME、既定 5m）。
  local wall_time="${PR_REVIEWER_ADJUDICATOR_WALL_TIME:-5m}"

  LOG="" \
  STAGE_MODEL="$model" \
  STAGE_MAX_TURNS="$max_turns" \
  STAGE_WALL_TIME="$wall_time" \
    qwen_run_stage "Adjudicator-pr${pr_number}-${sha}" "$rendered" \
      ${CLAUDE_HOOK_ARGS[@]+"${CLAUDE_HOOK_ARGS[@]}"} \
      >"$out_file" 2>"$err_file" || exec_rc=$?

  # read-only invariant 検査（実行直後 / pr_execute_qwen_review・pdr_invoke_reviewer 流用）。
  if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    git checkout -- . >/dev/null 2>&1 || true
    adj_warn "adj_classify_findings: workspace-modified を検出（read-only 違反）"
    return 3
  fi

  if [ "$exec_rc" -ne 0 ]; then
    # Qwen 適応: exit code を分類して観測ログに残す（53=max-turns / 55=budget-exceeded 等）。
    local status
    status="$(qwen_classify_exit_code "$exec_rc")"
    local err_excerpt
    err_excerpt=$(tail -c 512 "$err_file" 2>/dev/null || true)
    adj_warn "adj_classify_findings: qwen exec 失敗 (rc=${exec_rc} status=${status}, err_tail='${err_excerpt//$'\n'/ }')"
    return 1
  fi

  # Qwen 適応: stream-json（NDJSON）から最終応答テキストを抽出する（core_utils.sh）。
  # idd-claude の `jq -r '.result'` envelope 抽出は不要 — qwen_stream_result_text が
  # result イベントの `.result` を既に unwrap するため。
  local result_body
  result_body="$(qwen_stream_result_text "$out_file")"
  if [ -z "$result_body" ]; then
    adj_warn "adj_classify_findings: qwen 出力から最終応答テキストを抽出できない"
    return 2
  fi

  # result 本文中に前置き散文や code fence が混入する case に備え、最初の `{` から
  # 最後の `}` までを雑に切り出す（防御的）。
  local stripped
  stripped=$(printf '%s' "$result_body" | awk '
    BEGIN { started = 0; depth = 0 }
    {
      for (i = 1; i <= length($0); i++) {
        ch = substr($0, i, 1)
        if (!started) {
          if (ch == "{") { started = 1; depth = 1; printf "%s", ch }
        } else {
          printf "%s", ch
          if (ch == "{") depth++
          else if (ch == "}") {
            depth--
            if (depth == 0) { printf "\n"; exit }
          }
        }
      }
      if (started) printf "\n"
    }
  ')

  # 最終 valid JSON 検証
  if ! printf '%s' "$stripped" | jq -e '.' >/dev/null 2>&1; then
    adj_warn "adj_classify_findings: 切り出した本文が valid JSON でない"
    return 2
  fi

  printf '%s\n' "$stripped"
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_validate_decisions: 分類 JSON の妥当性を schema 検証
#   入力: $1 = findings_json (adj_extract_findings 出力)
#         $2 = decisions_json (adj_classify_findings 出力)
#   戻り値: 0 = valid / 1 = invalid（呼び出し元で fail-safe = 全件 legitimate に倒す）
#   出力: stdout 出力なし。invalid 検出時のみ adj_warn を 1 行 stderr に出す。
#
#   検証項目は idd-claude と同一（件数一致 / verdict 語彙 / id 連番 / summary 集計整合）。
#   #437: gate ON のとき verdict ∈ {legitimate, excessive, out-of-scope} と
#   `legitimate + excessive + out_of_scope == total` を許容。gate OFF は 2 値をバイト等価で維持。
# ─────────────────────────────────────────────────────────────────────────────
adj_validate_decisions() {
  local findings_json="${1:-}"
  local decisions_json="${2:-}"

  # findings_json の件数算出（不正なら 0 扱い）
  local findings_count=0
  if [ -n "$findings_json" ]; then
    findings_count=$(printf '%s' "$findings_json" | jq -r 'if type=="array" then length else 0 end' 2>/dev/null) || findings_count=0
    case "$findings_count" in
      ''|*[!0-9]*) findings_count=0 ;;
    esac
  fi

  if [ -z "$decisions_json" ]; then
    adj_warn "validation failed: decisions_json が空"
    return 1
  fi
  if ! printf '%s' "$decisions_json" | jq -e 'type == "object" and (.decisions | type == "array") and (.summary | type == "object")' >/dev/null 2>&1; then
    adj_warn "validation failed: decisions_json が JSON object でないか .decisions/.summary 構造が不正"
    return 1
  fi

  local decisions_count
  decisions_count=$(printf '%s' "$decisions_json" | jq -r '.decisions | length' 2>/dev/null)
  case "$decisions_count" in
    ''|*[!0-9]*) decisions_count=0 ;;
  esac

  # findings が空 → decisions も空でなければ不整合
  if [ "$findings_count" -eq 0 ]; then
    if [ "$decisions_count" -ne 0 ]; then
      adj_warn "validation failed: findings 空だが decisions=${decisions_count} 件"
      return 1
    fi
    return 0
  fi

  # 件数一致（Req 1.5）
  if [ "$decisions_count" -ne "$findings_count" ]; then
    adj_warn "validation failed: 件数不一致 findings=${findings_count} decisions=${decisions_count}"
    return 1
  fi

  # 各 decisions 要素に id / verdict / reason が存在し、verdict が許容値の厳密一致か。
  if adj_oos_enabled; then
    if ! printf '%s' "$decisions_json" | jq -e '
      .decisions | all(
        (has("id") and (.id | type == "number")) and
        (has("verdict") and (.verdict == "legitimate" or .verdict == "excessive" or .verdict == "out-of-scope")) and
        (has("reason") and (.reason | type == "string"))
      )
    ' >/dev/null 2>&1; then
      adj_warn "validation failed: decisions 各要素の id/verdict/reason 検証失敗（oos gate ON）"
      return 1
    fi
  else
    if ! printf '%s' "$decisions_json" | jq -e '
      .decisions | all(
        (has("id") and (.id | type == "number")) and
        (has("verdict") and (.verdict == "legitimate" or .verdict == "excessive")) and
        (has("reason") and (.reason | type == "string"))
      )
    ' >/dev/null 2>&1; then
      adj_warn "validation failed: decisions 各要素の id/verdict/reason 検証失敗"
      return 1
    fi
  fi

  # id が 1〜N の連番（軽い sanity check）
  if ! printf '%s' "$decisions_json" | jq -e --argjson n "$decisions_count" '
    ([.decisions[].id] | sort) == ([range(1; $n + 1)])
  ' >/dev/null 2>&1; then
    adj_warn "validation failed: id が 1〜${decisions_count} の連番でない"
    return 1
  fi

  # summary 検証: summary.total == decisions count / 集計整合性。
  if adj_oos_enabled; then
    if ! printf '%s' "$decisions_json" | jq -e --argjson n "$decisions_count" '
      ((.summary.out_of_scope // 0) | type == "number") and
      (.summary.total == $n) and
      ((.summary.legitimate + .summary.excessive + (.summary.out_of_scope // 0)) == .summary.total) and
      (.summary.legitimate == ([.decisions[] | select(.verdict == "legitimate")] | length)) and
      (.summary.excessive == ([.decisions[] | select(.verdict == "excessive")] | length)) and
      ((.summary.out_of_scope // 0) == ([.decisions[] | select(.verdict == "out-of-scope")] | length))
    ' >/dev/null 2>&1; then
      adj_warn "validation failed: summary 集計が decisions の verdict 集計と不整合（oos gate ON）"
      return 1
    fi
  else
    if ! printf '%s' "$decisions_json" | jq -e --argjson n "$decisions_count" '
      (.summary.total == $n) and
      ((.summary.legitimate + .summary.excessive) == .summary.total) and
      (.summary.legitimate == ([.decisions[] | select(.verdict == "legitimate")] | length)) and
      (.summary.excessive == ([.decisions[] | select(.verdict == "excessive")] | length))
    ' >/dev/null 2>&1; then
      adj_warn "validation failed: summary 集計が decisions の verdict 集計と不整合"
      return 1
    fi
  fi

  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_apply_label_decision: 裁定結果に基づき needs-iteration ラベルを add/remove
#   入力: $1 = pr_number, $2 = legitimate_count
#   出力: なし（log のみ）
#   戻り値: 0 = ok / 1 = ラベル操作失敗 / 2 = 入力検証失敗
#
#   - legitimate_count > 0 → `gh pr edit --add-label needs-iteration`（既付与で冪等 no-op）
#   - legitimate_count == 0 → `gh pr edit --remove-label needs-iteration`（未付与で冪等 no-op）
#   - 失敗時は WARN を 1 行残して rc=1 を返す。silent fail にしない。
# ─────────────────────────────────────────────────────────────────────────────
adj_apply_label_decision() {
  local pr_number="${1:-}"
  local legitimate_count="${2:-}"

  if ! [[ "$pr_number" =~ ^[0-9]+$ ]]; then
    adj_warn "adj_apply_label_decision: 無効な PR 番号 '${pr_number}'"
    return 2
  fi
  case "$legitimate_count" in
    ''|*[!0-9]*)
      adj_warn "adj_apply_label_decision: 無効な legitimate_count '${legitimate_count}'"
      return 2
      ;;
  esac

  local label="${LABEL_NEEDS_ITERATION:-needs-iteration}"
  local timeout_s="${PR_REVIEWER_GIT_TIMEOUT:-120}"

  if [ "$legitimate_count" -gt 0 ]; then
    if ! timeout "$timeout_s" \
        gh pr edit "$pr_number" --repo "$REPO" --add-label "$label" >/dev/null 2>&1; then
      adj_warn "adj_apply_label_decision: PR #${pr_number}: ${label} 付与失敗"
      return 1
    fi
    adj_log "PR #${pr_number}: ${label} を付与（legitimate=${legitimate_count} / 既付与で冪等 no-op）"
  else
    if ! timeout "$timeout_s" \
        gh pr edit "$pr_number" --repo "$REPO" --remove-label "$label" >/dev/null 2>&1; then
      adj_warn "adj_apply_label_decision: PR #${pr_number}: ${label} 解消失敗"
      return 1
    fi
    adj_log "PR #${pr_number}: ${label} を解消（legitimate=0 / 未付与で冪等 no-op）"
  fi
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_read_reviewer_verdict: head_ref の review-notes.md 最終 verdict を読む
#   入力: $1 = head_ref（例: qwen/issue-404-...）
#   出力: stdout に "approve" / "reject" / ""（不在 / RESULT 行不在）のいずれか
#   戻り値: 0 固定（不在 / 取得失敗は空文字列として返す）
#
#   Req: 3.3 / 3.5（Reviewer 先行優先 / Architecture Decision: qwen-review publisher contention）
#
#   挙動:
#     - head_ref から issue 番号を抽出（`qwen/issue-<N>-...`）。一致しなければ空文字列。
#     - `git ls-tree` で <N>- 始まりの spec ディレクトリを解決（catch-up と同経路）。
#     - `git show origin/<head_ref>:<spec>/review-notes.md` の最終 `RESULT:` 行から抽出。
#     - review-notes.md 不在 / RESULT 行不在 / 取得失敗は空文字列（fail-safe）。
# ─────────────────────────────────────────────────────────────────────────────
adj_read_reviewer_verdict() {
  local head_ref="${1:-}"

  if [ -z "$head_ref" ]; then
    printf '%s\n' ""
    return 0
  fi

  # head_ref から issue 番号を抽出
  local issue_number=""
  if [[ "$head_ref" =~ ^qwen/issue-([0-9]+)- ]]; then
    issue_number="${BASH_REMATCH[1]}"
  fi
  if [ -z "$issue_number" ]; then
    printf '%s\n' ""
    return 0
  fi

  local timeout_s="${PR_REVIEWER_GIT_TIMEOUT:-120}"

  local tree_out spec_dir_rel=""
  if ! tree_out=$(timeout "$timeout_s" \
      git ls-tree --name-only "origin/${head_ref}" -- "docs/specs/" 2>/dev/null); then
    printf '%s\n' ""
    return 0
  fi
  spec_dir_rel=$(printf '%s\n' "$tree_out" \
    | awk -v n="${issue_number}-" -F/ '$3 != "" && index($3, n) == 1 { print "docs/specs/" $3; exit }')
  if [ -z "$spec_dir_rel" ]; then
    printf '%s\n' ""
    return 0
  fi

  local notes_rel="${spec_dir_rel}/review-notes.md"

  if ! git cat-file -e "origin/${head_ref}:${notes_rel}" 2>/dev/null; then
    printf '%s\n' ""
    return 0
  fi

  local notes_body
  if ! notes_body=$(git show "origin/${head_ref}:${notes_rel}" 2>/dev/null); then
    printf '%s\n' ""
    return 0
  fi
  if [ -z "$notes_body" ]; then
    printf '%s\n' ""
    return 0
  fi

  local matches last
  matches=$(printf '%s' "$notes_body" \
    | grep -oE 'RESULT:[[:space:]]+(approve|reject)([^[:alnum:]_]|$)' 2>/dev/null || true)
  if [ -z "$matches" ]; then
    printf '%s\n' ""
    return 0
  fi
  last=$(printf '%s\n' "$matches" | tail -n 1)
  case "$last" in
    *approve*) printf '%s\n' "approve" ;;
    *reject*)  printf '%s\n' "reject"  ;;
    *)         printf '%s\n' ""        ;;
  esac
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_apply_status_decision: 裁定結果 + Reviewer verdict から qwen-review status を publish
#   入力: $1 = pr_number, $2 = sha, $3 = legitimate_count, $4 = pr_url, $5 = head_ref
#   出力: なし（log は pr_publish_qwen_status / pr_publish_commit_status 側で）
#   戻り値: pr_publish_qwen_status の戻り値（0/1/2/3/4）/ 2 = 入力検証失敗
#
#   Req: 3.2 (qwen-review publish 主体) / 3.3 (legitimate ゼロで success) /
#        3.4 (legitimate ≥1 で failure) / 3.5 (Reviewer reject で failure 強制 / 先行優先)
#
#   挙動（Architecture Decision: qwen-review publisher contention / Reviewer 先行優先）:
#     1. `adj_read_reviewer_verdict <head_ref>` で Reviewer の最終 verdict を取得
#     2. verdict が "reject" → legitimate_count に依らず result="reject"（status=failure）
#     3. それ以外（"approve" / "" 不在 / RESULT 行不在）→ legitimate_count で分岐:
#        - legitimate_count > 0 → result="reject"（failure）
#        - legitimate_count == 0 → result="approve"（success）
#     4. `pr_publish_qwen_status` を流用（既存関数 = qwen-review context の唯一の publisher）
# ─────────────────────────────────────────────────────────────────────────────
adj_apply_status_decision() {
  local pr_number="${1:-}"
  local sha="${2:-}"
  local legitimate_count="${3:-}"
  local pr_url="${4:-}"
  local head_ref="${5:-}"

  if ! [[ "$pr_number" =~ ^[0-9]+$ ]]; then
    adj_warn "adj_apply_status_decision: 無効な PR 番号 '${pr_number}'"
    return 2
  fi
  if ! [[ "$sha" =~ ^[0-9a-f]{7,40}$ ]]; then
    adj_warn "adj_apply_status_decision: 無効な sha '${sha}'"
    return 2
  fi
  case "$legitimate_count" in
    ''|*[!0-9]*)
      adj_warn "adj_apply_status_decision: 無効な legitimate_count '${legitimate_count}'"
      return 2
      ;;
  esac

  # Reviewer 先行優先（Behavior contract 2 / Req 3.5）
  local reviewer_verdict
  reviewer_verdict=$(adj_read_reviewer_verdict "$head_ref" 2>/dev/null || true)

  local result
  if [ "$reviewer_verdict" = "reject" ]; then
    result="reject"
    adj_log "PR #${pr_number}: Reviewer reject 検出（review-notes.md）→ qwen-review=failure（legitimate=${legitimate_count} を上書き / 先行優先）"
  else
    if [ "$legitimate_count" -gt 0 ]; then
      result="reject"
      adj_log "PR #${pr_number}: legitimate=${legitimate_count} → qwen-review=failure（Reviewer verdict='${reviewer_verdict}'）"
    else
      result="approve"
      adj_log "PR #${pr_number}: legitimate=0 → qwen-review=success（Reviewer verdict='${reviewer_verdict}'）"
    fi
  fi

  pr_publish_qwen_status "$pr_number" "$sha" "$result" "$pr_url"
  return $?
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_post_decision_comment: 裁定結果サマリ + excessive / out-of-scope 個別 marker を投稿
#   入力: $1 = pr_number, $2 = sha, $3 = findings_json, $4 = decisions_json
#   出力: なし（log のみ）
#   戻り値: 0 = ok（重複 skip 含む）/ 1 = 投稿失敗 / 2 = 入力検証失敗
#
#   Req: 4.1 / 4.3 / NFR 1.2
#
#   marker prefix（idd-qwen:pr-adjudicator*）は既存 `idd-qwen:pr-reviewer` /
#   `idd-qwen:pr-iteration` のいずれとも前方一致しない（self-filter 非衝突）。
#   excessive marker（pr-iteration-comments.sh の filter キー）/ out-of-scope marker
#   （pr-iteration.sh の decisions 再構成キー / `- severity:` `- file:` `- 理由（…）:` 行）の
#   投稿書式は消費側の regex と整合させること。
# ─────────────────────────────────────────────────────────────────────────────
adj_post_decision_comment() {
  local pr_number="${1:-}"
  local sha="${2:-}"
  local findings_json="${3:-}"
  local decisions_json="${4:-}"

  if ! [[ "$pr_number" =~ ^[0-9]+$ ]]; then
    adj_warn "adj_post_decision_comment: 無効な PR 番号 '${pr_number}'"
    return 2
  fi
  if ! [[ "$sha" =~ ^[0-9a-f]{7,40}$ ]]; then
    adj_warn "adj_post_decision_comment: 無効な sha '${sha}'"
    return 2
  fi

  local timeout_s="${PR_REVIEWER_GIT_TIMEOUT:-120}"

  # ── 重複判定: 既存コメントに同 (sha, kind=decision) marker が在れば skip ──
  local comments_json
  if comments_json=$(timeout "$timeout_s" \
      gh api "/repos/${REPO}/issues/${pr_number}/comments" 2>/dev/null); then
    if echo "$comments_json" | jq -e \
        --arg sha "$sha" \
        'any(.[]; (.body // "") | test("idd-qwen:pr-adjudicator sha=" + $sha + "[^>]*kind=decision"))' \
        >/dev/null 2>&1; then
      adj_log "PR #${pr_number}: 裁定コメント既存（sha=${sha} kind=decision）→ 再投稿 skip"
      return 0
    fi
  else
    # 取得失敗時は安全側（重複投稿回避）に倒し既存扱いで skip
    adj_warn "PR #${pr_number}: 既存コメント取得失敗（重複判定を skip = 安全側で既存扱い）"
    return 0
  fi

  # ── サマリコメント本文の組み立て ──
  local total legitimate excessive out_of_scope
  total=$(printf '%s' "$decisions_json" | jq -r '.summary.total // 0' 2>/dev/null || echo "0")
  legitimate=$(printf '%s' "$decisions_json" | jq -r '.summary.legitimate // 0' 2>/dev/null || echo "0")
  excessive=$(printf '%s' "$decisions_json" | jq -r '.summary.excessive // 0' 2>/dev/null || echo "0")
  out_of_scope=$(printf '%s' "$decisions_json" | jq -r '.summary.out_of_scope // 0' 2>/dev/null || echo "0")
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  case "$legitimate" in ''|*[!0-9]*) legitimate=0 ;; esac
  case "$excessive" in ''|*[!0-9]*) excessive=0 ;; esac
  case "$out_of_scope" in ''|*[!0-9]*) out_of_scope=0 ;; esac

  # #437 Req 3.3: gate ON のとき summary 本文に out-of-scope 件数行を追加する。gate OFF
  # （既定）では従来通り 3 行（total / legitimate / excessive）のままで byte 互換（NFR 1.3）。
  local summary_body
  if adj_oos_enabled; then
    summary_body=$(printf '## 自動裁定サマリ\n\n- total: %s\n- legitimate: %s\n- excessive: %s\n- out-of-scope: %s\n\n<!-- idd-qwen:pr-adjudicator sha=%s kind=decision -->\n' \
      "$total" "$legitimate" "$excessive" "$out_of_scope" "$sha")
  else
    summary_body=$(printf '## 自動裁定サマリ\n\n- total: %s\n- legitimate: %s\n- excessive: %s\n\n<!-- idd-qwen:pr-adjudicator sha=%s kind=decision -->\n' \
      "$total" "$legitimate" "$excessive" "$sha")
  fi

  if ! timeout "$timeout_s" \
      gh pr comment "$pr_number" --repo "$REPO" --body "$summary_body" >/dev/null 2>&1; then
    adj_warn "PR #${pr_number}: 裁定サマリコメント投稿失敗（sha=${sha}）"
    return 1
  fi
  adj_log "PR #${pr_number}: 裁定サマリコメント投稿（sha=${sha} total=${total} legit=${legitimate} excess=${excessive}）"

  # ── excessive 個別 marker コメントの投稿 ──
  # decisions の id 採番は 1〜N（adj_validate_decisions で連番検証済み）。
  # 未信頼値（reason / file / message）は jq でリテラル抽出後に printf へ渡す。
  if [ "$excessive" -gt 0 ]; then
    local excessive_rows
    excessive_rows=$(printf '%s' "$decisions_json" | jq -r '
      .decisions
      | map(select(.verdict == "excessive"))
      | .[]
      | [ (.id | tostring), (.severity // ""), (.file // ""), ((.line // 0) | tostring), (.reason // "") ]
      | @tsv
    ' 2>/dev/null) || excessive_rows=""

    if [ -n "$excessive_rows" ]; then
      while IFS=$'\t' read -r fid fseverity ffile fline freason; do
        [ -z "$fid" ] && continue
        local body
        body=$(printf '## 自動裁定: excessive\n\n- id: %s\n- severity: %s\n- file: %s\n- line: %s\n- 理由: %s\n\n<!-- idd-qwen:pr-adjudicator-excessive id=%s sha=%s -->\n' \
          "$fid" "$fseverity" "$ffile" "$fline" "$freason" "$fid" "$sha")
        if ! timeout "$timeout_s" \
            gh pr comment "$pr_number" --repo "$REPO" --body "$body" >/dev/null 2>&1; then
          adj_warn "PR #${pr_number}: excessive marker コメント投稿失敗（id=${fid} sha=${sha}）"
          continue
        fi
        adj_log "PR #${pr_number}: excessive marker 投稿（id=${fid} sha=${sha}）"
      done <<<"$excessive_rows"
    fi
  fi

  # ── #437 Req 3.3: out-of-scope 個別 marker コメントの投稿（gate ON 時のみ）──
  # verdict=out-of-scope の finding ごとに hidden marker
  # `<!-- idd-qwen:pr-adjudicator-out-of-scope id=<N> sha=<sha> -->` を含むコメントを 1 件投稿する。
  # `- severity:` / `- file:` / `- 理由（…）:` 行書式は pr-iteration.sh の decisions 再構成
  # regex（`^- severity: ` / `^- file: ` / `^- 理由（[^）]*）: `）と整合させること。gate OFF
  # （既定）では out_of_scope=0 のため本ブロックは no-op（NFR 1.1）。
  if adj_oos_enabled && [ "$out_of_scope" -gt 0 ]; then
    local oos_rows
    oos_rows=$(printf '%s' "$decisions_json" | jq -r '
      .decisions
      | map(select(.verdict == "out-of-scope"))
      | .[]
      | [ (.id | tostring), (.severity // ""), (.file // ""), ((.line // 0) | tostring), (.reason // "") ]
      | @tsv
    ' 2>/dev/null) || oos_rows=""

    if [ -n "$oos_rows" ]; then
      while IFS=$'\t' read -r oid oseverity ofile oline oreason; do
        [ -z "$oid" ] && continue
        local oos_body
        oos_body=$(printf '## 自動裁定: out-of-scope\n\n- id: %s\n- severity: %s\n- file: %s\n- line: %s\n- 理由（矛盾する確定事項 / 是正不能の根拠）: %s\n\n<!-- idd-qwen:pr-adjudicator-out-of-scope id=%s sha=%s -->\n' \
          "$oid" "$oseverity" "$ofile" "$oline" "$oreason" "$oid" "$sha")
        if ! timeout "$timeout_s" \
            gh pr comment "$pr_number" --repo "$REPO" --body "$oos_body" >/dev/null 2>&1; then
          adj_warn "PR #${pr_number}: out-of-scope marker コメント投稿失敗（id=${oid} sha=${sha}）"
          continue
        fi
        adj_log "PR #${pr_number}: out-of-scope marker 投稿（id=${oid} sha=${sha}）"
      done <<<"$oos_rows"
    fi
  fi

  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_resolve_spec_dir_from_head_ref: head_ref から docs/specs/<N>-<slug>/ 絶対パスを解決
#   入力: $1 = head_ref（例: qwen/issue-404-impl-foo）
#   出力: stdout に絶対パス（`pwd` 基準で resolve）または空文字列（不在 / 解決不能時）
#   戻り値: 0 固定（fail-safe / 解決不能でも空文字列で返す）
#
#   read-only（git ls-tree のみ）で副作用なし。cwd が REPO_DIR であることを前提とする。
# ─────────────────────────────────────────────────────────────────────────────
adj_resolve_spec_dir_from_head_ref() {
  local head_ref="${1:-}"
  if [ -z "$head_ref" ]; then
    printf '%s\n' ""
    return 0
  fi

  local issue_number=""
  if [[ "$head_ref" =~ ^qwen/issue-([0-9]+)- ]]; then
    issue_number="${BASH_REMATCH[1]}"
  fi
  if [ -z "$issue_number" ]; then
    printf '%s\n' ""
    return 0
  fi

  local timeout_s="${PR_REVIEWER_GIT_TIMEOUT:-120}"
  local tree_out spec_dir_rel=""
  if ! tree_out=$(timeout "$timeout_s" \
      git ls-tree --name-only "origin/${head_ref}" -- "docs/specs/" 2>/dev/null); then
    printf '%s\n' ""
    return 0
  fi
  spec_dir_rel=$(printf '%s\n' "$tree_out" \
    | awk -v n="${issue_number}-" -F/ '$3 != "" && index($3, n) == 1 { print "docs/specs/" $3; exit }')
  if [ -z "$spec_dir_rel" ]; then
    printf '%s\n' ""
    return 0
  fi

  local cwd
  cwd=$(pwd 2>/dev/null) || cwd=""
  if [ -n "$cwd" ]; then
    printf '%s\n' "${cwd}/${spec_dir_rel}"
  else
    printf '%s\n' "$spec_dir_rel"
  fi
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_log_summary: 裁定 1 行サマリを観測ログに出力
#   入力: $1 = pr_number, $2 = sha, $3 = total, $4 = legitimate, $5 = excessive,
#         $6 = out_of_scope（省略可 / gate ON 時のみ併記）
#   戻り値: 0 固定
# ─────────────────────────────────────────────────────────────────────────────
adj_log_summary() {
  local pr_number="${1:-}"
  local sha="${2:-}"
  local total="${3:-0}"
  local legitimate="${4:-0}"
  local excessive="${5:-0}"
  local out_of_scope="${6:-}"
  if adj_oos_enabled && [ -n "$out_of_scope" ]; then
    adj_log "裁定サマリ pr=#${pr_number} sha=${sha} total=${total} legitimate=${legitimate} excessive=${excessive} out_of_scope=${out_of_scope}"
  else
    adj_log "裁定サマリ pr=#${pr_number} sha=${sha} total=${total} legitimate=${legitimate} excessive=${excessive}"
  fi
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_extract_legitimate_count: decisions_json から「round を消費させる legitimate 件数」を算出
#   入力: $1 = decisions_json
#   出力: stdout に整数 1 行（不正値は 0）
#   戻り値: 0 固定
#   Req: 2.3 (out-of-scope を legitimate 件数から除外)
# ─────────────────────────────────────────────────────────────────────────────
adj_extract_legitimate_count() {
  local decisions_json="${1:-}"
  local legitimate
  legitimate=$(printf '%s' "$decisions_json" | jq -r '.summary.legitimate // 0' 2>/dev/null || echo "0")
  case "$legitimate" in ''|*[!0-9]*) legitimate=0 ;; esac
  printf '%s\n' "$legitimate"
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_extract_out_of_scope_count: decisions_json から out-of-scope 件数を算出
#   入力: $1 = decisions_json
#   出力: stdout に整数 1 行（不正値 / フィールド不在は 0）
#   戻り値: 0 固定
#   Req: 1.1 / 1.5 / 2.1
# ─────────────────────────────────────────────────────────────────────────────
adj_extract_out_of_scope_count() {
  local decisions_json="${1:-}"
  local oos
  oos=$(printf '%s' "$decisions_json" | jq -r '.summary.out_of_scope // 0' 2>/dev/null || echo "0")
  case "$oos" in ''|*[!0-9]*) oos=0 ;; esac
  printf '%s\n' "$oos"
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_route_out_of_scope: out-of-scope 裁定が出た PR を共通ルーティングヘルパへ委譲 (#437 Req 3)
#   入力: $1 = pr_number, $2 = sha, $3 = legitimate_count, $4 = out_of_scope_count,
#         $5 = decisions_json
#   出力: なし（委譲先 pi_route_out_of_scope_escalate の adj_log / pi_log / pi_warn のみ）
#   戻り値: 0 = ok（委譲 / skip 含む）/ 2 = 入力検証失敗
#   Req: 3.1 / 3.3
#
#   委譲条件: out-of-scope が 1 件以上 **かつ** legitimate が 0（round を消費させる in-scope
#   実害指摘が残っていない）の場合のみ pi_route_out_of_scope_escalate へ委譲する（Req 2.4）。
# ─────────────────────────────────────────────────────────────────────────────
adj_route_out_of_scope() {
  local pr_number="${1:-}"
  local sha="${2:-}"
  local legitimate_count="${3:-}"
  local out_of_scope_count="${4:-}"
  local decisions_json="${5:-}"

  # 0. gate OFF → no-op（防御的二重確認 / NFR 1.1）
  if ! adj_oos_enabled; then
    return 0
  fi

  if ! [[ "$pr_number" =~ ^[0-9]+$ ]]; then
    adj_warn "adj_route_out_of_scope: 無効な PR 番号 '${pr_number}'"
    return 2
  fi
  if ! [[ "$sha" =~ ^[0-9a-f]{7,40}$ ]]; then
    adj_warn "adj_route_out_of_scope: 無効な sha '${sha}'"
    return 2
  fi
  case "$legitimate_count" in ''|*[!0-9]*) legitimate_count=0 ;; esac
  case "$out_of_scope_count" in ''|*[!0-9]*) out_of_scope_count=0 ;; esac

  # 1. out-of-scope なし → 通常経路（何もしない）
  if [ "$out_of_scope_count" -eq 0 ]; then
    return 0
  fi

  # 2. in-scope な実害指摘が残る → Req 2.4: 還流せず通常 iteration 継続。
  if [ "$legitimate_count" -ge 1 ]; then
    adj_log "PR #${pr_number}: out-of-scope=${out_of_scope_count} legitimate=${legitimate_count} route=continue（in-scope 実害残存のため iteration 継続 / Req 2.4）"
    return 0
  fi

  # 3. legitimate_count == 0 かつ out-of-scope >= 1 → 共通ヘルパへ委譲（Req 3.1 / 3.3）。
  pi_route_out_of_scope_escalate "$pr_number" "$sha" "$decisions_json" "adjudicator" "$out_of_scope_count" || true
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_synthesize_all_legitimate_decisions: fallback 用に「全 finding を legitimate と扱う」
#   decisions JSON を合成する（Req 1.4「迷ったら legitimate」の徹底）
#   入力: $1 = findings_json (adj_extract_findings 出力)
#   出力: stdout に `{"decisions":[...全件 legitimate...],"summary":{...}}` を流す
#   戻り値: 0 = ok / 1 = findings_json が不正
# ─────────────────────────────────────────────────────────────────────────────
adj_synthesize_all_legitimate_decisions() {
  local findings_json="${1:-[]}"

  if ! printf '%s' "$findings_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    return 1
  fi

  printf '%s' "$findings_json" | jq -c '
    . as $f
    | (length) as $n
    | {
        decisions: [
          range(0; $n) as $i
          | {
              id: ($i + 1),
              severity: ($f[$i].severity // ""),
              file: ($f[$i].file // ""),
              line: ($f[$i].line // 0),
              verdict: "legitimate",
              reason: "fallback: 確信が持てないため legitimate に倒す（Req 1.4）"
            }
        ],
        summary: { total: $n, legitimate: $n, excessive: 0 }
      }
  '
}

# ─────────────────────────────────────────────────────────────────────────────
# adj_run_for_pr: 1 PR 分の adjudicator フローをオーケストレートする
#   入力: $1 = pr_number, $2 = sha, $3 = review_text（レビュアー stdout 全文。空 = レビュー失敗）,
#         $4 = pr_url, $5 = head_ref
#   出力: adj_log によるサマリ 1 行と各内部関数のログ
#   戻り値: 常に 0（fail-safe で非ゼロ exit を伝搬しない / Invariants）
#
#   Req: 2.6, 3.1, 3.2, 3.6, 4.2, 5.2, 5.4 / NFR 1.1, NFR 2.1
#
#   フロー:
#     0. gate OFF → 即 return 0（NFR 2.1 観測ログ diff ゼロ）
#     1. review_text 空（レビュー exec-failed）→ findings ゼロ経路へ合流（Req 2.3 / 3.6）
#     2. adj_extract_findings → rc=4（reconciliation mismatch）→ fallback モード適用
#     3. findings ゼロ → label remove + status publish
#     4. MAX_FINDINGS で truncate（コスト抑制 / WARN 1 行）
#     5. adj_classify_findings → rc=1/2/3 → fallback モード適用
#     6. adj_validate_decisions → rc=1 → fallback モード適用
#     7. 正常経路: adj_apply_label_decision → adj_apply_status_decision → adj_post_decision_comment
#        →（gate ON）adj_route_out_of_scope
#     8. adj_log_summary で 1 行サマリ
#
#   fallback モード（PR_REVIEWER_ADJUDICATOR_FALLBACK_ON_FAIL）:
#     - passthrough（既定）: publish / label / marker を全て skip、catch-up に引き継がせる
#     - legitimate: 全 finding を legitimate 扱い（needs-iteration 維持 + qwen-review=failure）
# ─────────────────────────────────────────────────────────────────────────────
adj_run_for_pr() {
  local pr_number="${1:-}"
  local sha="${2:-}"
  local review_text="${3:-}"
  local pr_url="${4:-}"
  local head_ref="${5:-}"

  # 0. gate OFF 早期 return（NFR 2.1 完全 no-op / gh / qwen / log 発火ゼロ）
  if ! adj_gate_enabled; then
    return 0
  fi

  if ! [[ "$pr_number" =~ ^[0-9]+$ ]]; then
    adj_warn "adj_run_for_pr: 無効な PR 番号 '${pr_number}'"
    return 0
  fi
  if ! [[ "$sha" =~ ^[0-9a-f]{7,40}$ ]]; then
    adj_warn "adj_run_for_pr: 無効な sha '${sha}'"
    return 0
  fi

  local fallback_mode="${PR_REVIEWER_ADJUDICATOR_FALLBACK_ON_FAIL:-passthrough}"

  # 1. review_text 空（レビュー exec-failed）→ findings ゼロ経路へ合流（Req 2.3 / 3.6）
  if [ -z "$review_text" ]; then
    adj_log "PR #${pr_number}: レビュー review_text 空（exec-failed）→ findings ゼロ経路（Req 3.6）"
    adj_apply_label_decision "$pr_number" "0" || true
    adj_apply_status_decision "$pr_number" "$sha" "0" "$pr_url" "$head_ref" || true
    adj_log_summary "$pr_number" "$sha" "0" "0" "0"
    return 0
  fi

  # 2. findings 抽出（reconciliation check 内蔵）
  local findings_json findings_rc=0
  findings_json=$(adj_extract_findings "$review_text") || findings_rc=$?

  if [ "$findings_rc" -eq 4 ]; then
    adj_warn "PR #${pr_number}: findings reconciliation mismatch → fallback=${fallback_mode}"
    if [ "$fallback_mode" = "legitimate" ]; then
      local synth_decisions
      if synth_decisions=$(adj_synthesize_all_legitimate_decisions "$findings_json" 2>/dev/null); then
        local total leg
        total=$(printf '%s' "$synth_decisions" | jq -r '.summary.total // 0' 2>/dev/null || echo "0")
        leg=$(printf '%s' "$synth_decisions" | jq -r '.summary.legitimate // 0' 2>/dev/null || echo "0")
        case "$total" in ''|*[!0-9]*) total=0 ;; esac
        case "$leg" in ''|*[!0-9]*) leg=0 ;; esac
        adj_apply_label_decision "$pr_number" "$leg" || true
        adj_apply_status_decision "$pr_number" "$sha" "$leg" "$pr_url" "$head_ref" || true
        adj_post_decision_comment "$pr_number" "$sha" "$findings_json" "$synth_decisions" || true
        adj_log_summary "$pr_number" "$sha" "$total" "$leg" "0"
      else
        adj_warn "PR #${pr_number}: fallback=legitimate 経路で decisions 合成失敗 → skip"
      fi
    else
      adj_log "PR #${pr_number}: fallback=passthrough → adjudicator skip（catch-up に引き継ぎ）"
    fi
    return 0
  fi

  local findings_count
  findings_count=$(printf '%s' "$findings_json" | jq -r 'if type=="array" then length else 0 end' 2>/dev/null || echo "0")
  case "$findings_count" in ''|*[!0-9]*) findings_count=0 ;; esac

  # 3. findings ゼロ経路（指摘なし / `## 指摘事項` 不在 等。VERDICT 経路の通常成功ケース）
  if [ "$findings_count" -eq 0 ]; then
    adj_apply_label_decision "$pr_number" "0" || true
    adj_apply_status_decision "$pr_number" "$sha" "0" "$pr_url" "$head_ref" || true
    adj_log_summary "$pr_number" "$sha" "0" "0" "0"
    return 0
  fi

  # 4. MAX_FINDINGS で truncate（コスト抑制 / WARN 1 行）
  local max_findings="${PR_REVIEWER_ADJUDICATOR_MAX_FINDINGS:-50}"
  case "$max_findings" in ''|*[!0-9]*) max_findings=50 ;; esac
  if [ "$findings_count" -gt "$max_findings" ]; then
    adj_warn "PR #${pr_number}: findings_count=${findings_count} > MAX=${max_findings} → 先頭 ${max_findings} 件に truncate"
    findings_json=$(printf '%s' "$findings_json" | jq -c --argjson n "$max_findings" '.[0:$n]')
    findings_count="$max_findings"
  fi

  # 5. spec_dir / base_ref / head_ref を解決して classify 呼び出し
  local spec_dir
  spec_dir=$(adj_resolve_spec_dir_from_head_ref "$head_ref")
  local base_ref="${BASE_BRANCH:-main}"

  local decisions_json classify_rc=0
  decisions_json=$(adj_classify_findings "$pr_number" "$sha" "$findings_json" "$spec_dir" "$base_ref" "$head_ref") || classify_rc=$?

  if [ "$classify_rc" -ne 0 ]; then
    adj_warn "PR #${pr_number}: adj_classify_findings 失敗 (rc=${classify_rc}) → fallback=${fallback_mode}"
    if [ "$fallback_mode" = "legitimate" ]; then
      local synth_decisions
      if synth_decisions=$(adj_synthesize_all_legitimate_decisions "$findings_json" 2>/dev/null); then
        local total leg
        total=$(printf '%s' "$synth_decisions" | jq -r '.summary.total // 0' 2>/dev/null || echo "0")
        leg=$(printf '%s' "$synth_decisions" | jq -r '.summary.legitimate // 0' 2>/dev/null || echo "0")
        case "$total" in ''|*[!0-9]*) total=0 ;; esac
        case "$leg" in ''|*[!0-9]*) leg=0 ;; esac
        adj_apply_label_decision "$pr_number" "$leg" || true
        adj_apply_status_decision "$pr_number" "$sha" "$leg" "$pr_url" "$head_ref" || true
        adj_post_decision_comment "$pr_number" "$sha" "$findings_json" "$synth_decisions" || true
        adj_log_summary "$pr_number" "$sha" "$total" "$leg" "0"
      else
        adj_warn "PR #${pr_number}: fallback=legitimate 経路で decisions 合成失敗 → skip"
      fi
    else
      adj_log "PR #${pr_number}: fallback=passthrough → adjudicator skip（catch-up に引き継ぎ）"
    fi
    return 0
  fi

  # 6. validate（Req 1.5 件数一致 / verdict / summary 整合）
  if ! adj_validate_decisions "$findings_json" "$decisions_json"; then
    adj_warn "PR #${pr_number}: adj_validate_decisions 失敗 → fallback=${fallback_mode}"
    if [ "$fallback_mode" = "legitimate" ]; then
      local synth_decisions
      if synth_decisions=$(adj_synthesize_all_legitimate_decisions "$findings_json" 2>/dev/null); then
        local total leg
        total=$(printf '%s' "$synth_decisions" | jq -r '.summary.total // 0' 2>/dev/null || echo "0")
        leg=$(printf '%s' "$synth_decisions" | jq -r '.summary.legitimate // 0' 2>/dev/null || echo "0")
        case "$total" in ''|*[!0-9]*) total=0 ;; esac
        case "$leg" in ''|*[!0-9]*) leg=0 ;; esac
        adj_apply_label_decision "$pr_number" "$leg" || true
        adj_apply_status_decision "$pr_number" "$sha" "$leg" "$pr_url" "$head_ref" || true
        adj_post_decision_comment "$pr_number" "$sha" "$findings_json" "$synth_decisions" || true
        adj_log_summary "$pr_number" "$sha" "$total" "$leg" "0"
      else
        adj_warn "PR #${pr_number}: fallback=legitimate 経路で decisions 合成失敗 → skip"
      fi
    else
      adj_log "PR #${pr_number}: fallback=passthrough → adjudicator skip（catch-up に引き継ぎ）"
    fi
    return 0
  fi

  # 7. 正常経路（label → status → comment）
  # #437 Req 2.3: round を駆動する legitimate 件数は out-of-scope を**除外**して算出する。
  local total legitimate excessive out_of_scope
  total=$(printf '%s' "$decisions_json" | jq -r '.summary.total // 0' 2>/dev/null || echo "0")
  legitimate=$(adj_extract_legitimate_count "$decisions_json")
  excessive=$(printf '%s' "$decisions_json" | jq -r '.summary.excessive // 0' 2>/dev/null || echo "0")
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  case "$excessive" in ''|*[!0-9]*) excessive=0 ;; esac

  adj_apply_label_decision "$pr_number" "$legitimate" || true
  adj_apply_status_decision "$pr_number" "$sha" "$legitimate" "$pr_url" "$head_ref" || true
  adj_post_decision_comment "$pr_number" "$sha" "$findings_json" "$decisions_json" || true

  # #437 Req 3.x: gate ON のとき out-of-scope 裁定を還流先へ振り分ける。gate OFF では
  # out_of_scope=0（schema 上 out-of-scope は弾かれている）かつ adj_route_out_of_scope が
  # 早期 return するため完全 no-op（NFR 1.1）。
  if adj_oos_enabled; then
    out_of_scope=$(adj_extract_out_of_scope_count "$decisions_json")
    adj_route_out_of_scope "$pr_number" "$sha" "$legitimate" "$out_of_scope" "$decisions_json" || true
    adj_log_summary "$pr_number" "$sha" "$total" "$legitimate" "$excessive" "$out_of_scope"
  else
    adj_log_summary "$pr_number" "$sha" "$total" "$legitimate" "$excessive"
  fi
  return 0
}
