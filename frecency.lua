local wezterm = require 'wezterm'

-- ============================================
-- Frecency (frequency + recency) スコアリング
-- zoxide の算出方式を踏襲: 使うたびに rank を加算し、
-- 合計が閾値を超えたら全体を減衰(aging)させて頭打ちにする。
-- 表示順は rank に「直近アクセスほど重く」なる経過時間の重みを掛けて決める。
-- ============================================

local M = {}

local store_file = wezterm.home_dir .. '/.config/wezterm/frecency.json'

local AGE_THRESHOLD = 100 -- スコープごとの rank 合計がこれを超えたら減衰
local AGE_FACTOR = 0.75

local function load()
    local f = io.open(store_file, 'r')
    if not f then return {} end
    local content = f:read('*a')
    f:close()
    local ok, data = pcall(wezterm.json_parse, content)
    if not ok or type(data) ~= 'table' then return {} end
    return data
end

local function save(data)
    local f = io.open(store_file, 'w')
    if f then
        f:write(wezterm.json_encode(data))
        f:close()
    end
end

-- 使われるたびに呼ぶ: scope 内の id の rank を加算し、最終アクセス時刻を更新する
function M.touch(scope, id)
    if not scope or not id or id == '' then return end
    local data = load()
    data[scope] = data[scope] or {}
    local entry = data[scope][id]
    local now = os.time()
    if entry then
        entry.rank = entry.rank + 1
        entry.last = now
    else
        entry = { rank = 1, last = now }
        data[scope][id] = entry
    end

    local total = 0
    for _, e in pairs(data[scope]) do total = total + e.rank end
    if total > AGE_THRESHOLD then
        for _, e in pairs(data[scope]) do e.rank = e.rank * AGE_FACTOR end
    end

    save(data)
end

-- 直近アクセスからの経過時間による重み（zoxide 相当: 直近ほど高い）
local function recency_weight(last, now)
    local elapsed = now - (last or 0)
    if elapsed < 3600 then
        return 4
    elseif elapsed < 86400 then
        return 2
    elseif elapsed < 604800 then
        return 0.5
    else
        return 0.25
    end
end

-- scope 内の id -> frecency スコア のテーブルを返す
function M.scores(scope)
    local data = load()
    local entries = data[scope] or {}
    local now = os.time()
    local result = {}
    for id, e in pairs(entries) do
        result[id] = e.rank * recency_weight(e.last, now)
    end
    return result
end

-- choices (id/label を持つテーブルの配列) を scope の frecency スコア降順に並べ替える。
-- 同点はラベルの昇順。key_fn は choice から frecency キーを取り出す関数（省略時は choice.id）。
function M.sort_by_frecency(choices, scope, key_fn)
    local scores = M.scores(scope)
    key_fn = key_fn or function(c) return c.id end
    table.sort(choices, function(a, b)
        local sa = scores[key_fn(a)] or 0
        local sb = scores[key_fn(b)] or 0
        if sa ~= sb then return sa > sb end
        return (a.label or '') < (b.label or '')
    end)
end

return M
