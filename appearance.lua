local wezterm = require 'wezterm'
local workspace = require 'workspace'

local M = {}

-- ============================================
-- Window
-- ============================================
M.window_decorations = "RESIZE"
M.window_padding = {
    left = '1cell',
    right = '1cell',
    top = '1cell',
    bottom = 0,
}
M.window_frame = {
    inactive_titlebar_bg = "none",
    active_titlebar_bg = "none",
    font_size = 16.0,
}

-- ============================================
-- Workspace Bar (tab bar repurposed)
-- ============================================
M.show_new_tab_button_in_tab_bar = false
M.use_fancy_tab_bar = false
M.tab_bar_at_bottom = true

-- ============================================
-- Colors
-- ============================================
M.color_scheme = 'Hybrid'
M.colors = {
    tab_bar = {
        background = 'none',
        -- Tab titles are hidden; workspace names are shown via left_status
        active_tab   = { bg_color = 'none', fg_color = 'none' },
        inactive_tab = { bg_color = 'none', fg_color = 'none' },
        inactive_tab_hover = { bg_color = 'none', fg_color = 'none' },
        new_tab      = { bg_color = 'none', fg_color = 'none' },
    }
}

-- ============================================
-- Fonts
-- ============================================
M.font_size = 14

-- ============================================
-- Apply to config
-- ============================================
function M.apply(config)
    -- Window
    config.window_decorations = M.window_decorations
    config.window_padding = M.window_padding
    config.window_frame = M.window_frame

    -- Workspace bar
    config.show_new_tab_button_in_tab_bar = M.show_new_tab_button_in_tab_bar
    config.use_fancy_tab_bar = M.use_fancy_tab_bar
    config.tab_bar_at_bottom = M.tab_bar_at_bottom

    -- Colors
    config.color_scheme = M.color_scheme
    config.colors = M.colors

    -- Fonts
    config.font_size = M.font_size

    -- Hide tab titles (workspace names are shown in left_status instead)
    wezterm.on('format-tab-title', function()
        return ''
    end)

    -- Workspace bar: all workspaces horizontally, active one highlighted.
    -- When the active workspace has multiple panes, show them as "ws: p1 | p2".
    wezterm.on('update-status', function(window, pane)
        local active_ws = window:active_workspace()
        local all_workspaces = wezterm.mux.get_workspace_names()
        table.sort(all_workspaces)

        -- Build pane context string for the active workspace
        local panes_info = window:active_tab():panes_with_info()
        local pane_labels = {}
        for _, p in ipairs(panes_info) do
            local name = workspace.get_pane_project(p.pane:pane_id())
                      or p.pane:get_title()
            if p.is_active then
                table.insert(pane_labels, '[' .. name .. ']')
            else
                table.insert(pane_labels, name)
            end
        end
        local pane_context = #panes_info > 1 and table.concat(pane_labels, ' | ') or nil

        local left_items = {}
        for i, ws in ipairs(all_workspaces) do
            local prefix = tostring(i) .. ':'
            local ws_label = workspace.get_workspace_display(ws)
            if ws == active_ws then
                local display = pane_context and (ws_label .. ': ' .. pane_context) or ws_label
                table.insert(left_items, { Foreground = { Color = '#d7af00' } })
                table.insert(left_items, { Attribute = { Intensity = 'Bold' } })
                table.insert(left_items, { Text = '  ' .. prefix .. display .. '  ' })
                table.insert(left_items, { Attribute = { Intensity = 'Normal' } })
            else
                table.insert(left_items, { Foreground = { Color = '#5c6370' } })
                table.insert(left_items, { Text = '  ' .. prefix .. ws_label .. '  ' })
            end
        end

        window:set_left_status(wezterm.format(left_items))

        local right_items = {}

        local key_table = window:active_key_table()
        if key_table == 'copy_mode' then
            table.insert(right_items, { Foreground = { Color = '#1a1b26' } })
            table.insert(right_items, { Background = { Color = '#7aa2f7' } })
            table.insert(right_items, { Attribute = { Intensity = 'Bold' } })
            table.insert(right_items, { Text = ' COPY ' })
            table.insert(right_items, { Attribute = { Intensity = 'Normal' } })
            table.insert(right_items, { Background = { Color = 'none' } })
        elseif key_table == 'search_mode' then
            table.insert(right_items, { Foreground = { Color = '#1a1b26' } })
            table.insert(right_items, { Background = { Color = '#9ece6a' } })
            table.insert(right_items, { Attribute = { Intensity = 'Bold' } })
            table.insert(right_items, { Text = ' SEARCH ' })
            table.insert(right_items, { Attribute = { Intensity = 'Normal' } })
            table.insert(right_items, { Background = { Color = 'none' } })
        end

        if window:leader_is_active() then
            table.insert(right_items, { Foreground = { Color = '#1a1b26' } })
            table.insert(right_items, { Background = { Color = '#e0af68' } })
            table.insert(right_items, { Attribute = { Intensity = 'Bold' } })
            table.insert(right_items, { Text = ' LEADER ' })
            table.insert(right_items, { Attribute = { Intensity = 'Normal' } })
            table.insert(right_items, { Background = { Color = 'none' } })
        end

        local conn = workspace.get_connection_status()
        if conn then
            local bg = conn.state == 'connecting' and '#7aa2f7'
                or conn.state == 'error' and '#f7768e'
                or '#9ece6a'
            local icon = conn.state == 'connecting' and '⋯ ' or conn.state == 'error' and '✗ ' or '✓ '
            table.insert(right_items, { Foreground = { Color = '#1a1b26' } })
            table.insert(right_items, { Background = { Color = bg } })
            table.insert(right_items, { Attribute = { Intensity = 'Bold' } })
            table.insert(right_items, { Text = ' ' .. icon .. conn.text .. ' ' })
            table.insert(right_items, { Attribute = { Intensity = 'Normal' } })
            table.insert(right_items, { Background = { Color = 'none' } })
        end

        table.insert(right_items, { Foreground = { Color = '#c6c6c6' } })
        table.insert(right_items, { Text = ' ' .. wezterm.strftime('%Y/%m/%d %H:%M:%S') .. ' ' })

        window:set_right_status(wezterm.format(right_items))
    end)
end

return M
