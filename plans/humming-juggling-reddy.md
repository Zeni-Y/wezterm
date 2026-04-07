# Plan: プロジェクト定義を JSON へ移行 + SSH config 連携

## Context

現在、プロジェクトは `projects/*.lua`（個別 Lua ファイル）で定義されている。
これを単一の `projects.json` に集約し、追記しやすい形式にする。
また、`~/.ssh/config` の Host 一覧をプロジェクトランチャーから選択して SSH 接続できるようにする。

## ファイル形式の選択: JSON

- WezTerm の Lua 環境には `wezterm.json_parse()` が標準で存在する
- YAML はパーサーライブラリが必要なため不採用
- TOML も同様に Lua からのパーサーがない
- JSON は追記しやすく、配列に要素を足す形式で自然に「追加していく」使い方ができる

## 変更対象ファイル

- `workspace.lua` — `load_projects()` の書き換え + SSH config パース追加
- `projects/` ディレクトリ — `*.lua` を削除、`projects.json` を新規作成
- `README.md` — フォーマットのドキュメント更新

## 実装詳細

### 1. `projects/projects.json` の新規作成

既存の 3 サンプルを JSON に変換した配列形式：

```json
[
  {
    "workspace": "example-local",
    "cwd": "~/projects/example",
    "tabs": [{ "cmd": "nvim ." }, { "cmd": "git log --oneline -20" }, {}]
  },
  {
    "workspace": "example-ssh",
    "ssh_host": "hg2d1",
    "cwd": "/home/zenimoto",
    "tabs": [{}]
  },
  {
    "workspace": "example-wsl",
    "wsl_distro": "Ubuntu-24.04",
    "cwd": "/home/zenimoto",
    "tabs": [{ "cmd": "nvim ." }, {}]
  }
]
```

### 2. `workspace.lua` の `load_projects()` 修正

```lua
local projects_file = wezterm.home_dir .. '/.config/wezterm/projects/projects.json'

local function load_projects()
    local projects = {}
    local f = io.open(projects_file, 'r')
    if not f then return projects end
    local content = f:read('*a')
    f:close()
    local ok, list = pcall(wezterm.json_parse, content)
    if not ok or type(list) ~= 'table' then return projects end
    for _, project in ipairs(list) do
        if project.workspace then
            project.cwd = expand_path(project.cwd)
            projects[project.workspace] = project
        end
    end
    return projects
end
```

### 3. `~/.ssh/config` パース & SSH ランチャー機能

`workspace.lua` に追加：

```lua
local function parse_ssh_hosts()
    local hosts = {}
    local path = wezterm.home_dir .. '/.ssh/config'
    local f = io.open(path, 'r')
    if not f then return hosts end
    for line in f:lines() do
        local host = line:match('^%s*[Hh]ost%s+(%S+)%s*$')
        if host and not host:match('[*?]') then
            table.insert(hosts, host)
        end
    end
    f:close()
    return hosts
end
```

`build_project_choices()` を修正して、SSH hosts をランチャーに追加する（`id = 'ssh:hostname'` のプレフィックスで区別）。
`switch_or_start_project()` に `ssh:` プレフィックス処理を追加：

- プロジェクト定義なしで SSH 接続（`cwd`なし、シェルのみ）
- workspace は `hostname` に設定

### 4. `projects/*.lua` の削除

`example-local.lua`, `example-ssh.lua`, `example-wsl.lua` を削除。

### 5. `README.md` のプロジェクト定義セクションを更新

JSON 形式の書き方と、SSH config 連携の説明に更新。

## 検証方法

1. WezTerm を再起動またはリロード（`Ctrl+w r`）
2. `Ctrl+w f` でプロジェクトランチャーを開く
   - `projects.json` のプロジェクトが表示されること
   - `~/.ssh/config` の Host が `[SSH] hostname` 等で表示されること
3. SSH host を選択 → 対応する SSH 接続の workspace が起動すること
4. `projects.json` に新しいプロジェクトを追記 → リロード後にランチャーに反映されること
