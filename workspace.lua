local wezterm = require 'wezterm'
local act = wezterm.action
local mux = wezterm.mux
local frecency = require 'frecency'

local M = {}

-- Tagged logger. View with the debug overlay (leader -> L) or by launching
-- wezterm.exe from a terminal, where wezterm.log_info also goes to stderr.
local function log(msg)
    wezterm.log_info('[workspace] ' .. msg)
end

-- ============================================
-- Connection Status (for status bar / notifications)
-- ============================================
-- wezterm.GLOBAL.connection_status = { text, state('connecting'|'ok'|'error'), expires_at }
-- Read by appearance.lua's update-status handler to render a status-bar indicator.
-- Also fires a toast immediately, since update-status can't repaint mid blocking call
-- (list_directory / ssh connect run synchronously on the GUI thread).
local function set_connection_status(window, text, state, ttl)
    log('status[' .. state .. ']: ' .. text .. ' (window=' .. tostring(window) .. ')')
    wezterm.GLOBAL.connection_status = {
        text = text,
        state = state,
        expires_at = os.time() + (ttl or 5),
    }
    if window then
        local ok, err = pcall(function()
            window:toast_notification('WezTerm', text, nil, state == 'error' and 6000 or 3000)
        end)
        if not ok then
            log('toast_notification failed: ' .. tostring(err))
        end
    else
        log('status set with no window handle -- toast skipped')
    end
end

function M.get_connection_status()
    local s = wezterm.GLOBAL.connection_status
    if not s then return nil end
    if os.time() > s.expires_at then return nil end
    return s
end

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

-- Single-quote a value for safe use in a remote shell command (handles spaces / symbols
-- in directory names, e.g. from `find` output).
local function shell_quote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- host_id 上の path 直下のサブディレクトリを列挙する (再帰しない)。
-- path は末尾に '..' を含んでよい: cd + pwd (Windows は Set-Location) 側で正規化
-- させるので、Lua 側で親パスの文字列計算をしなくて済む。path == '~' はリモートの
-- ホームディレクトリ (シェルに解決させる)。
-- 戻り値: { path = 正規化済み絶対パス, dirs = { 絶対パス... } }、失敗時は nil。
-- quiet は成功時のステータス/トーストを抑制する (階層移動のたびに通知が出ると
-- うるさいので、初回接続のみ表示する)。
local function list_directory(window, host_id, path, quiet)
    local cmd
    local is_remote = host_id ~= 'local'
    -- 1 行目に pwd (正規化済みパス)、2 行目以降に直下のディレクトリを絶対パスで出す
    local cd_part = path == '~' and 'cd' or ('cd ' .. shell_quote(path))
    local posix_cmd = cd_part .. ' && pwd && find "$PWD" -mindepth 1 -maxdepth 1 -type d | sort'
    if host_id == 'local' then
        if wezterm.target_triple:match('windows') then
            cmd = {
                'powershell.exe', '-NoProfile', '-Command',
                -- Set-Location 失敗時に後続を実行させない (exit code 非 0 で ok=false に落とす)
                "$ErrorActionPreference='Stop';" ..
                '[Console]::OutputEncoding=[System.Text.Encoding]::UTF8;' ..
                "Set-Location -LiteralPath '" .. path:gsub("'", "''") .. "';" ..
                '(Get-Location).Path;' ..
                'Get-ChildItem -Directory -Force | Select-Object -ExpandProperty FullName',
            }
        else
            cmd = { 'sh', '-c', posix_cmd }
        end
    elseif host_id:match('^ssh:') then
        local host = host_id:match('^ssh:(.+)$')
        cmd = { 'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', host, posix_cmd }
    elseif host_id:match('^wsl:') then
        local distro = host_id:match('^wsl:(.+)$')
        -- --exec 必須: なしだと wsl.exe が引数をスペースで再連結してシェルに渡すため
        -- クォートが落ち、`sh -c cd` までしか意図通り動かない。残りの pwd/find は
        -- wezterm.exe の cwd (インストール先) で実行されてしまう
        cmd = { 'wsl', '-d', distro, '--exec', 'sh', '-c', posix_cmd }
    else
        return nil
    end

    if is_remote and not quiet then
        set_connection_status(window, '接続中: ' .. host_id, 'connecting', 30)
    end

    wezterm.log_info('[list_directory] host=' .. host_id .. ' path=' .. path)
    local ok, stdout, stderr = wezterm.run_child_process(cmd)
    wezterm.log_info('[list_directory] ok=' .. tostring(ok) .. ' stdout_len=' .. #stdout .. ' stderr=' .. (stderr or ''))
    if not ok then
        local detail = stderr and stderr:gsub('%s+$', '') or ''
        set_connection_status(window, '一覧取得失敗: ' .. host_id .. (detail ~= '' and (' (' .. detail .. ')') or ''), 'error', 10)
        return nil
    end
    stdout = stdout:gsub('%z', ''):gsub('\r', '')
    local cur, dirs = nil, {}
    for line in stdout:gmatch('[^\n]+') do
        if line ~= '' then
            if not cur then
                cur = line
            else
                table.insert(dirs, line)
            end
        end
    end
    if not cur then
        set_connection_status(window, '一覧取得失敗: ' .. host_id .. ' (出力が空)', 'error', 10)
        return nil
    end
    wezterm.log_info('[list_directory] cwd=' .. cur .. ' found ' .. #dirs .. ' dir(s)')

    if is_remote and not quiet then
        set_connection_status(window, '接続成功: ' .. host_id, 'ok', 5)
    end

    return { path = cur, dirs = dirs }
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
        table.insert(remote, 'cd ' .. shell_quote(cwd))
    end
    if cmd then
        table.insert(remote, cmd .. '; $SHELL -l')
    else
        table.insert(remote, '$SHELL -l')
    end
    return { 'ssh', '-t', ssh_host, table.concat(remote, ' && ') }
end

-- Verify a newly-spawned workspace actually appeared in the mux. act.SwitchToWorkspace
-- with a `spawn` table fails silently (no error, no toast) if the spawn itself errors out
-- before a pane exists, so this is the only way to catch a truly "no reaction" case.
local function verify_workspace_appeared(window, name, label)
    log('verify_workspace_appeared: scheduled check for name=' .. name .. ' in 3s')
    wezterm.time.call_after(3, function()
        local names = wezterm.mux.get_workspace_names()
        local exists = false
        for _, n in ipairs(names) do
            if n == name then exists = true; break end
        end
        log('verify_workspace_appeared: name=' .. name .. ' exists=' .. tostring(exists)
            .. ' all_workspaces=[' .. table.concat(names, ', ') .. ']')
        if not exists then
            set_connection_status(window, '接続失敗(反応なし): ' .. (label or name), 'error', 10)
        end
    end)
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
                    pane:send_text('cd ' .. shell_quote(project.cwd) .. '\n')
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

local function switch_or_start_project_impl(window, pane, id)
    log('switch_or_start_project: id=' .. tostring(id) .. ' window=' .. tostring(window) .. ' pane=' .. tostring(pane))

    if id:match('^header:') then
        log('  -> header row, ignoring')
        return
    end

    frecency.touch('launcher', id)

    local ws_name = id:match('^workspace:(.+)$')
    if ws_name then
        log('  branch=ad-hoc-workspace name=' .. ws_name)
        window:perform_action(act.SwitchToWorkspace { name = ws_name }, pane)
        log('  perform_action(SwitchToWorkspace) returned')
        return
    end

    -- SSH host from ~/.ssh/config (no project definition)
    local ssh_host = id:match('^ssh:(.+)$')
    if ssh_host then
        local active = get_active_workspaces()
        log('  branch=ssh-host host=' .. ssh_host .. ' already_active=' .. tostring(active[ssh_host] and true or false))
        if active[ssh_host] then
            window:perform_action(act.SwitchToWorkspace { name = ssh_host }, pane)
            log('  perform_action(SwitchToWorkspace, no spawn) returned')
        else
            local ssh_args = build_ssh_args(ssh_host, nil, nil)
            log('  spawn args=' .. table.concat(ssh_args, ' '))
            set_connection_status(window, '接続中: ssh:' .. ssh_host, 'connecting', 15)
            window:perform_action(
                act.SwitchToWorkspace {
                    name = ssh_host,
                    spawn = { args = ssh_args, domain = { DomainName = 'local' } },
                },
                pane
            )
            log('  perform_action(SwitchToWorkspace, spawn) returned')
            verify_workspace_appeared(window, ssh_host, 'ssh:' .. ssh_host)
        end
        return
    end

    local name = id:match('^project:(.+)$')
    if not name then
        log('  -> id matched no known pattern, ignoring')
        return
    end

    local active = get_active_workspaces()
    local projects = load_projects()
    local project = projects[name]
    log('  branch=project name=' .. name
        .. ' already_active=' .. tostring(active[name] and true or false)
        .. ' project_found=' .. tostring(project ~= nil))
    if project then
        log('  project detail: cwd=' .. tostring(project.cwd)
            .. ' ssh_host=' .. tostring(project.ssh_host)
            .. ' wsl_distro=' .. tostring(project.wsl_distro))
    end

    if active[name] then
        window:perform_action(act.SwitchToWorkspace { name = name }, pane)
        log('  perform_action(SwitchToWorkspace, no spawn) returned')
    else
        local spawn = {}
        local label = name
        if project and project.ssh_host then
            local first_tab = project.tabs and project.tabs[1]
            spawn.args = build_ssh_args(project.ssh_host, project.cwd, first_tab and first_tab.cmd)
            spawn.domain = { DomainName = 'local' }
            label = 'ssh:' .. project.ssh_host
            log('  spawn.args=' .. table.concat(spawn.args, ' '))
            set_connection_status(window, '接続中: ' .. label, 'connecting', 15)
        else
            if project and project.wsl_distro then
                local distro = project.wsl_distro
                spawn.cwd = project.cwd
                if distro == true then
                    spawn.domain = { DomainName = 'WSL' }
                else
                    spawn.domain = { DomainName = 'WSL:' .. distro }
                end
                log('  spawn.cwd=' .. tostring(spawn.cwd) .. ' spawn.domain=' .. tostring(spawn.domain.DomainName))
            else
                spawn.cwd = project and project.cwd or wezterm.home_dir
                spawn.domain = { DomainName = 'local' }
                log('  spawn.cwd=' .. tostring(spawn.cwd) .. ' spawn.domain=local')
            end
        end

        window:perform_action(
            act.SwitchToWorkspace { name = name, spawn = spawn },
            pane
        )
        log('  perform_action(SwitchToWorkspace, spawn) returned')
        verify_workspace_appeared(window, name, label)

        if project and project.tabs then
            log('  scheduling setup_project_tabs, ' .. #project.tabs .. ' tab(s)')
            setup_project_tabs(project)
        end
    end
end

-- Wrapped so a Lua error deep in the chain (bad ssh config entry, malformed project
-- entry, etc.) surfaces as a status/toast instead of doing nothing visibly.
local function switch_or_start_project(window, pane, id)
    local ok, err = pcall(switch_or_start_project_impl, window, pane, id)
    if not ok then
        wezterm.log_error('[switch_or_start_project] ' .. tostring(err))
        set_connection_status(window, 'エラー: ' .. tostring(err), 'error', 12)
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

-- ============================================
-- New-workspace flow (host selector -> directory browser)
-- ============================================
-- RELIABILITY RULE: every wezterm.on / wezterm.action_callback in this flow is
-- registered at config-eval time (module top level), never at runtime inside
-- another callback or event handler. wezterm evaluates the config in a pool of
-- Lua contexts, and event/callback dispatch can land in any context of the pool.
-- A callback registered at runtime exists only in the one context that happened
-- to run that code, so dispatch to another context is a silent no-op -- this was
-- the recurring 「選んでも無反応」 bug (first the nested-selector variant, then
-- the callback created inside the 'workspace-dir-select' handler). Eval-time
-- registrations run identically in every pool context, so the callback exists
-- everywhere. Dynamic state is passed through wezterm.GLOBAL as JSON instead
-- (GLOBAL is shared across contexts; JSON because GLOBAL tables come back as
-- userdata proxies).

-- Open (or re-open) the directory browser at `path`. Always goes through
-- EmitEvent instead of opening the InputSelector directly: continuations set up
-- inside an InputSelector action callback are unreliable in this build (a nested
-- selector renders but its Enter callback never fires; call_after scheduled there
-- never fires -- wezterm/wezterm #3026 territory). EmitEvent goes through the
-- normal action-dispatch queue, so the handler runs after the current overlay has
-- fully closed. This also makes descend/ascend navigation work for free.
local function browse_directory(window, pane, host_id, path, quiet)
    wezterm.GLOBAL.pending_dir_select = wezterm.json_encode({
        host_id = host_id,
        path = path,
        quiet = quiet or false,
    })
    window:perform_action(act.EmitEvent 'workspace-dir-select', pane)
end

-- Enter callback of the directory-browser InputSelector (eval-time registration,
-- see RELIABILITY RULE above). Browsing context (host_id / current path) comes from
-- wezterm.GLOBAL.dir_browse_ctx, set by the 'workspace-dir-select' handler right
-- before it opens the selector.
local dir_select_action = wezterm.action_callback(function(dir_window, dir_pane, id)
    local raw = wezterm.GLOBAL.dir_browse_ctx
    if not raw then
        log('dir_select_action fired with no browse ctx, ignoring')
        return
    end
    local ok_parse, ctx = pcall(wezterm.json_parse, raw)
    if not ok_parse or not ctx then
        log('dir_select_action: failed to parse browse ctx, ignoring: ' .. tostring(ctx))
        return
    end
    local host_id, cur, sep = ctx.host_id, ctx.path, ctx.sep
    log('directory choice: id=' .. tostring(id) .. ' at ' .. cur .. ' (host=' .. host_id .. ')')
    if not id then
        wezterm.GLOBAL.dir_browse_ctx = nil
        log('  -> cancelled')
        return
    end
    if id == '..' then
        -- '..' の解決は list_directory の cd + pwd に任せる
        browse_directory(dir_window, dir_pane, host_id, cur .. sep .. '..', true)
        return
    end
    if id ~= '.' then
        browse_directory(dir_window, dir_pane, host_id, id, true)
        return
    end
    -- '.' = ここでワークスペース作成
    wezterm.GLOBAL.dir_browse_ctx = nil
    local cwd = cur
    frecency.touch('new_ws_dir:' .. host_id, cwd)
    local ok, err = pcall(function()
        local existing = find_existing_project(host_id, cwd)
        log('  find_existing_project -> ' .. tostring(existing and existing.workspace or nil))
        if existing then
            dir_window:toast_notification('WezTerm', 'Already exists: ' .. existing.workspace, nil, 3000)
            switch_or_start_project(dir_window, dir_pane, 'project:' .. existing.workspace)
            return
        end
        local project = build_new_project(host_id, cwd)
        log('  build_new_project -> workspace=' .. project.workspace)
        save_project(project)
        log('  save_project done, calling switch_or_start_project')
        switch_or_start_project(dir_window, dir_pane, 'project:' .. project.workspace)
        log('  switch_or_start_project call returned')
    end)
    if not ok then
        wezterm.log_error('[create_workspace_action] ' .. tostring(err))
        set_connection_status(dir_window, 'エラー: ' .. tostring(err), 'error', 12)
    else
        log('  directory-select handler completed without error')
    end
end)

-- VS Code のフォルダ選択風ディレクトリブラウザ。ホームから始めて 1 階層ずつ
-- 降りる/昇る。「ここでワークスペース作成」を選んだ時点のディレクトリで確定する。
wezterm.on('workspace-dir-select', function(window, pane)
    local raw = wezterm.GLOBAL.pending_dir_select
    wezterm.GLOBAL.pending_dir_select = nil
    if not raw then
        log('workspace-dir-select fired with no pending state, ignoring')
        return
    end
    local ok_parse, p = pcall(wezterm.json_parse, raw)
    if not ok_parse or not p then
        log('workspace-dir-select: failed to parse pending state, ignoring: ' .. tostring(p))
        return
    end
    local host_id = p.host_id
    local listing = list_directory(window, host_id, p.path, p.quiet)
    if not listing then
        log('workspace-dir-select: listing failed for path=' .. tostring(p.path) .. ', aborting')
        return
    end
    local cur = listing.path
    local sep = cur:find('\\') and '\\' or '/'

    local sub_choices = {}
    for _, d in ipairs(listing.dirs) do
        local name = d:match('[^/\\]+$') or d
        table.insert(sub_choices, { id = d, label = '  ' .. name })
    end
    -- 過去にワークスペースとして選んだことのあるディレクトリを上に (同点はラベル昇順)
    frecency.sort_by_frecency(sub_choices, 'new_ws_dir:' .. host_id)

    local choices = {
        { id = '.', label = '  ここでワークスペース作成 (' .. cur .. ')' },
        { id = '..', label = '  .. (親ディレクトリへ)' },
    }
    for _, c in ipairs(sub_choices) do table.insert(choices, c) end

    -- dir_select_action が読む文脈。選択された id ('.'/'..'/絶対パス) だけでは
    -- 「どこを見ていたか」が分からないので GLOBAL 経由で渡す
    wezterm.GLOBAL.dir_browse_ctx = wezterm.json_encode({
        host_id = host_id,
        path = cur,
        sep = sep,
    })

    log('workspace-dir-select: browsing ' .. cur .. ' with ' .. #sub_choices .. ' subdir(s)')
    window:perform_action(
        act.InputSelector {
            title = 'New Workspace - ' .. cur,
            choices = choices,
            fuzzy = true,
            action = dir_select_action,
        },
        pane
    )
    log('workspace-dir-select: perform_action(directory InputSelector) returned')
end)

-- Enter callback of the host InputSelector (eval-time registration, see
-- RELIABILITY RULE above).
-- IMPORTANT: use the window/pane wezterm hands to *this* callback, not the ones
-- from create_workspace_action. Once the host-selector overlay closes, the outer
-- `pane` id can already be stale ("pane id N is not valid"), which silently
-- aborts perform_action() with no visible error.
local host_select_action = wezterm.action_callback(function(host_window, host_pane, host_id)
    log('host selected: host_id=' .. tostring(host_id) .. ' host_window=' .. tostring(host_window) .. ' host_pane=' .. tostring(host_pane))
    if not host_id then
        log('  -> cancelled (no host_id)')
        return
    end
    frecency.touch('new_ws_host', host_id)
    -- ホームディレクトリからブラウズ開始。'~' はリモートシェルに解決させる
    local home = host_id == 'local' and wezterm.home_dir or '~'
    log('  starting directory browser at ' .. home)
    browse_directory(host_window, host_pane, host_id, home, false)
end)

-- Create workspace action: select host → browse directories → save & open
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
                action = host_select_action,
            },
            pane
        )
    end)
end

return M
