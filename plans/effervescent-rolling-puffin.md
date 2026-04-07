# Plan: Dynamic Workspace Creation via Host + Directory Selection

## Context

Currently, workspaces are defined statically in `workspace.json`. The user wants a dynamic workflow to create workspaces by:

1. Selecting a host (local / SSH / WSL)
2. Searching directories on that host via `find`
3. Auto-saving the result to `workspace.json` and opening it

Triggered by a new keybind `Leader+N`.

---

## Files to Modify

- `workspace.lua` — add 3 helpers + 1 exported function
- `keybinds.lua` — add `Leader+N` binding

---

## Implementation

### 1. Helper: `fetch_directories(host_id)` → `workspace.lua`

Runs `find` on the target host. Returns sorted list of directory paths.

```lua
local function fetch_directories(host_id)
    local cmd
    if host_id == 'local' then
        cmd = { 'find', wezterm.home_dir, '-maxdepth', '3', '-type', 'd' }
    elseif host_id:match('^ssh:') then
        local host = host_id:match('^ssh:(.+)$')
        cmd = { 'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10',
                host, 'find ~ -maxdepth 3 -type d' }
    elseif host_id:match('^wsl:') then
        local distro = host_id:match('^wsl:(.+)$')
        cmd = { 'wsl', '-d', distro, 'sh', '-c', 'find ~ -maxdepth 3 -type d' }
    else
        return {}
    end
    local ok, stdout, _ = wezterm.run_child_process(cmd)
    if not ok then return {} end
    local dirs = {}
    for line in stdout:gmatch('[^\n\r]+') do
        if line ~= '' then table.insert(dirs, line) end
    end
    table.sort(dirs)
    return dirs
end
```

### 2. Helper: `build_new_project(host_id, cwd)` → `workspace.lua`

Generates a unique workspace name from the directory basename + host.

```lua
local function build_new_project(host_id, cwd)
    local basename = cwd:match('[^/]+$') or cwd
    local ws_name = basename
    if host_id ~= 'local' then
        ws_name = basename .. '-' .. (host_id:match('^%a+:(.+)$') or host_id)
    end
    local projects = load_projects()
    local final = ws_name
    local i = 2
    while projects[final] do final = ws_name .. '-' .. i; i = i + 1 end

    local project = { workspace = final, cwd = cwd }
    if host_id:match('^ssh:') then
        project.ssh_host = host_id:match('^ssh:(.+)$')
    elseif host_id:match('^wsl:') then
        project.wsl_distro = host_id:match('^wsl:(.+)$')
    end
    return project
end
```

### 3. Helper: `save_project(project)` → `workspace.lua`

Appends a new project entry to `workspace.json`.

```lua
local function save_project(new_project)
    local list = {}
    local f = io.open(projects_file, 'r')
    if f then
        local ok, parsed = pcall(wezterm.json_parse, f:read('*a'))
        f:close()
        if ok and type(parsed) == 'table' then list = parsed end
    end
    table.insert(list, new_project)
    local f2 = io.open(projects_file, 'w')
    if f2 then f2:write(wezterm.json_encode(list)); f2:close() end
end
```

### 4. Exported: `M.create_workspace_action()` → `workspace.lua`

Three-stage flow: host → directory → save & open.

```lua
function M.create_workspace_action()
    return wezterm.action_callback(function(window, pane)
        -- Build host list
        local host_choices = { { id = 'local', label = '  local' } }
        for _, host in ipairs(parse_ssh_hosts()) do
            table.insert(host_choices, { id = 'ssh:' .. host, label = '  SSH: ' .. host })
        end
        local ok, stdout, _ = wezterm.run_child_process({ 'wsl', '--list', '--quiet' })
        if ok then
            stdout = stdout:gsub('%z', ''):gsub('\r', '')
            for line in stdout:gmatch('[^\n]+') do
                if line ~= '' then
                    table.insert(host_choices, { id = 'wsl:' .. line, label = '  WSL: ' .. line })
                end
            end
        end

        window:perform_action(
            act.InputSelector {
                title = 'New Workspace - Select Host',
                choices = host_choices,
                fuzzy = true,
                action = wezterm.action_callback(function(_, _, host_id)
                    if not host_id then return end
                    local dirs = fetch_directories(host_id)
                    if #dirs == 0 then
                        window:toast_notification('WezTerm', 'No directories found on ' .. host_id, nil, 3000)
                        return
                    end
                    local dir_choices = {}
                    for _, d in ipairs(dirs) do
                        table.insert(dir_choices, { id = d, label = d })
                    end
                    window:perform_action(
                        act.InputSelector {
                            title = 'New Workspace - Select Directory',
                            choices = dir_choices,
                            fuzzy = true,
                            action = wezterm.action_callback(function(_, _, cwd)
                                if not cwd then return end
                                local project = build_new_project(host_id, cwd)
                                save_project(project)
                                switch_or_start_project(window, pane, 'project:' .. project.workspace)
                            end),
                        },
                        pane
                    )
                end),
            },
            pane
        )
    end)
end
```

### 5. New keybind → `keybinds.lua`

Add after the `Leader+F` line (line 24):

```lua
{ key = 'n', mods = 'LEADER', action = workspace.create_workspace_action() }, -- new workspace
```

---

## Notes

- `wezterm.run_child_process` is synchronous — SSH `find` may block briefly (acceptable)
- WSL `--list --quiet` on Windows outputs UTF-16LE; null bytes are stripped via `gsub('%z', '')`
- Workspace name: `basename` for local, `basename-host` for SSH/WSL; conflicts resolved by `-2`, `-3` suffix
- After save, the new project appears in the existing `Leader+F` launcher on next open

---

## Verification

1. Press `Leader+N` → host list appears (local + SSH hosts + WSL distros)
2. Select SSH host → directory list fetches and appears (fuzzy searchable)
3. Select a directory → workspace opens and new entry appears in `workspace.json`
4. Press `Leader+F` → new workspace visible in project launcher
5. Test local host → home dir tree appears without SSH
6. Test WSL distro → WSL home dir tree appears
