local wezterm = require 'wezterm'

-- ============================================
-- お気に入りワークスペース
-- ============================================
-- leader f のランチャーに出てくる id (project:<名前> / ssh:<ホスト> / workspace:<名前>) を
-- 並び順つきで保存する。WezTerm 起動時 (gui-startup) にこの順で自動オープンする。
--
-- ~/.config/wezterm/favorites.json:
--   { "auto_open": true, "items": ["project:sandbox-Ubuntu-24.04", "ssh:hg2"] }
--
-- leader F の管理画面から追加/解除できるほか、このファイルを直接編集して
-- 並べ替えてもよい (保存すると設定リロードなしで次回起動から反映される)。
-- 素の配列形式 ["project:foo"] も読めるようにしてある。

local M = {}

local store_file = wezterm.home_dir .. '/.config/wezterm/favorites.json'

local function normalize(data)
    local state = { auto_open = true, items = {} }
    if type(data) ~= 'table' then return state end

    if data.auto_open ~= nil then
        state.auto_open = data.auto_open and true or false
    end

    -- { "items": [...] } 形式と、素の配列形式の両方を受ける
    local items = data.items
    if type(items) ~= 'table' then items = data end
    for _, id in ipairs(items) do
        if type(id) == 'string' and id ~= '' then
            table.insert(state.items, id)
        end
    end
    return state
end

-- { auto_open = bool, items = { id, ... } } を返す
function M.load()
    local f = io.open(store_file, 'r')
    if not f then return normalize(nil) end
    local content = f:read('*a')
    f:close()
    local ok, data = pcall(wezterm.json_parse, content)
    if not ok then return normalize(nil) end
    return normalize(data)
end

function M.save(state)
    local f = io.open(store_file, 'w')
    if not f then return false end
    f:write(wezterm.json_encode({
        auto_open = state.auto_open and true or false,
        items = state.items or {},
    }))
    f:close()
    return true
end

-- お気に入り id を登録順で返す
function M.items()
    return M.load().items
end

-- id -> 1 始まりの並び順
function M.position_map()
    local map = {}
    for i, id in ipairs(M.load().items) do
        map[id] = i
    end
    return map
end

function M.is_favorite(id)
    return M.position_map()[id] ~= nil
end

-- 登録されていなければ末尾に追加、登録済みなら解除する。追加したときだけ true を返す
function M.toggle(id)
    if not id or id == '' then return false end
    local state = M.load()
    for i, existing in ipairs(state.items) do
        if existing == id then
            table.remove(state.items, i)
            M.save(state)
            return false
        end
    end
    table.insert(state.items, id)
    M.save(state)
    return true
end

function M.auto_open_enabled()
    return M.load().auto_open
end

function M.set_auto_open(enabled)
    local state = M.load()
    state.auto_open = enabled and true or false
    M.save(state)
    return state.auto_open
end

return M
