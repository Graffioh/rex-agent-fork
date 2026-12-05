-- Detached one-shot Lua runner invoked asynchronously from `init.lua`.
--
-- Modes:
--   prompt  (default) -> local pane: wait for pane.copy, read clipboard, open native picker, fork
--   remote            -> remote pane: verify remote agent, read local clipboard, open native picker
--                        on the home server, then dispatch `agent_fork_execute` to the remote host
--   execute           -> direct fork on the target server after picker confirmation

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
local server = args.server or ""
local session_id = args.session_id or ""
local block_id = args.block_id or ""
local hint_agent = args.agent or ""
local delay_ms = tonumber(args.delay_ms) or 0

local cfg = config.load({})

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
  return ""
end

local function read_and_remove_json(path)
  if not path or path == "" then
    return nil
  end
  local parsed = util.read_json_file(path)
  os.remove(path)
  return parsed
end

local function read_last_host()
  local f = io.open(cfg.state_dir .. "/last_host", "r")
  if not f then
    return ""
  end
  local s = adapters.trim(f:read("*a") or "")
  f:close()
  return s
end

local function save_last_host(host_label)
  if not host_label or host_label == "" then
    return
  end
  util.ensure_dir_0700(cfg.state_dir)
  local f = io.open(cfg.state_dir .. "/last_host", "w")
  if f then
    f:write(host_label .. "\n")
    f:close()
  end
end

local function probe_host(rex_bin, host_label, target_block_id, timeout_s)
  local argv = { rex_bin, "--timeout", string.format("%.1fs", timeout_s or 1.5) }
  if host_label and host_label ~= "" then
    table.insert(argv, "-S")
    table.insert(argv, host_label)
  end
  table.insert(argv, "api")
  table.insert(argv, "call")
  table.insert(argv, "target.resolve")
  table.insert(argv, rex.json.encode({ kinds = { "session" }, queries = { target_block_id } }))
  local r = rex.exec(argv, { timeout = math.ceil((timeout_s or 1.5) + 1) })
  if not (r and r.ok and type(r.stdout) == "string" and r.stdout ~= "") then
    return nil
  end
  local ok_dec, data = pcall(rex.json.decode, r.stdout)
  if ok_dec and type(data) == "table" and type(data.results) == "table" and data.results[1] then
    local res0 = data.results[1]
    if res0.status == "resolved" and type(res0.target) == "table" and res0.target.session_id then
      return res0.target.session_id
    end
  end
  return nil
end

local function remote_check(rex_bin, host_label, sid, bid, log_errors)
  local r = rex.exec({
    rex_bin,
    "-S",
    host_label,
    "--timeout",
    "4s",
    "do",
    "agent_fork_check",
    "--args",
    "-",
    "--json",
  }, {
    stdin = rex.json.encode({ session_id = sid, block_id = bid }),
    timeout = 6,
  })
  if not (r and r.ok and type(r.stdout) == "string" and r.stdout ~= "") then
    if log_errors then
      local detail = r and ((r.stderr and r.stderr ~= "" and r.stderr) or r.stdout) or "exec failed"
      log("remote '" .. host_label .. "' agent_fork_check failed: " .. adapters.trim(tostring(detail)))
    end
    return false, false, nil
  end
  local ok_dec, parsed = pcall(rex.json.decode, r.stdout)
  if not ok_dec or type(parsed) ~= "table" then
    return false, false, nil
  end
  return true, parsed.is_agent == true, type(parsed.agent) == "string" and parsed.agent or nil
end

local function find_remote_owner(rex_bin, bid)
  local last = read_last_host()
  if last ~= "" then
    local sid = probe_host(rex_bin, last, bid, 2.0)
    if sid then
      return last, sid
    end
  end

  local hosts_res = rex.call("hosts.list", {})
  if not (hosts_res and type(hosts_res.hosts) == "table") then
    return nil, nil
  end
  local seen = {}
  if last ~= "" then
    seen[last] = true
  end
  for _, h in ipairs(hosts_res.hosts) do
    local lbl = h.label or h.id
    if type(lbl) == "string" and lbl ~= "" and not seen[lbl] then
      seen[lbl] = true
      local sid = probe_host(rex_bin, lbl, bid, 1.5)
      if sid then
        save_last_host(lbl)
        return lbl, sid
      end
    end
  end
  return nil, nil
end

local function run_home_picker(rex_bin, agent, text)
  local timeout_s = (tonumber(cfg.prompt_timeout) or 300) + 15
  local r = rex.exec({ rex_bin, "do", "agent_fork_pick", "--args", "-", "--json" }, {
    stdin = rex.json.encode({ agent = agent or "", text = text or "" }),
    timeout = timeout_s,
  })
  if not (r and r.ok and type(r.stdout) == "string" and r.stdout ~= "") then
    local detail = r and ((r.stderr and r.stderr ~= "" and r.stderr) or r.stdout) or "exec failed"
    log("home picker failed: " .. adapters.trim(tostring(detail)))
    return nil
  end
  local ok_dec, parsed = pcall(rex.json.decode, r.stdout)
  if not ok_dec or type(parsed) ~= "table" then
    log("home picker returned invalid json")
    return nil
  end
  return parsed
end

if block_id == "" then
  return { ok = false, err = "block_id is required" }
end

if delay_ms > 0 and rex.sleep then
  rex.sleep(delay_ms / 1000.0)
end

-- Remote mode: runs on the home server (e.g., Mac) for a pane on a remote host.
if mode == "remote" then
  local rex_bin = util.resolve_rex_bin(cfg)
  local host_label = nil
  local resolved_sid = nil
  local remote_agent = hint_agent ~= "" and hint_agent or nil
  local verified = false

  if server ~= "" and session_id ~= "" then
    local rpc_ok, is_agent, agent_name = remote_check(rex_bin, server, session_id, block_id, false)
    if rpc_ok then
      if not is_agent then
        return { ok = true, skipped = "not_an_agent_pane" }
      end
      host_label = server
      resolved_sid = session_id
      remote_agent = agent_name or remote_agent
      verified = true
      save_last_host(host_label)
    end
  end

  if not resolved_sid then
    -- Check local server first in case the pane actually lives here.
    local local_sid = probe_host(rex_bin, nil, block_id, 1.5)
    if local_sid then
      session_id = local_sid
      mode = "prompt"
    else
      host_label, resolved_sid = find_remote_owner(rex_bin, block_id)
      if not resolved_sid then
        log("owner not found for " .. tostring(block_id) .. " (hint=" .. (server ~= "" and server or "-") .. ")")
        return { ok = false, err = "owner_not_found" }
      end
    end
  end

  if mode == "remote" then
    if not verified then
      local rpc_ok, is_agent, agent_name = remote_check(rex_bin, host_label, resolved_sid, block_id, true)
      if not (rpc_ok and is_agent) then
        return { ok = true, skipped = "not_an_agent_pane" }
      end
      remote_agent = agent_name or remote_agent
    end

    local text = read_local_clipboard()
    local pick_res = run_home_picker(rex_bin, remote_agent, text)
    if not pick_res then
      return { ok = false, err = "picker_failed" }
    end
    if pick_res.action == "copy_only" then
      return { ok = true, err = "copy_only" }
    end
    if pick_res.action ~= "fork" then
      log("home picker returned " .. tostring(pick_res.action) .. ": " .. tostring(pick_res.err or ""))
      return { ok = false, err = tostring(pick_res.err or pick_res.action) }
    end

    local exec_r = rex.exec({
      rex_bin,
      "-S",
      host_label,
      "--timeout",
      "6s",
      "do",
      "agent_fork_execute",
      "--args",
      "-",
    }, {
      stdin = rex.json.encode({
        session_id = resolved_sid,
        block_id = block_id,
        text = text,
        split_dir = pick_res.split_dir or "",
        instruction = pick_res.instruction or "",
      }),
      timeout = 10,
    })
    if not (exec_r and exec_r.ok) then
      local detail = exec_r and ((exec_r.stderr and exec_r.stderr ~= "" and exec_r.stderr) or exec_r.stdout) or "exec failed"
      log("remote '" .. host_label .. "' execute failed: " .. adapters.trim(tostring(detail)))
      return { ok = false, err = detail }
    end
    return { ok = true }
  end
end

-- Local `prompt` or `execute` mode.
local payload = read_and_remove_json(args.payload_file)
local text = (payload and payload.text) or args.text or ""

if session_id == "" then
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

if session_id == "" then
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
  local new_block, ferr = fork.execute_fork(session_id, block_id, text, cfg, {
    info = info,
    split_dir = split_dir,
    instruction = instruction,
  })
  if ferr then
    log("fork error (" .. tostring(block_id) .. "): " .. tostring(ferr))
  end
  return { ok = (new_block ~= nil), block_id = new_block, err = ferr }
end

if text == "" then
  text = read_local_clipboard()
end

local new_block, ferr = fork.prompt_via_picker_action(session_id, block_id, info, text, cfg)
if ferr and ferr ~= "copy_only" then
  log("fork error (" .. tostring(block_id) .. "): " .. tostring(ferr))
end
return { ok = (new_block ~= nil), block_id = new_block, err = ferr }
