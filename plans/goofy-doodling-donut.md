# Plan: Workspace Tab Numbering + Leader+N Navigation

## Context

WezTerm workspaces are displayed as a horizontal list in the bottom status bar (sorted alphabetically). Currently, navigation is only possible via relative keys (j/k) or a fuzzy launcher. The user wants each workspace to show a visible index number and be directly accessible via `Leader+<number>`.

## Changes

### 1. `workspace.lua` — Add `switch_workspace_by_index_action(n)`

Add a new exported function after `switch_workspace_relative_action` (line 298):

```lua
function M.switch_workspace_by_index_action(n)
    return wezterm.action_callback(function(window, pane)
        local names = wezterm.mux.get_workspace_names()
        table.sort(names)
        if names[n] then
            window:perform_action(act.SwitchToWorkspace { name = names[n] }, pane)
        end
    end)
end
```

### 2. `appearance.lua` — Show index prefix in workspace bar

In the `update-status` callback, the loop over workspaces (lines 97–108) iterates a sorted list. Prefix each workspace with its 1-based index:

```lua
for i, ws in ipairs(all_workspaces) do
    local prefix = tostring(i) .. ':'
    if ws == active_ws then
        local display = pane_context and (ws .. ': ' .. pane_context) or ws
        table.insert(left_items, { Foreground = { Color = '#d7af00' } })
        table.insert(left_items, { Attribute = { Intensity = 'Bold' } })
        table.insert(left_items, { Text = '  ' .. prefix .. display .. '  ' })
        table.insert(left_items, { Attribute = { Intensity = 'Normal' } })
    else
        table.insert(left_items, { Foreground = { Color = '#5c6370' } })
        table.insert(left_items, { Text = '  ' .. prefix .. ws .. '  ' })
    end
end
```

Result example: ` 1:default    2:wsl-wezterm    3:hg2d1-home `

### 3. `keybinds.lua` — Add Leader+1 through Leader+9

Add to `M.keys` in the "Workspace navigation" section:

```lua
-- Direct workspace navigation by index
{ key = '1', mods = 'LEADER', action = workspace.switch_workspace_by_index_action(1) },
{ key = '2', mods = 'LEADER', action = workspace.switch_workspace_by_index_action(2) },
{ key = '3', mods = 'LEADER', action = workspace.switch_workspace_by_index_action(3) },
{ key = '4', mods = 'LEADER', action = workspace.switch_workspace_by_index_action(4) },
{ key = '5', mods = 'LEADER', action = workspace.switch_workspace_by_index_action(5) },
{ key = '6', mods = 'LEADER', action = workspace.switch_workspace_by_index_action(6) },
{ key = '7', mods = 'LEADER', action = workspace.switch_workspace_by_index_action(7) },
{ key = '8', mods = 'LEADER', action = workspace.switch_workspace_by_index_action(8) },
{ key = '9', mods = 'LEADER', action = workspace.switch_workspace_by_index_action(9) },
```

## Files Modified

- `workspace.lua` — new function after line 298
- `appearance.lua` — modify loop lines 97–108
- `keybinds.lua` — add 9 keybindings in the workspace navigation section

## Verification

1. Reload WezTerm config (`Leader+r`)
2. Confirm workspace bar shows `1:name`, `2:name`, etc.
3. Press `Leader+1` → switches to the first workspace
4. Press `Leader+2` → switches to the second workspace
5. Open a new workspace to confirm index shifts and `Leader+N` follows the updated order
