-- Detect which agentic CLI is running in a Rex pane and resolve its live session ID.

local util = require("rex_agent_fork.util")

local M = {}

local function basename(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local clean = path:gsub("\\", "/"):gsub("/+$", "")
  local base = clean:match("([^/]+)$") or clean
  base = base:gsub("^%-", "")
  base = base:gsub("%.exe$", "")
  return base:lower()
end

-- Check whether `full_lower` contains exact path component sequence `seg` (bounded by `/` or end).
local function has_path_segment(full_lower, seg)
  local padded = "/" .. full_lower:gsub("\\", "/") .. "/"
  return padded:find("/" .. seg .. "/", 1, true) ~= nil
end

local function match_agent_name(base, full_lower)
  if base == "claude" or base == "claude-code" then
    return "claude"
  end
  if base == "codex" or base == "codex-cli" then
    return "codex"
  end
  if base == "agy" or base == "antigravity" or base == "antigravity-cli" then
    return "agy"
  end

  -- Interpreter-hosted CLIs (e.g. node running .../claude-code/cli.js or .../@openai/codex/...).
  if full_lower and full_lower ~= "" then
    if has_path_segment(full_lower, "@anthropic-ai/claude-code")
      or has_path_segment(full_lower, "claude-code")
      or has_path_segment(full_lower, "bin/claude")
    then
      return "claude"
    end
    if has_path_segment(full_lower, "@openai/codex")
      or has_path_segment(full_lower, "codex-cli")
      or has_path_segment(full_lower, "bin/codex")
    then
      return "codex"
    end
    if has_path_segment(full_lower, "antigravity-cli")
      or has_path_segment(full_lower, "bin/agy")
    then
      return "agy"
    end
  end

  return nil
end

local PROCESS_FIELDS = { "invoked_path", "script", "argv0", "name", "path" }
local BINARY_FIELDS = { "invoked_path", "path" }

local function match_process(proc)
  if type(proc) ~= "table" then
    return nil
  end
  for _, key in ipairs(PROCESS_FIELDS) do
    local val = proc[key]
    if type(val) == "string" and val ~= "" then
      local agent = match_agent_name(basename(val), val:lower())
      if agent then
        return agent
      end
    end
  end
  return nil
end

local function pick_binary(proc, agent)
  for _, key in ipairs(BINARY_FIELDS) do
    local p = proc[key]
    if type(p) == "string" and p ~= "" then
      if match_agent_name(basename(p), "") == agent then
        return p
      end
    end
  end
  return agent
end

-- Normalize OSC 7 file:// URLs or plain paths into a local directory path.
function M.normalize_pwd(pwd)
  if type(pwd) ~= "string" or pwd == "" then
    return nil
  end
  local path = pwd:match("^file://[^/]*(/.*)$") or pwd
  path = path:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end)
  return path
end

-- Inspect the payload of `com.superlogical.terminal.process`.
-- Checks foreground first, then ancestors (handles agents mid-tool-call), then child.
function M.from_process(proc_resp, enabled_agents)
  if type(proc_resp) ~= "table" then
    return nil
  end

  local candidates = {}
  if type(proc_resp.foreground) == "table" then
    table.insert(candidates, proc_resp.foreground)
  end
  if type(proc_resp.ancestors) == "table" then
    for _, anc in ipairs(proc_resp.ancestors) do
      if type(anc) == "table" then
        table.insert(candidates, anc)
      end
    end
  end
  if type(proc_resp.child) == "table" then
    table.insert(candidates, proc_resp.child)
  end

  for _, proc in ipairs(candidates) do
    local agent = match_process(proc)
    if agent and (enabled_agents == nil or enabled_agents[agent] ~= false) then
      local cwd = proc.cwd
      if (not cwd or cwd == "") and type(proc_resp.foreground) == "table" then
        cwd = proc_resp.foreground.cwd
      end
      if (not cwd or cwd == "") and type(proc_resp.child) == "table" then
        cwd = proc_resp.child.cwd
      end
      return {
        agent = agent,
        binary = pick_binary(proc, agent),
        cwd = cwd,
        pid = proc.pid,
        process = proc,
      }
    end
  end

  return nil
end

-- Extract active session/conversation ID from a list of open file paths for a PID.
function M.session_id_from_paths(agent, paths)
  if type(paths) ~= "table" then
    return nil
  end

  if agent == "agy" then
    for _, p in ipairs(paths) do
      local id = p:match("/presence/([0-9a-fA-F%-]+)%.lock$")
      if id and #id >= 8 then
        return id
      end
    end
    for _, p in ipairs(paths) do
      local id = p:match("/conversations/([0-9a-fA-F%-]+)%.db$")
      if id and #id >= 8 then
        return id
      end
    end
  elseif agent == "codex" then
    for _, p in ipairs(paths) do
      local id = p:match("/sessions/.-([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]%-[0-9a-fA-F%-]+)%.jsonl$")
      if id and #id >= 16 then
        return id
      end
    end
  elseif agent == "claude" then
    for _, p in ipairs(paths) do
      local id = p:match("/%.claude/projects/[^/]+/([0-9a-fA-F%-]+)%.jsonl$")
      if id and #id >= 8 then
        return id
      end
    end
  end

  return nil
end

-- Inspect open file descriptors of `pid` (Linux /proc/<pid>/fd or macOS lsof)
-- to recover the exact active conversation/session ID even for already-running
-- processes or after in-TUI `/resume` and `/fork` switches.
function M.resolve_live_session_id(agent, pid)
  if not pid or not rex or not rex.exec then
    return nil
  end
  local pid_str = tostring(math.floor(tonumber(pid) or 0))
  if pid_str == "0" then
    return nil
  end

  local paths = {}
  local proc_check = io.open("/proc/" .. pid_str .. "/stat", "r")
  if proc_check then
    proc_check:close()
    local r = rex.exec({ "sh", "-c", "readlink /proc/" .. pid_str .. "/fd/* 2>/dev/null" }, { timeout = 2 })
    if r and type(r.stdout) == "string" then
      for line in r.stdout:gmatch("[^\r\n]+") do
        table.insert(paths, line)
      end
    end
  else
    local r = rex.exec({ "lsof", "-Fn", "-p", pid_str }, { timeout = 2 })
    if r and r.ok and type(r.stdout) == "string" then
      for line in r.stdout:gmatch("[^\r\n]+") do
        if line:sub(1, 1) == "n" then
          table.insert(paths, line:sub(2))
        end
      end
    end
  end

  return M.session_id_from_paths(agent, paths)
end

-- Read per-block, per-agent session metadata written by `rex-agent-fork hook <agent>`.
function M.read_block_session(state_dir, block_id, agent)
  if not state_dir or not block_id or block_id == "" or not agent or agent == "" then
    return nil
  end
  local base = state_dir .. "/blocks/" .. util.sanitize_id(block_id)
  local scoped = util.read_json_file(base .. "__" .. util.sanitize_id(agent) .. ".json")
  if scoped and scoped.agent == agent then
    return scoped
  end
  -- Backwards-compatible read of legacy block-only record.
  local legacy = util.read_json_file(base .. ".json")
  if legacy and legacy.agent == agent then
    return legacy
  end
  return nil
end

return M
