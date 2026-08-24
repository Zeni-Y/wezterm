local wezterm = require 'wezterm'
local act = wezterm.action
local mux = wezterm.mux
local frecency = require 'frecency'
local dircache = require 'dircache'
local favorites = require 'favorites'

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

-- ============================================
-- ディレクトリ一覧 (先読み + 永続キャッシュ)
-- ============================================
-- ディレクトリブラウザは 1 階層降りるたびに InputSelector を開き直すので、
-- そこで毎回 wsl.exe / ssh を同期起動していると選択のたびに GUI が固まる。
-- 1 回の取得で深さ dircache.PREFETCH_DEPTH までまとめて舐め、「親 -> 子一覧」に
-- 畳んで永続キャッシュへ入れておくことで、以降の上下移動はプロセス起動なしで描画する。

-- 走査から外すディレクトリ名。**一覧には出す** (降りようと思えば降りられる) が、
-- 先読みの再帰対象からは外す。node_modules や .git の中まで先読みすると 1 回の
-- 取得が桁違いに重くなり、先読みの意味が無くなるため。
local PRUNE_NAMES = {
    '.git', '.hg', '.svn',
    'node_modules', '.pnpm-store', '.yarn', '.bun',
    '.cache', '.npm', '.cargo', '.rustup', '.gradle', '.m2', '.nuget',
    '.venv', 'venv', '__pycache__', '.mypy_cache', '.ruff_cache', '.pytest_cache',
    '.direnv', '.terraform', '.next', '.nuxt', '.svelte-kit',
    'target', 'dist', 'build', '.Trash',
    -- Windows / リモート開発サーバの実体。数万ディレクトリ級で先読みを潰すので必ず外す
    'AppData', '$Recycle.Bin', '$RECYCLE.BIN', 'Application Data', 'Local Settings',
    '.vscode-server', '.cursor-server', '.windsurf-server',
}

-- 病的に広いツリー (共有ドライブなど) を掴んだときに GUI を止めないための保険
local SCAN_MAX_ENTRIES = 20000

-- PowerShell の単一引用符文字列用のエスケープ
local function ps_quote(s)
    return "'" .. tostring(s):gsub("'", "''") .. "'"
end

-- POSIX 側の走査コマンド。出力は 1 行目が pwd (正規化済み絶対パス)、
-- 2 行目以降が './a/b' 形式の相対パス。
-- 絶対パスではなく相対パスで出すのは、`find "$PWD"` の二重引用符を避けるため。
-- SSH の非同期暖機ではこの文字列を PowerShell の単一引用符文字列に埋めて渡すので、
-- 二重引用符が混ざると PowerShell 5.1 のネイティブコマンド引数渡しで壊れる。
local function posix_scan_cmd(path, depth)
    local names = {}
    for _, n in ipairs(PRUNE_NAMES) do
        table.insert(names, '-name ' .. shell_quote(n))
    end
    local cd_part = path == '~' and 'cd' or ('cd ' .. shell_quote(path))
    -- prune 対象も -print しているのは「降りないだけで一覧からは消さない」ため。
    -- 末尾の `| sort` は並べ替えついでに find の終了ステータス (アクセス不能な
    -- ディレクトリがあると 1 になる) を握り潰す役目も兼ねる。
    return cd_part .. ' && pwd && find . -mindepth 1 -maxdepth ' .. depth ..
        ' -type d \\( \\( ' .. table.concat(names, ' -o ') ..
        ' \\) -prune -print -o -print \\) 2>/dev/null | sort'
end

-- ローカル Windows 用。Get-ChildItem -Recurse には prune が無いので幅優先で自前に回す。
local function powershell_scan_script(path, depth)
    local names = {}
    for _, n in ipairs(PRUNE_NAMES) do
        table.insert(names, ps_quote(n))
    end
    return "$ErrorActionPreference='Stop';" ..
        '[Console]::OutputEncoding=[System.Text.Encoding]::UTF8;' ..
        -- Set-Location 失敗時に後続を実行させない (exit code 非 0 で ok=false に落とす)
        'Set-Location -LiteralPath ' .. ps_quote(path) .. ';' ..
        '$root=(Get-Location).Path;' ..
        '$root;' ..
        '$prune=@(' .. table.concat(names, ',') .. ');' ..
        '$q=New-Object System.Collections.Queue;' ..
        '$q.Enqueue(@($root,0));' ..
        '$emitted=0;' ..
        'while($q.Count -gt 0 -and $emitted -lt ' .. SCAN_MAX_ENTRIES .. '){' ..
        '$it=$q.Dequeue();$d=$it[1]+1;' ..
        '$kids=@(Get-ChildItem -LiteralPath $it[0] -Directory -Force -ErrorAction SilentlyContinue);' ..
        'foreach($k in $kids){' ..
        '$k.FullName;$emitted++;' ..
        -- @($a,$d) の $d は必ず変数に取っておく。@($a,$b+1) と書くと PowerShell は
        -- カンマ演算子を + より優先して ($a,$b)+1 = 3 要素の配列と解釈し、
        -- 深さが加算されないまま無限に降りていく
        'if($d -lt ' .. depth .. ' -and $prune -notcontains $k.Name){$q.Enqueue(@($k.FullName,$d))}' ..
        '}}'
end

local function scan_command(host_id, path, depth)
    if host_id == 'local' then
        if wezterm.target_triple:match('windows') then
            return { 'powershell.exe', '-NoProfile', '-Command', powershell_scan_script(path, depth) }
        end
        return { 'sh', '-c', posix_scan_cmd(path, depth) }
    elseif host_id:match('^ssh:') then
        local host = host_id:match('^ssh:(.+)$')
        return { 'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', host, posix_scan_cmd(path, depth) }
    elseif host_id:match('^wsl:') then
        local distro = host_id:match('^wsl:(.+)$')
        -- --exec 必須: なしだと wsl.exe が引数をスペースで再連結してシェルに渡すため
        -- クォートが落ち、`sh -c cd` までしか意図通り動かない。残りの pwd/find は
        -- wezterm.exe の cwd (インストール先) で実行されてしまう
        return { 'wsl', '-d', distro, '--exec', 'sh', '-c', posix_scan_cmd(path, depth) }
    end
    return nil
end

-- 走査出力を { root, 絶対パスの配列 } に分解する。
local function parse_scan_output(stdout)
    -- PowerShell 5.1 の Set-Content -Encoding utf8 は BOM を付ける
    stdout = stdout:gsub('^\239\187\191', ''):gsub('%z', ''):gsub('\r', '')
    local root, lines = nil, {}
    local base = nil
    for line in stdout:gmatch('[^\n]+') do
        if line ~= '' then
            if not root then
                root = line
                base = (root:gsub('/+$', '')) -- root が '/' のときに '//foo' を作らない
            else
                if line:sub(1, 2) == './' then
                    line = base .. '/' .. line:sub(3)
                end
                if #lines >= SCAN_MAX_ENTRIES then break end
                table.insert(lines, line)
            end
        end
    end
    return root, lines
end

-- 走査結果をキャッシュへ畳み込む。戻り値は root の直下一覧。
local function absorb_scan(host_id, requested_path, root, lines)
    local children = dircache.group_by_parent(root, lines, dircache.PREFETCH_DEPTH)
    dircache.put(host_id, children, requested_path == '~' and root or nil)
    return children[root] or {}
end

-- ============================================
-- 非同期の暖機
-- ============================================
-- run_child_process は GUI スレッドを止めるので、鮮度が落ちたキャッシュの取り直しには
-- background_child_process を使う。結果は待たず子プロセスにファイルへ吐かせ、
-- 「次にそのホストを触ったとき」に ingest_warm が拾う。反映は 1 手遅れるが、
-- call_after でのポーリングを持たずに済むぶん壊れにくい (待ち合わせに失敗しても
-- 単に取り込みが先送りになるだけで、同期取得の経路は無傷)。
local ASYNC_WARM = true

-- 'C:\Users\foo\bar' -> '/mnt/c/Users/foo/bar' (WSL から Windows 側の一時ファイルへ書かせる)
local function win_to_wsl_path(p)
    local drive, rest = p:match('^(%a):[\\/](.*)$')
    if not drive then return nil end
    return '/mnt/' .. drive:lower() .. '/' .. (rest:gsub('\\', '/'))
end

-- 同じホストへの暖機を短時間に何度も投げない。1 回のブラウズで何階層も降りると
-- そのたびに古いエントリを踏んで暖機が走り、同じ .part を複数のプロセスが
-- 同時に書いて壊れる (走査自体は数秒で終わるので、この間隔で十分間引ける)
local WARM_MIN_INTERVAL = 30

local function warm_in_background(host_id, path)
    if not ASYNC_WARM then return end
    -- GLOBAL のテーブルは userdata プロキシとして返ってくるので、
    -- ローカルにコピーして書き戻すのではなく直接添字代入する (pane_projects と同じ扱い)
    if not wezterm.GLOBAL.warm_last then wezterm.GLOBAL.warm_last = {} end
    local now = os.time()
    local last = wezterm.GLOBAL.warm_last[host_id]
    if last and (now - last) < WARM_MIN_INTERVAL then
        return
    end
    wezterm.GLOBAL.warm_last[host_id] = now

    local final, part = dircache.warm_paths(host_id)
    dircache.ensure_dir()
    local depth = dircache.PREFETCH_DEPTH
    local cmd

    if host_id:match('^wsl:') then
        local distro = host_id:match('^wsl:(.+)$')
        local wpart, wfinal = win_to_wsl_path(part), win_to_wsl_path(final)
        if not wpart or not wfinal then return end
        -- サブシェルで囲まないと `cd && pwd && find|sort > f` の `>` が最後の sort に
        -- しか効かず、1 行目の pwd がファイルに入らない
        cmd = { 'wsl', '-d', distro, '--exec', 'sh', '-c',
            '( ' .. posix_scan_cmd(path, depth) .. ' ) > ' .. shell_quote(wpart) ..
            ' && mv ' .. shell_quote(wpart) .. ' ' .. shell_quote(wfinal) }
    elseif host_id:match('^ssh:') then
        local host = host_id:match('^ssh:(.+)$')
        -- リモートにはローカルのファイルへ書けないので、PowerShell 側で受け取って落とす
        local remote = posix_scan_cmd(path, depth)
        cmd = { 'powershell.exe', '-NoProfile', '-Command',
            '& ssh -o BatchMode=yes -o ConnectTimeout=10 ' .. host .. ' ' .. ps_quote(remote) ..
            ' | Set-Content -LiteralPath ' .. ps_quote(part) .. ' -Encoding utf8;' ..
            'if($LASTEXITCODE -eq 0){Move-Item -Force -LiteralPath ' .. ps_quote(part) ..
            ' -Destination ' .. ps_quote(final) .. '}' }
    elseif host_id == 'local' then
        if wezterm.target_triple:match('windows') then
            cmd = { 'powershell.exe', '-NoProfile', '-Command',
                '& {' .. powershell_scan_script(path, depth) .. '}' ..
                ' | Set-Content -LiteralPath ' .. ps_quote(part) .. ' -Encoding utf8;' ..
                'Move-Item -Force -LiteralPath ' .. ps_quote(part) .. ' -Destination ' .. ps_quote(final) }
        else
            cmd = { 'sh', '-c',
                '( ' .. posix_scan_cmd(path, depth) .. ' ) > ' .. shell_quote(part) ..
                ' && mv ' .. shell_quote(part) .. ' ' .. shell_quote(final) }
        end
    else
        return
    end

    log('warm (async) host=' .. host_id .. ' path=' .. path)
    local ok, err = pcall(wezterm.background_child_process, cmd)
    if not ok then
        log('warm failed to spawn: ' .. tostring(err))
    end
end

-- 前回の暖機が吐いたファイルがあればキャッシュへ取り込んで消す。
local function ingest_warm(host_id)
    local final = dircache.warm_paths(host_id)
    local f = io.open(final, 'r')
    if not f then return end
    local content = f:read('*a')
    f:close()
    os.remove(final)
    local root, lines = parse_scan_output(content)
    if not root then
        log('warm file for ' .. host_id .. ' was empty, discarded')
        return
    end
    absorb_scan(host_id, nil, root, lines)
    log('warm ingested host=' .. host_id .. ' root=' .. root .. ' (' .. #lines .. ' dir(s))')
end

-- ============================================
-- 同期取得
-- ============================================
-- 戻り値: { path = 正規化済み絶対パス, dirs = { 絶対パス... } }、失敗時は nil。
-- quiet は成功時のステータス/トーストを抑制する (階層移動のたびに通知が出ると
-- うるさいので、初回接続のみ表示する)。
local function fetch_listing(window, host_id, path, quiet)
    local cmd = scan_command(host_id, path, dircache.PREFETCH_DEPTH)
    if not cmd then return nil end
    local is_remote = host_id ~= 'local'

    if is_remote and not quiet then
        set_connection_status(window, '接続中: ' .. host_id, 'connecting', 30)
    end

    wezterm.log_info('[list_directory] fetch host=' .. host_id .. ' path=' .. path
        .. ' depth=' .. dircache.PREFETCH_DEPTH)
    local ok, stdout, stderr = wezterm.run_child_process(cmd)
    wezterm.log_info('[list_directory] ok=' .. tostring(ok) .. ' stdout_len=' .. #stdout
        .. ' stderr=' .. (stderr or ''))
    if not ok then
        local detail = stderr and stderr:gsub('%s+$', '') or ''
        set_connection_status(window, '一覧取得失敗: ' .. host_id .. (detail ~= '' and (' (' .. detail .. ')') or ''), 'error', 10)
        return nil
    end

    local root, lines = parse_scan_output(stdout)
    if not root then
        set_connection_status(window, '一覧取得失敗: ' .. host_id .. ' (出力が空)', 'error', 10)
        return nil
    end
    local dirs = absorb_scan(host_id, path, root, lines)
    wezterm.log_info('[list_directory] cwd=' .. root .. ' direct=' .. #dirs
        .. ' prefetched=' .. #lines .. ' dir(s)')

    if is_remote and not quiet then
        set_connection_status(window, '接続成功: ' .. host_id, 'ok', 5)
    end

    return { path = root, dirs = dirs }
end

-- host_id 上の path 直下のサブディレクトリを列挙する。
-- キャッシュに当たればプロセスを起動せずに即返す。path == '~' はリモートのホーム
-- (初回だけシェルに解決させ、以降は解決済みの絶対パスをキャッシュから引く)。
-- force を立てると鮮度に関係なく取り直す (ブラウザの「再スキャン」項目用)。
local function list_directory(window, host_id, path, quiet, force)
    ingest_warm(host_id)

    local key = (path == '~') and dircache.home_of(host_id) or path
    if key and not force then
        local dirs, age = dircache.get(host_id, key)
        if dirs then
            wezterm.log_info('[list_directory] cache hit host=' .. host_id .. ' path=' .. key
                .. ' (' .. #dirs .. ' dir(s), age=' .. age .. 's)')
            if age > dircache.FRESH_TTL then
                warm_in_background(host_id, key)
            end
            return { path = key, dirs = dirs }
        end
    end

    return fetch_listing(window, host_id, path, quiet)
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

-- leader f のランチャー / leader F のお気に入り管理で共有する候補リストを作る。
-- opts.manage = true のときはお気に入り管理用に、自動オープンのトグル行と
-- 「定義が消えたお気に入り」(解除できるように) も混ぜる。
local function build_project_choices(opts)
    opts = opts or {}
    local projects = load_projects()
    local active = get_active_workspaces()
    local fav_pos = favorites.position_map()
    local project_items = {}
    local ssh_items = {}
    local seen = {}
    local by_id = {}

    -- お気に入りは専用セクションに出すので、通常セクションからは外す
    local function add_item(bucket, item)
        by_id[item.id] = item
        if not fav_pos[item.id] then
            table.insert(bucket, item)
        end
    end

    for name, project in pairs(projects) do
        seen[name] = true
        local is_active = active[name] and true or false
        add_item(project_items, {
            id = 'project:' .. name,
            body = (is_active and '● ' or '○ ') .. project_location_label(project),
            is_active = is_active,
        })
    end

    for name, _ in pairs(active) do
        if not seen[name] then
            add_item(project_items, {
                id = 'workspace:' .. name,
                body = '● ' .. name .. ' (ad-hoc)',
                is_active = true,
            })
        end
    end

    -- SSH hosts from ~/.ssh/config (not already defined as projects)
    for _, host in ipairs(parse_ssh_hosts()) do
        if not seen[host] then
            local is_active = active[host] and true or false
            add_item(ssh_items, {
                id = 'ssh:' .. host,
                body = (is_active and '● ' or '○ ') .. host,
                is_active = is_active,
            })
        end
    end

    local launcher_scores = frecency.scores('launcher')
    local function launcher_sort(a, b)
        if a.is_active ~= b.is_active then return a.is_active end
        local sa, sb = launcher_scores[a.id] or 0, launcher_scores[b.id] or 0
        if sa ~= sb then return sa > sb end
        return a.body < b.body
    end

    table.sort(project_items, launcher_sort)
    table.sort(ssh_items, launcher_sort)

    -- お気に入りは favorites.json の並び順 (= 起動時に開く順) のまま先頭に出す。
    -- ここだけ frecency で並べ替えないのは、順番自体がユーザーの指定だから。
    local fav_items = {}
    for i, id in ipairs(favorites.items()) do
        local item = by_id[id]
        if item then
            table.insert(fav_items, { id = id, body = '★' .. i .. ' ' .. item.body })
        elseif opts.manage then
            table.insert(fav_items, { id = id, body = '★' .. i .. ' ✗ 定義なし: ' .. id })
        end
    end

    -- Assemble with section headers
    local choices = {}

    local function push_section(header, items)
        if #items == 0 then return end
        table.insert(choices, { id = 'header:', label = header })
        for _, item in ipairs(items) do
            table.insert(choices, { id = item.id, label = '  ' .. item.body })
        end
    end

    if opts.manage then
        table.insert(choices, {
            id = 'favorite-option:auto_open',
            label = (favorites.auto_open_enabled() and '  [x]' or '  [ ]')
                .. ' WezTerm 起動時にお気に入りを自動で開く',
        })
    end

    push_section(opts.manage and '[favorite] Enter で ★ 解除' or '[favorite]', fav_items)
    push_section(opts.manage and '[project] Enter で ★ 追加' or '[project]', project_items)
    push_section(opts.manage and '[ssh] Enter で ★ 追加' or '[ssh]', ssh_items)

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

-- act.SwitchToWorkspace / mux.spawn_window に渡す spawn テーブルを組み立てる。
-- 第 2 戻り値は SSH のときだけ「接続中」表示用のラベル (それ以外は nil)。
local function build_project_spawn(project)
    local spawn = {}
    if project and project.ssh_host then
        local first_tab = project.tabs and project.tabs[1]
        spawn.args = build_ssh_args(project.ssh_host, project.cwd, first_tab and first_tab.cmd)
        spawn.domain = { DomainName = 'local' }
        log('  spawn.args=' .. table.concat(spawn.args, ' '))
        return spawn, 'ssh:' .. project.ssh_host
    end

    if project and project.wsl_distro then
        local distro = project.wsl_distro
        spawn.cwd = project.cwd
        if distro == true then
            spawn.domain = { DomainName = 'WSL' }
        else
            spawn.domain = { DomainName = 'WSL:' .. distro }
        end
        log('  spawn.cwd=' .. tostring(spawn.cwd) .. ' spawn.domain=' .. tostring(spawn.domain.DomainName))
        return spawn, nil
    end

    spawn.cwd = project and project.cwd or wezterm.home_dir
    spawn.domain = { DomainName = 'local' }
    log('  spawn.cwd=' .. tostring(spawn.cwd) .. ' spawn.domain=local')
    return spawn, nil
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
        local spawn, ssh_label = build_project_spawn(project)
        local label = ssh_label or name
        if ssh_label then
            set_connection_status(window, '接続中: ' .. label, 'connecting', 15)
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
            window:toast_notification('WezTerm', 'No projects found in ' .. projects_file, nil, 3000)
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
local function browse_directory(window, pane, host_id, path, quiet, force)
    wezterm.GLOBAL.pending_dir_select = wezterm.json_encode({
        host_id = host_id,
        path = path,
        quiet = quiet or false,
        force = force or false,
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
    local host_id, cur = ctx.host_id, ctx.path
    log('directory choice: id=' .. tostring(id) .. ' at ' .. cur .. ' (host=' .. host_id .. ')')
    if not id then
        wezterm.GLOBAL.dir_browse_ctx = nil
        log('  -> cancelled')
        return
    end
    if id == '..' then
        -- 親は Lua 側で計算する。シェルの cd + pwd に解決させると 1 階層上がるたびに
        -- プロセス起動が要るが、親は降りてくる途中でキャッシュ済みなので即描画できる
        local parent = dircache.parent_of(cur)
        if not parent then
            log('  -> already at root, staying')
            parent = cur
        end
        browse_directory(dir_window, dir_pane, host_id, parent, true)
        return
    end
    if id == '!rescan' then
        -- キャッシュを無視して取り直す (新しく作ったディレクトリが出てこないとき用)
        browse_directory(dir_window, dir_pane, host_id, cur, true, true)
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
    local listing = list_directory(window, host_id, p.path, p.quiet, p.force)
    if not listing then
        log('workspace-dir-select: listing failed for path=' .. tostring(p.path) .. ', aborting')
        return
    end
    local cur = listing.path

    local sub_choices = {}
    for _, d in ipairs(listing.dirs) do
        table.insert(sub_choices, { id = d, label = '  ' .. dircache.basename(d) })
    end
    -- 過去にワークスペースとして選んだことのあるディレクトリを上に (同点はラベル昇順)
    frecency.sort_by_frecency(sub_choices, 'new_ws_dir:' .. host_id)

    local choices = {
        { id = '.', label = '  ここでワークスペース作成 (' .. cur .. ')' },
    }
    if dircache.parent_of(cur) then
        table.insert(choices, { id = '..', label = '  .. (親ディレクトリへ)' })
    end
    for _, c in ipairs(sub_choices) do table.insert(choices, c) end
    -- キャッシュ経由で描いているので、ここで作ったばかりのディレクトリは出てこないことがある
    table.insert(choices, { id = '!rescan', label = '  ↻ 再スキャン (キャッシュを無視)' })

    -- dir_select_action が読む文脈。選択された id ('.'/'..'/絶対パス) だけでは
    -- 「どこを見ていたか」が分からないので GLOBAL 経由で渡す
    wezterm.GLOBAL.dir_browse_ctx = wezterm.json_encode({
        host_id = host_id,
        path = cur,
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

-- WSL のディストロ一覧。leader n を押すたびに wsl.exe を起動すると 0.2 秒ほど
-- 待たされるうえ、ディストロが増減するのは稀なので wezterm のプロセス寿命だけキャッシュする
-- (GLOBAL はコンテキスト間で共有され、wezterm 再起動で消える)
local function wsl_distros()
    local cached = wezterm.GLOBAL.wsl_distros
    if cached then
        local ok, list = pcall(wezterm.json_parse, cached)
        if ok and type(list) == 'table' then return list end
    end
    local distros = {}
    local ok, stdout, _ = wezterm.run_child_process({ 'wsl', '--list', '--quiet' })
    if ok then
        stdout = stdout:gsub('%z', ''):gsub('\r', '')
        for line in stdout:gmatch('[^\n]+') do
            if line ~= '' then table.insert(distros, line) end
        end
        wezterm.GLOBAL.wsl_distros = wezterm.json_encode(distros)
    end
    return distros
end

-- Create workspace action: select host → browse directories → save & open
function M.create_workspace_action()
    return wezterm.action_callback(function(window, pane)
        local host_choices = { { id = 'local', label = '  local' } }
        for _, host in ipairs(parse_ssh_hosts()) do
            table.insert(host_choices, { id = 'ssh:' .. host, label = '  SSH: ' .. host })
        end
        for _, distro in ipairs(wsl_distros()) do
            table.insert(host_choices, { id = 'wsl:' .. distro, label = '  WSL: ' .. distro })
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

-- ============================================
-- お気に入り (leader F で管理 / 起動時に自動オープン)
-- ============================================
-- 管理画面は leader f のランチャーと同じ候補リストを使い、Enter で ★ の付け外しをする。
-- 1 回選ぶたびに一覧を開き直すので、続けて複数を切り替えられる。開き直しは上の
-- RELIABILITY RULE に従って EmitEvent 経由で行う (InputSelector のコールバックの中から
-- 直接 InputSelector を開くと、描画はされても Enter が発火しない)。

local favorites_select_action = wezterm.action_callback(function(window, pane, id)
    if not id then
        log('favorites: closed')
        return
    end

    if id == 'favorite-option:auto_open' then
        local enabled = favorites.set_auto_open(not favorites.auto_open_enabled())
        log('favorites: auto_open -> ' .. tostring(enabled))
    elseif id:match('^header:') then
        log('favorites: header row, reopening')
    else
        local added = favorites.toggle(id)
        log('favorites: ' .. (added and 'added ' or 'removed ') .. id)
    end

    -- 切り替えた結果を反映した一覧で開き直す
    window:perform_action(act.EmitEvent 'workspace-favorites', pane)
end)

wezterm.on('workspace-favorites', function(window, pane)
    local choices = build_project_choices({ manage = true })
    window:perform_action(
        act.InputSelector {
            title = 'Favorites - Enter で ★ 切り替え / Esc で終了',
            choices = choices,
            fuzzy = true,
            action = favorites_select_action,
        },
        pane
    )
end)

-- Favorites manager action (used by keybinds)
function M.favorites_action()
    return wezterm.action_callback(function(window, pane)
        window:perform_action(act.EmitEvent 'workspace-favorites', pane)
    end)
end

-- ============================================
-- 起動時のお気に入り自動オープン
-- ============================================
-- gui-startup は GUI プロセスの起動時に 1 度だけ発火する (設定リロードでは発火しない)。
-- この時点では GUI ウィンドウが 1 つも無く window:perform_action(SwitchToWorkspace) は
-- 使えないので、ワークスペースごとに mux.spawn_window でウィンドウを作る。アクティブな
-- ワークスペース以外のウィンドウは GUI に表示されないので、開くのは 1 画面分だけになる。

local function start_favorite_workspace(id)
    local ws_name = id:match('^workspace:(.+)$')
    if ws_name then
        mux.spawn_window { workspace = ws_name }
        return ws_name
    end

    local ssh_host = id:match('^ssh:(.+)$')
    if ssh_host then
        mux.spawn_window {
            workspace = ssh_host,
            args = build_ssh_args(ssh_host, nil, nil),
            domain = { DomainName = 'local' },
        }
        return ssh_host
    end

    local name = id:match('^project:(.+)$')
    if not name then
        log('gui-startup: unknown favorite id, skipping: ' .. tostring(id))
        return nil
    end

    local project = load_projects()[name]
    if not project then
        log('gui-startup: no project definition for favorite, skipping: ' .. name)
        return nil
    end

    local spawn = build_project_spawn(project)
    spawn.workspace = name
    mux.spawn_window(spawn)
    if project.tabs then
        log('gui-startup: scheduling setup_project_tabs for ' .. name)
        setup_project_tabs(project)
    end
    return name
end

wezterm.on('gui-startup', function(cmd)
    -- `wezterm start -- <cmd>` のように起動コマンドを渡された場合はそちらを優先する
    if cmd then
        log('gui-startup: explicit command given, skipping favorites')
        mux.spawn_window(cmd)
        return
    end

    if not favorites.auto_open_enabled() then
        log('gui-startup: auto_open disabled')
        mux.spawn_window {}
        return
    end

    local first
    for _, id in ipairs(favorites.items()) do
        local ok, result = pcall(start_favorite_workspace, id)
        if ok then
            first = first or result
        else
            wezterm.log_error('[workspace] gui-startup: failed to open favorite '
                .. tostring(id) .. ': ' .. tostring(result))
        end
    end

    -- お気に入りが空 / 全部失敗したときにウィンドウが 1 つも無いと画面に何も出ないので保険
    if #mux.all_windows() == 0 then
        log('gui-startup: no favorite window opened, falling back to a default window')
        mux.spawn_window {}
        return
    end

    if first then
        log('gui-startup: activating workspace ' .. first)
        mux.set_active_workspace(first)
    end
end)

return M
