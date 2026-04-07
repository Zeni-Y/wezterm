# Plan: Leader+F 2 段階選択（Switch or New Window） + ラベル形式変更

## Context

フェーズ 1 実装済み（2 段階選択 Switch / New Tab）のフィードバックを反映する：

1. **New Tab → New Window**: 現ウィンドウにタブを追加するのではなく、新しい GUI ウィンドウを作成する
2. **ラベル形式**: VSCode/Zed 風に `user(host): /path` 形式で表示する

## 変更ファイル

- `/mnt/c/Users/zeki1/.config/wezterm/workspace.lua`

## 変更 1: `open_project_as_tab` → `open_project_in_new_window`

### 変更内容

`open_project_as_tab()` (line 283) を `open_project_in_new_window()` に改名・変更。
`mux_win:spawn_tab()` の代わりに `mux.spawn_window()` を使い、新しい GUI ウィンドウを作成する。

```lua
local function open_project_in_new_window(window, pane, id)
    if id:match('^header:') then return end

    local ws_name = id:match('^workspace:(.+)$')
    if ws_name then
        mux.spawn_window({ workspace = ws_name })
        return
    end

    local ssh_host = id:match('^ssh:(.+)$')
    if ssh_host then
        mux.spawn_window({
            workspace = ssh_host,
            args = build_ssh_args(ssh_host, nil, nil),
        })
        return
    end

    local name = id:match('^project:(.+)$')
    if not name then return end

    local projects = load_projects()
    local project = projects[name]

    local spawn = { workspace = name }
    if project and project.ssh_host then
        local first_tab = project.tabs and project.tabs[1]
        spawn.args = build_ssh_args(project.ssh_host, project.cwd, first_tab and first_tab.cmd)
    else
        spawn.cwd = project and project.cwd or wezterm.home_dir
        if project and project.wsl_distro then
            local distro = project.wsl_distro
            spawn.domain = distro == true
                and { DomainName = 'WSL' }
                or  { DomainName = 'WSL:' .. distro }
        end
    end

    local _, new_pane = mux.spawn_window(spawn)
    if new_pane then
        set_pane_project(new_pane:pane_id(), name)
    end

    if project and project.tabs then
        setup_project_tabs(project)
    end
end
```

### `project_launcher_action()` のラベルも変更

```lua
{ id = 'window', label = '  New Window' },
```

→ `action_id == 'window'` で `open_project_in_new_window()` を呼ぶ。

---

## 変更 2: ラベル形式 `user(host): /path`

### ヘルパー関数を追加 (`build_project_choices` の前)

```lua
local function project_location_label(project)
    local cwd = project.cwd or '?'
    local host = project.ssh_host or project.wsl_distro
    if not host then return cwd end
    local user = cwd:match('^/home/([^/]+)')
    if user then
        return user .. '(' .. host .. '): ' .. cwd
    end
    return '(' .. host .. '): ' .. cwd
end
```

### `build_project_choices()` のラベルを変更

現在 (line 90):

```lua
label = '  ' .. status .. name .. ' (' .. (project.cwd or '?') .. ')',
```

変更後:

```lua
label = '  ' .. status .. project_location_label(project),
```

表示例:
| 種別 | 現在 | 変更後 |
|------|------|--------|
| SSH | `● hg2d1-home (/home/zenimoto)` | `● zenimoto(hg2d1): /home/zenimoto` |
| WSL | `● wsl-wezterm (/mnt/c/...)` | `● zenimoto(Ubuntu-24.04): /mnt/c/...` ※ |
| Local | `● local-root (/mnt/c/Users/zeki1)` | `● /mnt/c/Users/zeki1` |

※ WSL は cwd が `/home/USERNAME` でない場合ユーザー名なしで `(Ubuntu-24.04): /path` 形式

---

## 実装の注意点

- `mux.spawn_window()` は `(MuxTab, MuxPane, MuxWindow)` を返す
- workspace 名は内部的に保持したまま（display label のみ変更）
- `setup_project_tabs()` は New Window でも呼ぶ（Switch Workspace と同等の動作）

## 検証方法

1. WezTerm リロード
2. `Leader+F` → プロジェクト一覧のラベルが `user(host): /path` 形式になることを確認
3. プロジェクト選択 → 2 段階目で `New Window` を選ぶ → 新しい GUI ウィンドウが開くことを確認
4. 既存ワークスペースがある場合、新しいウィンドウがそのワークスペース内に作成されることを確認
5. `Switch Workspace` は従来通り動作することを確認
