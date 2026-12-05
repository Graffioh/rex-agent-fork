-- Pure-Lua installer, uninstaller, and status tool for rex-agent-fork.
--
-- Usage:
--   rex do /path/to/rex-agent-fork/lua/rex_agent_fork/install.lua
--   rex do /path/to/rex-agent-fork/lua/rex_agent_fork/install.lua action=status
--   rex do /path/to/rex-agent-fork/lua/rex_agent_fork/install.lua action=uninstall
--
-- Optional key=value args:
--   copy=true        Copy Lua files instead of symlinking
--   all_hooks=true   Install hooks for all 3 CLIs even if not detected
--   codex_hook=true  Also install Codex SessionStart hook
--   no_claude=true   Skip Claude Code SessionStart hook
--   no_agy=true      Skip Antigravity (agy) SessionStart hook
--   no_reload=true   Skip `server.config_reload`

local function script_dir()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then
    src = src:sub(2)
  end
  return src:match("^(.*)[/\\][^/\\]+$") or "."
end

local MOD_DIR = script_dir()
local LUA_ROOT = MOD_DIR:gsub("[/\\]rex_agent_fork$", "")
if not package.path:find(LUA_ROOT .. "/?.lua", 1, true) then
  package.path = LUA_ROOT .. "/?.lua;" .. LUA_ROOT .. "/?/init.lua;" .. package.path
end

local config = require("rex_agent_fork.config")
local util = require("rex_agent_fork.util")

local INIT_START = "-- >>> rex-agent-fork >>>"
local INIT_END = "-- <<< rex-agent-fork <<<"
local HOOK_MARKERS = {
  "rex-agent-fork-hook",
  "rex-agent-fork hook",
  "rex_agent_fork/hook.lua",
}

local function trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_truthy(v)
  return v == true or v == "true" or v == 1 or v == "1"
end

local function path_exists(p)
  local r = rex.exec({ "test", "-e", p })
  return r and r.ok
end

local function is_symlink(p)
  local r = rex.exec({ "test", "-L", p })
  return r and r.ok
end

local function is_dir(p)
  local r = rex.exec({ "test", "-d", p })
  return r and r.ok
end

local function real_path(p)
  local r = rex.exec({ "sh", "-c", 'cd "$(dirname "$1")" 2>/dev/null && printf "%s/%s" "$(pwd -P)" "$(basename "$1")"', "--", p })
  if r and r.ok and r.stdout ~= "" then
    return trim(r.stdout)
  end
  return p
end

local function resolve_symlink_target(p)
  if not is_symlink(p) then
    return p
  end
  local r = rex.exec({ "readlink", p })
  if not (r and r.ok and r.stdout ~= "") then
    return p
  end
  local target = trim(r.stdout)
  if target:sub(1, 1) == "/" then
    return target
  end
  local dir = p:match("^(.*)/[^/]+$") or "."
  return dir .. "/" .. target
end

local function which(bin)
  local r = rex.exec({ "sh", "-c", 'command -v "$1" 2>/dev/null', "--", bin })
  if r and r.ok and trim(r.stdout) ~= "" then
    return trim(r.stdout)
  end
  return nil
end

local function lua_quote(s)
  local esc = tostring(s):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n")
  return '"' .. esc .. '"'
end

local function write_text_preserving_symlink(path, content)
  local target = resolve_symlink_target(path)
  local parent = target:match("^(.*)/[^/]+$")
  if parent and parent ~= "" then
    rex.exec({ "mkdir", "-p", parent })
  end
  local tmp = target .. ".tmp." .. tostring(os.time()) .. "." .. tostring(math.random(100000, 999999))
  local f, err = io.open(tmp, "w")
  if not f then
    error("failed to write " .. target .. ": " .. tostring(err))
  end
  f:write(content)
  f:close()
  if path_exists(target) then
    -- Preserve existing permissions if target already exists.
    rex.exec({ "sh", "-c", 'chmod --reference="$1" "$2" 2>/dev/null || chmod "$(stat -f %Lp "$1" 2>/dev/null || echo 644)" "$2" 2>/dev/null || true', "--", target, tmp })
  end
  local ok_mv, mv_err = os.rename(tmp, target)
  if not ok_mv then
    os.remove(tmp)
    error("failed to replace " .. target .. ": " .. tostring(mv_err))
  end
end

local function read_text(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function is_our_hook(cmd)
  if type(cmd) ~= "string" then
    return false
  end
  for _, m in ipairs(HOOK_MARKERS) do
    if cmd:find(m, 1, true) then
      return true
    end
  end
  return false
end

local function default_user_config_lua()
  return [[-- User overrides for rex-agent-fork (loaded by Rex init.lua and runner.lua).
return {
  -- Quick-prompt presets shown in Rex's native command-palette picker (`rex.ui.pick`).
  -- Set to {} to open a plain `rex.ui.input` prompt box with no preset list.
  presets = {
    "Explain this",
    "Review this",
  },

  -- Default split direction: "right" or "down".
  default_split = "right",

  -- Split ratio for the existing pane (0.1 to 0.9).
  split_ratio = 0.5,

  -- Seconds before an unanswered picker dismisses itself.
  prompt_timeout = 120,

  -- Antigravity CLI fork strategy: "slash_fork" (native /fork, default) or "context".
  agy_fork_mode = "slash_fork",

  -- Copy shortcut(s) that trigger copy + native fork picker inside agent panes.
  -- Outside agent panes, Cmd+C behaves like normal pane.copy. Set to {} to disable.
  copy_keys = { "cmd+c" },

  -- Milliseconds to wait after pane.copy before reading the clipboard.
  copy_delay_ms = 120,

  -- Manual hotkey to open the native fork picker from clipboard (false to disable).
  hotkey = "alt+shift+f",

  -- Enabled agent adapters.
  agents = {
    claude = true,
    codex = true,
    agy = true,
  },
}
]]
end

local function init_lua_snippet(lua_dir)
  local path_prefix = lua_quote(lua_dir .. "/?.lua;" .. lua_dir .. "/?/init.lua;")
  return table.concat({
    INIT_START,
    "package.path = " .. path_prefix .. " .. package.path",
    'require("rex_agent_fork").setup()',
    INIT_END,
  }, "\n")
end

local function update_init_lua(cfg_dir, lua_dir, add)
  rex.exec({ "mkdir", "-p", cfg_dir })
  local init_path = cfg_dir .. "/init.lua"
  local existing = read_text(init_path) or ""

  local lines = {}
  for ln in (existing .. "\n"):gmatch("(.-)\n") do
    table.insert(lines, ln)
  end
  if #lines > 0 and lines[#lines] == "" and existing:sub(-1) == "\n" then
    table.remove(lines)
  end

  local start_idx, end_idx = nil, nil
  for i, ln in ipairs(lines) do
    local t = trim(ln)
    if not start_idx and t == INIT_START then
      start_idx = i
    elseif start_idx and not end_idx and t == INIT_END then
      end_idx = i
      break
    end
  end

  if start_idx and not end_idx then
    error(init_path .. " has '" .. INIT_START .. "' without matching '" .. INIT_END .. "'; refusing to edit automatically")
  end

  local cleaned = {}
  if start_idx and end_idx then
    for i = 1, start_idx - 1 do
      table.insert(cleaned, lines[i])
    end
    for i = end_idx + 1, #lines do
      table.insert(cleaned, lines[i])
    end
  else
    cleaned = lines
  end

  while #cleaned > 0 and trim(cleaned[#cleaned]) == "" do
    table.remove(cleaned)
  end

  local updated = ""
  if add then
    local parts = {}
    if #cleaned > 0 then
      table.insert(parts, table.concat(cleaned, "\n"))
    end
    table.insert(parts, init_lua_snippet(lua_dir))
    updated = table.concat(parts, "\n\n") .. "\n"
  elseif #cleaned > 0 then
    updated = table.concat(cleaned, "\n") .. "\n"
  end

  if updated == existing then
    return "unchanged " .. init_path
  end

  if existing ~= "" then
    local bf = io.open(init_path .. ".bak", "w")
    if bf then
      bf:write(existing)
      bf:close()
    end
  end

  write_text_preserving_symlink(init_path, updated)
  return (add and "updated " or "cleaned ") .. init_path
end

local function load_json_object(path)
  local raw = read_text(path)
  if not raw or trim(raw) == "" then
    return {}
  end
  local ok, data = pcall(rex.json.decode, raw)
  if not ok or type(data) ~= "table" then
    error("invalid JSON in " .. path)
  end
  return data
end

local function update_nested_hook_file(path, hook_cmd, remove)
  if remove and not path_exists(path) then
    return "not present (" .. path .. ")"
  end

  local data = load_json_object(path)
  local hooks = data.hooks
  if type(hooks) ~= "table" then
    hooks = {}
  end
  local entries = hooks.SessionStart
  if type(entries) ~= "table" then
    entries = {}
  end

  local desired = {
    matcher = "*",
    hooks = {
      { type = "command", command = hook_cmd },
    },
  }

  local new_entries = {}
  local found_exact = false
  local changed = false

  for _, entry in ipairs(entries) do
    if type(entry) == "table" and type(entry.hooks) == "table" then
      local kept = {}
      local saw_ours = false
      for _, h in ipairs(entry.hooks) do
        if type(h) == "table" and is_our_hook(h.command) then
          saw_ours = true
          if not remove and h.command == hook_cmd and not found_exact then
            table.insert(kept, h)
            found_exact = true
          else
            changed = true
          end
        else
          table.insert(kept, h)
        end
      end
      if #kept > 0 then
        local copy_e = {}
        for k, v in pairs(entry) do
          copy_e[k] = v
        end
        copy_e.hooks = kept
        table.insert(new_entries, copy_e)
      elseif saw_ours then
        changed = true
      end
    else
      table.insert(new_entries, entry)
    end
  end

  if not remove and not found_exact then
    table.insert(new_entries, desired)
    changed = true
  end

  if not changed then
    return "unchanged (" .. path .. ")"
  end

  if #new_entries > 0 then
    hooks.SessionStart = new_entries
  else
    hooks.SessionStart = nil
  end
  if next(hooks) ~= nil then
    data.hooks = hooks
  else
    data.hooks = nil
  end

  write_text_preserving_symlink(path, util.encode_pretty_json(data))
  return (remove and "removed from " or "installed in ") .. path
end

local function update_agy_hook(path, hook_cmd, remove)
  if remove and not path_exists(path) then
    return "not present (" .. path .. ")"
  end

  local data = load_json_object(path)
  local hooks = data.hooks
  if type(hooks) ~= "table" then
    hooks = {}
  end
  local entries = hooks.SessionStart
  if type(entries) ~= "table" then
    entries = {}
  end

  local desired = { command = hook_cmd, show_output = false }
  local new_entries = {}
  local found_exact = false
  local changed = false

  for _, entry in ipairs(entries) do
    if type(entry) == "table" and is_our_hook(entry.command) then
      if not remove and entry.command == hook_cmd and not found_exact then
        table.insert(new_entries, entry)
        found_exact = true
      else
        changed = true
      end
    else
      table.insert(new_entries, entry)
    end
  end

  if not remove and not found_exact then
    table.insert(new_entries, desired)
    changed = true
  end

  if not changed then
    return "unchanged (" .. path .. ")"
  end

  if #new_entries > 0 then
    hooks.SessionStart = new_entries
  else
    hooks.SessionStart = nil
  end
  if next(hooks) ~= nil then
    data.hooks = hooks
  else
    data.hooks = nil
  end

  write_text_preserving_symlink(path, util.encode_pretty_json(data))
  return (remove and "removed from " or "installed in ") .. path
end

local function cleanup_legacy_artifacts(home)
  local removed = {}
  local bin_dir = home .. "/.local/bin"
  for _, name in ipairs({
    "rex-agent-fork",
    "rex-agent-fork-prompt",
    "rex-agent-fork-hook",
    "rex-agent-fork-route",
    "rex-agent-fork-mac",
  }) do
    local p = bin_dir .. "/" .. name
    if is_symlink(p) or path_exists(p) then
      os.remove(p)
      table.insert(removed, p)
    end
  end

  local plist = home .. "/Library/LaunchAgents/com.rex-agent-fork.mac.plist"
  if path_exists(plist) then
    rex.exec({ "launchctl", "unload", plist })
    os.remove(plist)
    table.insert(removed, plist)
  end

  local unit = home .. "/.config/systemd/user/rex-agent-fork.service"
  if path_exists(unit) then
    rex.exec({ "systemctl", "--user", "disable", "--now", "rex-agent-fork.service" })
    os.remove(unit)
    rex.exec({ "systemctl", "--user", "daemon-reload" })
    table.insert(removed, unit)
  end

  return removed
end

local function build_hook_cmd(rex_bin, hook_lua, agent)
  return util.shell_quote(rex_bin) .. " do " .. util.shell_quote(hook_lua) .. " agent=" .. agent
end

local function cmd_install(args)
  local home = util.home_dir()
  local cfg_dir = config.config_dir()
  local lua_dir = cfg_dir .. "/lua"
  local lua_dst = lua_dir .. "/rex_agent_fork"

  local legacy = cleanup_legacy_artifacts(home)

  rex.exec({ "mkdir", "-p", lua_dir })
  local src_real = real_path(MOD_DIR)
  local dst_real = path_exists(lua_dst) and real_path(lua_dst) or nil

  if is_truthy(args.copy) then
    if src_real ~= dst_real then
      rex.exec({ "rm", "-rf", lua_dst })
      local r = rex.exec({ "cp", "-R", MOD_DIR, lua_dst })
      if not (r and r.ok) then
        error("failed to copy Lua module to " .. lua_dst)
      end
    end
  else
    if src_real ~= dst_real then
      rex.exec({ "rm", "-rf", lua_dst })
      local r = rex.exec({ "ln", "-s", MOD_DIR, lua_dst })
      if not (r and r.ok) then
        error("failed to symlink Lua module to " .. lua_dst)
      end
    end
  end

  local init_msg = update_init_lua(cfg_dir, lua_dir, true)

  local user_cfg = cfg_dir .. "/rex_agent_fork_config.lua"
  local cfg_msg
  if not path_exists(user_cfg) then
    write_text_preserving_symlink(user_cfg, default_user_config_lua())
    cfg_msg = "created " .. user_cfg
  else
    cfg_msg = "kept existing " .. user_cfg
  end

  local rex_bin = util.resolve_rex_bin({})
  local hook_lua = lua_dst .. "/hook.lua"
  local claude_path = home .. "/.claude/settings.json"
  local codex_path = home .. "/.codex/hooks.json"
  local agy_path = home .. "/.gemini/config/hooks.json"

  local all_hooks = is_truthy(args.all_hooks)
  local c_msg = "skipped"
  if not is_truthy(args.no_claude) then
    if all_hooks or which("claude") or is_dir(home .. "/.claude") then
      c_msg = update_nested_hook_file(claude_path, build_hook_cmd(rex_bin, hook_lua, "claude"), false)
    else
      c_msg = "not detected (pass all_hooks=true to force)"
    end
  end

  local a_msg = "skipped"
  if not is_truthy(args.no_agy) then
    if all_hooks or which("agy") or is_dir(home .. "/.gemini") then
      a_msg = update_agy_hook(agy_path, build_hook_cmd(rex_bin, hook_lua, "agy"), false)
    else
      a_msg = "not detected (pass all_hooks=true to force)"
    end
  end

  local x_msg = "not needed (uses live FD lookup; pass codex_hook=true to install)"
  if is_truthy(args.codex_hook) or all_hooks then
    x_msg = update_nested_hook_file(codex_path, build_hook_cmd(rex_bin, hook_lua, "codex"), false)
  end

  local reload_msg = "skipped"
  if not is_truthy(args.no_reload) then
    local _, rerr = rex.call("server.config_reload", {})
    reload_msg = rerr and ("warning: " .. tostring(rerr)) or "reloaded"
  end

  local lines = {
    "rex-agent-fork installed (pure Lua, zero-daemon):",
    "  lua module : " .. lua_dst,
    "  init.lua   : " .. init_msg,
    "  user config: " .. cfg_msg,
    "  claude     : " .. c_msg,
    "  agy        : " .. a_msg,
    "  codex      : " .. x_msg,
    "  rex config : " .. reload_msg,
  }
  if #legacy > 0 then
    table.insert(lines, "  legacy     : removed " .. table.concat(legacy, ", "))
  end
  table.insert(lines, "")
  table.insert(lines, "Usage:")
  table.insert(lines, "  Highlight text in Claude Code, Codex, or agy and press Cmd+C (or Alt+Shift+F):")
  table.insert(lines, "    - Esc               -> keep clipboard copy only")
  table.insert(lines, "    - Pick / type prompt -> fork session into a split right pane")
  io.stdout:write(table.concat(lines, "\n") .. "\n")
  return true
end

local function cmd_uninstall(args)
  local home = util.home_dir()
  local cfg_dir = config.config_dir()
  local lua_dir = cfg_dir .. "/lua"
  local lua_dst = lua_dir .. "/rex_agent_fork"

  local legacy = cleanup_legacy_artifacts(home)

  if is_symlink(lua_dst) then
    os.remove(lua_dst)
  elseif path_exists(lua_dst) then
    rex.exec({ "rm", "-rf", lua_dst })
  end

  local init_msg = update_init_lua(cfg_dir, lua_dir, false)

  local function safe(fn)
    local ok, res = pcall(fn)
    return ok and res or ("error (" .. tostring(res) .. ")")
  end

  local c_msg = safe(function()
    return update_nested_hook_file(home .. "/.claude/settings.json", "", true)
  end)
  local x_msg = safe(function()
    return update_nested_hook_file(home .. "/.codex/hooks.json", "", true)
  end)
  local a_msg = safe(function()
    return update_agy_hook(home .. "/.gemini/config/hooks.json", "", true)
  end)

  local sdir = config.default_state_dir()
  if path_exists(sdir) then
    rex.exec({ "rm", "-rf", sdir })
  end

  local reload_msg = "skipped"
  if not is_truthy(args.no_reload) then
    local _, rerr = rex.call("server.config_reload", {})
    reload_msg = rerr and ("warning: " .. tostring(rerr)) or "reloaded"
  end

  local lines = {
    "rex-agent-fork uninstalled:",
    "  init.lua   : " .. init_msg,
    "  claude     : " .. c_msg,
    "  codex      : " .. x_msg,
    "  agy        : " .. a_msg,
    "  state dir  : removed " .. sdir,
    "  user config: kept " .. cfg_dir .. "/rex_agent_fork_config.lua (delete manually if desired)",
    "  rex config : " .. reload_msg,
  }
  if #legacy > 0 then
    table.insert(lines, "  legacy     : removed " .. table.concat(legacy, ", "))
  end
  io.stdout:write(table.concat(lines, "\n") .. "\n")
  return true
end

local function cmd_status()
  local cfg_dir = config.config_dir()
  local lua_dst = cfg_dir .. "/lua/rex_agent_fork"
  local sdir = config.default_state_dir()
  local rex_bin = util.resolve_rex_bin({})
  local last_host = trim(read_text(sdir .. "/last_host") or "")
  if last_host == "" then
    last_host = "(none)"
  end

  local tracked = {}
  local r = rex.exec({ "sh", "-c", 'ls -1 "$1"/*.json 2>/dev/null || true', "--", sdir .. "/blocks" })
  if r and r.ok and type(r.stdout) == "string" then
    for path in r.stdout:gmatch("[^\r\n]+") do
      local rec = util.read_json_file(path)
      if rec then
        table.insert(tracked, rec)
      end
    end
  end

  local lines = {
    "rex binary   : " .. rex_bin,
    "lua installed: " .. (path_exists(lua_dst) and ("yes (" .. lua_dst .. ")") or "no"),
    "last host    : " .. last_host,
    "tracked panes: " .. tostring(#tracked),
  }
  for _, rec in ipairs(tracked) do
    table.insert(lines, "  - " .. tostring(rec.block_id) .. " -> " .. tostring(rec.agent) .. " (" .. tostring(rec.session_id) .. ")")
  end
  io.stdout:write(table.concat(lines, "\n") .. "\n")
  return true
end

local args = rex.args or {}
local action = trim(tostring(args.action or "install")):lower()
if action == "install" then
  return cmd_install(args)
elseif action == "uninstall" then
  return cmd_uninstall(args)
elseif action == "status" then
  return cmd_status()
else
  error("unknown action: " .. action .. " (expected install, uninstall, or status)")
end
