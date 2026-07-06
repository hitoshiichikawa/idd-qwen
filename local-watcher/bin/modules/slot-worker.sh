#!/usr/bin/env bash
# slot-worker.sh — Phase C Slot Runner モジュール（idd-claude #16 / #466 / #467 の参照移植 / M2-1）
#
# 用途:
#   Phase C: Issue 入口並列化（worktree slot + dispatcher）の Slot Runner 一式。
#   ヘルパー関数群（ロガー / pre-claim filter / slot 失敗処理 / resume・slug 判定 /
#   qwen-review ステータス publish）と、その中核 `_slot_run_issue` 本体
#   （Triage 後の 1 Issue 実行: branch 準備 → design / impl 系のモード別ディスパッチ →
#   結果処理を担う巨大単一関数。移植元と同構造で温存）。
#
#   移植元: idd-claude local-watcher/bin/modules/slot-worker.sh（1,789 行）
#   移植規約: docs/porting/strategy.md §2 命名置換表 / §3 実行ラッパー契約
#
#   関数一覧（移植元 25 + Qwen 適応 6）:
#     - dispatcher_log / dispatcher_warn / dispatcher_error : Dispatcher 共通ロガー
#     - pclp_log / pclp_warn / pclp_error                   : pre-claim filter 共通ロガー
#     - check_existing_impl_pr                              : 実装 PR の既存有無 pre-claim 判定
#     - check_open_design_pr                                : 設計 PR の既存有無 pre-claim 判定
#     - _parallel_validate_slots                             : PARALLEL_SLOTS 設定値検証
#     - slot_log / slot_warn / slot_error                    : Slot Worker 共通ロガー
#     - _slot_mark_failed                                    : slot 失敗時の qwen-failed 遷移
#     - _resume_normalize_flag                                : resume フラグ正規化
#     - _resume_detect_existing_branch                        : 既存 branch 検出（resume 判定）
#     - _resume_branch_init                                   : resume 時の branch 初期化
#     - _resume_push                                          : resume 時の push 処理
#     - _resume_mark_nonff_failed                             : non-fast-forward 失敗時の遷移
#     - _normalize_slug                                       : slug 正規化（純粋関数）
#     - _slug_mismatch_escalate                                : slug 不一致時のエスカレーション
#     - _stage_checkpoint_assert_slug_match                    : stage checkpoint の slug 一致 assert
#     - _stage_checkpoint_has_resumable_state                  : resumable な checkpoint 状態の判定
#     - _resume_branch_assert_slug_match                       : resume branch の slug 一致 assert
#     - publish_qwen_review_status                            : qwen-review commit status publish
#                                                              （移植元 publish_claude_review_status を
#                                                              命名置換表に従いリネーム。責務同一）
#     - _slot_run_issue                                       : Slot Runner 本体（モード別ディスパッチ）
#   Qwen 適応で追加（Triage --json-schema 構造化出力 + フォールバック / Issue #42）:
#     - _triage_json_schema        : Triage 判定 JSON の組み込み JSON Schema を stdout に出力
#     - _triage_validate_json      : Triage JSON のローカル schema 検証（jq 構造チェック）
#     - _triage_extract_from_stream: stream-json 最終応答から JSON を抽出（フェンス耐性）
#     - _triage_ingest_result      : file 経路（Claude parity）→ stream 経路の順で JSON を確定
#     - _triage_attempt            : qwen_run_stage 1 回分の Triage 実行 + ingest
#     - slot_worker_init           : 未移植モジュール向け fallback shim の設置
#                                    （module loader の `<mod>_init` フックから呼ばれる）
#
# ─── Qwen 適応の要点（idd-claude との差分 / Issue #42）───
#   1. Qwen 実行はすべて core_utils.sh の `qwen_run_stage` 経由（qwen CLI を直接叩かない /
#      strategy.md §3）。ステージ毎に STAGE_MODEL / STAGE_MAX_TURNS / STAGE_WALL_TIME を
#      渡す（Triage=TRIAGE_*、design=DEV_*）。壁時間は `--max-wall-time`（*_WALL_TIME）で管理。
#   2. Triage の判定出力は `--json-schema` で構造化出力を強制（Claude 版よりパース堅牢化）。
#      Claude 版のパース経路（エージェントが {{FILE}} に heredoc 書き込み → jq 読み取り）も
#      温存し、以下の多段フォールバックを実装:
#        (a) {{FILE}} が存在し schema 検証 pass → 採用（Claude parity）
#        (b) (a) 失敗 → stream-json 最終応答テキストから JSON 抽出 + schema 検証 → 採用
#        (c) --json-schema 付き実行自体の失敗 / (a)(b) とも失敗 → schema なしで 1 回だけ
#            再実行し (a)(b) を再評価（qwen CLI がフラグ未対応な環境への保険）
#        (d) それでも失敗 → 従来どおり triage / triage-json stage で qwen-failed 遷移
#      schema は `_triage_json_schema`（組み込み）または `TRIAGE_JSON_SCHEMA_FILE`（運用者
#      override）で定義。`TRIAGE_JSON_SCHEMA_ENABLED=false` で schema 経路自体を opt-out 可能
#      （既定 true。いずれも watcher-config.sh 未定義のため使用箇所で `${VAR:-default}` 参照）。
#   3. idd-claude の `--bare`（TRIAGE_BARE=true）は Qwen Code の `--safe-mode` に写像する
#      （docs/porting/analysis.md「--safe-mode: extensions/skills/MCP を無効化したハーメチック
#      実行」/ watcher-config.sh が M2-1 での確定を予告していた判断点）。guard hook opt-in との
#      両立不可時に WARN を出して見送る分岐は移植元のまま温存。
#   4. quota-aware（qa_run_qwen_stage / exit 99 → needs-quota-wait 遷移）は **M6-2 で配線済み**。
#      Triage（_triage_attempt）/ design ステージは core_utils.sh の qwen_run_stage_quota_aware
#      経由で起動し、quota 枯渇（持続的 429）検出時に qa_handle_quota_exceeded で needs-quota-wait
#      へ遷移した上で Phase 0 停止（正常終了）する。quota-aware.sh 未ロード環境（fallback）では
#      qwen_run_stage 直呼びとなり rc=99 は発生せず、従来どおり qwen_classify_exit_code で失敗を観測する。
#   5. 未移植モジュールへの参照は「関数存在チェック（declare -F）で guard して skip」に適応
#      （後続 Issue の merge で自動有効化）。対象一覧:
#        - run-summary.sh (M2-5)      : rs_init / rs_set_issue / rs_set_mode / rs_set_result /
#                                       rs_emit → slot_worker_init が no-op shim を設置
#        - token-usage.sh (M2-5)      : tu_emit_issue_summary → 同上 no-op shim
#        - path-overlap.sh (M6-3)     : po_check_dispatch_gate / po_check_busy_wait /
#                                       po_busy_wait_reset → 本体 Dispatcher が unguarded に
#                                       呼ぶため pass-through shim を設置。
#                                       po_parse_triage_edit_paths / po_persist_edit_paths は
#                                       呼び出し箇所で declare -F guard
#        - impl-pipeline.sh (M2-3)    : _assert_base_branch_resolved → 同義 shim を設置
#                                       （純粋チェックのため design モードを先行有効化）。
#                                       run_impl_pipeline → 不在時は impl-pipeline-missing
#                                       stage で qwen-failed 遷移（明示エスカレーション）
#        - dependency-resolver.sh (M6-2): dr_check_dependencies → 呼び出し箇所 guard で skip
#        - scaffolding-health.sh (M2-5) : sh_preflight_gate → 呼び出し箇所 guard で skip
#        - needs-decisions-auto.sh (M6-2): nda_evaluate_auto_continue → guard（不在 = halt =
#                                       従来 needs-decisions 経路。移植元 rc=1 と等価）
#        - tasks-count-gate.sh (M3-1) : tc_run_post_architect_check → guard で skip
#        - slack-notify.sh (M6-4)     : sn_notify → guard で skip（イベント名は qwen-pickup）
#        - pr-iteration-exec.sh (M4-1): build_recovery_hint → guard（不在時は hint 省略）
#        - stage-checkpoint.sh (M2-4) : stage_checkpoint_find_impl_pr → guard（不在時は
#                                       観測失敗と同じ safe-side = slug guard 発火側）
#        - pr-reviewer-publish.sh (M4-2): pr_status_check_enabled / pr_publish_qwen_status →
#                                       guard（不在 = gate OFF 相当の no-op）
#      shim は load 順（slot-worker.sh が OPTIONAL 末尾 = 全 module の後）により、実 module が
#      配置された環境では設置されない（declare -F で既定義を検出して見送る）。
#   6. 命名置換（strategy.md §2）: branch `claude/issue-N-(impl|design)-*` → `qwen/...`、
#      ラベル文言 claude-claimed / claude-picked-up / claude-failed → qwen-*（gh 操作は
#      LABEL_* 変数経由で移植元と同一）、`_worktree_inject_claude` → `_worktree_inject_qwen`
#      （core_utils.sh の実関数名）、Triage 一時ファイルは `${TMPDIR:-/tmp}` 配下（テスト隔離）。
#
# 配置先:
#   $HOME/bin/modules/slot-worker.sh（install.sh が local-watcher/bin/modules/ から配置する）
#
# 依存:
#   - 本モジュールは qwen-issue-watcher.sh 本体から `source` される前提（単体起動しない）。
#   - `set -euo pipefail` は本体側で宣言済みのため、本モジュールでは宣言せず関数定義のみを持つ
#     （slot_worker_init も loader の `<mod>_init` フック経由で呼ばれる関数）。
#   - グローバル変数（$REPO / $BASE_BRANCH / $PARALLEL_SLOTS / $SPEC_DIR_REL / $LABEL_* /
#     $TRIAGE_* / $DEV_* 等）は watcher-config.sh で定義済み。bash の遅延束縛により
#     呼び出し時に解決される。
#   - `dispatcher_log` 等は本体終盤の Phase C Dispatcher からも呼ばれる（本体は slot-worker.sh
#     のロードを gate に Dispatcher を起動する）。
#   - `_slot_acquire` / `_slot_release` / `_worktree_*` / `qwen_run_stage` / `qwen_classify_exit_code` /
#     `qwen_stream_result_text` は modules/core_utils.sh に定義済み（M1-1 移植済）。
#
# セットアップ参照先:
#   README.md / install.sh / docs/porting/strategy.md
#
# SC2153 disable の背景（idd-claude #466 と同一 / split 起因の info 級誤検知抑止）:
#   本 module の resume 系関数は大文字グローバル環境変数 `$BRANCH`（Slot Runner で代入される
#   対象 branch 名）を参照する。同一ファイル内の別関数に小文字ローカル `branch` が存在するため、
#   module 単体解析では cross-file 可視性の喪失で SC2153（「typo では」）が発火する。
# shellcheck disable=SC2153

# ─── Phase C: Logger ───
# Dispatcher / Slot Worker / Worktree / Hook 共通の timestamp 形式（既存 mq_log 等と同じ）
dispatcher_log() {
  echo "[$(date '+%F %T')] dispatcher: $*"
}
dispatcher_warn() {
  echo "[$(date '+%F %T')] dispatcher: WARN: $*" >&2
}
dispatcher_error() {
  echo "[$(date '+%F %T')] dispatcher: ERROR: $*" >&2
}

# ─── Pre-Claim Probe Logger (idd-claude #65) ───
# claim 直前に linked impl PR を検出する Pre-Claim Filter 用 logger。
# 既存 mq_log / pi_log / drr_log / qa_log / dispatcher_log と同じ
# `[$(date '+%F %T')] <prefix>: ...` 形式に揃え、識別 prefix `pre-claim-probe:`
# で grep 集計できるようにする（Req NFR 2.1）。
pclp_log() {
  echo "[$(date '+%F %T')] pre-claim-probe: $*"
}
pclp_warn() {
  echo "[$(date '+%F %T')] pre-claim-probe: WARN: $*" >&2
}
pclp_error() {
  echo "[$(date '+%F %T')] pre-claim-probe: ERROR: $*" >&2
}

# ─── check_existing_impl_pr (idd-claude #65 / Pre-Claim Filter) ───
#
# 与えられた Issue 番号にリンクされた impl PR の有無と state を GraphQL で取得し、
# Dispatcher が当該 Issue を **claim する前** に skip すべきかを判定する。
#
# 事故起点の整理（idd-claude #65 / PR orphan 化）:
#   `qwen-failed` 復旧で `qwen-failed` のみが除去された Issue は、`auto-dev` が
#   残っているため次 cron tick で再 pickup されてしまう。claim 直前に linked PR の存在を
#   確認しないと、impl-resume が起動して既存 PR を `force-push` で破壊する事故が起きる。
#   本関数はその claim 直前のガードとして機能する。
#
# 入力:  $1 = issue_number（数値）
# 出力:  exit code で判定結果を返す
#        - 0 = pickup 続行 OK（linked impl PR なし or CLOSED のみ）
#        - 1 = skip すべき（OPEN or MERGED の impl PR が存在 / API 失敗 / レート制限）
# 副作用:
#        - 判定結果を pclp_log / pclp_warn で 1 行ログ出力
#          （fixed key=value 形式: `issue=#N pr=#P state=S reason=R`）
#        - GitHub GraphQL を `timeout "$DRR_GH_TIMEOUT"` で 1 回呼ぶ
#
# Fail-safe: GraphQL 失敗 / timeout / 4xx / 5xx / RATE_LIMITED / 不正レスポンスは
#            **すべて skip 扱い**（exit 1）に倒す。誤って claim して既存 PR を破壊する
#            リスクを最小化するため。
#
# 判別ロジック:
#   linked_prs = closedByPullRequestsReferences.nodes（Issue 視点の逆引き field）
#   for pr in linked_prs:
#     if headRefName が `^qwen/issue-${N}-design-` → design として無視 (warn)
#     else                                          → impl 扱い（未知 pattern も safe-side で
#                                                    impl 採用。false negative = 既存 PR 破壊
#                                                    を回避）
#   states 集約: OPEN 含む → skip / MERGED 含み OPEN なし → skip / CLOSED のみ → continue /
#                採用 PR 集合が空 → continue
check_existing_impl_pr() {
  local issue_number="$1"

  # 入力検証: 空 / 非数値は呼び出し側のミス。fail-safe で skip + error ログ。
  if [[ ! "$issue_number" =~ ^[1-9][0-9]*$ ]]; then
    pclp_error "skip issue=#${issue_number:-<empty>} reason=invalid-issue-number"
    return 1
  fi

  # $REPO は "owner/repo" 形式（既存 watcher 全体の前提）。GraphQL の引数として分解する。
  local owner repo_name
  owner="${REPO%%/*}"
  repo_name="${REPO##*/}"
  if [ -z "$owner" ] || [ -z "$repo_name" ] || [ "$owner" = "$REPO" ]; then
    pclp_error "skip issue=#${issue_number} reason=invalid-repo-env repo=${REPO:-<empty>}"
    return 1
  fi

  # GraphQL クエリ: Issue 視点の `closedByPullRequestsReferences` で linked PR を取得。
  # `includeClosedPrs: true` を明示して CLOSED PR も含めて返させる（CLOSED のみなら
  # continue する判定ロジックを正しく機能させるため）。
  # shellcheck disable=SC2016  # `$owner` / `$repo` / `$number` は GraphQL 変数記法であり bash 展開ではない（`-F` で値を渡す）
  local query='query($owner: String!, $repo: String!, $number: Int!) {
    repository(owner: $owner, name: $repo) {
      issue(number: $number) {
        closedByPullRequestsReferences(first: 20, includeClosedPrs: true) {
          nodes {
            number
            state
            headRefName
          }
        }
      }
    }
  }'

  # `gh api graphql` を timeout でラップ（既存 DRR / Phase A と同じ規律）。stderr を捕捉して
  # エラー本文をログに残せるようにする。
  local response gh_rc
  response=$(timeout "${DRR_GH_TIMEOUT:-${MERGE_QUEUE_GIT_TIMEOUT:-60}}" \
    gh api graphql \
      -f query="$query" \
      -F owner="$owner" \
      -F repo="$repo_name" \
      -F number="$issue_number" 2>&1) && gh_rc=0 || gh_rc=$?

  if [ "$gh_rc" -ne 0 ]; then
    # レート制限の場合は専用 reason で記録。それ以外は generic な失敗として記録。
    if echo "$response" | grep -qiE 'rate.?limit|RATE_LIMITED|HTTP 429|too many requests'; then
      pclp_warn "skip issue=#${issue_number} reason=rate-limited rc=${gh_rc}"
    else
      pclp_warn "skip issue=#${issue_number} reason=graphql-failed rc=${gh_rc}"
    fi
    return 1
  fi

  # GraphQL は HTTP 200 でも errors を返すケースがあるため明示的に検査する。
  if echo "$response" | jq -e '.errors // empty | length > 0' >/dev/null 2>&1; then
    if echo "$response" | jq -e '.errors // [] | map(.type // "") | any(. == "RATE_LIMITED")' >/dev/null 2>&1; then
      pclp_warn "skip issue=#${issue_number} reason=rate-limited"
    else
      pclp_warn "skip issue=#${issue_number} reason=graphql-errors"
    fi
    return 1
  fi

  # nodes 取得（schema mismatch / null は防衛的に空配列扱い）。
  local nodes_json
  if ! nodes_json=$(echo "$response" | jq -c '.data.repository.issue.closedByPullRequestsReferences.nodes // []' 2>/dev/null); then
    pclp_warn "skip issue=#${issue_number} reason=jq-parse-error"
    return 1
  fi

  # impl PR と判別された PR の (number, state) ペアを抽出する。
  # head pattern マッチング（Qwen 適応: `claude/` prefix → `qwen/` / strategy.md §2）:
  #   - `qwen/issue-${N}-design-...` → design として無視（warn）
  #   - その他すべて                  → impl として採用（safe-side / 未知 pattern も skip 側）
  local design_pattern="^qwen/issue-${issue_number}-design-"

  # nodes を 1 件ずつ評価して採用/不採用を確定する。
  # bash の連想配列で state ごとに「最初に見つけた PR 番号」を保持する。
  declare -A first_pr_by_state=()
  declare -A best_pr_by_state=()  # MERGED は最大番号 = 最新を採用
  local node total_nodes
  total_nodes=$(echo "$nodes_json" | jq 'length')
  if [ "$total_nodes" -eq 0 ]; then
    pclp_log "continue issue=#${issue_number} reason=no-linked-impl-pr"
    return 0
  fi

  local i=0
  while [ "$i" -lt "$total_nodes" ]; do
    node=$(echo "$nodes_json" | jq -c ".[$i]")
    local pr_num pr_state pr_head
    pr_num=$(echo "$node" | jq -r '.number // empty')
    pr_state=$(echo "$node" | jq -r '.state // empty')
    pr_head=$(echo "$node" | jq -r '.headRefName // empty')
    i=$((i+1))

    # 必須フィールド欠落は防衛的に skip（GraphQL schema は GA 済み API だが念のため）
    if [ -z "$pr_num" ] || [ -z "$pr_state" ]; then
      continue
    fi

    # impl/design 判別
    if [[ "$pr_head" =~ $design_pattern ]]; then
      # design PR が closedByPullRequestsReferences に含まれるのは設計上の異常
      # （PjM template は `Refs #N` を使うため）。warn だけ出して採用しない。
      pclp_warn "ignore issue=#${issue_number} pr=#${pr_num} head=${pr_head} reason=design-pr-in-closing-refs"
      continue
    fi

    # impl pattern に厳密マッチ または unknown pattern は impl として採用する（safe-side）
    case "$pr_state" in
      OPEN)
        if [ -z "${first_pr_by_state[OPEN]:-}" ]; then
          first_pr_by_state[OPEN]="$pr_num"
        fi
        ;;
      MERGED)
        if [ -z "${best_pr_by_state[MERGED]:-}" ] || [ "$pr_num" -gt "${best_pr_by_state[MERGED]}" ]; then
          best_pr_by_state[MERGED]="$pr_num"
        fi
        ;;
      CLOSED)
        if [ -z "${first_pr_by_state[CLOSED]:-}" ]; then
          first_pr_by_state[CLOSED]="$pr_num"
        fi
        ;;
      *)
        # 未知 state（GraphQL schema 拡張等）は防衛的に skip 側に倒す
        pclp_warn "skip issue=#${issue_number} pr=#${pr_num} reason=unknown-pr-state state=${pr_state}"
        return 1
        ;;
    esac
  done

  # state 集約結果から判定（OPEN > MERGED > CLOSED の包含関係）
  if [ -n "${first_pr_by_state[OPEN]:-}" ]; then
    pclp_log "skip issue=#${issue_number} pr=#${first_pr_by_state[OPEN]} state=OPEN reason=existing-impl-pr"
    return 1
  fi
  if [ -n "${best_pr_by_state[MERGED]:-}" ]; then
    pclp_log "skip issue=#${issue_number} pr=#${best_pr_by_state[MERGED]} state=MERGED reason=existing-impl-pr"
    return 1
  fi
  if [ -n "${first_pr_by_state[CLOSED]:-}" ]; then
    pclp_log "continue issue=#${issue_number} pr=#${first_pr_by_state[CLOSED]} reason=closed-only"
    return 0
  fi

  # 採用 PR 集合が空（すべての node が design として無視 / フィールド欠落 等）
  pclp_log "continue issue=#${issue_number} reason=no-linked-impl-pr"
  return 0
}

# ─── check_open_design_pr (idd-claude #191 / open design PR ガード) ───
#
# 与えられた Issue 番号に対応する head ブランチ `qwen/issue-<N>-design-*` の
# **OPEN な PR** が存在するかを検出し、Dispatcher が当該 Issue を **claim する前**
# に skip すべきかを判定する。
#
# 事故起点の整理（idd-claude #191）:
#   design フェーズの Issue が open な design PR を持っているのに保護ラベル
#   （`awaiting-design-review` / `blocked`）が外れると、watcher が当該 Issue を
#   再 pickup して design モードを再実行し、PjM が人間レビュー済みの design PR を
#   クローズして作り直す事故が起きる。check_existing_impl_pr は design PR を明示的に
#   ignore するため、open design PR の存在は再 dispatch を抑止しない。本関数は
#   ラベル保護とは独立した「最後の砦」ガードとして機能する（二重防御）。
#
# 入力:  $1 = issue_number（数値）
# 出力:  exit code で判定結果を返す
#        - 0 = pickup 続行 OK（open design PR なし）
#        - 1 = skip すべき（open design PR が存在 / API 失敗 / レート制限 / timeout）
# 副作用:
#        - 判定結果を pclp_log / pclp_warn で 1 行ログ出力
#        - `gh pr list --state open` を `timeout "$DRR_GH_TIMEOUT"` で 1 回呼ぶ
#
# 検出方式（linked 非依存）:
#   head ref で server-side 一次絞り込み → jq の strict prefix で同定。linked か否かに
#   依存しないため、PjM が `Refs #N` で design PR を作っていても検出できる。GitHub の
#   text search はトークン分解で他 Issue 用 design PR もヒットするため、最終一致は
#   issue 番号 fix の strict prefix `^qwen/issue-<N>-design-` で行う。
#
# Fail-safe: gh pr list 失敗 / timeout / レート制限 / jq parse 失敗は **すべて skip 扱い**
#   （exit 1）に倒す。検出系の不調を理由にレビュー済み design PR を破壊しない。
check_open_design_pr() {
  local issue_number="$1"

  # 入力検証: 空 / 非数値は呼び出し側のミス。fail-safe で skip + error ログ。
  if [[ ! "$issue_number" =~ ^[1-9][0-9]*$ ]]; then
    pclp_error "skip issue=#${issue_number:-<empty>} reason=invalid-issue-number-design-guard"
    return 1
  fi

  # head pattern を server-side クエリで一次絞り込み（in:head + 規約 prefix）。
  # noisy な候補取得に留め、最終一致判定は後段の jq の strict prefix で行う。
  local prs_json gh_rc
  prs_json=$(timeout "${DRR_GH_TIMEOUT:-${MERGE_QUEUE_GIT_TIMEOUT:-60}}" \
    gh pr list \
      --repo "$REPO" \
      --state open \
      --search "is:pr is:open qwen/issue-${issue_number}-design- in:head" \
      --json number,headRefName \
      --limit 20 2>&1) && gh_rc=0 || gh_rc=$?

  if [ "$gh_rc" -ne 0 ]; then
    if echo "$prs_json" | grep -qiE 'rate.?limit|RATE_LIMITED|HTTP 429|too many requests'; then
      pclp_warn "skip issue=#${issue_number} reason=design-pr-probe-rate-limited rc=${gh_rc}"
    else
      pclp_warn "skip issue=#${issue_number} reason=design-pr-probe-failed rc=${gh_rc}"
    fi
    return 1
  fi

  # head 名を issue 番号で strict 比較する（server-side の text search はトークン分解で
  # 他 Issue 用 PR もヒットしうるため）。head が `qwen/issue-${N}-design-<slug>` で
  # **厳密に** 始まる open PR のみを同定する。複数件マッチ時は PR 番号最大を採用。
  local strict_head_prefix="qwen/issue-${issue_number}-design-"
  local open_pr_number
  if ! open_pr_number=$(echo "$prs_json" | jq -r \
      --arg prefix "$strict_head_prefix" \
      '[(. // [])[]
        | select((.headRefName // "") | startswith($prefix))
        | .number
      ] | sort | last // ""' 2>/dev/null); then
    # jq parse 失敗も fail-safe で skip 側に倒す。
    pclp_warn "skip issue=#${issue_number} reason=design-pr-probe-jq-parse-error"
    return 1
  fi

  if [ -n "$open_pr_number" ]; then
    # open design PR が存在 → claim せず当該サイクルを skip
    pclp_log "skip issue=#${issue_number} pr=#${open_pr_number} reason=open-design-pr-exists"
    return 1
  fi

  # open design PR なし → 後続処理へ進む
  pclp_log "continue issue=#${issue_number} reason=no-open-design-pr"
  return 0
}

# ─── _parallel_validate_slots ───
#
# PARALLEL_SLOTS が正の整数として解釈できるかを検証する。
# - 0 / 負数 / 非数値 / 空文字 / 先頭ゼロ等の形式違反を拒否する
# - 不正なら ERROR ログを stderr に出力して return 1
# 戻り値: 0 = ok / 1 = invalid（呼び出し元 = 本体 Dispatcher でサイクル中断）
_parallel_validate_slots() {
  if [[ ! "$PARALLEL_SLOTS" =~ ^[1-9][0-9]*$ ]]; then
    dispatcher_error "PARALLEL_SLOTS は正の整数を指定してください: '$PARALLEL_SLOTS'"
    return 1
  fi
  return 0
}

# ─── Phase C: Slot Runner ───
#
# 1 Issue を 1 つの slot worktree で処理する Worker。Dispatcher から
# `( _slot_run_issue $n $issue_json ) &` の形でバックグラウンド fork される。
#
# 設計上の重要点:
#   - サブシェルで動くため、内部の `cd` / 環境変数変更は親に伝播しない
#   - 入口で _slot_acquire 済を前提（Dispatcher が取得済の lock fd を継承）
#   - claim（qwen-claimed ラベル付与）は Dispatcher 側で完了済
#   - 処理シーケンス:
#       1. slot 専用ログファイル open
#       2. _worktree_ensure → 失敗時 qwen-failed 化 + return
#       3. cd "$WT"
#       4. _worktree_reset → 失敗時 qwen-failed 化 + return
#       5. _hook_invoke → 失敗時 qwen-failed 化 + return
#       6. 既存 Issue 処理ロジック（Triage → mode 判定 → qwen 起動）を実行
#   - すべての qwen-failed 化は _slot_mark_failed パスに集約（新ラベル不可）

# slot worker 用ロガー（slot 番号 + Issue 番号を必ず prefix に含める）。
# サブシェル内で IDD_SLOT_NUMBER / NUMBER を読み取って prefix を組み立てる。
slot_log() {
  echo "[$(date '+%F %T')] slot-${IDD_SLOT_NUMBER:-?}: #${NUMBER:-?}: $*"
}
slot_warn() {
  echo "[$(date '+%F %T')] slot-${IDD_SLOT_NUMBER:-?}: #${NUMBER:-?}: WARN: $*" >&2
}
slot_error() {
  echo "[$(date '+%F %T')] slot-${IDD_SLOT_NUMBER:-?}: #${NUMBER:-?}: ERROR: $*" >&2
}

# claim 系ラベル（qwen-claimed / qwen-picked-up）を qwen-failed に置き換える
# 共通フロー（Worktree / Hook / その他サブシェル内エラー用）。run_impl_pipeline 内の
# mark_issue_failed と同じ操作を slot worker 文脈で再現する（mark_issue_failed は
# MODE / LOG 等を要求するため代用しない）。
#
# idd-claude #52: 両系統除去で post-Triage / pre-Triage どちらの失敗にも対応する。
# - pre-Triage 失敗時点では Issue は qwen-claimed のみ持つ
# - post-Triage（impl 着手後）失敗時点では Issue は qwen-picked-up のみ持つ
# - design ルートで Stage C 失敗等の想定外シーケンスでも残置を防ぐため両方除去する
# gh CLI は未付与ラベルの除去を no-op として扱うため安全（既存 || true で吸収）。
#
# 引数: $1 = stage 識別子, $2 = Issue コメントに追加する補足
_slot_mark_failed() {
  local stage="$1"
  local extra="$2"
  # run サマリ: 最終遷移を qwen-failed として記録。worktree / Hook / Triage 失敗等の
  # 早期終端からも呼ばれるが、_slot_run_issue 冒頭で rs_init 済（未移植時は
  # slot_worker_init の no-op shim / NFR: 変数代入のみで既存ラベル遷移に影響しない）。
  rs_set_result qwen-failed
  gh issue edit "$NUMBER" --repo "$REPO" \
    --remove-label "$LABEL_CLAIMED" --remove-label "$LABEL_PICKED" --add-label "$LABEL_FAILED" >/dev/null 2>&1 || true
  local hostname_val
  hostname_val=$(hostname)
  local body="⚠️ 自動開発が失敗しました（${hostname_val} / slot=${IDD_SLOT_NUMBER:-?} / 失敗 stage: ${stage}）。"
  if [ -n "$extra" ]; then
    body="${body}

${extra}"
  fi
  if [ -n "${LOG:-}" ]; then
    body="${body}

ログ: \`$LOG\`"
  fi
  body="${body}

問題を解決してから \`qwen-failed\` ラベルを外してください。"

  # idd-claude #65: 手動復旧手順を末尾に append。PR の有無が文脈で確定しないため
  # pr_present="unknown" を渡す（両ケース併記）。
  # Qwen 適応: build_recovery_hint は pr-iteration-exec.sh（M4-1 未移植）の提供関数のため
  # declare -F guard。不在時は hint を省略する（コメント本文の必須情報は上で完結済み）。
  if declare -F build_recovery_hint >/dev/null 2>&1; then
    body="${body}
$(build_recovery_hint "unknown")"
  fi
  gh issue comment "$NUMBER" --repo "$REPO" --body "$body" >/dev/null 2>&1 || true
}

# ─── impl-resume 保護ヘルパ群 (idd-claude #67) ───
#
# `IMPL_RESUME_PRESERVE_COMMITS=true` 配下で:
#   - `_resume_normalize_flag`            : env 値の strict 正規化（純粋関数）
#   - `_resume_detect_existing_branch`    : origin に branch があるかを ls-remote で判定
#   - `_resume_branch_init`               : impl-resume 用 branch 初期化の Strategy 分岐
#   - `_resume_push`                      : fast-forward 制約 push と non-ff 検出
#   - `_resume_mark_nonff_failed`         : non-ff 専用 qwen-failed 遷移ヘルパ
#
# `_slot_mark_failed` / `slot_log` / `slot_warn` を再利用するため、それらの定義より
# 後ろ、`_slot_run_issue` より前に配置する（forward reference を避ける）。

# env var の生値を厳密に "true" / "false" に正規化する純粋関数（副作用なし）。
# 引数:
#   $1 = mode（"preserve_default_off" | "tracking_default_on"）
#   $2 = 生 env 値（unset を許容 = 空文字として渡す）
# stdout: "true" または "false"
# 戻り値: 常に 0
#
# idd-claude #67 当時は受理値を完全一致 "true" / "false" のみとし、それ以外（空 / "True" /
# "1" / "yes" 等の typo）を安全側に倒す設計:
#   - preserve_default_off: "true" 完全一致のみ true、それ以外は false
#   - tracking_default_on : "false" 完全一致のみ false、それ以外（空文字含む）は true
# idd-claude #112 でデフォルトを反転し、Config ブロック上部の正規化ループで厳密 2 値に
# 整形した上で本関数に渡す（watcher-config.sh の正規化ループが idd-qwen でも同一）。
# 本関数の semantics 自体は変えない（pre-normalized 値をそのまま透過する表になっており、
# 後方互換性を維持する）。
_resume_normalize_flag() {
  local mode="$1"
  local raw="${2:-}"
  case "$mode" in
    preserve_default_off)
      if [ "$raw" = "true" ]; then
        echo "true"
      else
        echo "false"
      fi
      ;;
    tracking_default_on)
      if [ "$raw" = "false" ]; then
        echo "false"
      else
        echo "true"
      fi
      ;;
    *)
      # 不明な mode は安全側に倒して false を返す（呼び出し元の bug を表面化させる）
      echo "false"
      ;;
  esac
}

# 対象 branch が origin に存在するかを `git ls-remote --exit-code` で検出する。
# 引数: $1 = branch name（例: "qwen/issue-42-impl-..."）
# 戻り値:
#   0 = origin に存在
#   1 = 不在 / 検出失敗（ネットワーク失敗・タイムアウトを含めて呼び出し元では同等扱い）
# 副作用: なし（git ls-remote は read-only）
#
# PR の有無とは独立に branch 存在の真実値を取得する。`gh pr list` には依存しない
# （PR が close 済 / 未作成のケースで false negative を避ける）。失敗時は安全側に倒して
# fresh-init 経路に倒す。timeout 30 秒は既存 MERGE_QUEUE_GIT_TIMEOUT より短め
# （watcher 全体の cron 周期を圧迫しないため）。
_resume_detect_existing_branch() {
  local branch="$1"
  if [ -z "$branch" ]; then
    return 1
  fi
  # `git ls-remote --exit-code` は ref 不在で exit code 2 を返す。timeout は 30 秒。
  # ネットワーク失敗等の予期せぬ exit code はすべて「不在」として fail-safe。
  if timeout 30 git ls-remote --exit-code --heads origin "refs/heads/$branch" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

# `impl-resume` モードの branch 初期化を `IMPL_RESUME_PRESERVE_COMMITS` flag によって
# 2 戦略のいずれかにディスパッチする。既存の `git checkout -B "$BRANCH" "origin/$BASE_BRANCH"`
# + `git push -u origin "$BRANCH" --force-with-lease` シーケンスを内包する。
#
# 入力（環境変数経由）:
#   BRANCH                          : qwen/issue-N-impl-<slug> 形式
#   IMPL_RESUME_PRESERVE_COMMITS    : "true" / "false"（デフォルト "true"。
#                                     Config ブロック冒頭で厳密 2 値に正規化済み）
#   MODE                            : "impl-resume" 前提（呼び出し元で gate 済み）
# 戻り値:
#   0 = init 成功（HEAD = $BRANCH、push 済み）
#   非 0 = 失敗（呼び出し元で _slot_mark_failed 既に発射済み）
# 副作用:
#   - git checkout -B（local branch 作成）
#   - git push -u origin（fast-forward または force-with-lease。flag 値で分岐）
#   - SLOT_LOG / 標準出力にイベントログ追記
#   - 失敗時は _slot_mark_failed が gh issue edit + comment を発射
#   - 呼び出し後 RESUME_PRESERVE 変数を export（後段 prompt builder が参照 / M2-2 以降）
#
# 戦略:
#   PRESERVE=true（既定）+ branch 存在 → checkout -B BRANCH origin/BRANCH + fast-forward push
#   PRESERVE=true（既定）+ branch 不在 → checkout -B BRANCH origin/$BASE_BRANCH + fast-forward push
#   PRESERVE=false（明示 opt-out） → 本機能導入前と等価: checkout -B BRANCH origin/$BASE_BRANCH + force-with-lease push
#
# 注意: opt-in パスの fast-forward push と non-ff 検出ロジックは
# `_resume_push` / `_resume_mark_nonff_failed` 関数に切り出されている。
_resume_branch_init() {
  local preserve
  preserve=$(_resume_normalize_flag preserve_default_off "${IMPL_RESUME_PRESERVE_COMMITS:-}")
  export RESUME_PRESERVE="$preserve"

  if [ "$preserve" != "true" ]; then
    # ── 明示 opt-out パス (IMPL_RESUME_PRESERVE_COMMITS=false): 本機能導入前と等価 ──
    # worktree は detached HEAD で起動するため -B で新規 branch 作成
    # （local $BASE_BRANCH を持たない）
    if ! git checkout -B "$BRANCH" "origin/${BASE_BRANCH}"; then
      slot_warn "branch 作成に失敗: $BRANCH"
      _slot_mark_failed "branch-checkout" "ブランチ \`$BRANCH\` の作成に失敗しました。"
      return 1
    fi
    if ! git push -u origin "$BRANCH" --force-with-lease; then
      slot_warn "branch push に失敗: $BRANCH"
      _slot_mark_failed "branch-push" "ブランチ \`$BRANCH\` の push に失敗しました。"
      return 1
    fi
    slot_log "resume-mode=legacy-force-push branch=$BRANCH"
    return 0
  fi

  # ── デフォルト保護パス: PRESERVE=true ──
  # origin に branch が存在するか判定。存在すればそこから resume、不在なら
  # origin/$BASE_BRANCH 起点。
  local origin_sha=""
  if _resume_detect_existing_branch "$BRANCH"; then
    if ! git checkout -B "$BRANCH" "origin/$BRANCH"; then
      slot_warn "既存 branch resume に失敗: $BRANCH"
      _slot_mark_failed "branch-checkout" "既存 origin branch \`$BRANCH\` からの resume に失敗しました。"
      return 1
    fi
    origin_sha=$(git rev-parse --short=7 "origin/$BRANCH" 2>/dev/null || echo "unknown")
    slot_log "resume-mode=existing-branch branch=$BRANCH origin_sha=$origin_sha"
  else
    if ! git checkout -B "$BRANCH" "origin/${BASE_BRANCH}"; then
      slot_warn "branch 作成に失敗: $BRANCH"
      _slot_mark_failed "branch-checkout" "ブランチ \`$BRANCH\` の作成に失敗しました。"
      return 1
    fi
    slot_log "resume-mode=fresh-from-base branch=$BRANCH base=$BASE_BRANCH"
  fi

  # デフォルト保護パスの push は fast-forward 制約付き（_resume_push に委譲）。
  # _resume_push が non-ff を検出した場合は内部で qwen-failed 付与済み。
  if ! _resume_push "$BRANCH"; then
    return 1
  fi
  return 0
}

# fast-forward 制約付き push を実行し、stderr から非 fast-forward 検出時は
# 専用 stage `branch-nonff` で qwen-failed に遷移する。
# 引数: $1 = branch
# 戻り値:
#   0 = push 成功
#   1 = non-ff reject または push 失敗（qwen-failed 付与済み）
# 副作用:
#   - git push -u origin <branch>（force 系オプションを一切付けない）
#   - non-ff 検出時 / 失敗時は _slot_mark_failed が gh issue edit + comment 発射
#
# 失敗してもリトライしない / reset / rebase / merge を行わない。
# stderr 解析で "non-fast-forward" / "rejected.*non-fast" / "Updates were rejected"
# パターンを ERE で判定。non-ff 以外の push 失敗（ネットワーク等）は既存 branch-push
# 失敗パスに合流させる。
_resume_push() {
  local branch="$1"
  local stderr_tmp
  stderr_tmp=$(mktemp -t resume-push-XXXXXX.err 2>/dev/null || echo "")

  local rc=0
  if [ -n "$stderr_tmp" ]; then
    git push -u origin "$branch" 2>"$stderr_tmp" || rc=$?
  else
    # mktemp 失敗時のフォールバック（stderr 捕捉できないが push は試みる）
    git push -u origin "$branch" || rc=$?
  fi

  if [ "$rc" -eq 0 ]; then
    if [ -n "$stderr_tmp" ]; then
      rm -f "$stderr_tmp" 2>/dev/null || true
    fi
    return 0
  fi

  # 失敗。stderr の内容で non-ff か否かを判別
  local stderr_content=""
  if [ -n "$stderr_tmp" ] && [ -f "$stderr_tmp" ]; then
    stderr_content=$(cat "$stderr_tmp" 2>/dev/null || true)
  fi

  local stderr_tail=""
  if [ -n "$stderr_content" ]; then
    # コメント本文に過剰な行を入れないよう末尾 1500 文字程度に制限
    stderr_tail=$(echo "$stderr_content" | tail -c 1500)
  fi

  # POSIX ERE で non-fast-forward / rejected パターンを検出
  if echo "$stderr_content" | grep -Eq '(non-fast-forward|rejected.*non-fast|Updates were rejected because the (tip|remote))'; then
    slot_warn "non-ff push detected; aborting (branch=$branch)"
    slot_log "resume-failure=non-ff issue=#${NUMBER:-?} branch=$branch"
    _resume_mark_nonff_failed "$branch" "$stderr_tail"
  else
    # non-ff 以外の push 失敗（ネットワーク等）。既存 branch-push 失敗パスに合流。
    slot_warn "push に失敗（non-ff ではない）: $branch"
    slot_log "resume-failure=push-error issue=#${NUMBER:-?} branch=$branch"
    local body="ブランチ \`$branch\` の push に失敗しました（fast-forward 制約付き push）。"
    if [ -n "$stderr_tail" ]; then
      body="$body

\`\`\`
$stderr_tail
\`\`\`"
    fi
    _slot_mark_failed "branch-push" "$body"
  fi

  if [ -n "$stderr_tmp" ]; then
    rm -f "$stderr_tmp" 2>/dev/null || true
  fi
  return 1
}

# non-ff 専用の `qwen-failed` 遷移ヘルパ。
# 既存 `_slot_mark_failed` の薄い wrapper として、Issue コメントに「force-push 抑制で
# 停止した」旨と人間操作手順を記載する。
# 引数:
#   $1 = branch
#   $2 = stderr の tail（任意。診断情報として Issue コメントに含める）
# 戻り値: 常に 0
#
# 運用者がログ単独で原因と Issue 番号を特定できる粒度で記録。
# 既存 stage 識別子セット（branch-checkout / branch-push 等）に branch-nonff を追加。
_resume_mark_nonff_failed() {
  local branch="$1"
  local stderr_tail="${2:-}"
  local body="自動 force-push を抑制したため停止しました（impl-resume 保護機能）。

- 対象 branch: \`$branch\`
- 対象 Issue : #${NUMBER:-?}
- 検出理由 : non-fast-forward push（既存 origin branch に対し remote がローカル HEAD の祖先ではない）

### 次の手順

1. ローカルで \`git fetch origin\` 後、当該 branch の差分を確認
2. 必要なら手動で merge / rebase / cherry-pick で衝突解消
3. 解消できたら本 Issue から \`qwen-failed\` ラベルを除去すると次サイクルで再 pickup されます

> 注意: 本機能は \`IMPL_RESUME_PRESERVE_COMMITS=true\` でのみ動作します。
> 強制 fresh が必要なら \`IMPL_RESUME_PRESERVE_COMMITS=false\` に戻すか、
> \`git push origin :$branch\` で origin branch を削除してから再 pickup してください。"

  if [ -n "$stderr_tail" ]; then
    body="$body

### git stderr (tail)

\`\`\`
$stderr_tail
\`\`\`"
  fi

  _slot_mark_failed "branch-nonff" "$body"
  return 0
}

# ─── スラグ正規化と Stage Checkpoint Resume スラグ照合ガード (idd-claude #114) ───
#
# fork / mirror clone で Issue 番号が衝突したとき、無関係な過去 Issue の
# `docs/specs/<N>-*/` や `qwen/issue-<N>-impl-*` ブランチを誤って resume しないよう、
# Issue タイトル由来の expected-slug と既存成果物の found-slug を照合する。
#
# 共通関数:
#   - `_normalize_slug`                       : Issue タイトル → 正規化済みスラグ
#   - `_stage_checkpoint_assert_slug_match`   : spec dir 検出時のスラグ照合
#   - `_resume_branch_assert_slug_match`      : origin impl ブランチ resume 時の照合
#
# いずれも mismatch 検出時は `qwen-claimed` を取り除き `needs-decisions` を付与し、
# Issue コメントを 1 件投稿してから非 0 を返す（呼び出し元は skip して次 Issue へ進む）。

# Issue タイトルを「lowercase 化 / `a-z0-9` 以外をハイフン 1 個へ縮約 /
# 先頭 40 文字へ切り詰め / 末尾ハイフン除去」の順で正規化する純粋関数。
# 引数: $1 = タイトル（または任意の文字列）
# stdout: 正規化済みスラグ。空入力なら空文字。
# 戻り値: 常に 0
#
# 既存 spec dir 不在パスでの SLUG 導出と同じ規則を共通化する。
# 既存挙動と等価: `echo "$TITLE" | tr '[:upper:]' '[:lower:]' \
#                  | sed -E 's/[^a-z0-9]+/-/g' | cut -c1-40 | sed -E 's/-+$//'`
_normalize_slug() {
  local raw="${1:-}"
  if [ -z "$raw" ]; then
    echo ""
    return 0
  fi
  local res
  res=$(echo "$raw" | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9]+/-/g' | cut -c1-40 | sed -E 's/-+$//')
  if [ -z "$res" ]; then
    echo "issue"
  else
    echo "$res"
  fi
}

# スラグ不一致を検出したとき、`qwen-claimed` を除去して `needs-decisions` を付与し、
# Issue コメントを 1 件投稿する共通エスカレーション。
# 引数:
#   $1 = 種別ラベル（"spec-dir" | "resume-branch"）
#   $2 = expected-slug
#   $3 = found-slug
#   $4 = 検出された対象（spec dir path or branch name）
# 戻り値: 常に 0
# 副作用:
#   - gh issue edit / gh issue comment（失敗時は || true で吸収。skip 経路を阻まない）
#   - slot_log にイベント記録
_slug_mismatch_escalate() {
  local kind="$1"
  local expected="$2"
  local found="$3"
  local target="$4"

  local body
  body="🛑 自動処理を中止しました（スラグ照合不一致）。

- 種別: ${kind}
- 対象 Issue: #${NUMBER:-?}
- expected-slug（Issue タイトル由来）: \`${expected}\`
- found-slug（既存成果物由来）: \`${found}\`
- 検出対象: \`${target}\`

fork / mirror clone 由来の Issue 番号衝突により、無関係な過去 Issue の
\`docs/specs/<N>-*/\` または \`qwen/issue-<N>-impl-*\` ブランチを誤って resume
する事故を避けるため、当該 Issue の Stage Checkpoint Resume を中止しました。

### 次の手順

1. 検出対象 \`${target}\` が本 Issue (#${NUMBER:-?}) の成果物か確認してください
2. 無関係なら退避（rename / 削除）、対象なら手動で命名を揃えてください
3. 確認後、本 Issue から \`needs-decisions\` ラベルを外してください（次サイクルで再 pickup）"

  gh issue edit "$NUMBER" --repo "$REPO" \
    --remove-label "$LABEL_CLAIMED" \
    --add-label "$LABEL_NEEDS_DECISIONS" >/dev/null 2>&1 || true
  gh issue comment "$NUMBER" --repo "$REPO" --body "$body" >/dev/null 2>&1 || true
  slot_log "slug-mismatch escalated: kind=$kind issue=#${NUMBER:-?} expected=$expected found=$found target=$target"
  return 0
}

# `docs/specs/<N>-*/` 検出時のスラグ照合。
# 引数:
#   $1 = expected_slug（_normalize_slug の結果）
#   $2 = 検出された spec dir のパス（basename を見て slug を抽出）
# 戻り値:
#   0 = match（呼び出し元は従来どおり resume を継続）
#   1 = mismatch（呼び出し元はその Issue を skip する。escalate 済）
# 副作用:
#   - LOG に `stage-checkpoint: slug-match|slug-mismatch ...` を 1 行記録
#   - mismatch 時は `_slug_mismatch_escalate` が gh issue edit + comment を発射
_stage_checkpoint_assert_slug_match() {
  local expected="$1"
  local spec_dir="$2"
  local base found
  base=$(basename "$spec_dir")
  # `<N>-` プレフィックスを剥がして found-slug を取り出す。NUMBER が空のときは
  # 異常系の安全側挙動に従い mismatch 扱いに倒す。
  if [ -z "${NUMBER:-}" ]; then
    found=""
  else
    found="${base#"${NUMBER}-"}"
    # `<N>-` で始まらなかった場合は basename 全体を found とみなす（防御的）
    if [ "$found" = "$base" ]; then
      found=""
    fi
  fi

  if [ -n "$expected" ] && [ "$expected" = "$found" ]; then
    echo "stage-checkpoint: slug-match issue=#${NUMBER:-?} expected=${expected} found=${found}" | tee -a "$LOG"
    return 0
  fi

  echo "stage-checkpoint: slug-mismatch issue=#${NUMBER:-?} expected=${expected} found=${found}" | tee -a "$LOG"
  _slug_mismatch_escalate "spec-dir" "$expected" "$found" "$spec_dir"
  return 1
}

# spec-dir 経路の slug guard を発火させる前に「resumable state が実在するか」を判定する
# read-only ヘルパ（idd-claude #383）。fork/mirror 番号衝突誤 resume 防止は resumable state
# が実在する Issue では従来どおり発火し、resumable state が一切不在の fresh issue に
# ついては slug guard を skip して Stage A を新規実装として継続させる。
#
# resumable state の定義（OR 条件 / 4 観点いずれか 1 つでも真なら実在）:
#   (a) `stage_checkpoint_find_impl_pr` が OPEN または MERGED 状態の impl PR を 1 件以上検出
#   (b) origin 上に `refs/heads/qwen/issue-<N>-impl-*` 形式の branch が 1 本以上存在
#   (c) 検出対象 spec dir 配下で `impl-notes.md` が branch HEAD 上で tracked
#   (d) 検出対象 spec dir 配下で `review-notes.md` が branch HEAD 上で tracked
#
# 引数:
#   $1 = 検出対象の spec dir 絶対パス（`$WT/docs/specs/<N>-<slug>` 形式）
# 戻り値:
#   0 = resumable state 実在（呼び出し元は従来どおり slug guard を発火）
#   1 = resumable state 不在（呼び出し元は slug guard を skip して Stage A 継続）
#   2 = 判定失敗（gh API エラー・git エラー等。safe-side により呼び出し元は
#       0 と同等に扱い slug guard を発火させる）
# 副作用:
#   - LOG に `stage-checkpoint:` prefix で 1 行の判定結果ログを出力
#   - 検出失敗時は `stage-checkpoint: WARN` 形式で観測失敗の事実を 1 行出力
#
# `BRANCH` 変数はこの時点では未確定なので、(b) の branch 判定は
# `_resume_branch_assert_slug_match` と同様に slug 不問の prefix マッチ
# （`refs/heads/qwen/issue-<N>-impl-*`）で行う。
#
# Qwen 適応: (a) の `stage_checkpoint_find_impl_pr` は stage-checkpoint.sh（M2-4 未移植）の
# 提供関数のため declare -F guard。不在時は「観測失敗」と同じ safe-side（detection_failed）に
# 倒し、最終 return 2 → 呼び出し元は slug guard 発火側に進む（誤 skip を作らない）。
_stage_checkpoint_has_resumable_state() {
  local spec_dir="$1"
  local issue_num="${NUMBER:-}"

  # 入力検証: Issue 番号が numeric でない場合は判定不能 → safe-side（実在扱い）
  case "$issue_num" in
    ''|*[!0-9]*)
      echo "stage-checkpoint: WARN resumable-state-detection issue=#${issue_num:-?} reason=invalid-issue-number" >&2
      return 2
      ;;
  esac

  local detection_failed="false"

  # (a) 既存 impl PR を gh から観測。stage_checkpoint_find_impl_pr の戻り値:
  #     0 = OPEN/MERGED の impl PR あり / 1 = なし / 2 = gh API エラー
  local pr_info pr_rc=0
  if declare -F stage_checkpoint_find_impl_pr >/dev/null 2>&1; then
    pr_info=$(stage_checkpoint_find_impl_pr 2>/dev/null) || pr_rc=$?
    case "$pr_rc" in
      0)
        echo "stage-checkpoint: resumable-state-found issue=#${issue_num} observation=impl-pr detail=${pr_info}" | tee -a "$LOG"
        return 0
        ;;
      1)
        : # 不在。後続観点へ
        ;;
      *)
        echo "stage-checkpoint: WARN resumable-state-detection issue=#${issue_num} observation=impl-pr reason=gh-api-failure rc=${pr_rc}" >&2
        detection_failed="true"
        ;;
    esac
  else
    # stage-checkpoint.sh 未移植（M2-4）: impl PR 観測は不能。観測失敗と同じ safe-side に
    # 倒す（後続 Issue の merge で自動的に実観測へ切り替わる）。
    echo "stage-checkpoint: WARN resumable-state-detection issue=#${issue_num} observation=impl-pr reason=module-not-ported" >&2
    detection_failed="true"
  fi

  # (b) origin 上に `qwen/issue-<N>-impl-*` ブランチが 1 本でも存在するか。
  # `_resume_branch_assert_slug_match` と同じ prefix マッチを使う（slug 不問）。
  local prefix="qwen/issue-${issue_num}-impl-"
  local remote_refs ls_rc=0
  remote_refs=$(timeout 30 git ls-remote --heads origin -- "refs/heads/${prefix}*" 2>/dev/null) || ls_rc=$?
  if [ "$ls_rc" -eq 0 ]; then
    if [ -n "$remote_refs" ]; then
      echo "stage-checkpoint: resumable-state-found issue=#${issue_num} observation=impl-branch detail=${prefix}*" | tee -a "$LOG"
      return 0
    fi
  else
    echo "stage-checkpoint: WARN resumable-state-detection issue=#${issue_num} observation=impl-branch reason=ls-remote-failure rc=${ls_rc}" >&2
    detection_failed="true"
  fi

  # (c) / (d) 検出対象 spec dir 配下の impl-notes.md / review-notes.md を branch HEAD 上で
  # tracked 判定する。worktree の HEAD は base ブランチ（spec-dir 検出時点）なので、
  # umbrella spec が main に merge 済みでも impl-notes.md / review-notes.md は通常
  # impl PR ブランチ側にのみ存在するため、ここで tracked = resumable state ありとみなす。
  #
  # REPO_DIR は worktree path に上書き済（呼び出し元 _slot_run_issue が REPO_DIR=$WT に
  # 設定する）ため、`git -C "$REPO_DIR"` と spec_dir は同一 worktree を指す。
  local rel
  rel="docs/specs/$(basename "$spec_dir")"

  local impl_tracked review_tracked
  if impl_tracked=$(git -C "$REPO_DIR" ls-tree --name-only HEAD -- "$rel/impl-notes.md" 2>/dev/null); then
    if [ -n "$impl_tracked" ]; then
      echo "stage-checkpoint: resumable-state-found issue=#${issue_num} observation=impl-notes detail=${rel}/impl-notes.md" | tee -a "$LOG"
      return 0
    fi
  else
    echo "stage-checkpoint: WARN resumable-state-detection issue=#${issue_num} observation=impl-notes reason=git-ls-tree-failure" >&2
    detection_failed="true"
  fi

  if review_tracked=$(git -C "$REPO_DIR" ls-tree --name-only HEAD -- "$rel/review-notes.md" 2>/dev/null); then
    if [ -n "$review_tracked" ]; then
      echo "stage-checkpoint: resumable-state-found issue=#${issue_num} observation=review-notes detail=${rel}/review-notes.md" | tee -a "$LOG"
      return 0
    fi
  else
    echo "stage-checkpoint: WARN resumable-state-detection issue=#${issue_num} observation=review-notes reason=git-ls-tree-failure" >&2
    detection_failed="true"
  fi

  # 全 4 観点で「不在」または「観測失敗」。安全側挙動として、観測失敗が 1 件でも
  # あれば 2（実在不明）を返し、呼び出し元は slug guard 発火経路に倒す。
  if [ "$detection_failed" = "true" ]; then
    return 2
  fi

  # 全 4 観点が確定的に「不在」だった場合のみ slug guard を skip する。
  return 1
}

# origin の `qwen/issue-<N>-impl-*` ブランチを resume 候補として検出した際に
# 行うスラグ照合。origin の全 impl-* ブランチを ls-remote で列挙し、expected-slug と
# 一致するブランチが 1 つでも見つかれば match、見つからずかつ何らかの impl-* ブランチが
# 存在すれば mismatch として escalate する。
# 引数:
#   $1 = expected_slug
# 戻り値:
#   0 = match もしくは候補ブランチ自体が origin に存在しない（resume 対象外）
#   1 = mismatch（呼び出し元は impl-resume を中止して非 0 を返す）
# 副作用:
#   - LOG に `resume-branch: slug-match|slug-mismatch ...` を 1 行記録
#   - mismatch 時は `_slug_mismatch_escalate` が gh issue edit + comment を発射
#
# 失敗時の安全側挙動: ls-remote 自体が失敗（ネットワーク不調・タイムアウト）
# したときは「候補なし」として呼び出し元へ 0 を返す。後続の `_resume_detect_existing_branch`
# も同様にネットワーク失敗を不在扱いするため整合する。
_resume_branch_assert_slug_match() {
  local expected="$1"
  if [ -z "${NUMBER:-}" ]; then
    # 異常系。expected が決まらない場合は match 扱いで呼び出し元へ委ねる
    return 0
  fi

  local prefix="qwen/issue-${NUMBER}-impl-"
  local remote_refs
  if ! remote_refs=$(timeout 30 git ls-remote --heads origin "refs/heads/${prefix}*" 2>/dev/null); then
    # ネットワーク失敗等は不在扱い（既存 _resume_detect_existing_branch と同じ姿勢）
    return 0
  fi
  if [ -z "$remote_refs" ]; then
    return 0
  fi

  local found_slug match_found="false"
  local first_found=""
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    # 形式: "<sha>\trefs/heads/qwen/issue-<N>-impl-<slug>"
    local ref="${line##*$'\t'}"
    local branch="${ref#refs/heads/}"
    found_slug="${branch#"${prefix}"}"
    if [ -z "$first_found" ]; then
      first_found="$found_slug"
    fi
    if [ "$found_slug" = "$expected" ]; then
      match_found="true"
      break
    fi
  done <<< "$remote_refs"

  if [ "$match_found" = "true" ]; then
    echo "resume-branch: slug-match issue=#${NUMBER:-?} expected=${expected} found=${expected}" | tee -a "$LOG"
    return 0
  fi

  echo "resume-branch: slug-mismatch issue=#${NUMBER:-?} expected=${expected} found=${first_found}" | tee -a "$LOG"
  _slug_mismatch_escalate "resume-branch" "$expected" "$first_found" "${prefix}${first_found}"
  return 1
}

# ─── publish_qwen_review_status <round> ─────────────────────────────────────
#
# Qwen Reviewer ステージ完了直後（review-notes.md commit / push 済み）に呼ばれ、
# 当該 PR の head sha に対して `qwen-review` 安定 context 名で commit status を
# publish する（idd-claude #349 の publish_claude_review_status を命名置換表に従い
# リネーム移植。呼び出し元は impl-pipeline.sh / M2-3 移植予定）。
#
# 入力: $1 = round（観測ログ用。1 / 2 / 3 のいずれか）
# 戻り値: 0 = 成功 or gate OFF（no-op）/ 1 = best-effort 失敗（呼び出し側はパイプライン継続）
# 副作用: gh api -X POST /repos/.../statuses/<sha>（gate ON 時のみ）+ LOG
#
# 入口で `pr_status_check_enabled` を呼んで AND 二重 opt-in を確認するため、gate OFF
# 状態（既定）では外部副作用ゼロで return する。
#
# Qwen 適応: `pr_status_check_enabled` / `pr_publish_qwen_status` は
# pr-reviewer-publish.sh（M4-2 未移植）の提供関数のため declare -F guard。未移植時は
# gate OFF 相当の no-op（return 0）に倒す（後続 Issue の merge で自動有効化）。
#
# 設計判断:
#   - PR 番号と head sha は `gh pr list --head "$BRANCH" --state all` で 1 回引く
#     （review-notes.md commit / push 後の最新 head が返る）。
#   - `parse_review_result` で result を抽出。rc=0（approve / reject）以外（rc=2 装飾起因
#     parse 失敗 / rc=3 ファイル不在）は **publish しない**。
#   - target_url は review-notes.md の GitHub blob URL（HEAD sha 指定）に倒す。
#     blob URL が組み立てられない場合は PR の HTML URL に fallback。
#   - gate OFF / parse 失敗 / publish 失敗いずれもパイプラインを止めない。
publish_qwen_review_status() {
  local round="${1:-?}"
  # M4-2 未移植 guard: publish 基盤（pr-reviewer-publish.sh）不在なら gate OFF 相当の no-op。
  if ! declare -F pr_status_check_enabled >/dev/null 2>&1; then
    return 0
  fi
  # AND 二重 opt-in 早期判定（gh / git 呼び出しを skip するため）
  if ! pr_status_check_enabled; then
    # pr_publish_commit_status と整合する suppression ログを cycle あたり 1 行に制限。
    # FULL_AUTO_ENABLED OFF 起因は既存ログに委ね、本関数では本 gate OFF のみ記録。
    if [ "${PR_REVIEWER_STATUS_CHECK_ENABLED:-false}" != "true" ] \
        && [ "${PR_STATUS_GATE_SUPPRESS_LOGGED:-0}" != "1" ]; then
      pr_log "qwen-review status publish suppressed by PR_REVIEWER_STATUS_CHECK_ENABLED gate (round=${round} no-op)"
      PR_STATUS_GATE_SUPPRESS_LOGGED=1
    fi
    return 0
  fi

  local notes_path="${REPO_DIR}/${SPEC_DIR_REL}/review-notes.md"
  if [ ! -f "$notes_path" ]; then
    pr_warn "qwen-review status publish: review-notes.md not found at '${notes_path}' (round=${round} issue=#${NUMBER:-?})"
    return 1
  fi

  # parse 失敗時は publish せず WARN
  local parsed parse_rc=0
  parsed=$(parse_review_result "$notes_path") || parse_rc=$?
  if [ "$parse_rc" -ne 0 ] || [ -z "$parsed" ]; then
    pr_warn "qwen-review status publish: parse_review_result 失敗 rc=${parse_rc} (round=${round} issue=#${NUMBER:-?})"
    return 1
  fi
  local result
  result=$(echo "$parsed" | cut -f1)
  case "$result" in
    approve|reject) ;;
    *)
      pr_warn "qwen-review status publish: 不正な RESULT '${result}' (round=${round} issue=#${NUMBER:-?})"
      return 1
      ;;
  esac

  # PR 番号 / head sha を取得（BRANCH 経由）
  local pr_json pr_number sha pr_url
  if ! pr_json=$(timeout "${PR_REVIEWER_GIT_TIMEOUT:-120}" \
      gh pr list --repo "$REPO" --head "$BRANCH" --state all \
        --json number,headRefOid,url --limit 1 2>/dev/null); then
    pr_warn "qwen-review status publish: gh pr list 失敗 (branch=${BRANCH} issue=#${NUMBER:-?})"
    return 1
  fi
  pr_number=$(echo "$pr_json" | jq -r '.[0].number // empty' 2>/dev/null || echo "")
  sha=$(echo "$pr_json" | jq -r '.[0].headRefOid // empty' 2>/dev/null || echo "")
  pr_url=$(echo "$pr_json" | jq -r '.[0].url // empty' 2>/dev/null || echo "")

  if [ -z "$pr_number" ] || [ -z "$sha" ]; then
    pr_warn "qwen-review status publish: PR not found for branch=${BRANCH} (issue=#${NUMBER:-?})"
    return 1
  fi

  # target_url は review-notes.md の blob URL（HEAD sha 指定）に倒す。
  # blob URL は `https://github.com/<owner>/<repo>/blob/<sha>/<path>` 形式。
  local target_url=""
  if [ -n "$sha" ] && [ -n "$SPEC_DIR_REL" ]; then
    target_url="https://github.com/${REPO}/blob/${sha}/${SPEC_DIR_REL}/review-notes.md"
  elif [ -n "$pr_url" ]; then
    target_url="$pr_url"
  fi

  # publish（実 API 呼び出しは pr-reviewer-publish.sh 側 / M4-2 未移植時は WARN のみ）
  if ! declare -F pr_publish_qwen_status >/dev/null 2>&1; then
    pr_warn "qwen-review status publish: pr_publish_qwen_status 未移植のため skip (round=${round} pr=#${pr_number} / M4-2 で有効化)"
    return 1
  fi
  local pub_rc=0
  pr_publish_qwen_status "$pr_number" "$sha" "$result" "$target_url" || pub_rc=$?
  if [ "$pub_rc" -ne 0 ] && [ "$pub_rc" -ne 1 ]; then
    # rc=1 は gate OFF（既に上で弾いているはずだが念のため）。それ以外は WARN を残す。
    pr_warn "qwen-review status publish: pr_publish_qwen_status rc=${pub_rc} (round=${round} pr=#${pr_number} sha=${sha} issue=#${NUMBER:-?})"
    return 1
  fi
  return 0
}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Qwen 適応: Triage --json-schema 構造化出力 + 多段フォールバック（Issue #42）
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Triage 判定 JSON の組み込み JSON Schema を stdout に出力する純粋関数。
# triage-prompt.tmpl の「出力形式」節と 1:1 対応（status / needs_architect /
# architect_reason / rationale / decisions[] / edit_paths）。
# 運用者は `TRIAGE_JSON_SCHEMA_FILE`（ファイルパス）で丸ごと差し替え可能
# （消費側は _triage_attempt。優先順: FILE > 組み込み）。
# 戻り値: 常に 0
_triage_json_schema() {
  cat <<'IDD_TRIAGE_SCHEMA'
{
  "type": "object",
  "required": ["status", "needs_architect", "architect_reason", "rationale", "decisions", "edit_paths"],
  "properties": {
    "status": { "type": "string", "enum": ["ready", "needs-decisions"] },
    "needs_architect": { "type": "boolean" },
    "architect_reason": { "type": "string" },
    "rationale": { "type": "string" },
    "decisions": {
      "type": "array",
      "items": {
        "type": "object",
        "required": ["topic", "question", "options", "impact", "recommendation", "classification"],
        "properties": {
          "topic": { "type": "string" },
          "question": { "type": "string" },
          "options": { "type": "array", "items": { "type": "string" } },
          "impact": { "type": "string" },
          "recommendation": { "type": "string" },
          "classification": { "type": "string", "enum": ["safe", "human-only"] }
        }
      }
    },
    "edit_paths": { "type": "array", "items": { "type": "string" } }
  }
}
IDD_TRIAGE_SCHEMA
  return 0
}

# Triage JSON のローカル schema 検証（jq 構造チェック / CLI 非依存）。
# `--json-schema` は CLI 側の出力強制であり、file 経路（エージェント heredoc 書き込み）や
# schema フラグ未対応環境では強制が効かないため、消費前に必ず本関数で最小構造を検証する:
#   - JSON object であること
#   - .status が "ready" / "needs-decisions" のいずれか
#   - .needs_architect が boolean（Claude 版 `jq -r '.needs_architect // false'` の寛容性を
#     踏襲し、文字列 "true"/"false" も許容）
#   - .decisions が array
# 引数: $1 = 検証対象 JSON ファイルパス
# 戻り値: 0 = 検証 pass / 1 = fail（不在 / 空 / 非 JSON / 構造違反）
_triage_validate_json() {
  local file="${1:-}"
  if [ -z "$file" ] || [ ! -s "$file" ]; then
    return 1
  fi
  jq -e '
    (type == "object")
    and (.status == "ready" or .status == "needs-decisions")
    and (((.needs_architect | type) == "boolean")
         or .needs_architect == "true" or .needs_architect == "false")
    and ((.decisions | type) == "array")
  ' "$file" >/dev/null 2>&1
}

# stream-json（NDJSON）ログの最終応答テキストから Triage JSON を抽出する純粋ヘルパ。
# `--json-schema` 強制時は最終応答そのものが schema 準拠 JSON になる想定だが、
# コードフェンス（```json ... ```）や前後プローズの混入にも耐性を持たせる:
#   1. 全文をそのまま jq パース（object なら採用）
#   2. 失敗時は最初の `{` から最後の `}` までを切り出して再パース
# 引数: $1 = NDJSON ログファイルパス, $2 = 開始オフセット行数（省略時 0）
# stdout: compact JSON（成功時のみ）
# 戻り値: 0 = 抽出成功 / 1 = 失敗（result テキスト空 / JSON 非検出）
_triage_extract_from_stream() {
  local logfile="${1:-}"
  local offset="${2:-0}"
  if [ -z "$logfile" ] || [ ! -f "$logfile" ]; then
    return 1
  fi
  local text
  text="$(qwen_stream_result_text "$logfile" "$offset")"
  if [ -z "$text" ]; then
    return 1
  fi

  local candidate
  if candidate=$(printf '%s' "$text" | jq -c 'select(type == "object")' 2>/dev/null) \
      && [ -n "$candidate" ]; then
    printf '%s' "$candidate"
    return 0
  fi

  # コードフェンス / 前後プローズ混在への耐性: 最初の `{` から最後の `}` までを切り出す。
  local rest="${text#*\{}"
  if [ "$rest" = "$text" ]; then
    return 1
  fi
  local body="{${rest}"
  local trimmed="${body%\}*}"
  if [ "$trimmed" = "$body" ]; then
    return 1
  fi
  candidate="${trimmed}}"
  if candidate=$(printf '%s' "$candidate" | jq -c 'select(type == "object")' 2>/dev/null) \
      && [ -n "$candidate" ]; then
    printf '%s' "$candidate"
    return 0
  fi
  return 1
}

# Triage 実行後の判定 JSON を確定させる（file 経路 → stream 経路の順）。
#   経路 1（Claude parity 温存）: エージェントが heredoc で書いた {{FILE}} を schema 検証
#   経路 2（Qwen 適応）: stream-json 最終応答から抽出した JSON を schema 検証して
#                        {{FILE}} に書き出す（--json-schema 構造化出力の受け皿）
# 引数: $1 = TRIAGE_FILE パス, $2 = NDJSON ログパス, $3 = 開始オフセット行数
# 戻り値: 0 = TRIAGE_FILE に検証済み JSON が確定 / 1 = 両経路とも失敗
# 副作用: 経路 2 成功時に TRIAGE_FILE を作成（上書き）。slot_log / slot_warn 各 1 行。
_triage_ingest_result() {
  local triage_file="$1"
  local logfile="$2"
  local offset="${3:-0}"

  # 経路 1: エージェント書き込みファイル（Claude 版パースロジックの温存）
  if [ -f "$triage_file" ]; then
    if _triage_validate_json "$triage_file"; then
      slot_log "Triage JSON 確定: file 経路（schema 検証 pass）"
      return 0
    fi
    slot_warn "Triage JSON file 経路が schema 検証に失敗 → stream 経路へフォールバック"
  fi

  # 経路 2: stream-json 最終応答からの抽出（--json-schema 構造化出力）
  local extracted
  if extracted=$(_triage_extract_from_stream "$logfile" "$offset"); then
    local tmp_json
    tmp_json="$(mktemp -t triage-ingest-XXXXXX.json 2>/dev/null || echo "")"
    if [ -n "$tmp_json" ]; then
      printf '%s\n' "$extracted" > "$tmp_json"
      if _triage_validate_json "$tmp_json"; then
        if mv -f "$tmp_json" "$triage_file" 2>/dev/null; then
          slot_log "Triage JSON 確定: stream 経路（最終応答から抽出 / schema 検証 pass）"
          return 0
        fi
        rm -f "$tmp_json" 2>/dev/null || true
      else
        rm -f "$tmp_json" 2>/dev/null || true
        slot_warn "Triage stream 経路の抽出 JSON も schema 検証に失敗"
      fi
    fi
  fi
  return 1
}

# qwen_run_stage_quota_aware 1 回分の Triage 実行 + 判定 JSON ingest。
# 引数:
#   $1 = kind（"schema" = --json-schema 付与 / "plain" = Claude parity の素実行）
#   $2 = Triage プロンプト全文
#   $3 = TRIAGE_FILE パス
# 使用グローバル: LOG / REPO / REPO_SLUG / NUMBER / TRIAGE_MODEL / TRIAGE_MAX_TURNS /
#                 TRIAGE_WALL_TIME / TRIAGE_BARE / TRIAGE_JSON_SCHEMA_FILE / CLAUDE_HOOK_ARGS（任意）
# 戻り値: 0 = JSON 確定 / 1 = qwen 実行が非 0 終了 / 2 = 実行成功だが JSON 取得失敗 /
#         99 = quota 超過（M6-2 配線済み / qa_handle_quota_exceeded で needs-quota-wait 遷移後に伝播）
# 副作用: qwen_run_stage_quota_aware 経由の qwen 起動（stream は $LOG に tee 追記。stdout は
#         /dev/null に落として cron mail / SLOT_LOG への stream 洪水を防ぐ =
#         Claude 版 `>> "$LOG" 2>&1` と等価な観測面）。quota 検出時は needs-quota-wait 遷移。
_triage_attempt() {
  local kind="$1"
  local prompt="$2"
  local triage_file="$3"

  local -a extra=()
  # PreToolUse guard hook 注入引数（watcher 本体が構築 / 未 opt-in・未移植時は空配列）。
  # 空/unset 両対応の標準イディオム（bash 4.0 互換 / set -u 安全）。
  extra+=(${CLAUDE_HOOK_ARGS[@]+"${CLAUDE_HOOK_ARGS[@]}"})

  # TRIAGE_BARE（idd-claude #332 の `--bare` 相当）→ Qwen Code は `--safe-mode` を採用
  # （M2-1 判断 / docs/porting/analysis.md「--safe-mode: extensions/skills/MCP を無効化した
  # ハーメチック実行」。watcher-config.sh が本呼び出し元での確定を予告していた判断点）。
  # guard hook opt-in 時は --settings 経由の hook 注入を無効化しうるため、安全側に倒して
  # 見送り WARN を残す（移植元と同じ両立不可の明示）。
  if [ "${TRIAGE_BARE:-false}" = "true" ]; then
    if declare -F gh_is_enabled >/dev/null 2>&1 && gh_is_enabled; then
      echo "[$(date '+%F %T')] [$REPO] triage: WARN: TRIAGE_BARE=true は IDD_CLAUDE_HOOKS_ENABLED（guard hook）と併用できないため --safe-mode を見送ります（guard hook を優先）" >> "$LOG"
    else
      extra+=(--safe-mode)
    fi
  fi

  # --json-schema（Qwen 適応の中核 / strategy.md §1-4）。schema は組み込み
  # `_triage_json_schema` を既定とし、`TRIAGE_JSON_SCHEMA_FILE` で運用者 override 可能。
  # inline JSON 文字列として渡す（qwen_run_stage の extra args パススルー）。
  if [ "$kind" = "schema" ]; then
    local schema_json
    if [ -n "${TRIAGE_JSON_SCHEMA_FILE:-}" ] && [ -f "${TRIAGE_JSON_SCHEMA_FILE}" ]; then
      schema_json="$(cat "$TRIAGE_JSON_SCHEMA_FILE")"
    else
      schema_json="$(_triage_json_schema)"
    fi
    extra+=(--json-schema "$schema_json")
  fi

  # stream 抽出のスコープを本 attempt の追記分に限定する offset（LOG 行数）。
  local offset=0
  if [ -f "$LOG" ]; then
    offset=$(wc -l < "$LOG" | tr -d '[:space:]')
  fi

  # qwen_run_stage_quota_aware 契約（strategy.md §3 / M6-2）: STAGE_* を Triage 用に設定して起動。
  # quota 枯渇時は exit 99 を返す。壁時間は --max-wall-time（TRIAGE_WALL_TIME）で CLI ネイティブ管理。
  local run_rc=0 _qa_reset_file
  _qa_reset_file="/tmp/qa-reset-${REPO_SLUG}-${NUMBER}-triage-${kind}-$(date +%Y%m%d-%H%M%S)"
  STAGE_MODEL="$TRIAGE_MODEL" \
  STAGE_MAX_TURNS="$TRIAGE_MAX_TURNS" \
  STAGE_WALL_TIME="$TRIAGE_WALL_TIME" \
    qwen_run_stage_quota_aware "Triage" "$_qa_reset_file" "$prompt" ${extra[@]+"${extra[@]}"} >/dev/null || run_rc=$?

  # quota 検出（rc=99）: needs-quota-wait 遷移 + reset 永続化し、呼び出し側へ 99 を伝播する。
  # 呼び出し側は schema→plain フォールバックを挟まず即 return 0（再試行しても再枯渇するため）。
  if [ "$run_rc" = "99" ] && declare -F qa_handle_quota_exceeded >/dev/null 2>&1; then
    local _qa_epoch; _qa_epoch=$(cat "$_qa_reset_file" 2>/dev/null || echo "")
    qa_handle_quota_exceeded "$NUMBER" "Triage" "$_qa_epoch"
    rm -f "$_qa_reset_file"
    slot_log "Triage で quota 超過検出 → needs-quota-wait 遷移（kind=${kind}）"
    return 99
  fi
  rm -f "$_qa_reset_file"

  if [ "$run_rc" -ne 0 ]; then
    slot_warn "Triage qwen 実行が非 0 終了 (kind=${kind} rc=${run_rc} status=$(qwen_classify_exit_code "$run_rc"))"
    return 1
  fi
  if _triage_ingest_result "$triage_file" "$LOG" "$offset"; then
    return 0
  fi
  return 2
}

# ─── Slot Runner 本体: _slot_run_issue (idd-claude #16 / #467) ───

# 1 Issue を 1 slot worktree で処理する Worker 本体。
# サブシェル `( _slot_run_issue n issue_json ) &` から呼び出される前提。
#
# 引数:
#   $1 = slot 番号
#   $2 = Issue JSON (gh issue list の 1 要素)
# 戻り値:
#   0 = 成功 / 非ゼロ = 失敗（既に qwen-failed ラベルへ遷移済み）
#
# 副作用:
#   - サブシェル内で NUMBER / TITLE / BODY / URL / LABELS / TS / LOG / SLUG /
#     SPEC_DIR_REL / MODE / BRANCH などのグローバル変数を設定（親には伝播しない）
#   - $WT に cd（サブシェル内）
#   - qwen / gh / git の副作用は Issue ラベル遷移として外部観測可能
_slot_run_issue() {
  # slot 識別子をサブシェル内で見えるよう export（slot_log / _hook_invoke が参照）
  export IDD_SLOT_NUMBER="$1"
  local issue="$2"

  # ── Issue メタデータ抽出 ──
  NUMBER=$(echo "$issue" | jq -r '.number')
  TITLE=$(echo "$issue"  | jq -r '.title')
  BODY=$(echo "$issue"   | jq -r '.body // ""')
  URL=$(echo "$issue"    | jq -r '.url')
  LABELS=$(echo "$issue" | jq -r '.labels[].name')
  TS=$(date +%Y%m%d-%H%M%S)
  LOG="$LOG_DIR/issue-${NUMBER}-${TS}.log"

  # slot 運用ログ（worktree 初期化・hook 結果など）。Issue ログとは別系統で残す。
  local SLOT_LOG="$LOG_DIR/slot-${IDD_SLOT_NUMBER}-${NUMBER}-${TS}.log"
  # 以降の slot_log 行は stdout (cron mailer) と SLOT_LOG の両方に書き出す
  exec > >(tee -a "$SLOT_LOG") 2>&1

  slot_log "Worker 起動 (LOG=$LOG SLOT_LOG=$SLOT_LOG)"

  # ── per-run evidence サマリの初期化と終端 emit 配線（idd-claude #239） ──
  # rs_init で per-slot 状態変数を既定値にし、Issue 番号を確定。EXIT trap は本サブシェル
  # スコープローカル。run-summary.sh / token-usage.sh（M2-5）未移植時は slot_worker_init の
  # no-op shim が受ける（fail-open / || true で emit 失敗がサブシェル exit code を変えない）。
  rs_init
  rs_set_issue "$NUMBER"
  trap 'rs_emit || true; tu_emit_issue_summary || true' EXIT

  # ── Worktree 初期化（per-slot 永続 worktree）──
  local WT
  WT="$(_worktree_path "$IDD_SLOT_NUMBER")"
  export IDD_SLOT_WORKTREE="$WT"

  if ! _worktree_ensure "$IDD_SLOT_NUMBER"; then
    slot_warn "worktree 初期化に失敗 (path=$WT)"
    _slot_mark_failed "worktree-ensure" "Slot ${IDD_SLOT_NUMBER} の worktree 初期化に失敗しました（path=\`$WT\`）。"
    return 1
  fi
  slot_log "worktree 確保 OK (path=$WT)"

  # サブシェル内で worktree に cd（親には伝播しない）
  if ! cd "$WT"; then
    slot_warn "worktree への cd に失敗 (path=$WT)"
    _slot_mark_failed "worktree-cd" "worktree path への cd に失敗しました: \`$WT\`"
    return 1
  fi

  # REPO_DIR を worktree へ上書きする「前」に、注入元となる元の REPO_DIR
  # （install.sh が `.qwen/` を最新化したローカルクローン）を捕捉する。
  # _worktree_inject_qwen はこの元 REPO_DIR の `.qwen/` を worktree へコピーする。
  local SRC_REPO_DIR="$REPO_DIR"

  # slot worktree が REPO_DIR の意味を担う。サブシェル内で上書きするため
  # parent cron / launchd 側の REPO_DIR には伝播せず、後段の parse_review_result /
  # stage_checkpoint_* / `git -C "$REPO_DIR"` 系すべてが slot worktree を参照するようになる。
  # 既存 cron 起動文字列を変更する必要はない。
  REPO_DIR="$WT"

  # ── Worktree を origin/$BASE_BRANCH 最新へ強制リセット ──
  if ! _worktree_reset "$WT"; then
    slot_warn "worktree reset に失敗 (path=$WT)"
    _slot_mark_failed "worktree-reset" "Slot ${IDD_SLOT_NUMBER} の worktree を origin/${BASE_BRANCH} にリセットできませんでした。"
    return 1
  fi
  slot_log "worktree reset OK (origin/${BASE_BRANCH} 最新化 + clean -fdx)"

  # ── gitignore 運用 repo 向け `.qwen/` 注入（reset 完了後・hook / agent 起動前）──
  # worktree に `.qwen/` が無い（= gitignore 運用 repo）場合のみ、元 REPO_DIR の `.qwen/` を
  # worktree へ注入して agent runtime を健全化する。tracked 運用 repo は NO-OP。
  # fail-open のため _worktree_inject_qwen は常に 0 を返し、注入失敗で qwen-failed へ
  # 遷移させない（Qwen 適応: idd-claude の _worktree_inject_claude → core_utils.sh の
  # _worktree_inject_qwen / strategy.md §2）。
  _worktree_inject_qwen "$SRC_REPO_DIR" "$WT"

  # ── Scaffolding Health preflight gate（reset+注入後・agent stage 前）──
  # worktree 内の `.qwen/agents` / `.qwen/rules` 非空到達性を検査し、欠落時は loud WARN ＋
  # Issue コメント可視シグナルを残す。既定（SCAFFOLDING_HEALTH_HALT=off）は可視化のみで
  # 進行を止めず、`on` opt-in かつ missing のときだけ gate が非 0 を返す。
  # Qwen 適応: sh_preflight_gate は scaffolding-health.sh（M2-5 未移植）の提供関数のため
  # declare -F guard。不在時は skip（fail-open / 後続 Issue の merge で自動有効化）。
  if declare -F sh_preflight_gate >/dev/null 2>&1; then
    if ! sh_preflight_gate "$WT"; then
      # HALT opt-in かつ missing → agent stage を起動せず人間判断待ちへ遷移して当該 Issue を
      # 当該サイクル終了する。qwen-failed は付けない（足場欠落は「失敗」ではなく「人間判断
      # 待ち」）。claim 系ラベル（qwen-claimed / qwen-picked-up）を除去して auto-dev へ戻し、
      # dispatcher の in-flight 判定が誤らないようにする。
      gh issue edit "$NUMBER" --repo "$REPO" \
        --remove-label "$LABEL_CLAIMED" --remove-label "$LABEL_PICKED" >/dev/null 2>&1 || true
      slot_log "scaffolding-health: HALT により agent stage を起動せず人間判断待ち（claim 系ラベル除去 / Issue #${NUMBER}）"
      return 0
    fi
  else
    slot_log "phase skip: scaffolding-health preflight（モジュール scaffolding-health.sh 未移植 / M2-5 で有効化）"
  fi

  # ── SLOT_INIT_HOOK 起動（reset 後・qwen 起動前に 1 度だけ）──
  if ! _hook_invoke "$IDD_SLOT_NUMBER" "$WT"; then
    slot_warn "SLOT_INIT_HOOK の起動に失敗"
    _slot_mark_failed "slot-init-hook" "SLOT_INIT_HOOK が失敗しました（詳細はログ参照）。SLOT_INIT_HOOK=\`${SLOT_INIT_HOOK:-(unset)}\`"
    return 1
  fi
  if [ -n "${SLOT_INIT_HOOK:-}" ]; then
    slot_log "SLOT_INIT_HOOK 完了"
  fi

  # ── 既存 Issue 処理ロジックを実行 ──
  # ここから下は idd-claude の Issue ループ本体と等価。サブシェル内で動くため
  # NUMBER / MODE / LOG 等のグローバル変数変更は親に伝播しない。
  echo "=== Processing #$NUMBER: $TITLE (slot-${IDD_SLOT_NUMBER}) ===" | tee -a "$LOG"

  # ── 既存 spec ディレクトリの検出（設計 PR merge 済みか）と slug 決定 ──
  # expected-slug を Issue タイトルから先に決定し、既存 `docs/specs/<N>-*/` のスラグ部と
  # 照合する。不一致時は fork / mirror clone 由来の番号衝突と判断し、当該 Issue を skip
  # して人間判断に委ねる（idd-claude #114）。
  local EXPECTED_SLUG
  EXPECTED_SLUG=$(_normalize_slug "$TITLE")

  # `docs/specs/<N>-*/` を全件列挙（複数存在ケースも全件チェック対象）
  local SPEC_CANDIDATES=()
  local _spec_glob
  for _spec_glob in "$WT/docs/specs/${NUMBER}-"*; do
    [ -d "$_spec_glob" ] || continue
    SPEC_CANDIDATES+=("$_spec_glob")
  done

  local EXISTING_SPEC_DIR=""
  local HAS_EXISTING_SPEC=false
  if [ "${#SPEC_CANDIDATES[@]}" -gt 0 ]; then
    # 各候補のスラグを expected と比較。一致しかつ requirements.md があるものを採用する。
    # 複数一致は通常起こらないが、起きた場合は先頭採用（後方互換）。
    local _cand _cand_slug _matched_dir=""
    for _cand in "${SPEC_CANDIDATES[@]}"; do
      _cand_slug=$(basename "$_cand" | sed "s/^${NUMBER}-//")
      if [ "$_cand_slug" = "$EXPECTED_SLUG" ] && [ -f "$_cand/requirements.md" ]; then
        _matched_dir="$_cand"
        break
      fi
    done

    if [ -n "$_matched_dir" ]; then
      # 一致 → 従来どおり impl-resume を継続。LOG にスラグ照合 pass を記録
      HAS_EXISTING_SPEC=true
      EXISTING_SPEC_DIR="$_matched_dir"
      if ! _stage_checkpoint_assert_slug_match "$EXPECTED_SLUG" "$_matched_dir"; then
        return 1
      fi
      SLUG=$(basename "$EXISTING_SPEC_DIR" | sed "s/^${NUMBER}-//")
      echo "📂 既存 spec 検出: $EXISTING_SPEC_DIR (slug=$SLUG)" | tee -a "$LOG"
    else
      # docs/specs/<N>-* は存在するが expected-slug と一致するものがないケースは、
      # umbrella spec を sub-issue が共有する構成での fresh issue を誤 block しないため、
      # resumable state が実在するときのみ slug guard を発火させる（idd-claude #383）。
      # resumable state 不在（fresh issue）なら slug guard を skip して Stage A を新規実装
      # として継続する（SLUG は Issue タイトル由来の EXPECTED_SLUG を採用）。
      # 判定失敗（gh API エラー等）は safe-side に倒して従来の発火経路を維持する。
      local _first="${SPEC_CANDIDATES[0]}"
      local _resumable_rc=0
      _stage_checkpoint_has_resumable_state "$_first" || _resumable_rc=$?
      case "$_resumable_rc" in
        1)
          # resumable state 不在 → slug guard skip。`needs-decisions` 付与なし /
          # escalation コメント投稿なし / SLUG は Issue タイトル由来を採用。
          echo "stage-checkpoint: slug-guard-skipped issue=#${NUMBER:-?} expected=${EXPECTED_SLUG} found=$(basename "$_first" | sed "s/^${NUMBER}-//") reason=no-resumable-state" | tee -a "$LOG"
          SLUG="$EXPECTED_SLUG"
          ;;
        *)
          # resumable state 実在（0）/ 判定失敗の safe-side（2）/ 想定外 rc は全て
          # 従来どおり slug guard を発火させる方に倒す（safe-side default）。
          if ! _stage_checkpoint_assert_slug_match "$EXPECTED_SLUG" "$_first"; then
            return 1
          fi
          # 防御: _stage_checkpoint_assert_slug_match が 0 を返した（一致した）場合の
          # フォールバック（実装上は到達しないが silent fail を作らないため）
          HAS_EXISTING_SPEC=true
          EXISTING_SPEC_DIR="$_first"
          SLUG=$(basename "$EXISTING_SPEC_DIR" | sed "s/^${NUMBER}-//")
          ;;
      esac
    fi
  else
    # `docs/specs/<N>-*/` が存在しないとき → スラグ照合は発火させず従来どおり
    # Issue タイトル由来の新規スラグを採用する
    SLUG="$EXPECTED_SLUG"
  fi
  SPEC_DIR_REL="docs/specs/${NUMBER}-${SLUG}"

  # ── モード判定（design / impl / impl-resume）──
  NEEDS_ARCHITECT="false"
  ARCHITECT_REASON=""
  MODE=""

  if $HAS_EXISTING_SPEC; then
    echo "✅ #$NUMBER: 設計レビュー済み（spec dir あり） → impl-resume モード" | tee -a "$LOG"
    MODE="impl-resume"
    rs_set_mode impl-resume
  elif echo "$LABELS" | grep -qx "$LABEL_SKIP_TRIAGE"; then
    echo "skip-triage ラベルがあるため Triage をスキップ → impl モード" | tee -a "$LOG"
    ARCHITECT_REASON="Triage をスキップ（軽微な変更扱い）"
    MODE="impl"
    rs_set_mode impl
  else
    # ── Dependency Resolver Gate (idd-claude #146) ──
    # Triage 起動直前に Issue 本文の前提依存（canonical `Depends on:` /
    # alias `前提依存:` / alias `Blocked by:`）を機械検証し、依存先 Issue が
    # 未 merge のまま残る場合は `blocked` 付与 + コメント投稿 + claim 系ラベル
    # 除去で人間判断へ委ね、本サイクルの当該 Issue 処理を打ち切る。
    # `HAS_EXISTING_SPEC=true`（impl-resume 経路）および `skip-triage` 経路では呼び出さない。
    # Qwen 適応: dr_check_dependencies は dependency-resolver.sh（M6-2 未移植）の提供関数の
    # ため declare -F guard。不在時は「依存解決済み」として続行（後続 Issue で自動有効化）。
    if declare -F dr_check_dependencies >/dev/null 2>&1; then
      if ! dr_check_dependencies "$NUMBER" "$BODY" "$LABELS"; then
        slot_log "依存未解決により blocked 付与（idd-claude #146）"
        return 0
      fi
    else
      slot_log "phase skip: dependency-resolver gate（モジュール dependency-resolver.sh 未移植 / M6-2 で有効化）"
    fi

    # ── Triage フェーズ ──
    # Qwen 適応: 一時ファイルは ${TMPDIR:-/tmp} 配下（テスト隔離 / 既定は /tmp で移植元同等）。
    local TRIAGE_FILE="${TMPDIR:-/tmp}/triage-${REPO_SLUG}-${NUMBER}-${TS}.json"
    rm -f "$TRIAGE_FILE"

    # sed 置換文字列で特別扱いされる文字を網羅エスケープする（未信頼の Issue タイトル由来）。
    # `\`（エスケープ導入）→ `&`（被マッチ展開）→ 区切り `|` の順で処理する
    # （`\` を先に処理しないと後続で挿入した `\&` / `\|` が二重エスケープされる）。
    # 末尾が `\` のタイトルで sed 式が malformed 化する事故、および `&` による
    # `{{TITLE}}` 逐語混入を防ぐ。
    local TITLE_SAFE="$TITLE"
    TITLE_SAFE="${TITLE_SAFE//\\/\\\\}"
    TITLE_SAFE="${TITLE_SAFE//&/\\&}"
    TITLE_SAFE="${TITLE_SAFE//|/\\|}"
    local TRIAGE_PROMPT
    TRIAGE_PROMPT=$(sed \
      -e "s|{{NUMBER}}|${NUMBER}|g" \
      -e "s|{{TITLE}}|${TITLE_SAFE}|g" \
      -e "s|{{URL}}|${URL}|g" \
      -e "s|{{FILE}}|${TRIAGE_FILE}|g" \
      "$TRIAGE_TEMPLATE")

    echo "--- Triage 実行 ---" >> "$LOG"
    # Qwen 適応（Issue #42 / M6-2 配線済み）: core_utils.sh の qwen_run_stage_quota_aware 経由で
    # 起動する（strategy.md §3）。quota-aware 有効時は qa_run_qwen_stage でラップされ、quota 枯渇
    # （持続的 429）検出時に exit 99 → needs-quota-wait 遷移する（_triage_attempt が qa_handle_quota_exceeded
    # を呼び、本 case の 99 分岐が Phase 0 停止で受ける）。
    #
    # `--json-schema` 経路（既定 ON / TRIAGE_JSON_SCHEMA_ENABLED=false で opt-out）:
    #   1 回目は schema 付きで実行し、実行失敗 / JSON 取得失敗のいずれでも schema なしで
    #   1 回だけ再試行する（qwen CLI がフラグ未対応な環境・schema 逸脱出力への保険 =
    #   受入基準の「schema 検証失敗時のフォールバック」）。
    local _triage_rc=0
    if [ "${TRIAGE_JSON_SCHEMA_ENABLED:-true}" = "true" ]; then
      _triage_attempt schema "$TRIAGE_PROMPT" "$TRIAGE_FILE" || _triage_rc=$?
      # rc=99（quota 枯渇 / M6-2）は plain 再試行しても再枯渇するため fallback を挟まない。
      if [ "$_triage_rc" -ne 0 ] && [ "$_triage_rc" != "99" ]; then
        slot_warn "Triage(--json-schema) 経路が失敗 (rc=${_triage_rc}) → schema なしで再試行（フォールバック）"
        _triage_rc=0
        _triage_attempt plain "$TRIAGE_PROMPT" "$TRIAGE_FILE" || _triage_rc=$?
      fi
    else
      _triage_attempt plain "$TRIAGE_PROMPT" "$TRIAGE_FILE" || _triage_rc=$?
    fi
    case "$_triage_rc" in
      0)
        : # 判定 JSON 確定 → 後続処理へ
        ;;
      99)
        # quota 超過（M6-2 配線済み）: _triage_attempt 内で needs-quota-wait 遷移済み。
        # idd-claude #66 規約に従い watcher は正常終了（Phase 0 停止 / Resume Processor が次 tick で再開）。
        slot_log "Triage で quota 超過検出 → needs-quota-wait（Phase 0 停止）"
        return 0
        ;;
      1)
        echo "❌ Triage の実行に失敗" | tee -a "$LOG"
        # qwen-claimed は Dispatcher 側で付与済。Triage 失敗時は qwen-failed に遷移して
        # 人間判断に委ねる（Phase C ではすでに claim 済のため、ラベルを残置しない）。
        _slot_mark_failed "triage" "Triage（Qwen 実行）に失敗しました。"
        return 1
        ;;
      *)
        echo "❌ Triage 結果 JSON が取得できませんでした（file / stream 両経路とも失敗）" | tee -a "$LOG"
        _slot_mark_failed "triage-json" "Triage 結果 JSON が生成されませんでした（--json-schema 構造化出力と file 書き込みの両経路で取得に失敗）。"
        return 1
        ;;
    esac

    if [ ! -f "$TRIAGE_FILE" ]; then
      # 防御: _triage_attempt 成功時は必ず存在するが、silent fail を作らない
      echo "❌ Triage 結果 JSON が生成されませんでした" | tee -a "$LOG"
      _slot_mark_failed "triage-json" "Triage 結果 JSON が生成されませんでした。"
      return 1
    fi

    local STATUS DECISION_COUNT
    STATUS=$(jq -r '.status' "$TRIAGE_FILE")
    DECISION_COUNT=$(jq '.decisions | length' "$TRIAGE_FILE")
    NEEDS_ARCHITECT=$(jq -r '.needs_architect // false' "$TRIAGE_FILE")
    ARCHITECT_REASON=$(jq -r '.architect_reason // ""' "$TRIAGE_FILE")

    # ── Phase E: edit_paths 永続化 (idd-claude #18) ──
    # PATH_OVERLAP_CHECK=true のときのみ、Triage が返した edit_paths を sticky
    # comment として Issue に保存し、後続 cron tick で Path Overlap Checker が
    # 再読できるようにする。persist 失敗は warn のみで、Triage 全体は成功扱い。
    # Qwen 適応: po_* は path-overlap.sh（M6-3 未移植）の提供関数のため declare -F guard。
    if [ "${PATH_OVERLAP_CHECK:-off}" = "true" ]; then
      if declare -F po_parse_triage_edit_paths >/dev/null 2>&1 \
          && declare -F po_persist_edit_paths >/dev/null 2>&1; then
        local _po_paths_json
        _po_paths_json=$(po_parse_triage_edit_paths "$TRIAGE_FILE")
        if ! po_persist_edit_paths "$NUMBER" "$_po_paths_json"; then
          po_warn "issue=#${NUMBER} edit_paths sticky comment の保存に失敗（次サイクルで再評価 / fail-open）"
        else
          po_log "issue=#${NUMBER} edit_paths persisted paths=$(echo "$_po_paths_json" | jq -r 'join(",")')"
        fi
      else
        slot_warn "phase skip: edit_paths 永続化（モジュール path-overlap.sh 未移植 / M6-3 で有効化）"
      fi
    fi

    if [ "$STATUS" = "needs-decisions" ] && [ "$DECISION_COUNT" -gt 0 ]; then
      # ── needs-decisions 自動続行（idd-claude #362） ──
      # AND 二重 opt-in（FULL_AUTO_ENABLED=true AND NEEDS_DECISIONS_MODE in (classified, all-auto)）
      # 配下で、Triage が `safe` 分類した decisions について PM 第一推奨で自動続行する。
      # rc=0 = auto-continue 実行済 → 既存 COMMENT 組み立て + ラベル付け替えを **すべて skip**
      # して即 return 0。rc=1 = halt → 既存処理（needs-decisions 付与 + コメント投稿）へ。
      # Qwen 適応: nda_evaluate_auto_continue は needs-decisions-auto.sh（M6-2 未移植）の
      # 提供関数のため declare -F guard。不在時は halt（= 従来 needs-decisions 経路）と等価。
      if declare -F nda_evaluate_auto_continue >/dev/null 2>&1 \
          && nda_evaluate_auto_continue "$TRIAGE_FILE"; then
        slot_log "Triage 結果: needs-decisions → auto-continue（idd-claude #362, qwen-claimed 除去済・次サイクル再 pickup 待機）"
        return 0
      fi
      local COMMENT
      COMMENT=$(jq -r '
        "## 🤔 実装着手前に確認が必要な事項\n\n" +
        "Issue 内容を Qwen Code の Product Manager で精査した結果、" +
        "以下の判断は人間に委ねる必要があると判定しました。\n\n" +
        "> " + .rationale + "\n\n" +
        "---\n\n" +
        (.decisions | to_entries | map(
          "### " + ((.key + 1) | tostring) + ". " + .value.topic + "\n\n" +
          "**質問**: " + .value.question + "\n\n" +
          "**選択肢**:\n" +
          (.value.options | map("- " + .) | join("\n")) + "\n\n" +
          "**影響**: " + .value.impact + "\n\n" +
          "**推奨**: " + .value.recommendation + "\n"
        ) | join("\n---\n\n")) +
        "\n\n---\n\n" +
        "## 回答方法\n\n" +
        "1. 各項目についてこの Issue にコメントで回答してください。\n" +
        "2. すべての項目に結論が出たら、この Issue から **`needs-decisions` ラベルを外してください**。\n" +
        "3. ラベルが外れた時点で Qwen Code が自動で再 Triage し、追加論点が無ければ開発に着手します。\n" +
        "4. Triage をスキップして強制着手したい場合は `skip-triage` ラベルを付与してください。"
      ' "$TRIAGE_FILE")

      gh issue comment "$NUMBER" --repo "$REPO" --body "$COMMENT" >/dev/null 2>&1 || true
      # claim を取り消す（qwen-claimed 除去）+ needs-decisions 付与。
      # 次サイクルで人間が needs-decisions を外したら再ピックアップされる必要があるため、
      # claim 系ラベルを残してはいけない（Phase C 以降は Dispatcher が claim ラベルを
      # 事前に付与しているためここで取り消す / idd-claude #52）。
      gh issue edit "$NUMBER" --repo "$REPO" \
        --remove-label "$LABEL_CLAIMED" \
        --add-label "$LABEL_NEEDS_DECISIONS" >/dev/null 2>&1 || true
      echo "🟡 #$NUMBER: $DECISION_COUNT 件の決定事項を起票しました" | tee -a "$LOG"
      slot_log "Triage 結果: needs-decisions（qwen-claimed 取り消し済）"
      return 0
    fi

    if [ "$NEEDS_ARCHITECT" = "true" ]; then
      MODE="design"
      rs_set_mode design
      echo "🎨 #$NUMBER: Architect 必要 → design モード（理由: $ARCHITECT_REASON）" | tee -a "$LOG"
    else
      MODE="impl"
      rs_set_mode impl
      echo "✅ #$NUMBER: Triage 通過（Architect 不要） → impl モード" | tee -a "$LOG"
    fi
  fi

  # ── Triage 通過後のラベル付け替え（qwen-claimed → qwen-picked-up / idd-claude #52）──
  # impl / impl-resume モードでは、ここから先「実装フェーズ」に入るため Issue ラベルを
  # qwen-picked-up に付け替える。design モードは PjM (design-review) が
  # qwen-claimed → awaiting-design-review に直接付け替えるため、ここでは何もしない
  # （design ルートは qwen-picked-up を経由しない）。
  #
  # 単一の PATCH /issues/{n}（--remove-label A --add-label B）で原子的に行うことで
  # 同時 2 ラベル状態が長時間続かないことを構造的に満たす。branch 作成より前に実行する
  # ため、後続の長時間操作中はラベル状態が常に正しい。
  if [ "$MODE" = "impl" ] || [ "$MODE" = "impl-resume" ]; then
    if ! gh issue edit "$NUMBER" --repo "$REPO" \
        --remove-label "$LABEL_CLAIMED" \
        --add-label "$LABEL_PICKED" >/dev/null 2>&1; then
      slot_warn "Triage 通過後のラベル付け替えに失敗（qwen-claimed → qwen-picked-up）"
      _slot_mark_failed "label-handover" "Triage 通過後のラベル付け替え (qwen-claimed → qwen-picked-up) に失敗しました。"
      return 1
    fi
    slot_log "ラベル付け替え: qwen-claimed → qwen-picked-up（impl 着手）"
    # impl 着手（qwen-pickup）を Slack に 1 通通知（idd-claude #390 / gate / URL preflight /
    # fail-open はすべて sn_notify 内に閉じている）。
    # Qwen 適応: sn_notify は slack-notify.sh（M6-4 未移植）の提供関数のため declare -F guard。
    # イベント名は命名置換表に従い claude-pickup → qwen-pickup。
    if declare -F sn_notify >/dev/null 2>&1; then
      sn_notify qwen-pickup "$NUMBER" "https://github.com/$REPO/issues/$NUMBER" success "mode=${MODE} slot=${IDD_SLOT_NUMBER}" || true
    fi
  fi

  # ── ピックアップ表明コメント（claim 表明ラベルは Dispatcher が事前に付与済）──
  gh issue comment "$NUMBER" --repo "$REPO" \
    --body "🤖 ローカル Qwen Code ($(hostname)) が処理を開始しました（slot=${IDD_SLOT_NUMBER} / モード: ${MODE}）。" >/dev/null 2>&1 || true

  # ── ブランチを切る（モードに応じて名前を変える / strategy.md §2 命名置換表）──
  case "$MODE" in
    design)
      BRANCH="qwen/issue-${NUMBER}-design-${SLUG}"
      ;;
    impl|impl-resume)
      BRANCH="qwen/issue-${NUMBER}-impl-${SLUG}"
      ;;
  esac
  # impl-resume モードのときだけ Strategy Pattern による branch 初期化に分岐させる
  # （idd-claude #67）。design / impl モードでは本機能導入前と完全に等価な挙動を維持する。
  # `_resume_branch_init` は内部で `IMPL_RESUME_PRESERVE_COMMITS` を見て legacy / preserve
  # 戦略にディスパッチし、失敗時は `_slot_mark_failed` 既に発射済の状態で非 0 を返す。
  if [ "$MODE" = "impl-resume" ]; then
    # origin の `qwen/issue-<N>-impl-*` ブランチを resume 候補として検出するとき、
    # ブランチ名のスラグ部と expected-slug を照合する（idd-claude #114）。不一致時は
    # `_slug_mismatch_escalate` 経由で `needs-decisions` に倒し、本 Issue を skip する。
    # spec dir 経路で expected と一致した SLUG が確定済なので、ここで照合する expected は
    # `$SLUG` と同値（_normalize_slug の冪等性により）。
    if ! _resume_branch_assert_slug_match "$SLUG"; then
      return 1
    fi
    if ! _resume_branch_init; then
      return 1
    fi
  else
    # worktree は detached HEAD で起動するため -B で新規 branch 作成
    # （local $BASE_BRANCH を持たない）
    if ! git checkout -B "$BRANCH" "origin/${BASE_BRANCH}"; then
      slot_warn "branch 作成に失敗: $BRANCH"
      _slot_mark_failed "branch-checkout" "ブランチ \`$BRANCH\` の作成に失敗しました。"
      return 1
    fi
    if ! git push -u origin "$BRANCH" --force-with-lease; then
      slot_warn "branch push に失敗: $BRANCH"
      _slot_mark_failed "branch-push" "ブランチ \`$BRANCH\` の push に失敗しました。"
      return 1
    fi
  fi

  # ── モード別ディスパッチ ──
  if [ "$MODE" = "design" ]; then
    # 設計 PR 作成段階に進む前に BASE_BRANCH 実値が空でないことを検証する（idd-claude #96）。
    # `_assert_base_branch_resolved` は impl-pipeline.sh（M2-3）提供だが純粋チェックのため、
    # 未移植時は slot_worker_init が同義 shim を設置済み（design モードの先行有効化）。
    if ! _assert_base_branch_resolved; then
      echo "❌ #$NUMBER: design 中断（BASE_BRANCH 未解決）→ qwen-failed" | tee -a "$LOG"
      _slot_mark_failed "design-base-branch" "解決済み BASE_BRANCH が空文字または未定義のため設計フェーズを中断しました（idd-claude #96 Req 1.5）。"
      return 1
    fi
    local FLOW_LABEL STEPS DEV_PROMPT
    FLOW_LABEL="PM → Architect → PjM（設計 PR 作成ゲート）"
    STEPS=$(cat <<EOF
1. product-manager サブエージェントで要件定義を \`${SPEC_DIR_REL}/requirements.md\` に保存
   - Issue 本文と既存コメント（\`gh issue view ${NUMBER} --comments\`）を必ず読む
   - 人間がコメントで回答済みの決定事項は requirements に反映する
2. architect サブエージェントで設計書とタスク分割を保存
   - Triage 判定理由: ${ARCHITECT_REASON}
   - \`${SPEC_DIR_REL}/design.md\`（モジュール構成・データモデル・公開 IF・処理フロー・リスク）
   - \`${SPEC_DIR_REL}/tasks.md\`（Developer 向けタスク分割、各タスクが独立コミット可能な粒度）
3. project-manager サブエージェントを **design-review モード** で起動
   - 成果物は ${SPEC_DIR_REL}/ 配下の requirements / design / tasks のみ（実装コードは含めない）
   - title: \`spec(#${NUMBER}): <1 行サマリ>\`
   - **base: \`${BASE_BRANCH}\`** （\`gh pr create --base ${BASE_BRANCH}\` を必ず明示すること。GitHub のデフォルト base に依存しない）
   - Issue ラベル: qwen-claimed → awaiting-design-review に付け替え
   - Issue にコメントで設計 PR リンクと案内を投稿

この設計 PR が merge されるまで、実装フェーズには進みません。人間が merge した後、
次回のポーリングで Developer が自動起動し、実装 PR が別途作成されます。
EOF
)

    DEV_PROMPT=$(cat <<EOF
あなたはこのリポジトリの Qwen Code オーケストレーターです。
以下の Issue を ${FLOW_LABEL} のフローで進めてください。

## 対象 Issue
- Number: #${NUMBER}
- Title : ${TITLE}
- URL   : ${URL}
- Body  : |
${BODY}

## 作業ブランチ
${BRANCH}（${BASE_BRANCH} から派生・push 済み・現在チェックアウト中）

## 作業ディレクトリ
${SPEC_DIR_REL}/

## PR の base ブランチ（必ず明示）
解決済み base ブランチ: \`${BASE_BRANCH}\`

PjM サブエージェント（design-review モード）は \`gh pr create\` 実行時に
**必ず \`--base ${BASE_BRANCH}\`** を明示してください（GitHub のデフォルト base に依存しないこと）。
これは本サイクル開始時に watcher が \`BASE_BRANCH\` env から解決した実値であり、プレースホルダ
ではありません。PR 作成後は \`gh pr view <PR> --json baseRefName --jq '.baseRefName'\` で
取得した値が \`${BASE_BRANCH}\` と一致することを検証し、結果（一致 / 不一致 / 修正実施の有無）を
PR 本文の「確認事項」または Issue コメントに 1 行記載してください。不一致時は
\`gh pr edit <PR> --base ${BASE_BRANCH}\` で修正するか、修正不能なら PR 作成失敗扱いとして
Issue に状況を報告してください。

## 進め方
${STEPS}

## 制約
- ${BASE_BRANCH} に直接 push しないこと
- **\`gh pr create\` の \`--base\` を省略しないこと**（GitHub default に依存すると本リポジトリの
  \`BASE_BRANCH\` 設定と乖離する事故が起きる。idd-claude #96）
- 既存のテストを壊さないこと
- 不明点は推測せず、PR 本文の「確認事項」セクションに列挙すること
EOF
)

    echo "--- Development 実行（$MODE）---" >> "$LOG"
    # Qwen 適応（M6-2 配線済み）: core_utils.sh の qwen_run_stage_quota_aware 経由で起動する
    # （strategy.md §3）。quota-aware 有効時は qa_run_qwen_stage でラップされ、quota 枯渇時に
    # exit 99 → needs-quota-wait 遷移する。壁時間は --max-wall-time（DEV_WALL_TIME）で CLI
    # ネイティブ管理。stream は $LOG に tee 追記され、stdout は /dev/null に落とす（Claude 版
    # `>> "$LOG" 2>&1` と等価な観測面）。
    local _design_rc=0 _qa_reset_file_design
    _qa_reset_file_design="/tmp/qa-reset-${REPO_SLUG}-${NUMBER}-design-$(date +%Y%m%d-%H%M%S)"
    STAGE_MODEL="$DEV_MODEL" \
    STAGE_MAX_TURNS="$DEV_MAX_TURNS" \
    STAGE_WALL_TIME="$DEV_WALL_TIME" \
      qwen_run_stage_quota_aware "design" "$_qa_reset_file_design" "$DEV_PROMPT" ${CLAUDE_HOOK_ARGS[@]+"${CLAUDE_HOOK_ARGS[@]}"} >/dev/null || _design_rc=$?
    # quota 検出（rc=99）: needs-quota-wait 遷移 + reset 永続化して Phase 0 停止（return 0 /
    # Resume Processor が次 tick で再開）。fallback 環境では rc=99 は発生しない。
    if [ "$_design_rc" = "99" ] && declare -F qa_handle_quota_exceeded >/dev/null 2>&1; then
      local _qa_epoch_design; _qa_epoch_design=$(cat "$_qa_reset_file_design" 2>/dev/null || echo "")
      qa_handle_quota_exceeded "$NUMBER" "design" "$_qa_epoch_design"
      rm -f "$_qa_reset_file_design"
      echo "⏸️ #$NUMBER: $MODE で quota 超過検出 → needs-quota-wait" | tee -a "$LOG"
      slot_log "$MODE で quota 超過検出 → needs-quota-wait に遷移"
      return 0
    fi
    rm -f "$_qa_reset_file_design"
    if [ "$_design_rc" -eq 0 ]; then
      echo "✅ #$NUMBER: $MODE 完了" | tee -a "$LOG"
      slot_log "$MODE 完了"
      # Tasks Count Gate（idd-claude #147）— Architect 確定直後の tasks.md 件数を再評価し、
      # 8〜10 件で警告コメント、11 件以上で needs-decisions + Developer 抑止を適用。
      # fail-open（戻り値は常に 0）かつ TC_ENABLED=false で完全 opt-out 可。design 分岐
      # rc=0 case にのみ配置し、impl / impl-resume 経路には差し込まない。
      # Qwen 適応: tc_run_post_architect_check は tasks-count-gate.sh（M3-1 未移植）の
      # 提供関数のため declare -F guard。
      if declare -F tc_run_post_architect_check >/dev/null 2>&1; then
        tc_run_post_architect_check || true
      else
        slot_log "phase skip: tasks-count-gate（モジュール tasks-count-gate.sh 未移植 / M3-1 で有効化）"
      fi
      return 0
    fi
    echo "❌ #$NUMBER: $MODE 失敗 (rc=${_design_rc} status=$(qwen_classify_exit_code "$_design_rc"))" | tee -a "$LOG"
    _slot_mark_failed "$MODE" "design モードでの Qwen 実行が失敗しました（rc=${_design_rc} / $(qwen_classify_exit_code "$_design_rc")）。"
    return 1
  else
    # impl / impl-resume → Reviewer ゲートを含む stage 分割パイプラインへ。
    # run_impl_pipeline の戻り値契約:
    #   0 = 完了 / 良性停止（quota → needs-quota-wait / partial / Stage Checkpoint TERMINAL_OK）
    #   3 = 再 pickup 可能な保留（stage-a-verify round=1 差し戻し / idd-claude #219）。
    #       qwen-failed は未付与で qwen-picked-up も除去済み → 次 tick で再評価される。
    #   その他非 0 = 失敗。各 stage 内で `mark_issue_failed` 発火済み（qwen-failed 付与済み）。
    # Qwen 適応: run_impl_pipeline は impl-pipeline.sh（M2-2〜M2-3 未移植）の提供関数のため
    # declare -F guard。不在時は明示 stage `impl-pipeline-missing` で qwen-failed に遷移する
    # （silent fail / claim 残置 / 毎サイクル再 claim の churn をいずれも作らない設計判断。
    # M2-2 / M2-3 merge 後は本 guard を通過して自動的にパイプラインが有効化される）。
    if ! declare -F run_impl_pipeline >/dev/null 2>&1; then
      slot_warn "impl パイプライン未移植のため実装フェーズに進めません（modules/impl-pipeline.sh / M2-2〜M2-3）"
      _slot_mark_failed "impl-pipeline-missing" "impl / impl-resume モードの実行基盤（\`modules/impl-pipeline.sh\` ほか per-task-loop 系モジュール）が未移植のため、実装フェーズを開始できませんでした。後続 Issue（M2-2 / M2-3）の merge 後に \`qwen-failed\` ラベルを外すと再実行されます。"
      return 1
    fi
    local _impl_rc=0
    run_impl_pipeline || _impl_rc=$?
    case "$_impl_rc" in
      0)
        echo "✅ #$NUMBER: $MODE 完了（Reviewer ゲート通過 / PR 作成済み）" | tee -a "$LOG"
        slot_log "$MODE 完了（PR 作成済み）"
        return 0
        ;;
      3)
        # stage-a-verify round=1 差し戻し。qwen-failed は付与されておらず、
        # 虚偽の「qwen-failed 付与済み」を出さない（idd-claude #219 fix）。
        echo "⏸️ #$NUMBER: $MODE 保留（stage-a-verify 差し戻し / qwen-failed 未付与 / 次 tick で再評価）" | tee -a "$LOG"
        slot_log "$MODE 保留（stage-a-verify 差し戻し / 次 tick 再評価）"
        return 0
        ;;
      *)
        echo "❌ #$NUMBER: $MODE 失敗（qwen-failed 付与済み）" | tee -a "$LOG"
        slot_log "$MODE 失敗（qwen-failed 付与済み）"
        return 1
        ;;
    esac
  fi
}

# ─── slot_worker_init: 未移植モジュール向け fallback shim の設置（Qwen 適応 / Issue #42）───
#
# module loader（qwen-issue-watcher.sh の `_idd_source_module`）が slot-worker.sh を
# source した直後に `<mod>_init` 規約で本関数を 1 回呼ぶ。slot-worker.sh は OPTIONAL
# モジュール列の **末尾** で source されるため、この時点で「移植済みモジュールの関数は
# すべて定義済み」が保証される。ここで declare -F により未定義（= 未移植）の依存関数を
# 検出し、安全な fallback shim を設置する。実モジュールが merge された環境では既定義を
# 検出して設置を見送るため、後続 Issue の merge だけで自動的に実装へ切り替わる。
#
# 設置対象（すべて「定義が無い場合のみ」）:
#   - run-summary.sh (M2-5)   : rs_init / rs_set_issue / rs_set_mode / rs_set_result /
#                               rs_emit → no-op（観測サマリは変数代入のみの純粋記録のため）
#   - token-usage.sh (M2-5)   : tu_emit_issue_summary → no-op
#   - path-overlap.sh (M6-3)  : po_check_dispatch_gate / po_check_busy_wait /
#                               po_busy_wait_reset → pass-through（return 0）。
#                               本体 Phase C Dispatcher がこれらを unguarded に呼ぶため、
#                               shim が無いと command-not-found (rc=127) → `! cmd` 判定で
#                               全 Issue が dispatch skip される（機能欠落ではなく機能停止に
#                               なる）。PATH_OVERLAP_CHECK 既定 off の意味論とも一致する。
#   - impl-pipeline.sh (M2-3) : _assert_base_branch_resolved → idd-claude #96 と同義の
#                               純粋チェック（BASE_BRANCH 非空検証）。design モードを
#                               M2-3 より先に有効化するための同値実装。
#
# 戻り値: 常に 0
slot_worker_init() {
  local installed=()

  # run-summary.sh (M2-5) — per-run evidence サマリの記録系。純粋な状態記録のため no-op 可。
  if ! declare -F rs_init >/dev/null 2>&1; then
    rs_init() { return 0; }
    rs_set_issue() { return 0; }
    rs_set_mode() { return 0; }
    rs_set_result() { return 0; }
    rs_emit() { return 0; }
    installed+=("run-summary(rs_*)")
  fi

  # token-usage.sh (M2-5) — Issue 単位 token サマリ emit。観測のみのため no-op 可。
  if ! declare -F tu_emit_issue_summary >/dev/null 2>&1; then
    tu_emit_issue_summary() { return 0; }
    installed+=("token-usage(tu_emit_issue_summary)")
  fi

  # path-overlap.sh (M6-3) — 本体 Dispatcher の unguarded 呼び出し 3 関数。
  if ! declare -F po_check_dispatch_gate >/dev/null 2>&1; then
    po_check_dispatch_gate() { return 0; }
    installed+=("path-overlap(po_check_dispatch_gate)")
  fi
  if ! declare -F po_check_busy_wait >/dev/null 2>&1; then
    po_check_busy_wait() { return 0; }
    installed+=("path-overlap(po_check_busy_wait)")
  fi
  if ! declare -F po_busy_wait_reset >/dev/null 2>&1; then
    po_busy_wait_reset() { return 0; }
    installed+=("path-overlap(po_busy_wait_reset)")
  fi

  # impl-pipeline.sh (M2-3) — BASE_BRANCH 非空検証（idd-claude #96 Req 1.5 と同義）。
  if ! declare -F _assert_base_branch_resolved >/dev/null 2>&1; then
    _assert_base_branch_resolved() {
      if [ -z "${BASE_BRANCH:-}" ]; then
        echo "Error: BASE_BRANCH が空または未定義です。PR 作成プロンプトを組み立てられません（idd-claude #96 Req 1.5）" >&2
        return 1
      fi
      return 0
    }
    installed+=("impl-pipeline(_assert_base_branch_resolved)")
  fi

  if [ "${#installed[@]}" -gt 0 ]; then
    cu_log "slot-worker: 未移植モジュール向け fallback shim を設置: ${installed[*]}"
  fi
  return 0
}
