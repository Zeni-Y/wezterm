local wezterm = require 'wezterm'
local act = wezterm.action
local mux = wezterm.mux
local frecency = require 'frecency'

local M = {}

-- ============================================
-- Pane Project Tracking
-- ============================================
-- Maps pane_id (string) -> project name, persisted in GLOBAL across reloads
local function set_pane_project(pane_id, name)
    if not wezterm.GLOBAL.pane_projects then
        wezterm.GLOBAL.pane_projects = {}
    end
    wezterm.GLOBAL.pane_projects[tostring(pane_id)] = name
end

function M.get_pane_project(pane_id)
    local t = wezterm.GLOBAL.pane_projects
    return t and t[tostring(pane_id)]
end

-- ============================================
-- Project Workspace System
-- ============================================
local projects_file = wezterm.home_dir .. '/.config/wezterm/workspace.json'

-- Expand ~ to home directory
local function expand_path(path)
    if path and path:sub(1, 1) == '~' then
        return wezterm.home_dir .. path:sub(2)
    end
    return path
end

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

-- Parse ~/.ssh/config and return a list of Host entries (no wildcards)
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

local function fetch_directories(host_id)
    local cmd
    if host_id == 'local' then
        if wezterm.target_triple:match('windows') then
            cmd = {
                'powershell.exe', '-NoProfile', '-Command',
                '[Console]::OutputEncoding=[System.Text.Encoding]::UTF8;' ..
                'Get-ChildItem -Path $HOME -Directory -Recurse -Depth 2 |' ..
                'Select-Object -ExpandProperty FullName',
            }
        else
            cmd = { 'find', wezterm.home_dir, '-maxdepth', '3', '-type', 'd' }
        end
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
    wezterm.log_info('[fetch_directories] host=' .. host_id .. ' cmd=' .. table.concat(cmd, ' '))
    local ok, stdout, stderr = wezterm.run_child_process(cmd)
    wezterm.log_info('[fetch_directories] ok=' .. tostring(ok) .. ' stdout_len=' .. #stdout .. ' stderr=' .. (stderr or ''))
    if not ok then return {} end
    stdout = stdout:gsub('%z', ''):gsub('\r', '')
    local dirs = {}
    for line in stdout:gmatch('[^\n]+') do
        if line ~= '' then table.insert(dirs, line) end
    end
    wezterm.log_info('[fetch_directories] found ' .. #dirs .. ' dirs')
    if #dirs > 0 then wezterm.log_info('[fetch_directories] first=' .. dirs[1]) end
    table.sort(dirs)
    return dirs
end

local function find_existing_project(host_id, cwd)
    local projects = load_projects()
    for name, project in pairs(projects) do
        if project.cwd == cwd then
            if host_id == 'local' and not project.ssh_host and not project.wsl_distro then
                return project
            elseif host_id:match('^ssh:') then
                local host = host_id:match('^ssh:(.+)$')
                if project.ssh_host == host then return project end
            elseif host_id:match('^wsl:') then
                local distro = host_id:match('^wsl:(.+)$')
                if project.wsl_distro == distro then return project end
            end
        end
    end
    return nil
end

local function build_new_project(host_id, cwd)
    local basename = cwd:match('[^\\/]+$') or cwd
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

local function get_active_workspaces()
    local active = {}
    for _, win in ipairs(mux.all_windows()) do
        active[win:get_workspace()] = true
    end
    return active
end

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

local function build_project_choices()
    local projects = load_projects()
    local active = get_active_workspaces()
    local project_items = {}
    local ssh_items = {}
    local seen = {}

    for name, project in pairs(projects) do
        seen[name] = true
        local is_active = active[name] and true or false
        local status = is_active and '● ' or '○ '
        table.insert(project_items, {
            id = 'project:' .. name,
            label = '  ' .. status .. project_location_label(project),
            is_active = is_active,
        })
    end

    for name, _ in pairs(active) do
        if not seen[name] then
            table.insert(project_items, {
                id = 'workspace:' .. name,
                label = '  ● ' .. name .. ' (ad-hoc)',
                is_active = true,
            })
        end
    end

    local launcher_scores = frecency.scores('launcher')
    local function launcher_sort(a, b)
        if a.is_active ~= b.is_active then return a.is_active end
        local sa, sb = launcher_scores[a.id] or 0, launcher_scores[b.id] or 0
        if sa ~= sb then return sa > sb end
        return a.label < b.label
    end

    table.sort(project_items, launcher_sort)

    -- SSH hosts from ~/.ssh/config (not already defined as projects)
    for _, host in ipairs(parse_ssh_hosts()) do
        if not seen[host] then
            local is_active = active[host] and true or false
            local status = is_active and '● ' or '○ '
            table.insert(ssh_items, {
                id = 'ssh:' .. host,
                label = '  ' .. status .. host,
                is_active = is_active,
            })
        end
    end

    table.sort(ssh_items, launcher_sort)

    -- Assemble with section headers
    local choices = {}

    if #project_items > 0 then
        table.insert(choices, { id = 'header:', label = '[project]' })
        for _, item in ipairs(project_items) do
            table.insert(choices, { id = item.id, label = item.label })
        end
    end

    if #ssh_items > 0 then
        table.insert(choices, { id = 'header:', label = '[ssh]' })
        for _, item in ipairs(ssh_items) do
            table.insert(choices, { id = item.id, label = item.label })
        end
    end

    return choices, projects
end

-- Build SSH args for spawn_tab / SwitchToWorkspace spawn
local function build_ssh_args(ssh_host, cwd, cmd)
    local remote = {}
    if cwd then
        table.insert(remote, 'cd ' .. cwd)
    end
    if cmd then
        table.insert(remote, cmd .. '; $SHELL -l')
    else
        table.insert(remote, '$SHELL -l')
    end
    return { 'ssh', '-t', ssh_host, table.concat(remote, ' && ') }
end

local function setup_project_tabs(project)
    local tabs = project.tabs or {}
    local start_index = project.ssh_host and 2 or 1

    if start_index > #tabs then return end

    wezterm.time.call_after(0.3, function()
        local workspace_windows = {}
        for _, win in ipairs(mux.all_windows()) do
            if win:get_workspace() == project.workspace then
                table.insert(workspace_windows, win)
            end
        end

        if #workspace_windows == 0 then return end
        local mux_win = workspace_windows[1]

        for i = start_index, #tabs do
            local tab_config = tabs[i]
            local tab, pane

            if project.ssh_host then
                tab, pane = mux_win:spawn_tab {
                    args = build_ssh_args(project.ssh_host, project.cwd, tab_config.cmd)
                }
            else
                if i == 1 then
                    tab = mux_win:active_tab()
                    pane = tab:active_pane()
                else
                    local tab_spawn = {}
                    if project.wsl_distro then
                        local distro = project.wsl_distro
                        if distro == true then
                            tab_spawn.domain = { DomainName = 'WSL' }
                        else
                            tab_spawn.domain = { DomainName = 'WSL:' .. distro }
                        end
                    end
                    tab, pane = mux_win:spawn_tab(tab_spawn)
                end
                if project.cwd then
                    pane:send_text('cd ' .. project.cwd .. '\n')
                end
                if tab_config.cmd then
                    pane:send_text(tab_config.cmd .. '\n')
                end
            end
        end

        local first_tab = mux_win:tabs()[1]
        if first_tab then
            first_tab:activate()
        end
    end)
end

local function switch_or_start_project(window, pane, id)
    if id:match('^header:') then return end

    frecency.touch('launcher', id)

    local ws_name = id:match('^workspace:(.+)$')
    if ws_name then
        window:perform_action(act.SwitchToWorkspace { name = ws_name }, pane)
        return
    end

    -- SSH host from ~/.ssh/config (no project definition)
    local ssh_host = id:match('^ssh:(.+)$')
    if ssh_host then
        local active = get_active_workspaces()
        if active[ssh_host] then
            window:perform_action(act.SwitchToWorkspace { name = ssh_host }, pane)
        else
            window:perform_action(
                act.SwitchToWorkspace {
                    name = ssh_host,
                    spawn = { args = build_ssh_args(ssh_host, nil, nil), domain = { DomainName = 'local' } },
                },
                pane
            )
        end
        return
    end

    local name = id:match('^project:(.+)$')
    if not name then return end

    local active = get_active_workspaces()
    local projects = load_projects()
    local project = projects[name]

    if active[name] then
        window:perform_action(act.SwitchToWorkspace { name = name }, pane)
    else
        local spawn = {}
        if project and project.ssh_host then
            local first_tab = project.tabs and project.tabs[1]
            spawn.args = build_ssh_args(project.ssh_host, project.cwd, first_tab and first_tab.cmd)
            spawn.domain = { DomainName = 'local' }
        else
            if project and project.wsl_distro then
                local distro = project.wsl_distro
                spawn.cwd = project.cwd
                if distro == true then
                    spawn.domain = { DomainName = 'WSL' }
                else
                    spawn.domain = { DomainName = 'WSL:' .. distro }
                end
            else
                spawn.cwd = project and project.cwd or wezterm.home_dir
                spawn.domain = { DomainName = 'local' }
            end
        end

        window:perform_action(
            act.SwitchToWorkspace { name = name, spawn = spawn },
            pane
        )

        if project and project.tabs then
            setup_project_tabs(project)
        end
    end
end

-- Return display label for a workspace: basename(host) or basename
function M.get_workspace_display(ws_name)
    local projects = load_projects()
    local project = projects[ws_name]
    if not project then return ws_name end
    local cwd = project.cwd or ''
    local basename = cwd:match('[^\\/]+$') or cwd
    local host = project.ssh_host or (type(project.wsl_distro) == 'string' and project.wsl_distro)
    if host then
        return basename .. '(' .. host .. ')'
    else
        return basename
    end
end

-- Switch to workspace by 1-based index (sorted alphabetically)
function M.switch_workspace_by_index_action(n)
    return wezterm.action_callback(function(window, pane)
        local names = wezterm.mux.get_workspace_names()
        table.sort(names)
        if names[n] then
            window:perform_action(act.SwitchToWorkspace { name = names[n] }, pane)
        end
    end)
end

-- Switch to adjacent workspace (delta: +1 = next, -1 = prev), sorted alphabetically
function M.switch_workspace_relative_action(delta)
    return wezterm.action_callback(function(window, pane)
        local names = wezterm.mux.get_workspace_names()
        table.sort(names)
        local current = window:active_workspace()

        local idx = 1
        for i, name in ipairs(names) do
            if name == current then idx = i; break end
        end

        local next_idx = ((idx - 1 + delta) % #names) + 1
        window:perform_action(act.SwitchToWorkspace { name = names[next_idx] }, pane)
    end)
end

-- Workspace list selector (like tab navigator)
function M.workspace_list_action()
    return wezterm.action_callback(function(window, pane)
        local names = wezterm.mux.get_workspace_names()
        table.sort(names)
        local current = window:active_workspace()

        local choices = {}
        for _, name in ipairs(names) do
            local label = (name == current) and ('● ' .. name) or ('○ ' .. name)
            table.insert(choices, { id = name, label = label })
        end

        window:perform_action(
            act.InputSelector {
                title = 'Switch Workspace',
                choices = choices,
                fuzzy = true,
                action = wezterm.action_callback(function(_, inner_pane, id)
                    if id then
                        window:perform_action(act.SwitchToWorkspace { name = id }, inner_pane)
                    end
                end),
            },
            pane
        )
    end)
end

-- Rename current workspace
function M.rename_workspace_action()
    return act.PromptInputLine {
        description = 'Rename workspace',
        action = wezterm.action_callback(function(window, pane, line)
            if line and line ~= '' then
                wezterm.mux.rename_workspace(window:active_workspace(), line)
            end
        end),
    }
end

-- Split current pane and open a chosen project in the new pane
-- direction: 'Right' | 'Left' | 'Bottom' | 'Top'
function M.split_with_project_action(direction)
    return wezterm.action_callback(function(window, pane)
        local projects = load_projects()
        local choices = {}
        for name, project in pairs(projects) do
            table.insert(choices, {
                id = name,
                label = name .. ' (' .. (project.cwd or '?') .. ')',
            })
        end
        table.sort(choices, function(a, b) return a.label < b.label end)

        if #choices == 0 then
            window:toast_notification('WezTerm', 'No projects found', nil, 3000)
            return
        end

        window:perform_action(
            act.InputSelector {
                title = 'Open in split pane',
                choices = choices,
                fuzzy = true,
                action = wezterm.action_callback(function(_, _, id, _)
                    if not id then return end
                    local project = projects[id]
                    if not project then return end

                    local split_args = { direction = direction }

                    if project.ssh_host then
                        local first_tab = project.tabs and project.tabs[1]
                        split_args.args = build_ssh_args(
                            project.ssh_host, project.cwd,
                            first_tab and first_tab.cmd
                        )
                    else
                        split_args.cwd = project.cwd
                        if project.wsl_distro then
                            local distro = project.wsl_distro
                            split_args.domain = distro == true
                                and { DomainName = 'WSL' }
                                or  { DomainName = 'WSL:' .. distro }
                        end
                    end

                    local new_pane = pane:split(split_args)
                    set_pane_project(new_pane:pane_id(), id)

                    -- Run first tab command if not SSH (SSH already has it in args)
                    if not project.ssh_host then
                        local first_tab = project.tabs and project.tabs[1]
                        if first_tab and first_tab.cmd then
                            new_pane:send_text(first_tab.cmd .. '\n')
                        end
                    end
                end),
            },
            pane
        )
    end)
end

-- Project launcher action (used by keybinds)
function M.project_launcher_action()
    return wezterm.action_callback(function(window, pane)
        local choices, _ = build_project_choices()

        if #choices == 0 then
            window:toast_notification('WezTerm', 'No projects found in ' .. projects_dir, nil, 3000)
            return
        end

        window:perform_action(
            act.InputSelector {
                title = 'Switch to Project',
                choices = choices,
                fuzzy = true,
                action = wezterm.action_callback(function(inner_window, inner_pane, id, label)
                    if id then
                        switch_or_start_project(inner_window, inner_pane, id)
                    end
                end),
            },
            pane
        )
    end)
end

-- Create workspace action: select host → select directory → save & open
function M.create_workspace_action()
    return wezterm.action_callback(function(window, pane)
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

        frecency.sort_by_frecency(host_choices, 'new_ws_host')

        window:perform_action(
            act.InputSelector {
                title = 'New Workspace - Select Host',
                choices = host_choices,
                fuzzy = true,
                action = wezterm.action_callback(function(_, _, host_id)
                    if not host_id then return end
                    frecency.touch('new_ws_host', host_id)
                    local dirs = fetch_directories(host_id)
                    if #dirs == 0 then
                        window:toast_notification('WezTerm', 'No directories found on ' .. host_id, nil, 3000)
                        return
                    end
                    local dir_choices = {}
                    for _, d in ipairs(dirs) do
                        table.insert(dir_choices, { id = d, label = d })
                    end
                    local dir_scope = 'new_ws_dir:' .. host_id
                    frecency.sort_by_frecency(dir_choices, dir_scope)
                    window:perform_action(
                        act.InputSelector {
                            title = 'New Workspace - Select Directory',
                            choices = dir_choices,
                            fuzzy = true,
                            action = wezterm.action_callback(function(_, _, cwd)
                                if not cwd then return end
                                frecency.touch(dir_scope, cwd)
                                local existing = find_existing_project(host_id, cwd)
                                if existing then
                                    window:toast_notification('WezTerm', 'Already exists: ' .. existing.workspace, nil, 3000)
                                    switch_or_start_project(window, pane, 'project:' .. existing.workspace)
                                    return
                                end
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

return M
