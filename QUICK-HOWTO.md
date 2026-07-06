# Quick HowTo: 既存リポジトリに idd-qwen を導入する

**所要時間: 約 15 分**。
GitHub にある既存のリポジトリに idd-qwen のワークフローを追加し、最初の自動開発 Issue が
動くまでの最短手順をまとめたドキュメントです。

> 包括的な仕様・複数 repo 運用・カスタマイズは [README.md](./README.md) を参照してください。
> 本ドキュメントは「ローカル watcher 方式 + 単一リポジトリ」に絞っています（idd-qwen が
> 現時点でサポートする唯一の実行経路です）。

---

## 0. 前提

- GitHub リポジトリへの push 権限と、既にローカルクローン済みのワーキングコピーがあること
- macOS / Linux / WSL のいずれかで、常時稼働可能な PC がある（自動開発 watcher を動かすため）
- 以下のコマンドがインストール済み:
  - `gh`（GitHub CLI、`gh auth login` 済み）
  - `jq`
  - `flock`（Linux 標準。macOS は `brew install util-linux`）
  - Node.js **22 以上**
  - `qwen`（Qwen Code CLI、`npm install -g @qwen-code/qwen-code@latest`）
- **Qwen の認証情報**（次のいずれか。**Qwen OAuth 無料枠は 2026-04-15 に廃止済み**のため必須）:
  - **Alibaba Cloud Coding Plan**（推奨）: `BAILIAN_CODING_PLAN_API_KEY` を発行済み
  - **OpenAI 互換 API**: `OPENAI_API_KEY` / `OPENAI_BASE_URL` / `OPENAI_MODEL`
    （DashScope / ModelScope / OpenRouter / ローカル vLLM・Ollama 等）

未インストールのものがあれば、先に揃えてから進めてください。認証設定の詳細は
[README の「認証設定」節](./README.md#認証設定qwen-oauth-無料枠廃止に伴う必須設定)を参照してください。

---

## 1. テンプレートを既存 repo に配置する（ワンライナー）

対象リポジトリのルートに `cd` してから、以下を実行します。

```bash
cd /path/to/your-existing-repo

curl -fsSL https://raw.githubusercontent.com/hitoshiichikawa/idd-qwen/main/setup.sh \
  | bash -s -- --all
```

`--all` は **対象 repo へのテンプレート配置 + ローカル watcher のインストール**を一気に行います。
途中で対話プロンプトが出る場合は Enter で進めて構いません。

実行後の状態:

| 配置先 | 内容 |
|---|---|
| 対象 repo | `QWEN.md` / `.qwen/agents/` / `.qwen/rules/` / `.github/ISSUE_TEMPLATE/feature.yml` / `.github/scripts/idd-qwen-labels.sh` |
| `$HOME/bin/` | `qwen-issue-watcher.sh` / `watcher-config.sh` / `modules/*.sh` / `triage-prompt.tmpl` 等の `*.tmpl` |
| `$HOME/.idd-qwen/` | upstream のクローン（更新時に再 pull する場所）|

> **既存の `QWEN.md` がある場合**: 上書きされず、最新 template が `QWEN.md.org` として
> 並置されます。後で必要な記述を統合してください（[Step 3](#3-qwenmd-を自プロジェクト用にチューニング) 参照）。

> **`curl | bash` を信用したくない場合**: スクリプトを先に読んでから実行できます。
> ```bash
> curl -fsSL https://raw.githubusercontent.com/hitoshiichikawa/idd-qwen/main/setup.sh -o /tmp/setup.sh
> less /tmp/setup.sh    # 内容確認
> bash /tmp/setup.sh --all
> ```

---

## 2. GitHub ラベルを作成する

idd-qwen が状態管理に使うラベルを repo に作成します。

```bash
cd /path/to/your-existing-repo
bash .github/scripts/idd-qwen-labels.sh
```

冪等なので何度実行しても安全です（既存ラベルはスキップ）。
作成されるラベル: `auto-dev` / `needs-decisions` / `awaiting-design-review` / `qwen-claimed` /
`qwen-picked-up` / `ready-for-review` / `qwen-failed` / `skip-triage` / `needs-rebase` / `needs-iteration` /
`needs-quota-wait` / `staged-for-release` / `st-failed` / `awaiting-slot` / `blocked` / `hotfix`

> Step 1 の `--all` 実行時は、この手動実行は不要です（install.sh が配置直後に自動実行します。
> `gh` 未認証等で自動実行が skip された場合のみ、ここに戻って手動実行してください）。

---

## 3. QWEN.md を自プロジェクト用にチューニング

配置された `QWEN.md` には汎用テンプレート（Node.js + TypeScript の例）が入っています。
**このファイルが全エージェントの行動指針**になるので、自プロジェクトに合わせて書き換えてください。

最低限編集すべき箇所:

- **「技術スタック」節**: 自プロジェクトの言語 / フレームワーク / テストランナー / lint に書き換え
- **「コード規約」節**: TypeScript 例ブロックを自言語の慣習に置換（Python / Go / Rust 等）
- **「テスト規約」節**: 末尾の TS 例を自プロジェクトのフレームワーク慣習に置換
- **「機密情報の扱い」節**: 自プロジェクト固有の禁止情報を列挙

書き換えたら commit して push:

```bash
git add QWEN.md .qwen .github
git commit -m "chore: introduce idd-qwen workflow templates"
git push
```

> **既存 QWEN.md があった場合**: `QWEN.md.org` を見ながら、必要な独自規約を追加します。
> 既存の規約と idd-qwen の規約は基本的に共存可能です。

---

## 4. cron に watcher を登録する（Linux / WSL）

watcher を 2 分ごとに起動するように cron を登録します。

```bash
crontab -e
```

末尾に以下を追加（`owner/your-repo` と `$HOME/work/your-repo` を自分の値に）:

```cron
*/2 * * * * REPO=owner/your-repo REPO_DIR=$HOME/work/your-repo $HOME/bin/qwen-issue-watcher.sh >> $HOME/.qwen-issue-watcher/cron.log 2>&1
```

認証情報（`BAILIAN_CODING_PLAN_API_KEY` または `OPENAI_API_KEY` 等）は cron が読むログイン
シェルの profile を経由しないため、cron entry に env として明示するか、per-repo env ファイル
（[README の「per-repo env ファイル」節](./README.md#per-repo-env-ファイルcrontab-行長限界の解消)参照）
経由で渡してください。

> **macOS の場合**: cron でも動きますが、再起動後の自動復帰のために launchd を推奨します。
> 設定方法は [README の launchd 節](./README.md#macos-launchd-に登録) を参照。

### 動作確認

cron が動いているかは以下で確認できます:

```bash
# 直近のログを追跡
tail -f $HOME/.qwen-issue-watcher/cron.log

# 手動で 1 サイクル実行（cron を待たずに動作確認できる）
REPO=owner/your-repo REPO_DIR=$HOME/work/your-repo $HOME/bin/qwen-issue-watcher.sh
```

装備状態を read-only で確認したい場合は `--doctor` サブコマンドも使えます:

```bash
$HOME/bin/qwen-issue-watcher.sh --doctor
```

`qwen` / `gh` / `jq` / `flock` 等の依存バイナリの有無、`qwen` のバージョン、
モジュールのロード状況をまとめてレポートします（watcher サイクルは実行しません）。

---

## 5. 最初の Issue で動かしてみる

ブラウザで対象 repo の Issues タブを開き、**「New issue」 → 「機能要望・改善（idd-qwen 自動開発）」**
テンプレートを選択します（ステップ 1 で配置した `feature.yml` テンプレート）。

簡単なお題で試すのがおすすめです。例:

- `README.md` の typo 修正
- 既存スクリプトに 1 つコメントを追加
- 新規ファイルに「Hello」と書く

Issue 作成時に `auto-dev` ラベルが自動で付きます。**最大 2 分後**（cron 起動後）に watcher が
Issue を検出し、以下の流れが自動進行します:

```
auto-dev (起票)
   ↓
qwen-claimed       ← Dispatcher が claim、Triage 実行中
   ↓
qwen-picked-up     ← Triage 通過、実装フェーズ開始
   ↓
ready-for-review   ← 実装 PR 作成完了 (10〜30 分)
```

進捗は Issue のラベル変化と `$HOME/.qwen-issue-watcher/cron.log` で観察できます。

PR が作成されたらレビューして merge してください。これで最初のサイクルが完了です。

---

## 5.5 fork / mirror clone から導入するときの注意（履歴持ち込み警告）

GitHub の fork や `git push --mirror` で別 repo の履歴ごと持ち込んだリポジトリに
`install.sh --repo` を流すと、引き継がれた古い `docs/specs/<番号>-<slug>/` ディレクトリや
`qwen/issue-<番号>-*` ブランチが **新しい Issue 番号と衝突して watcher が誤った spec を
resume 対象に選ぶ**事故が発生し得ます。

これを未然に防ぐため、`install.sh` は配置完了直後に以下 3 種類の検出を行い、
該当があれば警告を表示します（**install 自体は止めません。exit 0 で完走します**）:

| カテゴリ | 検出対象 |
|---|---|
| `[docs-specs]` | `docs/specs/<数字>-*/` 形式のディレクトリが 1 件以上存在する |
| `[qwen-branches]` | `origin` リモートに `qwen/issue-<数字>-(design\|impl)-*` ブランチが 1 件以上存在する |
| `[orphan-branches]` | 上記ブランチの `<数字>` の **過半数**が対象 repo の現存 Issue 番号（open + closed）と一致しない（fork/mirror 由来の可能性が高い） |

### 警告が出たときの推奨対応

警告を見たら、idd-qwen を本格的に動かす前に以下のクリーンアップを実施してください:

```bash
# 1. 古い docs/specs/ を一覧（先頭が数字 - のディレクトリ）
ls -d docs/specs/[0-9]*-*/

# 2. 不要なものを削除（自分のリポジトリの Issue とつながりがないことを確認してから）
rm -rf docs/specs/<番号>-<slug>/

# 3. 古い qwen/issue-* ブランチを一覧
git ls-remote --heads origin 'qwen/issue-*'

# 4. 不要な remote ブランチを削除（同上、自分の Issue と紐付くものは残す）
git push origin --delete qwen/issue-<番号>-<slug>

# 5. ローカル追跡ブランチもまとめて掃除（任意）
git remote prune origin
```

> 1 件ずつ削除するのが安全です。一括削除する場合は必ず事前に `gh issue list --state all`
> で対応 Issue の有無を確認してください。

### 警告を無視して install を続行した場合

警告を無視しても install 自体は正常完了（exit 0）します。ただし watcher を動かすと
以下のリスクがあります:

- **watcher が古い `docs/specs/<番号>-*/` ディレクトリを resume 対象として誤検出**し、新規
  Issue に対して別 Issue 用の requirements/design を読みに行く可能性
- **watcher が古い `qwen/issue-<番号>-*` ブランチに対して force push** や `--rebase` を
  かけて、fork 元で進行中だった作業を破壊する可能性

idd-qwen 専用に新規 repo（fork ではなく `git init` から始めたもの）を使うのが最も
安全です。fork から始めざるを得ない場合は、本節のクリーンアップを実施してから cron / watcher を
有効化してください。

### `--dry-run` で事前確認する

`--dry-run` を付ければファイルシステムを変更せず、警告だけ事前に確認できます:

```bash
./install.sh --repo /path/to/your-project --dry-run
# あるいは curl 経由（setup.sh は --dry-run を install.sh に透過する）
curl -fsSL https://raw.githubusercontent.com/hitoshiichikawa/idd-qwen/main/setup.sh \
  | bash -s -- --repo /path/to/your-project --dry-run
```

検出処理は `--dry-run` 下でも実施され、警告行は `[DRY-RUN] WARNING:` プレフィックスで
出力されます。

---

## 6. トラブルシューティング（最頻出 3 件）

### `qwen が見つかりません` エラーが cron.log に出る

cron は対話シェルの profile を読まないため、`PATH` に `qwen` のパスが入っていないことが
原因です。`$HOME/bin/qwen-issue-watcher.sh` 冒頭で `~/.local/bin` / `/usr/local/bin` /
`/opt/homebrew/bin` を PATH に追加していますが、それ以外の場所に `qwen` がある場合は
`crontab -e` の先頭に明示的な PATH を書いてください:

```cron
PATH=/path/to/qwen/bin:/usr/local/bin:/usr/bin:/bin
*/2 * * * * REPO=owner/your-repo ...
```

### 認証エラー（401 / invalid API key 等）が出る

Qwen OAuth の無料枠は 2026-04-15 に廃止されているため、`qwen auth` のような対話ログインでは
解決しません。以下のいずれかを再確認してください:

```bash
# Alibaba Cloud Coding Plan を使う場合
echo "$BAILIAN_CODING_PLAN_API_KEY"   # 空でないか確認

# OpenAI 互換 API を使う場合
echo "$OPENAI_API_KEY"
echo "$OPENAI_BASE_URL"
```

cron / launchd はログインシェルの `~/.bashrc` 等を読まないため、これらの環境変数は
cron entry の env 指定または per-repo env ファイル（README 参照）経由で明示的に渡す
必要があります。詳細は [README の「認証設定」節](./README.md#認証設定qwen-oauth-無料枠廃止に伴う必須設定)
を参照してください。

### Issue に `qwen-failed` ラベルが付いて止まった

watcher が連続失敗したことを示します。`$HOME/.qwen-issue-watcher/logs/<repo-slug>/issue-<番号>-*.log`
で原因を確認し、修正してから手動でラベルを外すと次回サイクルで再開されます:

```bash
gh issue edit <番号> --repo owner/your-repo --remove-label qwen-failed
```

**PR が既に作成済みの場合は、先に `ready-for-review` を付与してから** `qwen-failed` を
除去してください（順序を誤ると進行中 PR を破壊する恐れがあります。詳細は
[README の `qwen-failed` 状態の Issue から手動復旧する手順](./README.md#qwen-failed-状態の-issue-から手動復旧する手順)を参照）。

### `per-task-implementer-failed` / `error_max_turns` 対応（per-task ループ運用時）

`PER_TASK_LOOP_ENABLED=true` の per-task Implementer ループ運用で、失敗通知コメント本文と
watcher ログに stage 識別子 `per-task-implementer-failed` が記録された状態で `qwen-failed`
停止した場合（`per-task-implementer-failed` 自体は GitHub ラベルではなく、実際に付与される
ラベルは `qwen-failed` のみです）は、Implementer が **許容 turn 上限（`DEV_MAX_TURNS`、既定 60）
に到達して Qwen exit code 53（`error_max_turns` 相当）で終了した状態**を示します。
**必ずしも実テスト失敗ではありません**。

最頻出ケースの対応要約:

1. **タスク粒度の是正を最優先**（`tasks.md` を細かく切り直す）。frontend / UI / テスト重めは
   「UI = 1 component + 1 test = 1 task」を目安に
2. やむを得ない場合のみ **`DEV_MAX_TURNS` を一時引き上げ**（恒久的な cron 書き換えは非推奨）
3. 同じ task で連続失敗が続くなら **手動仕上げ**に切り替える

復旧時の **ラベル操作順序**は impl PR の有無で異なります。impl PR が既に存在する場合は
**先に `ready-for-review` を付与してから** `qwen-failed` を除去してください（順序を誤ると
進行中 PR を破壊する恐れあり）。

詳細手順・原因切り分け（429/529 過負荷 / 実テスト失敗との区別）・impl PR の有無別の復旧手順は
README の **[`per-task-implementer-failed` / `error_max_turns` 対応](./README.md#per-task-implementer-failed--error_max_turns-対応)**
節を参照してください。

特に **turn-heavy な親タスクが `error_max_turns`（Qwen exit code 53）で詰まった場合**（`tasks.md` をフラット化
して未完了タスクを最上位 ID に細分化 → impl-resume で続行する流れ）は、README の
**[分割復旧手順（turn-heavy 親タスクが溢れたときの tasks.md フラット化手順）](./README.md#分割復旧手順turn-heavy-親タスクが溢れたときの-tasksmd-フラット化手順)**
節に 6 ステップ（診断 → 分割設計 → tasks.md フラット化編集 → commit & push → ラベル復旧
→ 監視）でまとまっています。

---

## 7. 次に読むもの

- **[README.md](./README.md)** — 包括的な仕様、複数 repo 運用、サブエージェント詳細
- **`QWEN.md`**（配置済み） — 自プロジェクト用に編集する全エージェント憲章
- **[docs/porting/](./docs/porting/)** — idd-claude からの移植戦略・Qwen 適応ポイントの解説
- **README の `## 使い方`「Issue の書き方（PM を誤解させないコツ）」節** — Issue 作成時に PM エージェントを誤解させないための 3 原則
- **README の `## Merge Queue Processor (Phase A)` 節** — approved PR の自動 rebase（opt-in 機能）
- **README の `## PR Iteration Processor (#26)` 節** — レビューコメント起点の反復開発（opt-in 機能）
- **README の `### per-task-implementer-failed / error_max_turns 対応` 節** — per-task ループ運用時の失敗対応詳細
- **README の `#### 分割復旧手順（turn-heavy 親タスクが溢れたときの tasks.md フラット化手順）` 節** — turn-heavy 親タスクが詰まった際の 6 ステップ復旧手順（tasks.md フラット化規約 / ラベル復旧順序 / 粒度 vs 設計の分岐基準）
