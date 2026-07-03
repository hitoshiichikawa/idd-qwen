# idd-qwen 再構築: 移植戦略

> 作成日: 2026-07-03
> 現状分析は [analysis.md](./analysis.md) を参照。

## 1. 基本方針

1. **移植元は idd-claude 一本**(`~/github/idd-claude`)。idd-codex 由来の旧実装は参照しない
   (必要なら git 履歴から参照可能)
2. **アーキテクチャは変更しない**。ディレクトリ構成・モジュール分割・ラベルステートマシン・
   フェーズ順序は idd-claude と 1:1 対応を維持する。将来 idd-claude 側の改善を
   追従移植しやすくするため
3. **Qwen 適応は基盤層に隔離する**。CLI 呼び出し・出力パース・リトライ・モデル選択は
   `core_utils.sh` と `watcher-config.sh` に閉じ込め、上位 50+ モジュールは
   基盤層の関数を呼ぶだけにする(idd-claude も同構造)
4. **Qwen 固有の改善は採用する**: exit code 53/55 によるエラー分類、`--max-wall-time`、
   `QWEN_CODE_UNATTENDED_RETRY`、Triage での `--json-schema`
5. **各 Issue は idd-claude の対応ファイルを明記した「参照移植」**とする。
   ゼロから設計せず、移植元を Read して Qwen 用に適応する

## 2. 命名規約(claude → qwen 置換表)

| idd-claude | idd-qwen |
|---|---|
| `claude` CLI | `qwen` CLI |
| `CLAUDE.md` | `QWEN.md` |
| `.claude/agents/` `.claude/rules/` | `.qwen/agents/` `.qwen/rules/` |
| ラベル `auto-dev`(トリガー) | `auto-dev`(同一) |
| ラベル `claude-claimed` / `claude-picked-up` / `claude-failed` | `qwen-claimed` / `qwen-picked-up` / `qwen-failed` |
| その他ラベル(`needs-decisions`, `ready-for-review` 等 13 種) | 同一(プレフィックスなし) |
| ブランチ `claude/issue-<N>-impl-<slug>` | `qwen/issue-<N>-impl-<slug>` |
| ブランチ `claude/issue-<N>-design-<slug>` | `qwen/issue-<N>-design-<slug>` |
| `~/bin/issue-watcher.sh` | `~/bin/qwen-issue-watcher.sh` |
| `~/.issue-watcher/<slug>.env` | `~/.qwen-issue-watcher/<slug>.env` |
| launchd `com.local.issue-watcher` | `com.local.qwen-issue-watcher` |
| モデル既定 `claude-opus-4-8` 等 | `qwen3-coder-plus` 等(環境変数で差し替え可) |

## 3. Qwen 実行ラッパーの契約(基盤層の中核)

`core_utils.sh` に集約する。全モジュールはこれ経由で Qwen を起動する。

```bash
qwen -p "<prompt>" \
  --approval-mode yolo \
  --model "$STAGE_MODEL" \
  --max-session-turns "$STAGE_MAX_TURNS" \
  --max-wall-time "${STAGE_WALL_TIME:-15m}" \
  --output-format stream-json
# 環境: QWEN_CODE_UNATTENDED_RETRY=1(429/529 は CLI 側でリトライ)
# exit code: 0=成功 / 53=ターン上限 / 55=ツールコール上限 / 130=中断 → 分類して上位に返す
```

## 4. マイルストーン計画

依存順に M0 → M7。M0〜M2 完了で MVP(Issue → 実装 PR の最短パス)が動く。

| マイルストーン | 内容 | 完了時にできること |
|---|---|---|
| **M0 Bootstrap** | ラベル・テンプレート・エージェント定義 | 対象 repo への scaffolding 配置 |
| **M1 基盤** | core_utils / config / メインループ | watcher が起動しポーリングする |
| **M2 コアパイプライン** | triage → dispatch → 実装 → 検証 | **MVP: Issue から実装 PR が自動で出る** |
| **M3 設計パイプライン** | Architect / 設計 PR ゲート | 複雑 Issue の設計 PR フロー |
| **M4 レビュー/イテレーション** | pr-iteration / pr-reviewer / adjudicator | PR の自動レビュー・修正ループ |
| **M5 マージ自動化** | merge-queue / auto-rebase / auto-merge | approve 後の全自動マージ |
| **M6 回復系・opt-in** | failed-recovery / quota / 依存解決ほか | 無人運転の堅牢化 |
| **M7 配布・QA** | インストーラ / テスト / ドキュメント | 第三者が導入可能 |

## 5. Issue 分割と推奨モデル

推奨モデルの基準:

- **fable**: 複数モジュールにまたがる状態機械・オーケストレーション・意味論的判断を含む移植
  (移植ミスが全体を壊す中核部)
- **opus**: 単一責務だが規模が大きい/Qwen 適応の判断を含むモジュール移植
- **sonnet**: 宣言的・機械的な移植(設定、ラベル、ドキュメント、小規模モジュール)

| # | タイトル | 移植元(idd-claude) | 規模目安 | 依存 | モデル |
|---|---|---|---|---|---|
| M0-1 | ラベル体系 + .github テンプレート + repo 骨格 | `repo-template/.github/`(labels script, ISSUE_TEMPLATE) | 小 | - | sonnet |
| M0-2 | repo-template: QWEN.md + agents(8) + rules(7) | `repo-template/CLAUDE.md`, `.claude/agents/`, `.claude/rules/` | 大(ドキュメント) | M0-1 | opus |
| M1-1 | core_utils + env-loader(Qwen 実行ラッパー含む) | `modules/core_utils.sh`(798), `env-loader.sh` | 中 | - | opus |
| M1-2 | watcher-config(全環境変数・feature flags) | `watcher-config.sh`(1,421) | 中(宣言的) | M1-1 | sonnet |
| M1-3 | メインループ + モジュールローダ + doctor | `issue-watcher.sh`(888) | 中 | M1-1, M1-2 | opus |
| M2-1 | triage + dispatch + slot-worker | `slot-worker.sh`(1,788), triage prompt tmpl | 大 | M1-3, M0-2 | **fable** |
| M2-2 | per-task-loop ファミリ(TDD ループ) | `per-task-loop*.sh`×4(約 2,800) | 大 | M2-1 | **fable** |
| M2-3 | impl-pipeline ファミリ(ステージ実行+Reviewer) | `impl-pipeline*.sh`×3(約 2,600) | 大 | M2-2 | **fable** |
| M2-4 | stage-a-verify + stage-checkpoint | `stage-a-verify.sh`(1,224), `stage-checkpoint.sh`(911) | 中 | M2-3 | opus |
| M2-5 | scaffolding-health + run-summary + token-usage | 同名 3 モジュール | 小〜中 | M1-3 | sonnet |
| M3-1 | 設計 PR フロー(design-reviewer + release + tasks-count-gate) | `pr-design-reviewer.sh`(1,020), `design-review-release.sh`, `tasks-count-gate.sh` | 中 | M2-1 | opus |
| M3-2 | context-map + debugger-gate | `context-map.sh`, `debugger-gate.sh` | 中 | M2-2 | opus |
| M4-1 | pr-iteration ファミリ(needs-iteration ループ) | `pr-iteration*.sh`×4(約 3,000) | 大 | M2-3 | **fable** |
| M4-2 | pr-reviewer ファミリ + adjudicator | `pr-reviewer*.sh`×3(約 2,600), `adjudicator.sh`(1,530) | 大 | M4-1 | opus |
| M5-1 | merge-queue + auto-rebase(semantic 含む) | `merge-queue.sh`, `auto-rebase.sh`(1,518) | 大 | M2-3 | **fable** |
| M5-2 | auto-merge ファミリ(arm/design/disarm/merged) | `auto-merge*.sh`×4 | 中 | M5-1 | opus |
| M6-1 | failed-recovery ファミリ + stale-pickup-reaper | `failed-recovery*.sh`×3, `stale-pickup-reaper.sh` | 中 | M2-1 | opus |
| M6-2 | quota-aware + needs-decisions-auto + 依存解決 | `quota-aware.sh`, `needs-decisions-auto.sh`, `dependency-resolver.sh`(851), `dep-cycle-detect.sh` | 中 | M2-1 | opus |
| M6-3 | path-overlap + promote-pipeline(opt-in) | `path-overlap.sh`(1,043), `promote-pipeline.sh`(881) | 中 | M5-1 | opus |
| M6-4 | slack-notify + guard-hook(Qwen hooks) + security-review | `slack-notify.sh`, `guard-hook.sh` + `hooks/`, `security-review.sh`(1,184) | 中 | M1-3 | opus |
| M7-1 | インストーラ(setup / install / install-lib / launchd・cron) | `setup.sh`, `install.sh`, `install-lib.sh`(計約 2,600) | 中 | M2-5 | opus |
| M7-2 | テストスイート + shellcheck CI | `tests/`(約 5,000) | 大 | M2 完了後随時 | opus |
| M7-3 | README + QUICK-HOWTO | `README.md`, `QUICK-HOWTO.md` | 中(ドキュメント) | M7-1 | sonnet |

計 23 Issue。fable ×5 / opus ×14 / sonnet ×4。

### モデル割当の考え方

- **M2-1〜M2-3, M4-1, M5-1 を fable にする理由**: slot 排他・ステージ遷移・差し戻し
  ループ・semantic rebase は idd-claude の中核であり、参照移植でも「どの挙動が契約で
  どこが Claude 固有か」の判断が頻発する。ここの品質が全体の成否を決める
- **設定・ドキュメント・小規模モジュールを sonnet にする理由**: 移植元があり宣言的な
  内容のため、機械的な置換+検証で完了する
- 迷ったら opus。fable はコスト・キュー時間が高いので中核 5 件に限定

## 6. 各 Issue の共通規約(起票フォーマット)

各 Issue 本文には以下を含める:

1. **目的**: このモジュール群が watcher 全体で担う役割
2. **移植元**: `~/github/idd-claude/` 配下の具体ファイルパスと行数
3. **Qwen 適応ポイント**: CLI フラグ・exit code・命名置換など、単純コピーで済まない箇所
4. **受入基準**: 移植完了の判定条件(関数パリティ、shellcheck パス、既存テスト相当の検証)
5. **依存 Issue**: 先行して merge が必要な Issue 番号
6. **推奨モデル**: fable / opus / sonnet

## 7. リスクと対策

| リスク | 対策 |
|---|---|
| Qwen の stream-json スキーマが Claude と異なりパースが壊れる | M1-1 で実 CLI 出力のサンプルを fixture 化し、パーサをテストで固定 |
| qwen3-coder-plus の指示追従が Claude より弱く、エージェント出力契約が守られない | 出力契約に `--json-schema` を利用(Triage 等)。プロンプトに出力例を明示。M2 で実運用検証 |
| 無料枠廃止によりテスト実行コストが発生 | 開発中は OpenAI 互換エンドポイント(ローカル vLLM 等)で smoke test 可能な設計(`OPENAI_BASE_URL` 外出し) |
| idd-claude 側の継続開発と乖離 | アーキテクチャ 1:1 維持 + 本ドキュメントの置換表により、将来の差分追従を機械化しやすくする |
| 23 Issue の依存順ミス | 各 Issue に依存を明記。M0→M7 の順で消化 |
