#!/usr/bin/env bash
# stale-pickup-reaper.sh — watcher の Stale Pickup Reaper モジュール
#
# Qwen 適応（idd-claude #379 → idd-qwen M6-1 / strategy.md §2）:
#   1. 命名置換のみ（本モジュールは qwen CLI を起動せず gh / flock / fuser のみ使用）:
#      `claude-picked-up` → `qwen-picked-up` / `claude-claimed` → `qwen-claimed` /
#      `claude-failed` → `qwen-failed`（いずれもコメント文言。ラベル実体は $LABEL_PICKED /
#      $LABEL_CLAIMED / $LABEL_FAILED 変数経由）。marker JSON 配置先は
#      $STALE_PICKUP_REAPER_STATE_DIR（`$HOME/.qwen-issue-watcher/stale-pickup/$REPO_SLUG`）。
#   2. 3 観点 AND 判定（marker 経過時間 / slot ロック保持 / セッション存在）・誤爆防止の
#      safety fallback は Claude 非依存のためロジック無変更で温存する。
#
# 用途:
#   watcher セッションがクラッシュ / OOM / マシン再起動などで異常終了したとき、
#   `qwen-picked-up` / `qwen-claimed` ラベルが Issue に残り続け、dispatcher が
#   「処理中」とみなして候補から永久除外する停止状態を、3 観点（marker 経過時間 /
#   slot ロック保持 / セッション存在）の AND 判定で「非アクティブ」と確定した Issue
#   についてのみ `auto-dev` 状態へ自動復帰させる Stale Pickup Reaper を集約する。
#   failed-recovery (#359) が `qwen-failed` のみを扱う構造の gap を埋める位置付け。
#
#   - sr_is_enabled    : 単独 opt-in gate（STALE_PICKUP_REAPER_ENABLED=true 厳密一致）
#   - sr_marker_path   : marker JSON の絶対パスを返す純粋関数
#   - sr_load_marker   : marker JSON 読み出し（不在 / parse 失敗で `{}` を返す fail-open）
#   - sr_save_marker   : marker JSON の atomic write（mktemp → mv -f）
#
#   - sr_fetch_candidates  : 候補列挙（label filter / qwen-picked-up + qwen-claimed）
#
#   - sr_check_marker_age : marker.first_seen_at の経過時間を閾値判定（観点 1）
#   - sr_check_slot_lock  : slot lock file の保持状態を flock で観測（観点 2）
#   - sr_check_session    : lock 保持 pid の生存を kill -0 で観測（観点 3）
#   - sr_is_active        : 3 観点 AND 結合（全観点 rc=0 のときのみ inactive 確定）
#
#   - sr_revert_to_auto_dev      : ラベル除去 + auto-dev 残存確認（同サイクル冪等）
#   - process_stale_pickup_reaper : watcher 本体からの単一エントリ（fail-continue / 戻り値常に 0）
#
# 配置先:
#   $HOME/bin/modules/stale-pickup-reaper.sh（install.sh が local-watcher/bin/modules/ から配置する）
#
# 依存:
#   - 本モジュールは issue-watcher.sh 本体から `source` される前提（単体起動しない）。
#   - `set -euo pipefail` は本体側で宣言済みのため、本モジュールでは宣言せず関数定義のみを持つ。
#   - ロガー（sr_log / sr_warn / sr_error）は core_utils.sh にあるため本モジュールでは
#     再定義しない（task 1 で追加済み）。
#   - グローバル変数（$STALE_PICKUP_REAPER_ENABLED / $STALE_PICKUP_REAPER_THRESHOLD_MINUTES /
#     $STALE_PICKUP_REAPER_STATE_DIR / $STALE_PICKUP_REAPER_MAX_ISSUES /
#     $STALE_PICKUP_REAPER_GH_TIMEOUT）は本体冒頭の Config ブロックで定義済み
#     （task 1 で追加済み）。bash の遅延束縛により呼び出し時に解決される。
#   - 外部 CLI: jq / mktemp（永続化レイヤ）/ gh / date / flock / fuser / lsof（後続 task）。
#   - 関数 prefix `sr_` を namespace として採用する。
#
# セットアップ参照先:
#   README.md（オプション機能一覧 / Stale Pickup Reaper 節）/ install.sh（配置ロジック）
#   設計参照: docs/specs/379-feat-watcher-qwen-picked-up-issue-reap/design.md

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Gate Layer
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Stale Pickup Reaper の単独 opt-in gate（純粋関数 / 副作用なし / Req 1.1〜1.4 /
# NFR 1.1）。`STALE_PICKUP_REAPER_ENABLED=true` 厳密一致のときのみ 0 を返し、それ以外
# （未設定 / 空 / `false` / 0 / True / TRUE / 1 / on / yes / 前後空白 / typo 等）は
# 1 を返して OFF として扱う。Config ブロック側 `case` で値は既に `true` / `false` に
# 正規化されているが、本関数も二重防御として `=true` のみ enabled として読む。
#
# failed-recovery の `fr_is_enabled` と異なり、FULL_AUTO_ENABLED は要求しない単独 gate
# である（design.md "FULL_AUTO_ENABLED 配下に置くか単独 gate か" の判定根拠 1〜3）。
#
# Returns:
#   0 = enabled（処理可）
#   1 = disabled（処理しない）
sr_is_enabled() {
  [ "${STALE_PICKUP_REAPER_ENABLED:-false}" = "true" ] || return 1
  return 0
}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Persistence Layer
#
# 各候補 Issue ごとに 1 ファイルの marker JSON を
# $STALE_PICKUP_REAPER_STATE_DIR/<issue>.json に保存する。failed-recovery (#359) の
# state schema と同じ atomic write + repo-slug 分離方針を採用する（NFR 2.3）。
#
# JSON schema（design.md "Marker State Model" 節）:
#   {
#     "issue": <int>,
#     "first_seen_at": "<ISO 8601 UTC>",
#     "last_seen_at":  "<ISO 8601 UTC>",
#     "last_known_labels": ["qwen-picked-up", "auto-dev", ...],
#     "status": "observing" | "reverted",
#     "revert_at": "<ISO 8601 UTC or empty>"
#   }
#
#   - first_seen_at: SPR が当該 Issue の pickup ラベル滞留を最初に観測した時刻
#                    （= タイムスタンプ marker の起算点）
#   - last_seen_at:  直近の観測時刻（毎サイクル更新）
#   - status:        observing（観測中）/ reverted（既に SPR が auto-dev へ戻した）
#   - revert_at:     revert 実施時刻（status=reverted のときのみ非空、observing は空文字）
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Args: $1 = issue number
# Stdout: 絶対パス（$STALE_PICKUP_REAPER_STATE_DIR/<issue>.json）
# Returns: 0（常に）
sr_marker_path() {
  local issue_number="$1"
  printf '%s/%s.json' "$STALE_PICKUP_REAPER_STATE_DIR" "$issue_number"
}

# Issue 番号に対応する marker JSON を stdout に出力する（NFR 2.2 / NFR 2.3）。
# ファイル不在 / JSON parse 失敗時は安全側 fallback として `{}` を返し、呼出側は
# 既定値（first_seen_at=now, last_known_labels=[] 等）で初期化できる（fail-open）。
#
# Args: $1 = issue number
# Stdout: JSON 全体（不在 / 破損時は `{}`）
# Returns: 0（常に）
sr_load_marker() {
  local issue_number="$1"
  local marker_file
  marker_file=$(sr_marker_path "$issue_number")
  if [ ! -f "$marker_file" ]; then
    printf '%s' "{}"
    return 0
  fi
  # jq -e で parse 失敗時は非 0 終了 → `{}` で fallback
  local content
  if ! content=$(jq -c '.' "$marker_file" 2>/dev/null); then
    printf '%s' "{}"
    return 0
  fi
  printf '%s' "$content"
  return 0
}

# marker JSON を atomic write で永続化する（NFR 2.3 / NFR 3.1）。`mkdir -p` で
# state_dir を冪等確保し、同一 dir 上の `mktemp` で temp file を作成して `mv -f` で
# atomic rename することで、read-modify-write 中の中断でも破損ファイルを残さない。
# すべての値を `jq --arg` / `--argjson` で sanitize（NFR 3.1）。
#
# Args:
#   $1 = issue number (int)
#   $2 = first_seen_at (ISO 8601 UTC string)
#   $3 = last_seen_at  (ISO 8601 UTC string)
#   $4 = labels_json   (JSON array string, 例: '["qwen-picked-up","auto-dev"]')
#   $5 = status        (enum: "observing" | "reverted")
#   $6 = revert_at     (ISO 8601 UTC string、status=observing 時は空文字)
#
# 副作用:
#   - $STALE_PICKUP_REAPER_STATE_DIR を mkdir -p で作成（既存なら no-op）
#   - marker JSON ファイルを atomic に書き換える
#
# Returns: 0 = persisted, 1 = failure (呼出側を落とさない / sr_warn で警告)
sr_save_marker() {
  local issue_number="$1"
  local first_seen_at="$2"
  local last_seen_at="$3"
  local labels_json="$4"
  local status="$5"
  local revert_at="$6"

  # state_dir を冪等確保（既存なら no-op、所有者は cron 実行ユーザー）
  if ! mkdir -p "$STALE_PICKUP_REAPER_STATE_DIR" 2>/dev/null; then
    sr_warn "sr_save_marker: mkdir -p \"$STALE_PICKUP_REAPER_STATE_DIR\" 失敗"
    return 1
  fi

  local marker_file
  marker_file=$(sr_marker_path "$issue_number")

  # labels_json が空 / 非 JSON 配列なら空配列で正規化（NFR 3.1 / fail-safe）。
  # 呼出側が `[]` 既定を渡すケースに加え、想定外入力（空文字 / null / 非配列値）に
  # 対する保険として正規化する。`jq` は空入力に対しても rc=0 で空出力を返すため、
  # 空出力もここで `[]` に倒す（後続 `--argjson` が空文字で失敗するのを防ぐ）。
  local labels_normalized=""
  if [ -n "$labels_json" ]; then
    labels_normalized=$(printf '%s' "$labels_json" | jq -c 'if type == "array" then . else [] end' 2>/dev/null) || labels_normalized=""
  fi
  if [ -z "$labels_normalized" ]; then
    labels_normalized="[]"
  fi

  # marker JSON を組み立てる（全値 --arg / --argjson 経由 / NFR 3.1）。
  local new_marker
  if ! new_marker=$(jq -n \
      --argjson issue "$issue_number" \
      --arg first_seen_at "$first_seen_at" \
      --arg last_seen_at "$last_seen_at" \
      --argjson last_known_labels "$labels_normalized" \
      --arg status "$status" \
      --arg revert_at "$revert_at" \
      '{
        issue: $issue,
        first_seen_at: $first_seen_at,
        last_seen_at: $last_seen_at,
        last_known_labels: $last_known_labels,
        status: $status,
        revert_at: $revert_at
      }' 2>/dev/null); then
    sr_warn "sr_save_marker: JSON 組み立て失敗 issue=$issue_number"
    return 1
  fi

  # atomic write: 同一 dir に temp file → mv -f で rename
  local tmp_file
  if ! tmp_file=$(mktemp "${marker_file}.XXXXXX" 2>/dev/null); then
    sr_warn "sr_save_marker: mktemp 失敗 issue=$issue_number"
    return 1
  fi
  if ! printf '%s\n' "$new_marker" > "$tmp_file" 2>/dev/null; then
    rm -f "$tmp_file"
    sr_warn "sr_save_marker: temp file 書き込み失敗 issue=$issue_number"
    return 1
  fi
  if ! mv -f "$tmp_file" "$marker_file" 2>/dev/null; then
    rm -f "$tmp_file"
    sr_warn "sr_save_marker: atomic rename 失敗 issue=$issue_number"
    return 1
  fi
  return 0
}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Candidate Selection Layer
#
# `qwen-picked-up` / `qwen-claimed` ラベルが残ったままの open Issue を server-side
# filter で列挙し、Stale Pickup Reaper の入力となる候補集合を返す。failed-recovery
# (#359) の `fr_fetch_failed_issues` と同方針の 4 段ガード（timeout / JSON 検証 /
# 空入力 / 非 array fallback）を踏襲し、取得失敗時は空 JSON 配列 `[]` を返して
# `sr_warn` 1 行で警告（fail-continue）。
#
# 関連 AC:
#   - Req 2.1: qwen-picked-up ラベル付き Issue を走査対象とする
#   - Req 2.2: qwen-claimed ラベル付き Issue も走査対象に含める
#   - Req 2.3: 人間判断待ちラベル（needs-decisions / awaiting-design-review /
#              needs-quota-wait / blocked / staged-for-release / hold）を server-side
#              filter で除外
#   - Req 2.4: qwen-failed Issue は failed-recovery の領分のため除外
#   - Req 2.5: server-side label filter のみで走査する（client-side filter 不使用）
#   - NFR 1.2: `--repo` / `--state open` で対象範囲を明示し既存 dispatcher と整合
#   - NFR 3.1: 既存 `LABEL_*` 定数を参照し未定義ラベル文字列の inline 展開を避ける
#   - NFR 5.2: 取得失敗時も非破壊（sr_warn + `[]` 返却 / fail-continue）
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# sr_fetch_candidates: qwen-picked-up / qwen-claimed Issue 群を列挙する。
#
# 仕様:
#   - 2 クエリを発行する（`gh --search` の `label:"A" OR label:"B"` 構文は
#     server-side で安定しないため、1 次条件を分けて発行し jq で結合する方式を
#     採用 / failed-recovery と異なる点）。
#     クエリ 1: `label:"$LABEL_PICKED"` + 除外条件
#     クエリ 2: `label:"$LABEL_CLAIMED"` + 除外条件
#   - 除外条件（両クエリ共通 / Req 2.3, 2.4）:
#       -label:"$LABEL_FAILED"
#       -label:"$LABEL_NEEDS_DECISIONS"
#       -label:"$LABEL_AWAITING_DESIGN"
#       -label:"$LABEL_NEEDS_QUOTA_WAIT"
#       -label:"$LABEL_BLOCKED"
#       -label:"$LABEL_STAGED_FOR_RELEASE"
#       -label:"hold"   # LABEL_HOLD 定数は未定義のため literal で渡す（design.md 準拠）
#   - 取得後、jq で 2 結果を結合 + `unique_by(.number)` で dedup し、`--limit
#     "$STALE_PICKUP_REAPER_MAX_ISSUES"` で truncate（jq 側で `.[0:N]`）。
#   - `timeout "$STALE_PICKUP_REAPER_GH_TIMEOUT"` で外部呼び出しを保護。
#   - 取得失敗（timeout / gh エラー / 非 JSON / 空文字）時は `sr_warn` 1 行 + `[]` 返却。
#
# Stdout: JSON 配列文字列（候補なし / 取得失敗時は `[]`）
# Returns: 0（常に。fail-continue）
sr_fetch_candidates() {
  local exclude_filter
  exclude_filter="-label:\"$LABEL_FAILED\" -label:\"$LABEL_NEEDS_DECISIONS\" -label:\"$LABEL_AWAITING_DESIGN\" -label:\"$LABEL_NEEDS_QUOTA_WAIT\" -label:\"$LABEL_BLOCKED\" -label:\"$LABEL_STAGED_FOR_RELEASE\" -label:\"hold\""

  # クエリ 1: qwen-picked-up 候補
  local picked_json
  if ! picked_json=$(timeout "$STALE_PICKUP_REAPER_GH_TIMEOUT" gh issue list \
      --repo "$REPO" \
      --state open \
      --search "label:\"$LABEL_PICKED\" $exclude_filter" \
      --json number,labels,title,url,updatedAt \
      --limit "$STALE_PICKUP_REAPER_MAX_ISSUES" 2>/dev/null); then
    sr_warn "sr_fetch_candidates: gh issue list 失敗（label:$LABEL_PICKED / timeout または API エラー）"
    echo "[]"
    return 0
  fi
  # 空文字 / 非 JSON は安全側で `[]` に正規化（fr_fetch_failed_issues と同パターン）
  if [ -z "$picked_json" ]; then
    picked_json="[]"
  fi
  if ! printf '%s' "$picked_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    sr_warn "sr_fetch_candidates: gh issue list が JSON 配列を返さなかった（label:$LABEL_PICKED）"
    picked_json="[]"
  fi

  # クエリ 2: qwen-claimed 候補
  local claimed_json
  if ! claimed_json=$(timeout "$STALE_PICKUP_REAPER_GH_TIMEOUT" gh issue list \
      --repo "$REPO" \
      --state open \
      --search "label:\"$LABEL_CLAIMED\" $exclude_filter" \
      --json number,labels,title,url,updatedAt \
      --limit "$STALE_PICKUP_REAPER_MAX_ISSUES" 2>/dev/null); then
    sr_warn "sr_fetch_candidates: gh issue list 失敗（label:$LABEL_CLAIMED / timeout または API エラー）"
    echo "[]"
    return 0
  fi
  if [ -z "$claimed_json" ]; then
    claimed_json="[]"
  fi
  if ! printf '%s' "$claimed_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    sr_warn "sr_fetch_candidates: gh issue list が JSON 配列を返さなかった（label:$LABEL_CLAIMED）"
    claimed_json="[]"
  fi

  # 2 結果を結合 + dedup + truncate（jq で完結 / NFR 3.1: --argjson 経由）
  local merged_json
  if ! merged_json=$(jq -n -c \
      --argjson picked "$picked_json" \
      --argjson claimed "$claimed_json" \
      --argjson limit "$STALE_PICKUP_REAPER_MAX_ISSUES" \
      '($picked + $claimed) | unique_by(.number) | .[0:$limit]' 2>/dev/null); then
    sr_warn "sr_fetch_candidates: jq 結合 / dedup 失敗"
    echo "[]"
    return 0
  fi
  printf '%s' "$merged_json"
  return 0
}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Active Decision Layer
#
# 復旧候補 Issue が「現在もアクティブな処理セッションに握られているか」を 3 観点
# （marker 経過時間 / slot ロック保持 / セッション存在）の AND で判定する。
# 1 つでも「アクティブの可能性あり」を示すと revert 候補から外し、3 観点すべてが
# 「非アクティブ寄り」と確定したときのみ非アクティブと判定する（誤検出回避優先 /
# Req 3.1〜3.5 / NFR 4.1 / NFR 4.2）。
#
# 関連 AC:
#   - Req 3.1: 3 観点 AND で「非アクティブ」確定
#   - Req 3.2: いずれか 1 観点でも「アクティブの可能性あり」なら revert しない
#   - Req 3.3: 判定中の副作用ゼロ（read-only / gh を呼ばない）
#   - Req 3.4: 根拠取得失敗時は「アクティブの可能性あり」として safe-side fallback
#   - Req 3.5: 判定根拠を 1 行ログ（age / lock / sess）で記録
#   - Req 4.2: 経過時間が閾値未満なら復旧対象とせず継続観測
#   - Req 6.3: branch 状態を「アクティブ」根拠にしない（本 layer は branch を見ない）
#   - NFR 4.1: 判定イベント種別と issue 番号を 1 行ログで記録
#   - NFR 4.2: 見送り理由を 1 行ログで記録
#
# 戻り値の語義（design.md "Service Interface" 節と整合）:
#   - sr_check_marker_age:  0=aged (閾値超), 1=fresh (閾値未満 / 不明)
#   - sr_check_slot_lock:   0=no slot lock, 1=some slot lock held, 2=判定不能（権限等）
#   - sr_check_session:     0=no session detected, 1=session may be alive (safe-side 含む)
#   - sr_is_active:         0=active or unknown (keep / 何もしない),
#                           1=inactive (revert へ進む)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# marker.first_seen_at から現在までの経過分数を閾値判定する純粋関数（Req 3.1 観点 1 /
# Req 4.2 / Req 4.4 / NFR 4.1）。
#
# Args: $1 = marker_json (string)
# Returns:
#   0 = aged   (経過時間 >= $STALE_PICKUP_REAPER_THRESHOLD_MINUTES)
#   1 = fresh  (閾値未満 / first_seen_at 不在 / date parse 失敗 / 全て safe-side fresh)
#
# 副作用なし（read-only）。`date` 系の挙動は GNU date（Linux）と BSD date（macOS）の
# 両方を順に試行する。両方失敗時は Req 3.4 の safe-side fallback として fresh 扱い。
sr_check_marker_age() {
  local marker_json="$1"
  local first_seen_at
  first_seen_at=$(printf '%s' "$marker_json" | jq -r '.first_seen_at // empty' 2>/dev/null)
  if [ -z "$first_seen_at" ]; then
    # first_seen_at 不在 / 空文字 → safe-side fresh（初回観測扱い / Req 4.2 と整合）
    return 1
  fi

  # GNU date (Linux) を優先、失敗時 BSD date (macOS) fallback、両方失敗は safe-side fresh
  local first_epoch=""
  first_epoch=$(date -d "$first_seen_at" +%s 2>/dev/null) || first_epoch=""
  if [ -z "$first_epoch" ]; then
    first_epoch=$(date -j -f "%Y-%m-%dT%H:%M:%SZ" "$first_seen_at" "+%s" 2>/dev/null) || first_epoch=""
  fi
  if [ -z "$first_epoch" ]; then
    # date parse 失敗 → safe-side fresh（Req 3.4 / 保守的 fallback）
    return 1
  fi

  local now_epoch
  now_epoch=$(date +%s)
  local age_minutes=$(( (now_epoch - first_epoch) / 60 ))

  if [ "$age_minutes" -ge "$STALE_PICKUP_REAPER_THRESHOLD_MINUTES" ]; then
    return 0  # aged: 閾値超
  fi
  return 1   # fresh: 閾値未満
}

# Slot lock file の保持状態を `flock -n -x` で観測する（Req 3.1 観点 2 / Req 3.4）。
#
# Args: $1 = marker_json (将来拡張用。現状未使用 / 引数を受け取るが解析しない)
# Returns:
#   0 = no slot lock held (全 lock file が `flock -n` で取得成功 = 非アクティブ寄り)
#   1 = some slot lock held (1 つでも `flock -n` で取得失敗 = アクティブの可能性あり)
#   2 = 判定不能（flock binary 不在 等 / Req 3.4 で 1 と同等の safe-side として扱う）
#
# 副作用なし（試行的 flock は -n で non-blocking、true を即解放するため lock を奪わない）。
# lock file glob が 1 つもマッチしないとき（slot lock が一切無い）は rc=0（no lock held）。
sr_check_slot_lock() {
  # 将来拡張用に引数を受け取るが本実装では未参照（SC2034 を `:` 参照で意図的に抑止）
  local _marker_json="${1:-}"
  : "$_marker_json"

  # `flock` binary が無い環境では判定不能 → safe-side（rc=2）
  if ! command -v flock >/dev/null 2>&1; then
    return 2
  fi

  # glob 展開: lock file が無いケースは `*` がそのまま残るため `-f` で実在チェック
  local lockfile
  local some_held=0
  local any_exists=0
  # shellcheck disable=SC2231  # glob 展開を意図する
  for lockfile in "$SLOT_LOCK_DIR/${REPO_SLUG}-slot-"*.lock; do
    [ -f "$lockfile" ] || continue
    any_exists=1
    # `flock -n -x <lockfile> true`: non-blocking で排他取得を試行 → 即 true で解放。
    # 既に他プロセスが排他保持中なら rc != 0（取得失敗 = 保持中）。
    if ! flock -n -x "$lockfile" true 2>/dev/null; then
      some_held=1
      break  # 1 つでも保持中なら結論確定。残りを試行する必要なし
    fi
  done

  if [ "$any_exists" = "0" ]; then
    # lock file が 1 つも存在しない → no lock held
    return 0
  fi
  if [ "$some_held" = "1" ]; then
    return 1  # 1 つでも保持中 = アクティブの可能性あり
  fi
  return 0    # 全 lock file が取得可能 = no slot lock held
}

# Lock file 保持 pid の生存確認で「watcher / qwen セッション存在」を判定する
# （Req 3.1 観点 3 / Req 3.4）。
#
# Args: $1 = marker_json (将来拡張用 / 現状未使用)
# Returns:
#   0 = no session detected (lock file 不在 / 全 pid が非生存)
#   1 = session may be alive (1 件でも pid 生存 / fuser & lsof 不在で判定不能含む safe-side)
#
# 副作用なし（pid 取得・生存確認のみ）。Linux は `fuser`、macOS は `lsof -t` で
# lock file 保持 pid を取得し、`kill -0 <pid>` で生存確認する。fuser / lsof どちらも
# 不在の環境では Req 3.4 の safe-side として rc=1 を返す。
sr_check_session() {
  # 将来拡張用に引数を受け取るが本実装では未参照（SC2034 を `:` 参照で意図的に抑止）
  local _marker_json="${1:-}"
  : "$_marker_json"

  # lock file が一切無いケースは「保持 pid 自体が存在しない」= no session
  local lockfile
  local any_lockfile=0
  for lockfile in "$SLOT_LOCK_DIR/${REPO_SLUG}-slot-"*.lock; do
    [ -f "$lockfile" ] || continue
    any_lockfile=1
    break
  done
  if [ "$any_lockfile" = "0" ]; then
    return 0
  fi

  # pid 取得手段の選定: Linux fuser → macOS lsof の順に試行。両方不在は safe-side。
  local pid_tool=""
  if command -v fuser >/dev/null 2>&1; then
    pid_tool="fuser"
  elif command -v lsof >/dev/null 2>&1; then
    pid_tool="lsof"
  else
    return 1  # fuser / lsof 双方不在 → safe-side（Req 3.4）
  fi

  # 各 lock file から pid を取得し生存確認
  local pids pid
  for lockfile in "$SLOT_LOCK_DIR/${REPO_SLUG}-slot-"*.lock; do
    [ -f "$lockfile" ] || continue
    pids=""
    case "$pid_tool" in
      fuser)
        # `fuser <file>` は stdout に pid を空白区切りで出力（stderr に file 名等を出すため抑止）
        pids=$(fuser "$lockfile" 2>/dev/null || true)
        ;;
      lsof)
        # `lsof -t` は pid のみを改行区切りで出力
        pids=$(lsof -t "$lockfile" 2>/dev/null || true)
        ;;
    esac

    if [ -z "$pids" ]; then
      # この lock file からは pid を取得できなかった → safe-side で「保持の可能性あり」
      # （他 lock file で生存 pid を見つけても結論変わらないので即 return しない / 累積判定）
      # ただし lock file が存在する以上、pid 取得自体ができないのは Req 3.4 の対象として
      # safe-side 寄りに倒す。次の lock file 検査を続けるが、ここで return 1 しても良い。
      return 1
    fi

    for pid in $pids; do
      # pid が数値であることを念のため検証（NFR 3.1 / fuser 出力に他文字混入の保険）
      case "$pid" in
        ''|*[!0-9]*) continue ;;
      esac
      if kill -0 "$pid" 2>/dev/null; then
        return 1  # 1 件でも生存 pid あり = session may be alive
      fi
    done
  done

  # すべての pid が非生存（または lock file 自体が 0 件）→ no session detected
  return 0
}

# 3 観点（marker_age / slot_lock / session）の AND 結合で「非アクティブ」確定を判定する
# （Req 3.1, 3.2, 3.3, 3.4, 3.5 / Req 6.3 / NFR 4.1 / NFR 4.2）。
#
# 戻り値の語義（design.md "Service Interface" / `if sr_is_active` の自然構文）:
#   0 = active or unknown (keep / 復旧アクションを行わない)
#   1 = inactive (revert へ進む)
#
# AND 判定: age == 0 AND lock == 0 AND sess == 0 のときのみ「非アクティブ確定」（return 1）。
# それ以外（いずれか 1 観点でも「アクティブの可能性あり」を示す）は keep（return 0）。
#
# 判定根拠は `sr_log` で 1 行記録（Req 3.5 / NFR 4.1 / NFR 4.2）:
#   非アクティブ確定時: `issue=#N inactive (age>threshold, no slot lock, no session) age=$age lock=$lock sess=$sess`
#   keep 時:            `issue=#N keep age=$age lock=$lock sess=$sess`
#
# Args: $1 = marker_json (string)
sr_is_active() {
  local marker_json="$1"
  local age lock sess
  local issue_id

  # issue 番号を marker JSON から抽出（ログ識別用 / 未含有時は `?` で fallback）
  issue_id=$(printf '%s' "$marker_json" | jq -r '.issue // "?"' 2>/dev/null) || issue_id="?"

  age=0
  sr_check_marker_age "$marker_json" || age=$?
  lock=0
  sr_check_slot_lock "$marker_json" || lock=$?
  sess=0
  sr_check_session "$marker_json" || sess=$?

  if [ "$age" = "0" ] && [ "$lock" = "0" ] && [ "$sess" = "0" ]; then
    sr_log "issue=#$issue_id inactive (age>threshold, no slot lock, no session) age=$age lock=$lock sess=$sess"
    return 1  # inactive 確定 → revert へ
  fi
  sr_log "issue=#$issue_id keep age=$age lock=$lock sess=$sess"
  return 0    # active or unknown → keep
}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Recovery Action Layer
#
# `sr_is_active` で「非アクティブ確定」となった Issue から `qwen-picked-up` /
# `qwen-claimed` を除去し、`auto-dev` の残存を確認・必要なら付与する。branch は
# 一切触らない（Req 6.2 / `git` を呼ばない）。同サイクル内の重複起動は
# `SR_PROCESSED_THIS_CYCLE` in-memory set で防ぐ（NFR 2.1）。
#
# 関連 AC:
#   - Req 3.1 NFR 3.1: issue 番号 `^[0-9]+$` 検証（未信頼入力 sanitize）
#   - Req 5.1: qwen-picked-up 除去
#   - Req 5.2: qwen-claimed 除去
#   - Req 5.3: auto-dev 残存確認 / 欠落時に再付与
#   - Req 5.4: 終端理由 + 経過時間を 1 行ログ記録
#   - Req 5.5: 同一サイクル内の重複呼び出しを idempotent な no-op で吸収
#   - Req 5.6: ラベル除去 / 付与失敗時は中途半端な状態を残さず次サイクル再評価
#   - Req 6.1: branch 不在でも復旧継続（branch を見ない）
#   - Req 6.2: branch 温存（`git` を呼ばない）
#   - NFR 1.2: 既存ラベル契約（remove / add の組み合わせ）を変更しない
#   - NFR 2.1: SR_PROCESSED_THIS_CYCLE で同サイクル重複起動防止
#   - NFR 3.1: gh コマンドは `--` でオプション解釈打ち切り、issue を数値検証
#   - NFR 3.2: secrets をログに出さない
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# 同サイクル内に既に revert 済みの Issue 番号を保持する（NFR 2.1 / Req 5.5）。
# orchestrator 起動の度に bash プロセスごと再初期化されるため、明示 unset は不要。
SR_PROCESSED_THIS_CYCLE="${SR_PROCESSED_THIS_CYCLE:-}"

# 非アクティブ確定 Issue から qwen-picked-up / qwen-claimed を除去し、auto-dev の
# 残存を確認する。1 PATCH で複数 `--remove-label` を発行する既存パターン
# （issue-watcher.sh:4794 等の round=1 defer と同型）に揃える。
#
# Args:
#   $1 = issue number (`^[0-9]+$` を満たす整数)
#   $2 = marker_json  (first_seen_at から経過分数の算出 / prev_labels CSV ログ用)
#
# Returns:
#   0 = reverted（または同サイクル内 2 回目以降の idempotent no-op）
#   1 = failed（gh API 失敗 / 不正な issue 番号 等。caller は marker を observing のまま
#        温存し次サイクルで再評価する / Req 5.6）
#
# 副作用:
#   - gh issue edit を最大 2 回発行する（remove ラベル PATCH / 必要時 add-label PATCH）
#   - SR_PROCESSED_THIS_CYCLE に当該 issue 番号を append（重複起動防止）
#   - sr_log で 1 行（issue / reason / 経過分 / prev_labels）を記録
sr_revert_to_auto_dev() {
  local issue="$1"
  local marker_json="${2:-{\}}"

  # NFR 3.1: issue 番号の数値検証（未信頼入力 sanitize）。
  # 不正値は gh / git に流す前に reject（path 横断・引数注入の予防）。
  case "$issue" in
    ''|*[!0-9]*)
      sr_warn "sr_revert_to_auto_dev: 不正な issue 番号 issue=$(printf '%q' "$issue")（数値以外 / reject）"
      return 1
      ;;
  esac

  # NFR 2.1: 同サイクル内 2 回目以降は idempotent no-op（gh API を 1 回も呼ばない）。
  case " $SR_PROCESSED_THIS_CYCLE " in
    *" $issue "*)
      sr_log "issue=#$issue skip (already processed in this cycle)"
      return 0
      ;;
  esac

  # marker から prev_labels CSV と経過分数を算出（ログ用 / 副作用なし）。
  local prev_labels_csv=""
  prev_labels_csv=$(printf '%s' "$marker_json" | jq -r '
    if (.last_known_labels // null) | type == "array"
    then (.last_known_labels | join(","))
    else ""
    end
  ' 2>/dev/null) || prev_labels_csv=""

  local age_minutes="?"
  local first_seen_at
  first_seen_at=$(printf '%s' "$marker_json" | jq -r '.first_seen_at // empty' 2>/dev/null) || first_seen_at=""
  if [ -n "$first_seen_at" ]; then
    local first_epoch=""
    first_epoch=$(date -d "$first_seen_at" +%s 2>/dev/null) || first_epoch=""
    if [ -z "$first_epoch" ]; then
      first_epoch=$(date -j -f "%Y-%m-%dT%H:%M:%SZ" "$first_seen_at" "+%s" 2>/dev/null) || first_epoch=""
    fi
    if [ -n "$first_epoch" ]; then
      local now_epoch
      now_epoch=$(date +%s)
      age_minutes=$(( (now_epoch - first_epoch) / 60 ))
    fi
  fi

  # 1 回目 PATCH: qwen-picked-up / qwen-claimed を 1 リクエストで除去
  # （round=1 defer / mark_issue_needs_decisions と同型 / Req 5.1, 5.2）。
  if ! gh issue edit "$issue" --repo "$REPO" -- \
      --remove-label "$LABEL_PICKED" \
      --remove-label "$LABEL_CLAIMED" >/dev/null 2>&1; then
    sr_warn "sr_revert_to_auto_dev: issue=#$issue ラベル除去失敗（qwen-picked-up / qwen-claimed）"
    return 1
  fi

  # 2 回目: 現在のラベルを取得し、auto-dev 欠落時のみ付与する（Req 5.3）。
  # 取得失敗時は WARN + 付与 skip（remove が成功している以上、半端な状態は残らない /
  # 次サイクルで dispatcher が auto-dev 不在に気付けば再判定の機会がある / Req 5.6）。
  local labels_json
  if ! labels_json=$(gh issue view "$issue" --repo "$REPO" --json labels 2>/dev/null); then
    sr_warn "sr_revert_to_auto_dev: issue=#$issue 現ラベル取得失敗（auto-dev 付与判定 skip）"
  else
    local has_autodev
    has_autodev=$(printf '%s' "$labels_json" | jq -r --arg trigger "$LABEL_TRIGGER" '
      if (.labels // null) | type == "array"
      then (any(.labels[]; .name == $trigger))
      else false
      end
    ' 2>/dev/null) || has_autodev="false"
    if [ "$has_autodev" != "true" ]; then
      if ! gh issue edit "$issue" --repo "$REPO" -- \
          --add-label "$LABEL_TRIGGER" >/dev/null 2>&1; then
        sr_warn "sr_revert_to_auto_dev: issue=#$issue auto-dev 付与失敗（次サイクル再評価へ）"
        return 1
      fi
    fi
  fi

  # 重複起動防止 set に append（NFR 2.1）。space-separated で idempotent に追加。
  SR_PROCESSED_THIS_CYCLE="$SR_PROCESSED_THIS_CYCLE $issue"
  sr_log "issue=#$issue reverted reason=stale-pickup orphan age=${age_minutes}m prev_labels=$prev_labels_csv"
  return 0
}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Orchestrator Layer
#
# 1 watcher サイクルの SPR エントリ。Gate → Candidate → Marker update → Active 判定 →
# Revert を直列実行し、全例外を fail-continue で吸収する（NFR 5.2）。watcher サイクル
# 全体を絶対に落とさない（戻り値は常に 0）。
#
# 関連 AC:
#   - Req 1.1〜1.4 / NFR 1.1: gate OFF / 不正値で副作用ゼロ（gh stub が 1 回も呼ばれない）
#   - Req 5.5 / NFR 2.1: 同サイクル内重複起動防止（SR_PROCESSED_THIS_CYCLE）
#   - Req 5.6: 例外を sr_warn で吸収して次の候補へ進む（fail-continue）
#   - NFR 5.2: watcher サイクルを落とさない（戻り値常に 0）
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

process_stale_pickup_reaper() {
  # 1 段目 gate: opt-in OFF なら gh API を一切呼ばずに return 0（NFR 1.1）。
  if ! sr_is_enabled; then
    return 0
  fi

  sr_log "process_stale_pickup_reaper: 起動 (THRESHOLD_MINUTES=${STALE_PICKUP_REAPER_THRESHOLD_MINUTES} MAX_ISSUES=${STALE_PICKUP_REAPER_MAX_ISSUES})"

  # 候補列挙（Req 2.x）。失敗時は sr_fetch_candidates が `[]` を返すため fail-continue。
  local candidates_json
  candidates_json=$(sr_fetch_candidates 2>/dev/null || echo "[]")
  if [ -z "$candidates_json" ]; then
    candidates_json="[]"
  fi
  local candidates_count
  candidates_count=$(printf '%s' "$candidates_json" | jq -r 'length' 2>/dev/null || echo "0")
  if ! [[ "$candidates_count" =~ ^[0-9]+$ ]]; then
    candidates_count=0
  fi
  sr_log "process_stale_pickup_reaper: 候補 ${candidates_count} 件"

  local now_iso
  now_iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u '+%Y-%m-%dT%H:%M:%S')

  local i=0
  while [ "$i" -lt "$candidates_count" ]; do
    local issue_number labels_json_compact marker_json first_seen_at
    issue_number=$(printf '%s' "$candidates_json" | jq -r --argjson i "$i" '.[$i].number // empty' 2>/dev/null || echo "")

    # NFR 3.1: 数値以外の issue 番号は skip（後続関数も検証するが orchestrator 段で早期 reject）
    if ! [[ "$issue_number" =~ ^[0-9]+$ ]]; then
      sr_warn "process_stale_pickup_reaper: 不正な issue 番号 index=${i}（skip）"
      i=$((i + 1))
      continue
    fi

    # 2 段目 gate（NFR 2.1）: 既に同サイクル内で revert 処理した Issue は skip。
    case " $SR_PROCESSED_THIS_CYCLE " in
      *" $issue_number "*)
        sr_log "issue=#$issue_number skip (already processed in this cycle)"
        i=$((i + 1))
        continue
        ;;
    esac

    # 候補の labels を `["name1","name2",...]` の JSON 配列文字列に変換（sr_save_marker 引数用）。
    labels_json_compact=$(printf '%s' "$candidates_json" | jq -c --argjson i "$i" '
      [(.[$i].labels // []) | .[].name]
    ' 2>/dev/null) || labels_json_compact="[]"
    if [ -z "$labels_json_compact" ]; then
      labels_json_compact="[]"
    fi

    # marker をロードし first_seen_at / last_seen_at を更新（observing に保存）。
    marker_json=$(sr_load_marker "$issue_number" 2>/dev/null || echo "{}")
    if [ -z "$marker_json" ]; then
      marker_json="{}"
    fi
    first_seen_at=$(printf '%s' "$marker_json" | jq -r '.first_seen_at // empty' 2>/dev/null || echo "")
    if [ -z "$first_seen_at" ]; then
      first_seen_at="$now_iso"
    fi

    if ! sr_save_marker "$issue_number" "$first_seen_at" "$now_iso" "$labels_json_compact" "observing" ""; then
      sr_warn "process_stale_pickup_reaper: issue=#${issue_number} marker save 失敗（next-cycle で再試行）"
      i=$((i + 1))
      continue
    fi

    # 保存後の marker を再ロード（first_seen_at を含む完全な JSON を sr_is_active へ渡す）。
    marker_json=$(sr_load_marker "$issue_number" 2>/dev/null || echo "{}")
    if [ -z "$marker_json" ]; then
      marker_json="{}"
    fi

    # 3 観点 AND 判定（Req 3.1〜3.5）。アクティブの可能性ありなら何もせず次へ。
    if sr_is_active "$marker_json"; then
      i=$((i + 1))
      continue
    fi

    # 非アクティブ確定 → revert（Req 5.x）。失敗時は marker を observing のまま温存。
    if sr_revert_to_auto_dev "$issue_number" "$marker_json"; then
      # 成功時は marker を status=reverted で更新（Req 5.5 の冪等性 / 再観測時の状態識別）。
      if ! sr_save_marker "$issue_number" "$first_seen_at" "$now_iso" "$labels_json_compact" "reverted" "$now_iso"; then
        sr_warn "process_stale_pickup_reaper: issue=#${issue_number} reverted marker save 失敗（実害なし / 次サイクル再保存）"
      fi
    else
      sr_warn "process_stale_pickup_reaper: issue=#${issue_number} revert 失敗（observing のまま温存 / 次サイクル再評価）"
    fi
    i=$((i + 1))
  done

  sr_log "process_stale_pickup_reaper: サマリ candidates=${candidates_count}"
  return 0
}
