#!/usr/bin/env bash
# quota-aware.sh — watcher の Quota-Aware 待機制御プロセッサモジュール（idd-claude #66 参照移植 / M6-2）
#
# 用途:
#   qwen-issue-watcher.sh から切り出した quota 枯渇検出・待機制御プロセッサを集約する。
#   Qwen / OpenAI 互換 API の持続的なレート制限（429）枯渇を Stage 実行中の qwen CLI の
#   stream-json / stderr から検知し、当該 Issue を `needs-quota-wait` 状態にして reset 予定
#   時刻を repo slug 単位の $LOG_DIR 配下に永続化する。次サイクル以降の Quota Resume
#   Processor が reset+grace 経過した Issue からラベルを除去して通常 pickup ループに戻す。
#   - qa_parse_session_limit_reset : 平文 `resets <time>` から reset epoch を解決（純粋関数）
#   - qa_detect_rate_limit  : stream-json / 平文を fold して quota 枯渇イベントを検出（Qwen 適応）
#   - qa_run_qwen_stage     : Stage 実行 wrapper（tee + 検出 + exit 99 sentinel）
#   - qa_persist_reset_time : reset 時刻の永続化（Issue 番号 keyed JSON）
#   - qa_load_reset_time    : reset 時刻の読み出し（移行期は本文 marker フォールバック）
#   - qa_build_escalation_comment / build_partial_escalation_comment : 状況コメント生成
#   - qa_handle_quota_exceeded : quota 検出時のラベル付与・コメント投稿・永続化
#   - process_quota_resume  : Resume Processor（全 Processor 先頭で起動）
#
# 配置先:
#   $HOME/bin/modules/quota-aware.sh（install.sh が local-watcher/bin/modules/ から配置する）
#
# 依存:
#   - 本モジュールは qwen-issue-watcher.sh 本体から `source` される前提（単体起動しない）。
#   - `set -euo pipefail` は本体側で宣言済みのため、本モジュールでは宣言せず関数定義のみを持つ。
#   - ロガー（qa_log / qa_warn / qa_error / qa_format_iso8601）は core_utils.sh にあるため
#     本モジュールでは再定義しない。
#   - グローバル変数（$REPO / $QUOTA_AWARE_ENABLED / $QUOTA_RESUME_GRACE_SEC /
#     $LABEL_NEEDS_QUOTA_WAIT / $LABEL_CLAIMED / $LABEL_PICKED / $LABEL_FAILED / $LOG /
#     $LOG_DIR / reset 永続化先パス等）は本体冒頭 / watcher-config.sh で定義済み。bash の
#     遅延束縛により呼び出し時に解決される。
#   - 外部 CLI: gh / jq / date / qwen。
#
# Qwen 適応（本 Issue 最大の判断点 / docs/porting/strategy.md §3・§4）:
#   idd-claude は Claude Max の 5 時間ローリング quota を claude CLI の `rate_limit_event`
#   （status=exceeded / rejected）JSON および平文「You've hit your session limit」で検知して
#   いた。Qwen / OpenAI 互換 API では単発の 429/529 は `QWEN_CODE_UNATTENDED_RETRY=1`（CLI 内
#   リトライ）が一次防衛で吸収するため、watcher 側の役割は「CLI 内リトライで吸収できない
#   **持続的枯渇**」の検出に限定される。従って qa_detect_rate_limit の検出シグナルを次の
#   Qwen 向けに再定義した（移植元の 2-pass 構造 + TSV 出力契約は温存）:
#     - JSON pass: `is_error==true` かつ 429 相当のステータス（api_error_status / status_code /
#       code / error.code / error.status_code == 429）または quota 系エラー識別子
#       （RESOURCE_EXHAUSTED / insufficient_quota / rate_limit / too many requests）を持つ
#       result / error イベントを `qwen_quota_exhausted` として検出する。idd-claude 互換の
#       rate_limit_event_v2/v1 / synthetic_429_result 経路も温存する（Qwen が同型を出しても拾う）。
#     - Plain pass: 非 JSON 早期 exit 行のうち API エラー識別子（RESOURCE_EXHAUSTED /
#       insufficient_quota / rate_limit_exceeded）を含む行を保守的に検出する（自由文プロ
#       ンプト出力での偽陽性を避けるため、汎用語 "quota"/"rate limit" 単独では検出しない）。
#   reset 予定時刻: OpenAI 互換のレート制限は多くの場合 stream-json に reset 時刻を含まない。
#   明示フィールド（resetsAt / reset_at / retry_after / retryDelay）があればそれを採用し、
#   無ければ `now + QUOTA_AWARE_DEFAULT_COOLDOWN_SEC`（既定 900s）を fallback reset epoch と
#   して算出する。これにより reset 時刻不明でも needs-quota-wait ゲート → 自動再開の一巡が
#   成立する（idd-claude の「reset 欠落は素通し」挙動は Qwen では持続枯渇を放置するため不採用）。
#
#   TSV 出力契約は idd-claude と完全一致（`<detection_path>\t<epoch>`, epoch は数値）に保つ。
#   failed-recovery-invoke.sh は `declare -F qa_detect_rate_limit` guard で本関数を自動採用し、
#   awk（TSV 2 列目 epoch 検出）で quota 99 sentinel を判定するため、本契約の維持が必須。
#
# セットアップ参照先:
#   README.md（ディレクトリ構成・modules 化 migration note） / install.sh（配置ロジック）
#   移植参照: docs/porting/strategy.md（§2 命名置換表 / §3 実行ラッパー契約 / §4 exit code）
#   移植元設計: idd-claude docs/specs/66-feat-watcher-claude-max-quota-rate-limit/design.md

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Quota-Aware Watcher Helpers (idd-claude #66 / Qwen 適応)
#
#   QUOTA_AWARE_ENABLED=false（明示 opt-out）では本セクションの全関数は呼ばれるが、
#   Stage Wrapper は `"$@"` 素通しで本機能導入前と 100% 互換（NFR 2.1）。
#   watcher-config.sh で既定 true（#112 でデフォルト有効化）。
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# 平文セッション上限メッセージから `resets <time>` を抽出し、TZ を尊重した「直近の
# 該当時刻」UNIX epoch を stdout に返す純粋関数。Qwen では明示 reset 時刻を含む平文が
# 出た場合の汎用パーサとして温存する（idd-claude #416 由来）。
#
# 入力:
#   $1 = 1 行の平文メッセージ（例: "... resets 7:40pm (Asia/Tokyo)"）
# 出力:
#   stdout: UNIX epoch (integer) on success / 空文字列 on failure
#   return: 0 = epoch 取得成功 / 1 = 失敗（reset 欠落 fallback）
#
# 解決ロジック: `resets <HH:MM[am|pm]?>` と任意の `(<TZ>)` を抽出し、TZ 付き GNU date で
# 当日同時刻の epoch を解決。過去なら +86400 で翌日扱い。GNU date 専用（macOS BSD date は
# 本パス未対応で fallback）。
qa_parse_session_limit_reset() {
  local line="$1"
  local time_str=""
  local tz=""
  local now_epoch reset_epoch out

  # bash の `[[ =~ ]]` 内では `\(` がパースエラーになるため正規表現を変数で渡す。
  local re_with_tz='resets[[:space:]]+([0-9]{1,2}(:[0-9]{2})?[[:space:]]*([aApP][mM])?)[[:space:]]*\(([^)]+)\)'
  local re_no_tz='resets[[:space:]]+([0-9]{1,2}(:[0-9]{2})?[[:space:]]*([aApP][mM])?)'
  if [[ "$line" =~ $re_with_tz ]]; then
    time_str="${BASH_REMATCH[1]}"
    tz="${BASH_REMATCH[4]}"
  elif [[ "$line" =~ $re_no_tz ]]; then
    time_str="${BASH_REMATCH[1]}"
    tz=""
  else
    return 1
  fi

  # 余計な空白を圧縮（`7:40 PM` → `7:40PM`。GNU date は両方受理する）。
  time_str=$(printf '%s' "$time_str" | tr -d '[:space:]')
  if [ -z "$time_str" ]; then
    return 1
  fi

  if [ -n "$tz" ]; then
    out=$(TZ="$tz" date -d "$time_str" +%s 2>/dev/null)
    now_epoch=$(TZ="$tz" date +%s 2>/dev/null)
  else
    out=$(date -d "$time_str" +%s 2>/dev/null)
    now_epoch=$(date +%s 2>/dev/null)
  fi

  if ! [[ "$out" =~ ^[0-9]+$ ]] || ! [[ "$now_epoch" =~ ^[0-9]+$ ]]; then
    return 1
  fi
  reset_epoch="$out"

  # 解決 epoch が現在より過去なら翌日 +86400、未来ならそのまま採用。
  if [ "$reset_epoch" -lt "$now_epoch" ]; then
    reset_epoch=$((reset_epoch + 86400))
  fi
  printf '%s' "$reset_epoch"
  return 0
}

# Qwen 適応の cooldown 秒数を検証済み整数で返す（純粋関数）。
# 明示 reset 時刻を欠く持続枯渇検出時に `now + cooldown` を fallback reset epoch とするために
# 使う。未設定 / 非整数 / 0 以下は既定 900（15 分）に正規化する（安全側 = 過小 cooldown で
# 即再 pickup し quota を再燃させない側）。config で QUOTA_AWARE_DEFAULT_COOLDOWN_SEC を
# 上書き可能。
qa_default_cooldown_sec() {
  local c="${QUOTA_AWARE_DEFAULT_COOLDOWN_SEC:-900}"
  case "$c" in
    ''|*[!0-9]*) c=900 ;;
    *) [ "$c" -le 0 ] && c=900 ;;
  esac
  printf '%s' "$c"
}

# stdin の qwen CLI 出力 stream を fold し、quota 枯渇イベントを検出して
# `<detection_path>\t<reset_epoch>` 形式の TSV を 1 検出 1 行で stdout に出力する（Qwen 適応）。
#
# 検出経路（detection_path フィールド値）:
#   - `qwen_quota_exhausted`  : is_error==true かつ 429 相当 status / quota 系エラー識別子を
#                               持つ result / error イベント（Qwen / OpenAI 互換の一次経路）
#   - `rate_limit_event_v2`   : idd-claude 互換 `type==rate_limit_event` かつ
#                               `rate_limit_info.status == "rejected"`
#   - `rate_limit_event_v1`   : idd-claude 互換 `type==rate_limit_event` かつ `status == "exceeded"`
#   - `synthetic_429_result`  : idd-claude 互換 `type==result` かつ `is_error==true` かつ
#                               `api_error_status == 429`
#   - `qwen_quota_plain`      : 非 JSON 早期 exit 行のうち API エラー識別子を含む行（保守的検出）
#
# Reset 時刻: 明示フィールド（rate_limit_info.resetsAt / .resets_at / .reset_at / top-level 同名 /
#   retry_after / retryDelay 秒）があればそれを epoch 化。無ければ `now + cooldown` を採用する。
#   epoch は常に数値で出力する（Qwen は reset 不明でも needs-quota-wait ゲートに載せるため / Qwen 適応）。
#
# 出力契約（idd-claude と一致）:
#   - 1 検出 1 行: `<detection_path>\t<epoch>`（epoch は `^[0-9]+$`）
#   - 解析失敗（非 JSON / schema 違い）の行は無視して継続
#   - 同一 stream に複数検出があっても全件出力（呼び出し側で `tail -1` 等を選択）
#
# 実装メモ: jq は default だと stdin を "concatenated JSON" として一括 parse するため、
# 無効な 1 行があると stream 全体が fatal で止まる。stream を停止させない要件を満たすため
# `-R`（raw input）で 1 行ずつ受け取り、各行を `try fromjson catch null` で個別 parse する。
# 平文経路は stdin を一時バッファに保持して 2 pass（JSON pass + 平文 pass）で走査する。
qa_detect_rate_limit() {
  # stdin を 1 度だけ全行読み出して buffer に保持する（jq pass と平文 pass に同じ入力を流す）。
  local buf
  buf=$(cat)

  local cooldown
  cooldown=$(qa_default_cooldown_sec)

  # ── Pass 1: JSON 検出経路（qwen_quota_exhausted / rate_limit_event_v2/v1 / synthetic_429_result）──
  # shellcheck disable=SC2016  # 単一引用符内は jq プログラム。$line/$j 等は jq 変数（bash 展開ではない）
  printf '%s' "$buf" | jq -R -r --argjson cooldown "$cooldown" '
    # 入力 1 行を JSON object に折りたたむ。fromjson 失敗 / 非 object は捨てる。
    . as $line
    | (try ($line | fromjson) catch null)
    | select(type == "object") as $j

    # ── 429 相当の status コード候補（数値 or "429" 文字列）を収集 ──
    | ( [ $j.api_error_status?, $j.status_code?, $j.code?,
          ($j.error? | objects | .code?),
          ($j.error? | objects | .status_code?) ]
        | map(select(. != null)) ) as $codes
    | ( ($codes | any(. == 429 or . == "429")) ) as $has_429

    # ── quota 系エラー識別子を error オブジェクト / subtype / result 本文から収集 ──
    | ( [ ($j.error? | objects | .status?),
          ($j.error? | objects | .type?),
          ($j.error? | objects | .message?),
          $j.subtype?, $j.result? ]
        | map(select(type == "string")) | map(ascii_downcase) | join(" ") ) as $errtext
    | ( ($errtext | test("resource_exhausted|insufficient_quota|rate.?limit|too many requests|quota exceeded")) ) as $has_quota_text
    | ( ($j.is_error? == true) and ($has_429 or $has_quota_text) ) as $qwen_quota

    # ── detection_path 判定（先頭優先。idd-claude 互換経路を先に、汎用 Qwen 経路を後に）──
    | (
        if ($j.type? == "rate_limit_event")
           and ((($j.rate_limit_info? // {}) | .status?) == "rejected") then
          "rate_limit_event_v2"
        elif ($j.type? == "rate_limit_event")
             and ($j.status? == "exceeded") then
          "rate_limit_event_v1"
        elif ($j.type? == "result")
             and ($j.is_error? == true)
             and $has_429 then
          "synthetic_429_result"
        elif $qwen_quota then
          "qwen_quota_exhausted"
        else
          empty
        end
      ) as $path

    # ── reset epoch 候補: 明示フィールド（ネスト → top → retry 秒）→ fallback（now + cooldown）──
    | ( ($j.rate_limit_info? // {}) | (.resetsAt // .resets_at // .reset_at // null) ) as $nested
    | ( $j | (.resetsAt // .reset_at // .resets_at // null) ) as $top
    | ( $j.retry_after // $j.retryAfter // ($j.error? | objects | .retry_after?)
          // $j.retryDelay // ($j.error? | objects | .retryDelay?) // null ) as $retry
    | ( if $nested != null then $nested elif $top != null then $top else null end ) as $raw_reset
    | (
        if $raw_reset != null then
          ( if ($raw_reset | type) == "number" then ($raw_reset | floor)
            elif ($raw_reset | type) == "string" then
              (try ($raw_reset | fromdateiso8601)
                catch (try ($raw_reset | tonumber | floor) catch null))
            else null end )
        elif $retry != null then
          (try (($retry | tonumber) + now | floor) catch null)
        else null end
      ) as $epoch_num

    # epoch は常に数値で出力（明示値が取れなければ now + cooldown）。
    | ( if $epoch_num != null then ($epoch_num | tostring) else ((now + $cooldown) | floor | tostring) end ) as $epoch_str

    | "\($path)\t\($epoch_str)"
  ' 2>/dev/null

  # ── Pass 2: 平文 API エラー識別子検出（非 JSON 早期 exit / 保守的）──
  # 自由文プロンプト出力での偽陽性を避けるため、汎用語ではなく API エラー識別子の固定
  # トークンに限定してマッチする。reset は明示 `resets <time>` があれば採用、無ければ
  # now + cooldown を fallback とする（常に数値 epoch）。
  local now_epoch fallback_epoch
  now_epoch=$(date +%s 2>/dev/null || echo 0)
  fallback_epoch=$((now_epoch + cooldown))

  local plain_line
  while IFS= read -r plain_line; do
    [ -z "$plain_line" ] && continue
    # JSON 行は Pass 1 が既に判定済み。トークンが JSON error オブジェクト内に現れる行を
    # ここで二重検出して fallback epoch で上書きしないよう、valid JSON 行は skip する。
    if printf '%s' "$plain_line" | jq -e . >/dev/null 2>&1; then
      continue
    fi
    local epoch=""
    if epoch=$(qa_parse_session_limit_reset "$plain_line"); then
      printf 'qwen_quota_plain\t%s\n' "$epoch"
    else
      printf 'qwen_quota_plain\t%s\n' "$fallback_epoch"
    fi
  done < <(printf '%s' "$buf" | grep -E -i 'RESOURCE_EXHAUSTED|insufficient_quota|rate_limit_exceeded' 2>/dev/null || true)
}

# 1 ステージ分の qwen 実行を横断ラップする Stage Wrapper（idd-claude qa_run_claude_stage の
# Qwen 版 / 命名置換表 claude→qwen）。M6-2（#78）で全ステージ（Triage / design / per-task
# implementer|redo|reviewer / impl-pipeline StageA〜C / Reviewer / Debugger）を core_utils.sh の
# qwen_run_stage_quota_aware 経由で本 wrapper に **配線済み**。本 wrapper は内側コマンド（tee 抑止版
# qwen_run_stage）を tee + qa_detect_rate_limit へ通し、quota 検出時に exit 99 を返す。
# failed-recovery は独自 wrapper + qa_detect_rate_limit を使う（qa_run_qwen_stage は経由しない）。
#
# 引数: <stage_label> <reset_file> -- <cmd...>
# Returns:
#   0     : qwen 正常終了 + quota 検出なし（既存挙動互換）
#   99    : quota 検出（reset epoch が $reset_file に書かれている）
#   N≠0,99: qwen 自体の非ゼロ exit（quota 以外の失敗、既存フロー委譲）
#
# 副作用:
#   - $LOG（呼び出し側で設定済み）に stream 出力を追記
#   - $reset_file は空（quota 検出なし）または epoch 1 行
qa_run_qwen_stage() {
  local stage_label="$1"
  local reset_file="$2"
  shift 2
  # 引数 separator '--' を skip
  if [ "${1:-}" = "--" ]; then
    shift
  fi

  # stage 実行前の $LOG 行数を offset として記録し、実行後に本 stage が追記した範囲のみから
  # token usage を抽出する。token-usage.sh 未ロード環境でも従来挙動で完走するよう declare -F guard。
  local _tu_offset=0
  if declare -F tu_mark_log_offset >/dev/null 2>&1; then
    _tu_offset=$(tu_mark_log_offset)
  fi

  # opt-out: 既存挙動の素通し実行。tee も解析も走らない（NFR 2.1）。
  if [ "${QUOTA_AWARE_ENABLED:-true}" != "true" ]; then
    local _tu_rc=0
    set +e
    "$@"
    _tu_rc=$?
    set -e
    if declare -F tu_report_stage_usage >/dev/null 2>&1; then
      tu_report_stage_usage "$stage_label" "$_tu_offset" || true
    fi
    return "$_tu_rc"
  fi

  # opt-in: stream を tee で 2 系統に分岐（$LOG への append / qa_detect_rate_limit への pipe）。
  : > "$reset_file"
  local detect_file="${reset_file}.detect"
  : > "$detect_file"
  qa_log "stage start label=$stage_label"

  # set +e/-e で囲って pipefail 起因の即時 exit を抑止し、PIPESTATUS[0] = qwen 本体 exit code を
  # 確実に取り出す（`|| true` は PIPESTATUS を 0 で上書きするため使えない）。
  local qwen_rc=0
  set +e
  "$@" 2>&1 | tee -a "$LOG" | qa_detect_rate_limit > "$detect_file"
  local _qa_pipestatus=("${PIPESTATUS[@]}")
  set -e
  qwen_rc="${_qa_pipestatus[0]:-0}"

  # stage 単位の token usage を $LOG へ 1 行追記（fail-open / 観測のみ / 検出解釈より先に呼ぶ）。
  if declare -F tu_report_stage_usage >/dev/null 2>&1; then
    tu_report_stage_usage "$stage_label" "$_tu_offset" || true
  fi

  # 検出 TSV を解釈する。epoch を持つ検出のうち最新行を採用 → exit 99 経路（reset 永続化に必要）。
  if [ -s "$detect_file" ]; then
    local _epoch_line _path _epoch
    _epoch_line=$(awk -F '\t' 'NF >= 2 && $2 ~ /^[0-9]+$/ { last = $0 } END { print last }' "$detect_file")
    if [ -n "$_epoch_line" ]; then
      _path="${_epoch_line%%$'\t'*}"
      _epoch="${_epoch_line#*$'\t'}"
      _epoch=$(printf '%s' "$_epoch" | tr -d '[:space:]')
      printf '%s\n' "$_epoch" > "$reset_file"
      qa_log "stage detected exceeded label=$stage_label path=${_path} reset_epoch=$_epoch"
      rm -f "$detect_file"
      return 99
    fi

    # epoch 付き検出ゼロだが検出経路だけは観測できたケース（Qwen 適応で epoch は常に数値の
    # ため通常到達しないが、構造 parity のため温存）。
    local _last_line
    _last_line=$(tail -1 "$detect_file")
    _path="${_last_line%%$'\t'*}"
    qa_warn "stage detected without reset label=$stage_label path=${_path} (既存フローに委譲 / qwen_rc=$qwen_rc)"
    : > "$reset_file"
  fi
  rm -f "$detect_file"
  return "$qwen_rc"
}

# reset 予定時刻のローカル永続化ファイル（idd-claude #169）。
# repo slug 単位で分離済みの $LOG_DIR 配下に Issue 番号 keyed の JSON で永続化する。
# JSON 形状: { "<issue_number>": <reset_epoch_int>, ... }（1 Issue 最新値 1 件）。
QUOTA_RESET_STATE_FILE="${QUOTA_RESET_STATE_FILE:-$LOG_DIR/quota-reset-times.json}"

# reset 予定時刻をローカルファイルへ Issue 番号 keyed で永続化する。Issue body への書き込みは
# 一切行わない。書込はアトミック（temp file → mv）。
#
# Args: $1 = issue number, $2 = reset epoch (integer)
# Return: 0 = persisted, 1 = failure (warn only, do not fail caller)
qa_persist_reset_time() {
  local issue_number="$1"
  local epoch="$2"

  # 不正な epoch（数値以外）は永続化しない。
  if ! [[ "$epoch" =~ ^[0-9]+$ ]]; then
    return 1
  fi

  # 永続化先ディレクトリを確保（$LOG_DIR は通常起動時に mkdir 済みだが防御的に）。
  local state_dir
  state_dir=$(dirname "$QUOTA_RESET_STATE_FILE")
  if ! mkdir -p "$state_dir" 2>/dev/null; then
    return 1
  fi

  # 既存ファイルを基に Issue 番号 key を upsert する。ファイル不在 / 破損時は空 object から初期化。
  local base_json="{}"
  if [ -f "$QUOTA_RESET_STATE_FILE" ]; then
    local existing
    if existing=$(jq -e '.' "$QUOTA_RESET_STATE_FILE" 2>/dev/null); then
      base_json="$existing"
    fi
  fi

  # アトミック書込: temp file に出力 → mv で置換（同一ディレクトリに作り mv を atomic に保つ）。
  local tmp_file
  if ! tmp_file=$(mktemp "${QUOTA_RESET_STATE_FILE}.XXXXXX" 2>/dev/null); then
    return 1
  fi
  if ! printf '%s' "$base_json" | jq \
      --arg num "$issue_number" \
      --argjson epoch "$epoch" \
      '. + {($num): $epoch}' > "$tmp_file" 2>/dev/null; then
    rm -f "$tmp_file"
    return 1
  fi
  if ! mv -f "$tmp_file" "$QUOTA_RESET_STATE_FILE" 2>/dev/null; then
    rm -f "$tmp_file"
    return 1
  fi
  return 0
}

# Issue 番号に対応する reset epoch を返す。
# 読取順: 1) ローカルファイル（優先） 2) Issue body の hidden marker
# `<!-- idd-qwen:quota-reset:<epoch>:v1 -->`（移行期フォールバック）。
# 破損ファイル / 不正値 / 双方不在いずれの場合も数値以外を返さず return 1。
#
# Args: $1 = issue number
# Stdout: epoch (integer) on success, empty on failure
# Return: 0 = found, 1 = absent or malformed (caller must skip removal)
qa_load_reset_time() {
  local issue_number="$1"

  # 1) ローカルファイル優先。破損ファイルは jq -e が非 0 で抜けフォールバックに進む。
  if [ -f "$QUOTA_RESET_STATE_FILE" ]; then
    local local_epoch
    local_epoch=$(jq -er --arg num "$issue_number" \
      '.[$num] | select(type == "number") | floor | tostring' \
      "$QUOTA_RESET_STATE_FILE" 2>/dev/null)
    if [[ "$local_epoch" =~ ^[0-9]+$ ]]; then
      printf '%s' "$local_epoch"
      return 0
    fi
  fi

  # 2) フォールバック: Issue body の hidden marker（移行期）。
  local body
  if ! body=$(gh issue view "$issue_number" --repo "$REPO" --json body --jq '.body' 2>/dev/null); then
    return 1
  fi
  local epoch
  epoch=$(printf '%s' "$body" \
    | sed -nE 's/.*<!-- idd-qwen:quota-reset:([0-9]+):v1 -->.*/\1/p' \
    | tail -1)
  if [[ "$epoch" =~ ^[0-9]+$ ]]; then
    printf '%s' "$epoch"
    return 0
  fi
  return 1
}

# escalation コメント本文を組み立てる（純粋関数 / 副作用なし）。
# Args: $1 = stage label, $2 = epoch, $3 = ISO 8601 string
# Stdout: コメント本文（markdown）
qa_build_escalation_comment() {
  local stage_label="$1" epoch="$2" iso8601="$3"
  cat <<EOF
## ⏸️ Qwen quota exceeded（quota wait）

watcher が \`${stage_label}\` 実行中に qwen CLI から持続的なレート制限（429 / quota 枯渇）を検知しました。
CLI 内リトライ（\`QWEN_CODE_UNATTENDED_RETRY=1\`）でも吸収できなかったため、当該 Issue を一時的に
**\`${LABEL_NEEDS_QUOTA_WAIT:-needs-quota-wait}\`** 状態にしています。quota が reset された後、watcher が
自動的に通常 pickup ループへ戻します。

### 検知情報

- 検知 Stage: \`${stage_label}\`
- reset 予定時刻 (UNIX epoch): \`${epoch}\`
- reset 予定時刻 (ISO 8601): \`${iso8601}\`
- 適用 grace 秒数: \`${QUOTA_RESUME_GRACE_SEC}\` 秒（reset 後この秒数を経過するまで pickup を抑止）

### 自動復帰の条件

- 次サイクルの Quota Resume Processor が、現在時刻が \`reset 予定時刻 + grace\` を超えていることを
  検知すると、\`${LABEL_NEEDS_QUOTA_WAIT:-needs-quota-wait}\` ラベルを自動除去します
- ラベル除去後の cron tick で Dispatcher が通常 pickup 候補として再選定します
- \`${LABEL_FAILED:-qwen-failed}\` ラベルは付与していません（quota 起因と他失敗の混同を避けるため）

### 手動介入したい場合

- 即時再開: \`${LABEL_NEEDS_QUOTA_WAIT:-needs-quota-wait}\` ラベルを手動で外すと次サイクルで pickup されます
- quota 起因でないと判断する場合: \`${LABEL_NEEDS_QUOTA_WAIT:-needs-quota-wait}\` を \`${LABEL_FAILED:-qwen-failed}\` に
  手動付け替えしてください（reset 予定時刻は watcher 環境内のローカルファイルに保持されており、Issue body の編集は不要です）

---

_本コメントは Quota-Aware Watcher が自動投稿しました。_
EOF
}

# ─── build_partial_escalation_comment <status_code> <impl_notes_path> <tasks_md_path> <branch> ───
#
# Partial Status Gate（idd-claude #148）のエスカレーションコメント本文を組み立てる純粋関数。
# 副作用なし。本関数は stdout に markdown 本文を出力するのみで、`gh issue comment` 呼出は
# 呼出側の責務。impl-pipeline.sh の impl_pipeline_init が declare -F guard で本実装を検出して
# 縮退 shim を設置しない（quota-aware.sh は impl-pipeline.sh より前に source される）。
#
# 入力:
#   $1 = status_code    ("partial_blocked" または "partial_overrun")
#   $2 = impl_notes_path (Halt 理由抽出元 / impl-notes.md)
#   $3 = tasks_md_path   (残タスク fallback / tasks.md)
#   $4 = branch          (push 済み branch 名)
build_partial_escalation_comment() {
  local status_code="$1"
  local impl_notes_path="$2"
  local tasks_md_path="$3"
  local branch="$4"

  # ── status 別のタイトル ──
  local title
  case "$status_code" in
    partial_blocked)
      title="⏸️ Developer が partial_blocked を報告しました（外部依存で進行不能）"
      ;;
    partial_overrun)
      title="⏸️ Developer が partial_overrun を報告しました（turn budget 残量不足）"
      ;;
    *)
      title="⏸️ Developer が partial 状態を報告しました（${status_code}）"
      ;;
  esac

  # ── Halt 理由抽出（impl-notes.md の `## Partial Halt Reason` セクション本文） ──
  local halt_reason=""
  if [ -f "$impl_notes_path" ]; then
    halt_reason=$(awk '
      /^## Partial Halt Reason[[:space:]]*$/ { in_section=1; next }
      in_section && /^## / { exit }
      in_section { print }
    ' "$impl_notes_path" 2>/dev/null || true)
  fi
  if [ -z "$halt_reason" ]; then
    halt_reason="(impl-notes.md に \`## Partial Halt Reason\` セクションが見つかりませんでした)"
  fi

  # ── push 済み commit 一覧（${BASE_BRANCH}..HEAD） ──
  local commit_list=""
  if [ -n "${REPO_DIR:-}" ] && [ -d "$REPO_DIR/.git" ]; then
    commit_list=$(git -C "$REPO_DIR" log --oneline "${BASE_BRANCH}..HEAD" 2>/dev/null || true)
  fi
  if [ -z "$commit_list" ]; then
    commit_list="(${BASE_BRANCH}..HEAD に commit がありません / または git log 取得に失敗しました)"
  fi

  # ── 残タスク一覧（impl-notes.md `## Pending Tasks` 優先、なければ tasks.md fallback） ──
  local pending=""
  if [ -f "$impl_notes_path" ]; then
    pending=$(awk '
      /^## Pending Tasks[[:space:]]*$/ { in_section=1; next }
      in_section && /^## / { exit }
      in_section { print }
    ' "$impl_notes_path" 2>/dev/null || true)
  fi
  if [ -z "$pending" ] && [ -f "$tasks_md_path" ]; then
    pending=$(grep -E '^- \[ \]\*? ' "$tasks_md_path" 2>/dev/null || true)
  fi
  if [ -z "$pending" ]; then
    pending="(残タスクが特定できませんでした。\`${SPEC_DIR_REL:-docs/specs/<N>-<slug>}/tasks.md\` を直接確認してください)"
  fi

  # ── 本文組立（heredoc） ──
  cat <<EOF
<!-- idd-qwen:partial-status:${status_code} -->

## ${title}

watcher が Stage A 完了直後の Partial Status Gate で Developer の自己宣言を検出しました。
当該 Issue は \`${LABEL_NEEDS_DECISIONS:-needs-decisions}\` 状態に切り替わり、人間判断（依存解消 / Issue 分割 /
手動続行）を仰ぐフローに入ります。Reviewer は **起動されません**。

### 検知情報

- 報告された status code: \`${status_code}\`
- 対象 branch: \`${branch}\`
- 対象 Issue: #${NUMBER:-(unknown)}

## Halt 理由

${halt_reason}

## Push 済み commit 一覧

\`\`\`
${commit_list}
\`\`\`

## 残タスク一覧

\`\`\`
${pending}
\`\`\`

## 推奨アクション

partial の種別に応じて以下のいずれかを選択してください:

- **依存 Issue を先に進める**: \`partial_blocked\` で halt 理由が「未 merge の依存 Issue」の
  場合は、当該 Issue を先に解決後、本 Issue の \`${LABEL_NEEDS_DECISIONS:-needs-decisions}\` を除去して再 pickup させる
- **Issue を分割する**: 残タスクが本 Issue の本来 scope を超えていると判断した場合、サブ Issue
  を起票して残タスクを移送し、本 Issue は close または scope を縮小して continue
- **手動で続行する**: \`partial_overrun\` で turn budget 不足だった場合、当該 branch を手動
  checkout して残タスクを実装し、commit + push 後に \`${LABEL_NEEDS_DECISIONS:-needs-decisions}\` を除去する

## 次の手順

人間判断で対処方針を決めた後、Issue から \`${LABEL_NEEDS_DECISIONS:-needs-decisions}\` ラベルを除去してください。
次の watcher サイクルで本 Issue は通常 pickup 候補として再評価され、自動進行が再開されます。

---

_本コメントは Partial Status Gate が自動投稿しました。_
EOF
}

# quota 検知時の副作用（永続化 → ラベル付け替え → escalation コメント → ログ）を
# 1 関数で原子的に実行する。`qwen-failed` は **付与しない**。
#
# Args: $1 = issue number, $2 = stage label, $3 = reset epoch
# Return: 0 always（副作用失敗は warn でログ、呼び出し側はラベル付与済み前提で続行）
qa_handle_quota_exceeded() {
  local issue_number="$1" stage_label="$2" epoch="$3"
  local iso8601
  iso8601=$(qa_format_iso8601 "$epoch")

  # 1. 永続化（失敗してもラベル付与に進む。次 tick で再判定可能）。
  if qa_persist_reset_time "$issue_number" "$epoch"; then
    qa_log "reset persisted issue=#$issue_number stage=$stage_label reset_epoch=$epoch file=$QUOTA_RESET_STATE_FILE"
  else
    qa_warn "issue=$issue_number stage=$stage_label reset_epoch=$epoch reset 永続化に失敗（ラベル付与は継続）"
  fi

  # 2. ラベル付け替え（qwen-claimed / qwen-picked-up を除去 → needs-quota-wait 付与。
  #    qwen-failed は付与しない）。
  if ! gh issue edit "$issue_number" --repo "$REPO" \
      --remove-label "$LABEL_CLAIMED" \
      --remove-label "$LABEL_PICKED" \
      --add-label "$LABEL_NEEDS_QUOTA_WAIT" >/dev/null 2>&1; then
    qa_warn "issue=$issue_number stage=$stage_label ラベル付け替えに失敗"
  fi

  # 3. escalation コメント。
  local comment_body
  comment_body=$(qa_build_escalation_comment "$stage_label" "$epoch" "$iso8601")
  if ! gh issue comment "$issue_number" --repo "$REPO" --body "$comment_body" >/dev/null 2>&1; then
    qa_warn "issue=$issue_number stage=$stage_label escalation コメント投稿に失敗"
  fi

  # 4. ログ（grep 可能形式）。
  qa_log "exceeded issue=#$issue_number stage=$stage_label reset_epoch=$epoch reset_iso=$iso8601 grace_sec=$QUOTA_RESUME_GRACE_SEC"
  return 0
}

# Quota Resume Processor: cron tick 冒頭で `needs-quota-wait` 付き Issue を走査し、
# reset+grace 経過分のラベルを自動除去する。
#
# - opt-out 時は即時 return 0
# - 0 件時は API 1 回で return 0
# - 各 Issue で reset 取得失敗 / 不正値はラベル維持
# - API 失敗は warn 吸収して return 0 を保証
process_quota_resume() {
  if [ "${QUOTA_AWARE_ENABLED:-true}" != "true" ]; then
    return 0
  fi
  qa_log "Resume Processor 開始 (grace=${QUOTA_RESUME_GRACE_SEC}s)"

  local issues_json
  if ! issues_json=$(gh issue list --repo "$REPO" \
        --label "$LABEL_NEEDS_QUOTA_WAIT" --state open \
        --json number --limit 50 2>/dev/null); then
    qa_warn "needs-quota-wait Issue 取得に失敗（後続 Processor 継続）"
    return 0
  fi

  local count
  count=$(printf '%s' "$issues_json" | jq 'length' 2>/dev/null || echo 0)
  if [ "$count" -eq 0 ]; then
    qa_log "対象 Issue なし"
    return 0
  fi

  local now_epoch
  now_epoch=$(date -u +%s)

  local issue_number reset_epoch threshold
  while IFS= read -r issue_number; do
    [ -z "$issue_number" ] && continue
    if ! reset_epoch=$(qa_load_reset_time "$issue_number"); then
      qa_warn "issue=$issue_number reset 時刻読み出し失敗 → ラベル維持"
      continue
    fi
    threshold=$((reset_epoch + QUOTA_RESUME_GRACE_SEC))
    if [ "$now_epoch" -lt "$threshold" ]; then
      qa_log "issue=#$issue_number waiting reset_epoch=$reset_epoch now=$now_epoch wait_sec=$((threshold - now_epoch))"
      continue
    fi
    if gh issue edit "$issue_number" --repo "$REPO" \
        --remove-label "$LABEL_NEEDS_QUOTA_WAIT" >/dev/null 2>&1; then
      qa_log "resumed issue=#$issue_number reset_epoch=$reset_epoch reset_iso=$(qa_format_iso8601 "$reset_epoch") elapsed_sec=$((now_epoch - reset_epoch))"
    else
      qa_warn "issue=$issue_number ラベル除去に失敗（次サイクルで再評価）"
    fi
  done < <(printf '%s' "$issues_json" | jq -r '.[].number')

  return 0
}
