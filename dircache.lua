local wezterm = require 'wezterm'

-- ============================================
-- ディレクトリ一覧キャッシュ (leader n のディレクトリブラウザ用)
-- ============================================
-- ブラウザは 1 階層降りるたびに InputSelector を開き直す (workspace.lua の
-- RELIABILITY RULE 参照)。そのたびに wsl.exe / ssh を同期起動していると毎回
-- 0.3〜3 秒 GUI が固まり、選択のたびに画面が切り替わって待たされる。
--
--   1. 1 回のコマンドで深さ PREFETCH_DEPTH までまとめて舐め、
--   2. 「親 -> 子一覧」に畳んでディスクへ永続化する
--
-- ことで、以降の階層移動 (降りる・上がる) をプロセス起動なしで描画できるようにする。
--
-- ディスクに置くのは、wezterm が Lua コンテキストのプールを持っていて
-- モジュールローカル変数や require のキャッシュがコンテキスト間で共有されないため。
-- ブラウザのイベントハンドラは毎回別のコンテキストに落ちうるので、
-- インメモリのキャッシュだと当たったり外れたりする。ファイル経由なら確実に共有でき、
-- wezterm 再起動後の初回も当たる。

local M = {}

-- 深さ D までまとめて取ると、「子一覧が完全だと確定する」のは深さ D-1 のノードまで
-- (深さ D のノードの子は出力に含まれないので未知)。4 なら ~/ghq/github.com/<user>/<repo>
-- (ホームから深さ 4) までプロセス起動 1 回で降りられる。
M.PREFETCH_DEPTH = 4

-- これを超えたキャッシュは使わず同期で取り直す (ディレクトリを新規作成しても
-- 一覧に出てこない、という状態が延々続くのを防ぐ)
M.HARD_TTL = 6 * 3600

-- これを超えたら「表示はキャッシュから即座に、裏でこっそり取り直す」対象にする
M.FRESH_TTL = 300

local cache_dir = wezterm.home_dir .. '/.config/wezterm/.dircache'


local function safe_name(host_id)
    return (tostring(host_id):gsub('[^%w%-%._]', '_'))
end

local function store_path(host_id)
    return cache_dir .. '/' .. safe_name(host_id) .. '.json'
end

-- 非同期暖機 (background_child_process) の書き出し先。書き込み中の中途半端な
-- ファイルを読まないよう、子プロセス側で .part に書いてから rename させる。
function M.warm_paths(host_id)
    local base = cache_dir .. '/warm-' .. safe_name(host_id) .. '.txt'
    return base, base .. '.part'
end

local dir_ready = false
local function ensure_dir()
    if dir_ready then return end
    -- io.open は途中のディレクトリを作らないので、書けるかどうかで存在を判定する
    local probe = io.open(cache_dir .. '/.keep', 'w')
    if probe then
        probe:close()
        dir_ready = true
        return
    end
    local cmd
    if wezterm.target_triple:match('windows') then
        cmd = { 'cmd.exe', '/c', 'mkdir', (cache_dir:gsub('/', '\\')) }
    else
        cmd = { 'mkdir', '-p', cache_dir }
    end
    pcall(wezterm.run_child_process, cmd)
    dir_ready = true
end

M.ensure_dir = ensure_dir

-- ストア形式: { home = <'~' の解決結果>, entries = { [絶対パス] = { t = 取得時刻, d = {子の絶対パス...} } } }
function M.load(host_id)
    local f = io.open(store_path(host_id), 'r')
    if not f then return { entries = {} } end
    local content = f:read('*a')
    f:close()
    local ok, data = pcall(wezterm.json_parse, content)
    if not ok or type(data) ~= 'table' or type(data.entries) ~= 'table' then
        return { entries = {} }
    end
    return data
end

function M.save(host_id, store)
    ensure_dir()
    local f = io.open(store_path(host_id), 'w')
    if not f then return false end
    f:write(wezterm.json_encode(store))
    f:close()
    return true
end

-- 戻り値: 子ディレクトリの配列, 経過秒数。無い / HARD_TTL 超過なら nil。
function M.get(host_id, path, store)
    if not path then return nil end
    store = store or M.load(host_id)
    local e = store.entries[path]
    if not e or type(e.d) ~= 'table' then return nil end
    local age = os.time() - (e.t or 0)
    if age > M.HARD_TTL then return nil end
    return e.d, age
end

-- children: { [親の絶対パス] = {子の絶対パス...} }。1 回の読み書きでまとめて反映する。
function M.put(host_id, children, home)
    local store = M.load(host_id)
    local now = os.time()
    -- HARD_TTL を過ぎたものはどうせ使わないので、ここで落としてファイルの肥大化を止める
    -- (掃除しないと「一度でも覗いたディレクトリ」が永久に溜まり続ける)
    for path, e in pairs(store.entries) do
        if (now - (e.t or 0)) > M.HARD_TTL then store.entries[path] = nil end
    end
    local n = 0
    for path, dirs in pairs(children) do
        store.entries[path] = { t = now, d = dirs }
        n = n + 1
    end
    if home then store.home = home end
    M.save(host_id, store)
    return n
end

-- '~' の解決結果 (リモートのホームの絶対パス)。未取得なら nil。
function M.home_of(host_id)
    return M.load(host_id).home
end


-- ============================================
-- パス操作 (ローカル Windows は '\'、それ以外は '/' 区切り。両方を受ける)
-- ============================================


-- 親ディレクトリの絶対パス。ルートまで来ていたら nil。
-- '..' をシェルの cd + pwd に解決させると 1 階層上がるたびにプロセス起動が要るので、
-- Lua 側で計算してキャッシュを引けるようにする。
function M.parent_of(path)
    if not path or path == '' then return nil end
    local p = path
    if #p > 1 then p = (p:gsub('[/\\]+$', '')) end
    if p == '' then return nil end            -- '/' 自身
    if p:match('^%a:$') then return nil end   -- 'C:\' 自身
    local parent = p:match('^(.*)[/\\][^/\\]+$')
    if not parent then return nil end
    if parent == '' then return '/' end
    if parent:match('^%a:$') then return parent .. '\\' end
    return parent
end

function M.basename(path)
    return path:match('[^/\\]+$') or path
end

-- 深さ D までのフラットな絶対パス一覧を「親 -> 子配列」に畳む。
-- 深さ D の行は「深さ D-1 のノードの子」を埋めるためだけに使い、
-- それ自身の子は未知なのでエントリを作らない (作ると空ディレクトリと区別できなくなる)。
function M.group_by_parent(root, lines, maxdepth)
    local root_prefix = (root:gsub('[/\\]+$', ''))
    local children = { [root] = {} }

    -- 1 パス目: 子一覧が完全だと確定するノード分のバケツを先に作る。
    -- find / Get-ChildItem は親を先に出すが、順序に依存しないようにしておく。
    local depths = {}
    for _, p in ipairs(lines) do
        local rel = p:sub(#root_prefix + 2)
        local d = 1
        for _ in rel:gmatch('[/\\]') do d = d + 1 end
        depths[p] = d
        if d < maxdepth then children[p] = children[p] or {} end
    end

    -- 2 パス目: 各行を親のバケツへ入れる。親のバケツが無い = 想定外の深さの行なので捨てる。
    for _, p in ipairs(lines) do
        local parent = M.parent_of(p)
        local bucket = parent and children[parent]
        if bucket then table.insert(bucket, p) end
    end

    for _, bucket in pairs(children) do
        table.sort(bucket)
    end
    return children
end

return M
