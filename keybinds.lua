local wezterm = require 'wezterm'
local act = wezterm.action
local workspace = require 'workspace'

local M = {}

-- ============================================
-- Leader Key
-- ============================================
M.leader = { key = 'w', mods = 'CTRL', timeout_milliseconds = 1000 }

-- ============================================
-- Keys
-- Tab / pane operations are handled by zellij / tmux inside each workspace
-- ============================================
M.keys = {
    -- Pane split with project selection
    { key = '%', mods = 'LEADER|SHIFT', action = workspace.split_with_project_action('Right') },  -- split right
    { key = '"', mods = 'LEADER|SHIFT', action = workspace.split_with_project_action('Bottom') }, -- split down
    { key = 'x', mods = 'LEADER',       action = act.CloseCurrentPane { confirm = true } },       -- close pane
    { key = 'z', mods = 'LEADER',       action = act.TogglePaneZoomState },                       -- zoom toggle

    -- Workspace navigation (tab-like operations)
    { key = 'f', mods = 'LEADER',       action = workspace.project_launcher_action() },          -- project launcher (fuzzy)
    { key = 'n', mods = 'LEADER',       action = workspace.create_workspace_action() },          -- new workspace (host → dir)
    { key = 'w', mods = 'LEADER',       action = workspace.workspace_list_action() },            -- list workspaces
    { key = 'F', mods = 'LEADER|SHIFT', action = workspace.favorites_action() },                -- favorites (★ = auto-open on startup)
    { key = 'j', mods = 'LEADER',       action = workspace.switch_workspace_relative_action(-1) }, -- prev workspace
    { key = 'k', mods = 'LEADER',       action = workspace.switch_workspace_relative_action(1) },  -- next workspace
    { key = '1', mods = 'LEADER',       action = workspace.switch_workspace_by_index_action(1) },  -- workspace 1
    { key = '2', mods = 'LEADER',       action = workspace.switch_workspace_by_index_action(2) },  -- workspace 2
    { key = '3', mods = 'LEADER',       action = workspace.switch_workspace_by_index_action(3) },  -- workspace 3
    { key = '4', mods = 'LEADER',       action = workspace.switch_workspace_by_index_action(4) },  -- workspace 4
    { key = '5', mods = 'LEADER',       action = workspace.switch_workspace_by_index_action(5) },  -- workspace 5
    { key = '6', mods = 'LEADER',       action = workspace.switch_workspace_by_index_action(6) },  -- workspace 6
    { key = '7', mods = 'LEADER',       action = workspace.switch_workspace_by_index_action(7) },  -- workspace 7
    { key = '8', mods = 'LEADER',       action = workspace.switch_workspace_by_index_action(8) },  -- workspace 8
    { key = '9', mods = 'LEADER',       action = workspace.switch_workspace_by_index_action(9) },  -- workspace 9
    { key = ',', mods = 'LEADER',       action = workspace.rename_workspace_action() },          -- rename workspace
    { key = '&', mods = 'LEADER|SHIFT', action = act.CloseCurrentTab { confirm = true } },       -- close workspace

    -- Search & Quick Select (WezTerm buffer level)
    { key = 's', mods = 'LEADER', action = act.QuickSelect },                                          -- quick select
    { key = '/', mods = 'LEADER', action = act.Search 'CurrentSelectionOrEmptyString' },               -- search
    {
        key = 'u',
        mods = 'LEADER',
        action = act.QuickSelectArgs { -- open URL
            label = 'open url',
            patterns = { 'https?://\\S+' },
            action = wezterm.action_callback(function(window, pane)
                local url = window:get_selection_text_for_pane(pane)
                wezterm.open_with(url)
            end),
        }
    },

    -- Misc
    { key = 'd', mods = 'LEADER',       action = act.QuitApplication },                      -- detach (quit)
    { key = ':', mods = 'LEADER|SHIFT', action = act.ActivateCommandPalette },               -- command palette
    { key = 'r', mods = 'LEADER',       action = act.ReloadConfiguration },                  -- reload config
    { key = 'b', mods = 'LEADER|CTRL',  action = act.SendKey { key = 'b', mods = 'CTRL' } }, -- pass Ctrl+b to inner multiplexer
    { key = 'l', mods = 'LEADER',       action = act.ShowDebugOverlay },                     -- log / debug overlay (wezterm.log_info output)
}

-- ============================================
-- Apply to config
-- ============================================
function M.apply(config)
    config.leader = M.leader
    config.keys = M.keys
end

return M
