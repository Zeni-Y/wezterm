# Plan: Create troubleshooting.md

## Context

WezTerm のデバッグ方法をまとめたドキュメントを作成する。
Lua エラーの確認方法、ログ出力方法、デバッグツールの使い方を記録する。

## Task

`/mnt/c/Users/zeki1/.config/wezterm/troubleshooting.md` を新規作成する。

## File Content

```markdown
# WezTerm Troubleshooting

## エラーログの確認

### Debug Overlay（最優先）

`Ctrl+Shift+L` で Debug Overlay を開く。

- Lua エラーが発生すると自動的にスタックトレースが記録される
- エラー発生後にオーバーレイを開いても履歴は残っている
- Lua REPL としても使える（状態の確認が可能）

表示例：
```

ERROR wezterm_mux > lua error: ...workspace.lua:305: attempt to index nil value
stack traceback:
workspace.lua:305: in function 'switch_or_start_project'
workspace.lua:524: in function <workspace.lua:522>

````

## ログを追加する

`wezterm.log_info()` などを使って任意の箇所にログを埋め込む。
出力はDebug Overlayに表示される。

```lua
wezterm.log_info('called with id: ' .. tostring(id))
wezterm.log_warn('spawn config: ' .. wezterm.json_encode(spawn))
wezterm.log_error('unexpected nil value')
````

テーブルの内容を確認したい場合：

```lua
wezterm.log_info(wezterm.json_encode(some_table))
```

## 詳細ログ（WEZTERM_LOG）

WezTerm を起動する前に環境変数を設定するとログが詳細になる。

```fish
# fish shell
WEZTERM_LOG=warn wezterm start
WEZTERM_LOG=debug wezterm start
WEZTERM_LOG=trace wezterm start
```

## クラッシュ時

WezTerm が完全にクラッシュした場合、ターミナルから起動することで stderr にエラーが流れる。

```powershell
# PowerShellから起動
wezterm.exe 2>&1
```

```fish
# WSLから起動
/mnt/c/Program\ Files/WezTerm/wezterm.exe 2>&1
```

## Debug Overlay REPL で状態確認

`Ctrl+Shift+L` を開いた後、コンソールに直接 Lua を実行できる。

```lua
-- アクティブなワークスペース一覧
wezterm.mux.get_workspace_names()

-- GLOBAL状態の確認
wezterm.GLOBAL

-- pane_projectsの確認
wezterm.GLOBAL.pane_projects
```

```

## Files to Create
- `/mnt/c/Users/zeki1/.config/wezterm/troubleshooting.md`
```
