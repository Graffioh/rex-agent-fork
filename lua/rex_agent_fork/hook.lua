-- Pure-Lua SessionStart hook recorder invoked via:
--   rex do /path/to/lua/rex_agent_fork/hook.lua agent=claude
--   rex do /path/to/lua/rex_agent_fork/hook.lua agent=agy
--   rex do /path/to/lua/rex_agent_fork/hook.lua agent=codex
--
-- Reads the agent's hook JSON payload from stdin and records the active
-- session ID under $REX_AGENT_FORK_STATE_DIR/blocks/<block>__<agent>.json.
-- Silently no-ops when invoked outside a Rex pane ($REX_BLOCK unset).

local function script_dir()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then
    src = src:sub(2)
  end
  return src:match("^(.*)[/\\][^/\\]+$") or "."
end

local lua_root = script_dir():gsub("[/\\]rex_agent_fork$", "")
local lua_pat = lua_root .. "/?.lua"
if not package.path:find(lua_pat, 1, true) then
  package.path = lua_root .. "/?.lua;" .. lua_root .. "/?/init.lua;" .. package.path
end

local config = require("rex_agent_fork.config")
local util = require("rex_agent_fork.util")

local function trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local block_id = trim(os.getenv("REX_BLOCK") or "")
if block_id == "" then
  return { ok = true, skipped = "outside_rex" }
end

local args = rex.args or {}
local agent = trim(tostring(args.agent or "")):lower()
if agent ~= "claude" and agent ~= "codex" and agent ~= "agy" then
  return { ok = false, err = "agent must be claude, codex, or agy" }
end

local payload = {}
local ok_read, raw = pcall(function()
  return io.read("*a")
end)
if ok_read and type(raw) == "string" then
  raw = trim(raw)
  if raw ~= "" then
    local ok_dec, parsed = pcall(rex.json.decode, raw)
    if ok_dec and type(parsed) == "table" then
      payload = parsed
    end
  end
end

local session_id = nil
for _, key in ipairs({ "session_id", "conversationId", "conversation_id", "thread_id", "threadId" }) do
  local val = trim(payload[key])
  if val ~= "" then
    session_id = val
    break
  end
end
if not session_id and agent == "agy" then
  local env_id = trim(os.getenv("ANTIGRAVITY_CONVERSATION_ID") or "")
  if env_id ~= "" then
    session_id = env_id
  end
end
if not session_id and agent == "codex" then
  local env_id = trim(os.getenv("CODEX_THREAD_ID") or "")
  if env_id ~= "" then
    session_id = env_id
  end
end
if not session_id then
  return { ok = true, skipped = "no_session_id" }
end

local cwd = trim(payload.cwd)
if cwd == "" and type(payload.workspacePaths) == "table" and type(payload.workspacePaths[1]) == "string" then
  cwd = trim(payload.workspacePaths[1])
end
if cwd == "" then
  cwd = trim(os.getenv("PWD") or "")
end

local transcript = trim(payload.transcript_path or payload.transcriptPath)
if transcript == "" then
  transcript = nil
end

local state_dir = config.default_state_dir()
local blocks_dir = state_dir .. "/blocks"
util.ensure_dir_0700(state_dir)
util.ensure_dir_0700(blocks_dir)

local stem = util.sanitize_id(block_id) .. "__" .. util.sanitize_id(agent)
local target = blocks_dir .. "/" .. stem .. ".json"
local tmp = target .. ".tmp." .. tostring(os.time()) .. "." .. tostring(math.random(100000, 999999))

local record = {
  agent = agent,
  block_id = block_id,
  session_id = session_id,
  cwd = cwd,
  transcript_path = transcript,
  updated_at = os.time(),
}

local f = io.open(tmp, "w")
if f then
  f:write(util.encode_pretty_json(record))
  f:close()
  if rex and rex.exec then
    rex.exec({ "chmod", "600", tmp })
  end
  os.rename(tmp, target)
end

return { ok = true, agent = agent, block_id = block_id, session_id = session_id }
