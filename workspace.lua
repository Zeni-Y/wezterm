local wezterm = require 'wezterm'
local act = wezterm.action
local mux = wezterm.mux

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

    table.sort(project_items, function(a, b)
        if a.is_active ~= b.is_active then return a.is_active end
        return a.label < b.label
    end)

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

    table.sort(ssh_items, function(a, b)
        if a.is_active ~= b.is_active then return a.is_active end
        return a.label < b.label
    end)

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
                    spawn = { args = build_ssh_args(ssh_host, nil, nil) },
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
        else
            spawn.cwd = project and project.cwd or wezterm.home_dir
            if project and project.wsl_distro then
                local distro = project.wsl_distro
                if distro == true then
                    spawn.domain = { DomainName = 'WSL' }
                else
                    spawn.domain = { DomainName = 'WSL:' .. distro }
                end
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

local function open_project_in_new_tab(window, pane, id)
    if id:match('^header:') then return end

    local mux_win = window:mux_window()

    local ws_name = id:match('^workspace:(.+)$')
    if ws_name then
        mux_win:spawn_tab({})
        return
    end

    local ssh_host = id:match('^ssh:(.+)$')
    if ssh_host then
        mux_win:spawn_tab({ args = build_ssh_args(ssh_host, nil, nil) })
        return
    end

    local name = id:match('^project:(.+)$')
    if not name then return end

    local projects = load_projects()
    local project = projects[name]

    local tab, new_pane
    if project and project.ssh_host then
        local first_tab = project.tabs and project.tabs[1]
        tab, new_pane = mux_win:spawn_tab({
            args = build_ssh_args(project.ssh_host, project.cwd, first_tab and first_tab.cmd)
        })
    else
        local spawn = {}
        if project and project.wsl_distro then
            local distro = project.wsl_distro
            spawn.domain = distro == true
                and { DomainName = 'WSL' }
                or  { DomainName = 'WSL:' .. distro }
        end
        tab, new_pane = mux_win:spawn_tab(spawn)
        if project and project.cwd then
            new_pane:send_text('cd ' .. project.cwd .. '\n')
        end
        local first_tab = project and project.tabs and project.tabs[1]
        if first_tab and first_tab.cmd then
            new_pane:send_text(first_tab.cmd .. '\n')
        end
    end

    if new_pane then
        set_pane_project(new_pane:pane_id(), name)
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
                action = wezterm.action_callback(function(_, _, id, _)
                    if not id or id:match('^header:') then return end

                    window:perform_action(
                        act.InputSelector {
                            title = 'Open as...',
                            choices = {
                                { id = 'switch', label = '  Switch Workspace' },
                                { id = 'tab',    label = '  New Tab' },
                            },
                            fuzzy = false,
                            action = wezterm.action_callback(function(w2, p2, action_id)
                                if action_id == 'switch' then
                                    switch_or_start_project(w2, p2, id)
                                elseif action_id == 'tab' then
                                    open_project_in_new_tab(w2, p2, id)
                                end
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
