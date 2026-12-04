-- Default configuration and user override loader for rex-agent-fork.

local util = require("rex_agent_fork.util")

local M = {}

function M.config_dir()
  local xdg = util.getenv_nonempty("XDG_CONFIG_HOME")
  if xdg then
    return xdg .. "/rex"
  end
  return util.home_dir() .. "/.config/rex"
end

function M.default_state_dir()
  local override = util.getenv_nonempty("REX_AGENT_FORK_STATE_DIR")
  if override then
    return override
  end
  local xdg = util.getenv_nonempty("XDG_STATE_HOME")
  if xdg then
    return xdg .. "/rex-agent-fork"
  end
  return util.home_dir() .. "/.local/state/rex-agent-fork"
end

M.defaults = {
  -- Prompt UI style:
  --   "picker" -> native Rex command-palette popup (`rex.ui.pick`, default)
  --   "float"  -> multi-line floating terminal pane (`session.new_layer`)
  prompt_ui = "picker",

  -- Quick-prompt presets shown in the native picker (set to {} for Fork right / Fork down only).
  presets = {
    "Explain this",
    "Fix this",
    "Investigate root cause",
    "Write a test for this",
  },

  -- Geometry [x, y, w, h] (fractions of window) when prompt_ui = "float".
  float_bounds = { 0.18, 0.22, 0.64, 0.46 },

  -- Default split direction: "right" or "down".
  default_split = "right",

  -- Split ratio for the existing pane (0 < ratio < 1).
  split_ratio = 0.5,

  -- Cap excerpt size sent to the forked CLI so arguments stay well below OS limits.
  max_selection_bytes = 32768,

  -- Seconds before an unanswered floating prompt dismisses itself.
  prompt_timeout = 60,

  -- Antigravity CLI fork strategy:
  --   "slash_fork" -> native `/fork` inside a right split running `agy --resume <id>` (default)
  --   "context"    -> fresh `agy -i` session referencing the parent transcript path
  agy_fork_mode = "slash_fork",

  -- Close the forked pane automatically when the agent exits normally.
  -- Quick failures (< 250ms) stay open regardless so errors remain readable.
  exit_on_completion = true,

  -- Copy shortcut(s) that trigger copy + floating fork prompt inside agent panes
  -- (behave like normal pane.copy in all other panes). Set to {} or false to disable.
  copy_keys = { "cmd+c" },

  -- Milliseconds to wait after pane.copy before reading the clipboard.
  copy_delay_ms = 120,

  -- Manual hotkey to open the floating fork prompt from clipboard (false to disable).
  hotkey = "alt+shift+f",

  -- Enabled agent adapters.
  agents = {
    claude = true,
    codex = true,
    agy = true,
  },

  -- Optional explicit binary overrides (set automatically by `rex-agent-fork install`).
  cli_bin = nil,
  python_bin = nil,
  rex_bin = nil,

  -- Private state directory (0700) for per-pane session hooks and transient files.
  state_dir = nil,
}

local function deep_copy(tbl)
  if type(tbl) ~= "table" then
    return tbl
  end
  local out = {}
  for k, v in pairs(tbl) do
    out[k] = deep_copy(v)
  end
  return out
end

-- Merge map tables recursively, but REPLACE arrays or empty tables `{}` verbatim
-- so user overrides like `copy_keys = {}` actually clear defaults.
local function is_array_or_empty(tbl)
  if next(tbl) == nil then
    return true
  end
  return #tbl > 0
end

local function deep_merge(base, overrides)
  if type(overrides) ~= "table" then
    return base
  end
  for k, v in pairs(overrides) do
    if type(v) == "table" and type(base[k]) == "table" and not is_array_or_empty(v) then
      deep_merge(base[k], v)
    else
      base[k] = deep_copy(v)
    end
  end
  return base
end

function M.load(overrides)
  local cfg = deep_copy(M.defaults)
  cfg.state_dir = M.default_state_dir()

  local user_cfg_path = util.getenv_nonempty("REX_AGENT_FORK_CONFIG")
    or (M.config_dir() .. "/rex_agent_fork_config.lua")
  if util.file_exists(user_cfg_path) then
    local ok, loaded = pcall(dofile, user_cfg_path)
    if ok and type(loaded) == "table" then
      deep_merge(cfg, loaded)
    end
  end

  if type(overrides) == "table" then
    deep_merge(cfg, overrides)
  end

  return cfg
end

return M
