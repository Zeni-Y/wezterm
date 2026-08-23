local wezterm = require 'wezterm'
local config = wezterm.config_builder()

-- Load modules
local appearance = require 'appearance'
local keybinds = require 'keybinds'

-- Misc
config.automatically_reload_config = true
-- WezTerm 自前の SSH_AUTH_SOCK 注入を止める。Windows の ssh.exe がこれを優先して
-- 1Password エージェント (\\.\pipe\openssh-ssh-agent) に届かなくなり、公開鍵認証が失敗するため
config.mux_enable_ssh_agent = false
config.scrollback_lines = 30000
config.enable_kitty_graphics = true

-- Apply modules
appearance.apply(config)
keybinds.apply(config)

-- Audio
config.audible_bell = "Disabled"

return config
