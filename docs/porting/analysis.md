# idd-qwen 再構築: 現状分析

> 作成日: 2026-07-03
> 本ドキュメントは idd-qwen を idd-claude ベースで作り直すにあたっての現状分析です。
> 移植計画は [strategy.md](./strategy.md) を参照。

## 1. 旧 idd-qwen の問題点(全削除の根拠)

旧実装は idd-codex からの直接移植で、以下の構造的問題を抱えていた。

| 問題 | 詳細 |
|---|---|
| **メイン watcher が stub** | `idd-qwen-issue-watcher.sh`(721 行)は 161 関数中 14 関数のみ実装。README が謳うフローは動作しない |
| **命名の混乱** | ラベルが全て `codex-*`(16 種)、モジュールに `codex-guard.sh` が残存。Qwen 用ツールなのに Codex の遺物だらけ |
| **移植元の不一致** | idd-codex(11,726 行版)を移植元にしていたが、最新・最良の実装は idd-claude 側(watcher 本体+54 モジュール、約 35,000 行)に進化しており、追従できていなかった |
| **DRY 違反** | `.qwen/` と `repo-template/.qwen/` にエージェント/ルール定義が完全重複(32 ファイル) |
| **テスト不足** | 19 モジュール中テストは 2 ファイルのみ |
| **不正なデフォルト値** | `QWEN_MODEL=gpt-5.5` など、Qwen で使えないモデル ID がデフォルトに紛れ込んでいた |

旧実装で品質が高かった部分(`core_utils.sh` の Qwen 実行ラッパー、`pr-reviewer.sh`、
`failed-recovery.sh` 等)も、idd-claude の最新実装から移植し直す方が一貫性が高いため、
**コードベースは全削除し、idd-claude を単一の移植元とする**。

git 履歴は保持しているため、旧実装は `git log` から参照可能
(全削除 commit の直前: `git show <cleanup-commit>^:qwen-watcher/...`)。

## 2. 移植元: idd-claude の構成

移植元は `~/github/idd-claude`(GitHub: `hitoshiichikawa/idd-claude`)。

### 規模

| コンポーネント | 規模 |
|---|---|
| watcher 本体(`issue-watcher.sh` + `watcher-config.sh`) | 約 2,300 行 |
| モジュール(`local-watcher/bin/modules/`) | 54 ファイル / 約 32,600 行 |
| エージェント定義(`.claude/agents/`) | 8 ファイル |
| ルール(`.claude/rules/`) | 7 ファイル |
| インストーラ(`setup.sh` / `install.sh` / `install-lib.sh`) | 約 2,600 行 |
| テスト(`tests/`) | 約 5,000 行 |
| repo-template + ドキュメント | 約 30,000 行 |

### アーキテクチャ

- **ラベル駆動ステートマシン**: GitHub ラベルで状態遷移を表現(トリガー `auto-dev` →
  `claude-claimed` → `claude-picked-up` → `ready-for-review` / `awaiting-design-review` /
  `claude-failed` など 16 種)
- **メインループ**: cron / launchd から 2 分間隔で起動、flock で排他、
  Phase 0〜U の順で 20+ のプロセッサをディスパッチ
- **多段エージェントパイプライン**: Triage → PM → (Architect: 設計 PR ゲート) →
  Developer(per-task TDD ループ) → Reviewer → PjM(PR 作成)
- **プロンプト駆動エージェント**: Claude Code のサブエージェント機構は使わず、
  `.claude/agents/*.md` の内容をプロンプトに注入して `claude --print` をステージごとに独立起動
- **opt-in 機能群**: merge-queue / auto-rebase(semantic 含む) / auto-merge /
  pr-iteration / pr-reviewer(外部ツールレビュー) / adjudicator / promote-pipeline /
  path-overlap / security-review / failed-recovery / quota-aware / Slack 通知 など

### モジュール分類(54 ファイル)

| カテゴリ | 主なモジュール |
|---|---|
| 基盤 | core_utils, env-loader, context-map |
| マージ系(Phase A) | merge-queue, auto-rebase |
| 昇格系(Phase B) | promote-pipeline, path-overlap |
| 実行系(Phase C) | slot-worker, per-task-loop×4, impl-pipeline×3, stage-a-verify, stage-checkpoint |
| イテレーション | pr-iteration×4 |
| レビュー | pr-reviewer×3, adjudicator, pr-design-reviewer, security-review |
| 自動マージ | auto-merge, auto-merge-design, auto-merge-disarm, auto-merge-merged, design-review-release |
| 回復系 | failed-recovery×3, stale-pickup-reaper, quota-aware, needs-decisions-auto |
| 依存管理 | dependency-resolver, dep-cycle-detect |
| ゲート/計測 | scaffolding-health, tasks-count-gate, debugger-gate, run-summary, token-usage, guard-hook |
| 通知 | slack-notify |

## 3. Qwen Code 仕様(2026-07-02 時点 / v0.19.5)

公式ドキュメント: https://qwenlm.github.io/qwen-code-docs/en/
リポジトリ: https://github.com/QwenLM/qwen-code

### Claude Code → Qwen Code 対応表

| 観点 | Claude Code(idd-claude 現行) | Qwen Code | 適応難度 |
|---|---|---|---|
| ヘッドレス実行 | `claude --print "<prompt>"` | `qwen -p "<prompt>"` | 低(フラグ名のみ) |
| 権限バイパス | `--permission-mode bypassPermissions` | `--yolo` / `--approval-mode yolo` | 低 |
| ターン上限 | `--max-turns N` | `--max-session-turns N`(超過時 **exit code 53**) | 低 |
| 出力形式 | `--output-format stream-json` | `--output-format stream-json`(NDJSON)/ `json` | 低〜中(JSON スキーマ差分の検証要) |
| 実行時間上限 | (watcher 側で `timeout`) | `--max-wall-time "15m"` がネイティブ、`--max-tool-calls N`(exit 55) | 改善余地 |
| 529/429 リトライ | watcher 側で検出・リトライ | `QWEN_CODE_UNATTENDED_RETRY=1` で CLI 側が指数バックオフ | 簡素化可能 |
| メモリファイル | `CLAUDE.md`(階層ロード) | `QWEN.md`(同じ階層ロード、`@import` 対応、`context.fileName` で改名可) | 低 |
| エージェント定義 | `.claude/agents/*.md` | `.qwen/agents/*.md`(frontmatter: name/description/model/approvalMode/tools/maxTurns 等) | 低〜中 |
| ルール条件ロード | `.claude/rules/*.md` + `paths:` frontmatter | ネイティブ機構なし → プロンプトから `Read` させる方式に変更 | 中 |
| フック | PreToolUse Guard Hook(exit 2 で block) | 同一規約の hooks(PreToolUse ほか多数イベント、exit 2 = block) | 低 |
| 設定 | `.claude/settings.json` | `~/.qwen/settings.json` / `.qwen/settings.json`(`permissions.allow/ask/deny` 形式も対応) | 低 |
| セッション再開 | `-c` / `-r` | `--continue` / `--resume [id]` | 低 |
| モデル指定 | `--model claude-opus-4-8` | `--model <id>` or `OPENAI_MODEL` env(provider 依存) | 中(下記) |

### 認証・モデル(重要な制約)

- **Qwen OAuth 無料枠(2000 req/日)は 2026-04-15 に廃止済み**。運用には以下のいずれかが必要:
  1. **Alibaba Cloud Coding Plan**(サブスク): `BAILIAN_CODING_PLAN_API_KEY` +
     専用 `OPENAI_BASE_URL`。利用可能モデル: `qwen3-coder-plus`, `qwen3-coder-next`,
     `qwen3.5-plus`, `qwen3-max-2026-01-23` ほか
  2. **OpenAI 互換 API**: `OPENAI_API_KEY` / `OPENAI_BASE_URL` / `OPENAI_MODEL`
     (DashScope, ModelScope, OpenRouter, ローカル vLLM/Ollama)
- 認証の非対話設定は `~/.qwen/settings.json` の `modelProviders` +
  `security.auth.selectedType` + 環境変数(`qwen auth` サブコマンドは廃止済み)
- watcher の設計上、モデル ID・エンドポイントは**すべて環境変数で外出し**し、
  デフォルトは Coding Plan 前提(`qwen3-coder-plus`)とする

### 自動化に有利な Qwen 固有機能(積極採用)

- **決定的 exit code**: 53(ターン上限)/ 55(ツールコール上限)/ 130(SIGINT)
  → watcher のエラー分類が Claude 版より堅牢にできる
- `--max-wall-time` / `--max-tool-calls`: watcher 側 `timeout` ラッパーの簡素化
- `QWEN_CODE_UNATTENDED_RETRY=1`: 429/529 リトライを CLI に委譲
- `--json-schema`: 構造化出力(Triage の JSON 判定などに利用可)
- `--safe-mode`: extensions/skills/MCP を無効化したハーメチック実行

### 注意点

- fork 型サブエージェントは親に結果を返さない(idd-claude はサブエージェント機構自体を
  使っていないため影響なし。**プロンプト注入方式を維持**する)
- カスタムコマンドは Markdown 形式が推奨(TOML は deprecated)。ただし idd-claude 同様、
  カスタムコマンドには依存しない設計とする
- プロンプトの指示追従性はモデル依存(qwen3-coder-plus 前提で調整し、
  ステージごとの出力契約は `--json-schema` や明示フォーマットで固くする)

## 4. 結論

- Qwen Code はヘッドレス実行・エージェント定義・hooks・設定の各面で Claude Code と
  ほぼ 1:1 の対応があり、**idd-claude のアーキテクチャを変更せずに移植可能**
- 差分は (a) CLI フラグ名 (b) モデル ID/認証 (c) 出力 JSON の形式 (d) rules の条件ロード、
  の 4 点に集約され、いずれも基盤層(`core_utils` / `watcher-config`)に閉じ込められる
- よって移植戦略は「**基盤層に Qwen 適応を隔離し、上位モジュールは忠実に移植**」とする
  → 詳細は [strategy.md](./strategy.md)
