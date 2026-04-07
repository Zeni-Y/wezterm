# Plan: Persist opened workspaces in project launcher

## Context

Leader+F (`project_launcher_action`) のリストは 2 種類のエントリを表示する:

1. **workspace.json のプロジェクト** → 常に表示 (○/●)
2. **ad-hoc ワークスペース** → `mux.all_windows()` でアクティブな間だけ表示

`workspace.json` には example-\* しか定義されていないため、ユーザーが実際に使うワークスペースは ad-hoc 扱いになる。タブを全部閉じると `get_active_workspaces()` から消えてリストにも表示されなくなる。

**ゴール**: 一度でも launcher から開いたワークスペースは、タブを閉じた後も ○ (inactive) として常に表示し続ける。

## 実装方針

`wezterm.GLOBAL.known_workspaces` に開いたワークスペースの情報を記録し、`build_project_choices()` でそこから補完する。

`wezterm.GLOBAL` は config リロードをまたいで保持され、WezTerm が起動している間は消えない。

## 変更ファイル

**`/mnt/c/Users/zeki1/.config/wezterm/workspace.lua`** のみ変更

### 1. `known_workspaces` 読み書きヘルパー (新規追加)

```lua
local function get_known_workspaces()
    if not wezterm.GLOBAL.known_workspaces then
        wezterm.GLOBAL.known_workspaces = {}
    end
    return wezterm.GLOBAL.known_workspaces
end

local function remember_workspace(name, id_prefix)
    local known = get_known_workspaces()
    known[name] = id_prefix .. name  -- 例: "workspace:myws", "ssh:host1"
end
```

### 2. `switch_or_start_project()` で呼び出し

3 つの分岐それぞれで `remember_workspace()` を呼ぶ:

```lua
-- workspace: 分岐
remember_workspace(ws_name, 'workspace:')

-- ssh: 分岐
remember_workspace(ssh_host, 'ssh:')

-- project: 分岐
remember_workspace(name, 'project:')
```

### 3. `build_project_choices()` で `known_workspaces` を表示

既存の active/project ループの後に追加:

```lua
-- known だが seen でないもの (workspace.json になく、現在 active でもない)
for name, id in pairs(get_known_workspaces()) do
    if not seen[name] then
        seen[name] = true
        local label_suffix = id:match('^ssh:') and '' or ' (closed)'
        table.insert(project_items, {
            id = id,
            label = '  ○ ' .. name .. label_suffix,
            is_active = false,
        })
    end
end
```

`seen` テーブルは workspace.json プロジェクトと active ワークスペースを既にカバーしているので、重複しない。

## 表示の変化例

| 状態                         | 表示                   |
| ---------------------------- | ---------------------- |
| 未開封 (workspace.json のみ) | ○ example-local (~/..) |
| アクティブ                   | ● myproject (closed)   |
| 閉じた後 (known に記録済み)  | ○ myproject (closed)   |

## 検証方法

1. WezTerm 起動 → Leader+F → 任意のプロジェクトまたは新規ワークスペースを開く
2. そのワークスペースのタブを全部閉じる
3. Leader+F を再度開く → ○ で表示されることを確認
4. 再選択すると → ワークスペースが再作成されることを確認
