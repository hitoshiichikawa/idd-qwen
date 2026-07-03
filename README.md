# idd-qwen

Issue-Driven Development with Qwen Code — GitHub Issue を起点に
[Qwen Code](https://github.com/QwenLM/qwen-code) のエージェント機能で自動開発を行う
ワークフローテンプレート。

## ⚠️ 再構築中(2026-07)

本リポジトリは [idd-claude](https://github.com/hitoshiichikawa/idd-claude) ベースで
ゼロから再構築中です。旧実装(idd-codex ベースの stub 移植)は削除されました
(git 履歴からは参照可能です)。

- **現状分析**: [docs/porting/analysis.md](docs/porting/analysis.md)
- **移植戦略・Issue 計画**: [docs/porting/strategy.md](docs/porting/strategy.md)
- **進捗**: [Issues](../../issues) / [Milestones](../../milestones)(M0 Bootstrap → M7 配布・QA)

## 完成時の姿(idd-claude と同一アーキテクチャ)

- GitHub ラベル駆動のステートマシン(トリガー `auto-dev` → `qwen-claimed` → … → PR)
- 多段エージェントパイプライン: Triage → PM → (Architect: 設計 PR ゲート) →
  Developer(per-task TDD ループ) → Reviewer → PjM
- cron / launchd で動く watcher + 50+ モジュール(merge-queue / auto-rebase /
  auto-merge / pr-iteration / failed-recovery など)
- Qwen Code のヘッドレス実行(`qwen -p --approval-mode yolo --output-format stream-json`)

## 前提

- Qwen Code v0.19+(`npm install -g @qwen-code/qwen-code@latest`、Node.js 22+)
- 認証: Alibaba Cloud Coding Plan または OpenAI 互換 API
  (Qwen OAuth 無料枠は 2026-04-15 廃止済み)
- `gh` / `jq` / `git` / `flock`
