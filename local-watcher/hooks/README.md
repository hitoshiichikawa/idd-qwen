# idd-qwen PreToolUse Guard Hook (opt-in 初版)

idd-qwen の watcher が起動する Qwen Code エージェントに対し、`PreToolUse` フック経由で
**base ブランチ宛 push**・**無条件 force push**・**guard install dir の自己改変**を機械的に
deny する初版（G0 + G1 + G2）。移植元は idd-claude `#294` の Claude Code 版で、Qwen Code
の hooks 規約（PreToolUse / stdin JSON / exit 2 = block + stderr feedback / Qwen 内蔵
ツール名）に適応している。

## 配置先（user-scope）

| ファイル | 配置先（既定） |
|---|---|
| `idd-guard.sh` | `$HOME/.idd-qwen/hooks/idd-guard.sh` |
| `idd-guard-settings.json` | `$HOME/.idd-qwen/hooks/idd-guard-settings.json` |
| `README.md` | `$HOME/.idd-qwen/hooks/README.md` |

`IDD_CLAUDE_HOOKS_DIR` 環境変数で配置先 override 可（変数名は idd-claude パリティのため
温存 / Issue #56 リネーム判断: 据置）。sudo 不要（user-scope 専用）。

配置は `install.sh --local`（M7-1）が user-scope に行う。`repo-template/` には配布しない。

## 設定注入（Qwen Code 適応）

Claude Code は `claude --settings <file>` で追加 settings を注入できたが、**Qwen Code には
`--settings` 相当の CLI フラグが存在しない**（settings は system / `~/.qwen/settings.json` /
project `.qwen/settings.json` の固定 4 階層からのみロードされる）。

したがって idd-qwen では guard hook を CLI 引数ではなく **settings ファイルの `"hooks"` キー
へのマージ**で注入する。`guard-hook.sh` の `gh_inject_settings <settings.json>` が
`idd-guard-settings.json` テンプレの `__IDD_HOOK_PATH__` を hook 本体の絶対パスに置換して、
対象 `.qwen/settings.json` の `.hooks.PreToolUse` に冪等マージする（既存エントリは保全、
同一 command の重複エントリは除去してから追加）。watcher は opt-in 時にこれを user-scope
`~/.qwen/settings.json` へ適用する。

## 環境変数契約

| Var | 用途 | Default |
|---|---|---|
| `IDD_HOOK_BASE_BRANCH` | G1 で deny 対象とする base ブランチ名 | `main` |
| `IDD_CLAUDE_HOOKS_DIR` | G0 で保護する install dir | `$HOME/.idd-qwen/hooks` |
| `IDD_HOOK_LOG` | 設定時は判定結果を 1 行 append（任意） | （未設定 = no-op） |

watcher は preflight 通過後に `export IDD_HOOK_BASE_BRANCH="$BASE_BRANCH"` を 1 度だけ行い、
qwen プロセスから hook プロセスへ継承される。

## 検査範囲（Qwen 内蔵ツール名）

- **G0**: `edit` / `write_file`（Claude alias: `Edit` / `Write` / `NotebookEdit`）で install
  dir 配下の path を変更しようとした場合に deny。`run_shell_command`（Claude alias: `Bash`）
  経由は mutation キーワード（`rm` / `mv` / `sed -i` / `chmod` / リダイレクト / `tee`）と
  install dir リテラルの両方を含む場合のみ best-effort で deny
- **G1**: `git push <remote> <base>` / `HEAD:<base>` / `:<base>` / `+<base>` / `-C path push ...` /
  暗黙 remote / `--delete <base>` などの全形態を deny
- **G2**: `-f` / `--force` で deny。`--force-with-lease(=...)` は base 以外なら allow。
  refspec 先頭の `+` は base 以外でも deny

## 既知の限界（NFR 3.1〜3.3）

- top-level `run_shell_command` 文字列のみ解析する。`sh -c "..."` / `$(...)` / wrapper script
  内部の push は捕捉できない
- 引数なしの bare `git push` で現ブランチが偶然 base と一致するケースは literal 解析では
  判定不能（NFR 3.2）
- G0 の `run_shell_command` 経由 mutation 検出は best-effort であり全件捕捉を保証しない（NFR 3.3）
- 本初版は role/spec guard / secrets guard を含まない（NFR 3.4）

## decision 出力契約（Qwen Code）

- deny: **exit 2** + stderr に理由（Qwen は exit 2 時 stdout を無視し stderr を model への
  フィードバックとして渡す）
- allow: **exit 0**（stdout / stderr なし）
- jq 不在 / JSON parse 失敗は **fail-closed**（exit 2 + stderr）

## opt-in 手順

watcher の cron / launchd 行に `IDD_CLAUDE_HOOKS_ENABLED=true` を加える（詳細は repo root の
`README.md` を参照。本ファイルは hook ローカル参照用の短文）。

## 未検証事項（qwen CLI 未インストールのため / Issue #56 申し送り）

- runtime が hook に発する `tool_name` の実値が Qwen 内蔵名（`run_shell_command` 等）か表示名
  かは未検証。hook は両命名を受理して robust 化しているが、実 qwen での確認が必要。
- `~/.qwen/settings.json` への注入で全 qwen セッションに guard が適用されるが、watcher 起動
  経路のみに限定したい場合は worktree の project `.qwen/settings.json` への注入へ切替える
  余地がある（worktree 生成は M2 系モジュール管轄）。
