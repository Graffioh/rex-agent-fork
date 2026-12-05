-- Local detached one-shot runner invoked asynchronously from `init.lua`.
--
-- Running via `rex do runner.lua ...` keeps `Cmd+C` / hotkey handlers
-- non-blocking, allows `pane.copy` to finish before reading the clipboard,
-- and hosts the floating prompt pane + native split fork cleanly.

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

local adapters = require("rex_agent_fork.adapters")
local config = require("rex_agent_fork.config")
local fork = require("rex_agent_fork.fork")
local util = require("rex_agent_fork.util")

local args = rex.args or {}
local mode = args.mode or "prompt"
local session_id = args.session_id
local block_id = args.block_id
local client_id = args.client_id
local delay_ms = tonumber(args.delay_ms) or 0
local cli_bin = args.cli_bin
local python_bin = args.python_bin

local overrides = {}
if cli_bin and cli_bin ~= "" then
  overrides.cli_bin = cli_bin
end
if python_bin and python_bin ~= "" then
  overrides.python_bin = python_bin
end
local cfg = config.load(overrides)

local function log(msg)
  local line = "[rex-agent-fork] " .. tostring(msg) .. "\n"
  io.stderr:write(line)
  io.stderr:flush()
  util.ensure_dir_0700(cfg.state_dir)
  local f = io.open(cfg.state_dir .. "/runner.log", "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S ") .. line)
    f:close()
  end
end

local function read_and_remove(path)
  if not path or path == "" then
    return nil
  end
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  os.remove(path)
  return data
end

-- Read local system clipboard (macOS pbpaste with UTF-8 locale, or Linux wl-paste/xclip).
local function read_local_clipboard()
  if util.file_exists("/usr/bin/pbpaste") then
    local r = rex.exec({ "/usr/bin/env", "LC_ALL=en_US.UTF-8", "/usr/bin/pbpaste" }, { timeout = 2 })
    if r and r.ok and type(r.stdout) == "string" and r.stdout ~= "" then
      return r.stdout
    end
  end
  for _, cmd in ipairs({
    { "wl-paste", "-n" },
    { "xclip", "-selection", "clipboard", "-o" },
    { "xsel", "--clipboard", "--output" },
  }) do
    local r = rex.exec(cmd, { timeout = 1 })
    if r and r.ok and type(r.stdout) == "string" and r.stdout ~= "" then
      return r.stdout
    end
  end
  return nil
end

local function read_and_remove_json(path)
  if not path or path == "" then
    return nil
  end
  local parsed = util.read_json_file(path)
  os.remove(path)
  return parsed
end

local payload = read_and_remove_json(args.payload_file)
local text = (payload and payload.text) or read_and_remove(args.text_file) or args.text

if not block_id or block_id == "" then
  return { ok = false, err = "block_id is required" }
end

if delay_ms > 0 and rex.sleep then
  rex.sleep(delay_ms / 1000.0)
end

if not session_id or session_id == "" then
  local resolved = rex.call("target.resolve", {
    kinds = { "session" },
    queries = { block_id },
  })
  if resolved and resolved.results and resolved.results[1]
    and resolved.results[1].status == "resolved"
    and resolved.results[1].target
  then
    session_id = resolved.results[1].target.session_id
  end
end

if not session_id or session_id == "" then
  log("session_not_found for " .. tostring(block_id))
  return { ok = false, err = "session_not_found" }
end

local info, ierr = fork.inspect_agent(session_id, block_id, cfg)
if not info then
  if ierr then
    log("inspect_agent failed (" .. tostring(block_id) .. "): " .. tostring(ierr))
  end
  return { ok = false, err = ierr or "not_an_agent_pane" }
end

local adapter = adapters.get(info.agent)
if not adapter then
  return { ok = false, err = "unsupported_agent" }
end

if mode == "execute" then
  local split_dir = (payload and payload.split_dir ~= "" and payload.split_dir) or cfg.default_split or "right"
  local instruction = (payload and payload.instruction ~= "" and payload.instruction) or nil
  local new_block, ferr = fork.execute_fork(session_id, block_id, text or "", cfg, {
    info = info,
    split_dir = split_dir,
    instruction = instruction,
  })
  if ferr then
    log("fork error (" .. tostring(block_id) .. "): " .. tostring(ferr))
  end
  return { ok = (new_block ~= nil), block_id = new_block, err = ferr }
end

if not text or text == "" then
  text = read_local_clipboard()
end

local paste_client = nil
if (not text or text == "") and cfg.prompt_ui == "float" then
  paste_client = fork.resolve_app_client_id(client_id)
end

local new_block, ferr = fork.prompt_and_fork(session_id, block_id, info, adapter, text or "", cfg, {
  paste_from_client_id = paste_client,
})
if ferr and ferr ~= "copy_only" and ferr ~= "already_open" then
  log("fork error (" .. tostring(block_id) .. "): " .. tostring(ferr))
end
return { ok = (new_block ~= nil), block_id = new_block, err = ferr }
