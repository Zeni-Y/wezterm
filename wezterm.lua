local wezterm = require 'wezterm'
local config = wezterm.config_builder()

-- Load modules
local appearance = require 'appearance'
local keybinds = require 'keybinds'

-- Misc
config.automatically_reload_config = true
config.scrollback_lines = 30000
config.enable_kitty_graphics = true

-- Apply modules
appearance.apply(config)
keybinds.apply(config)

-- Audio
config.audible_bell = "Disabled"

return config
