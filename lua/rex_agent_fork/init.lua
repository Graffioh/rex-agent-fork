-- Rex init.lua entrypoint for rex-agent-fork (zero-daemon, on-demand architecture).
--
-- Installed automatically by `rex-agent-fork install`:
--   package.path = "/path/to/rex/lua/?.lua;/path/to/rex/lua/?/init.lua;" .. package.path
--   require("rex_agent_fork").setup({ cli_bin = "/path/to/rex-agent-fork" })

local adapters = require("rex_agent_fork.adapters")
local config = require("rex_agent_fork.config")
local detect = require("rex_agent_fork.detect")
local fork = require("rex_agent_fork.fork")
local util = require("rex_agent_fork.util")

local M = {
  adapters = adapters,
  config = config,
  detect = detect,
  fork = fork,
  util = util,
}

local text_seq = 0

local function write_temp_text(state_dir, text)
  text_seq = text_seq + 1
  local tmp_dir = state_dir .. "/tmp"
  util.ensure_dir_0700(tmp_dir)
  local path = tmp_dir .. "/text-" .. tostring(os.time()) .. "-" .. tostring(text_seq) .. ".txt"
  local f, err = io.open(path, "w")
  if not f then
    return nil, err
  end
  f:write(text)
  f:close()
  return path
end

local function write_temp_json(state_dir, tbl)
  text_seq = text_seq + 1
  local tmp_dir = state_dir .. "/tmp"
  util.ensure_dir_0700(tmp_dir)
  local path = tmp_dir .. "/exec-" .. tostring(os.time()) .. "-" .. tostring(text_seq) .. ".json"
  local ok, err = util.write_json_file(path, tbl)
  if not ok then
    return nil, err
  end
  return path
end

local function log_error(cfg, msg)
  local sdir = cfg and cfg.state_dir
  if not sdir or sdir == "" then
    return
  end
  util.ensure_dir_0700(sdir)
  local f = io.open(sdir .. "/runner.log", "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S ") .. "[rex-agent-fork init] " .. tostring(msg) .. "\n")
    f:close()
  end
end

local function spawn_local_runner(cfg, params)
  local runner = util.module_dir() .. "/runner.lua"
  local argv = {
    util.resolve_rex_bin(cfg),
    "do",
    runner,
  }
  if cfg.cli_bin and cfg.cli_bin ~= "" then
    params.cli_bin = cfg.cli_bin
  end
  if cfg.python_bin and cfg.python_bin ~= "" then
    params.python_bin = cfg.python_bin
  end
  for k, v in pairs(params) do
    if v ~= nil and v ~= "" then
      table.insert(argv, tostring(k) .. "=" .. tostring(v))
    end
  end
  local h, err = rex.exec.start(argv, { detach = true })
  if not h then
    log_error(cfg, "spawn_local_runner failed: " .. tostring(err))
  end
end

local function spawn_remote_router(cfg, params)
  local cli_bin = util.resolve_cli_bin(cfg)
  if not cli_bin then
    log_error(cfg, "spawn_remote_router: cli_bin not found")
    return
  end
  local argv = {}
  if cfg.python_bin and util.file_exists(cfg.python_bin) then
    table.insert(argv, cfg.python_bin)
  end
  table.insert(argv, cli_bin)
  table.insert(argv, "route")
  table.insert(argv, "--block-id")
  table.insert(argv, tostring(params.block_id or ""))
  if params.server and params.server ~= "" then
    table.insert(argv, "--server")
    table.insert(argv, tostring(params.server))
  end
  if params.session_id and params.session_id ~= "" then
    table.insert(argv, "--session-id")
    table.insert(argv, tostring(params.session_id))
  end
  table.insert(argv, "--client-id")
  table.insert(argv, tostring(params.client_id or ""))
  table.insert(argv, "--delay-ms")
  table.insert(argv, tostring(params.delay_ms or 0))
  table.insert(argv, "--rex-bin")
  table.insert(argv, util.resolve_rex_bin(cfg))
  local h, err = rex.exec.start(argv, { detach = true })
  if not h then
    log_error(cfg, "spawn_remote_router failed: " .. tostring(err))
  end
end

-- Check whether the focused block runs a supported agent CLI and whether it lives
-- locally or on a remote Rex server (`ctx.server` is set when Rex.app proxies a
-- home-server action for a remote pane). Non-agent panes return immediately with
-- zero subprocesses.
local function dispatch_trigger(ctx, cfg, delay_ms)
  if not ctx.block_id or ctx.block_id == "" then
    log_error(
      cfg,
      "dispatch_trigger: missing ctx.block_id (session="
        .. tostring(ctx.session_id)
        .. ", server="
        .. tostring(ctx.server)
        .. ")"
    )
    return
  end

  local is_remote = (type(ctx.server) == "string" and ctx.server ~= "")

  if ctx.session_id and ctx.session_id ~= "" then
    local proc = rex.call("com.superlogical.terminal.process", {
      session_id = ctx.session_id,
      block_id = ctx.block_id,
      args = {},
    })
    if proc then
      if not detect.from_process(proc, cfg.agents) then
        return
      end
      if is_remote then
        spawn_remote_router(cfg, {
          server = ctx.server,
          session_id = ctx.session_id,
          block_id = ctx.block_id,
          client_id = ctx.client_id or "",
          delay_ms = delay_ms,
        })
      else
        spawn_local_runner(cfg, {
          session_id = ctx.session_id,
          block_id = ctx.block_id,
          client_id = ctx.client_id or "",
          delay_ms = delay_ms,
        })
      end
      return
    end
  end

  -- Block is not on the local server (or process probe failed); route to the owning remote Rex host.
  spawn_remote_router(cfg, {
    server = is_remote and ctx.server or "",
    session_id = ctx.session_id or "",
    block_id = ctx.block_id,
    client_id = ctx.client_id or "",
    delay_ms = delay_ms,
  })
end

function M.setup(opts)
  local cfg = config.load(opts)

  -- Bound to Cmd+C by default:
  --   * Always copies selection to clipboard via `pane.copy`.
  --   * Outside agent panes, returns immediately with zero subprocesses (local)
  --     and never sends clipboard text to non-agent remote panes.
  --   * Inside Claude Code, Codex, or agy, opens the floating fork prompt pane.
  rex.action{
    name = "agent_fork_copy",
    title = "Agent Fork: Copy (or Fork in Agent Panes)",
    run = function(ctx)
      rex.client.queue("pane.copy")
      local live_cfg = config.load(opts)
      dispatch_trigger(ctx, live_cfg, live_cfg.copy_delay_ms or 120)
    end,
  }

  -- Manual trigger (default Alt+Shift+F): opens the fork prompt from
  -- the current clipboard without modifying clipboard selection.
  rex.action{
    name = "agent_fork",
    title = "Agent Fork: Open Fork Prompt",
    run = function(ctx)
      local live_cfg = config.load(opts)
      dispatch_trigger(ctx, live_cfg, 0)
    end,
  }

  -- Privacy probe called by remote `rex-agent-fork route` BEFORE sending clipboard text.
  rex.action{
    name = "agent_fork_check",
    title = "Agent Fork: Check Whether Pane Runs an Agent CLI",
    run = function(ctx, args)
      args = args or {}
      local live_cfg = config.load(opts)
      local session_id = args.session_id or ctx.session_id or ""
      local block_id = args.block_id or ctx.block_id or ""
      if session_id == "" or block_id == "" then
        return { is_agent = false }
      end
      local info = fork.inspect_agent(session_id, block_id, live_cfg)
      return {
        is_agent = (info ~= nil),
        agent = info and info.agent or nil,
      }
    end,
  }

  -- Remote entrypoint called by `rex-agent-fork route` via stdin (`--args -`)
  -- once `agent_fork_check` confirms the target pane runs a supported agent CLI.
  rex.action{
    name = "agent_fork_text",
    title = "Agent Fork: Open Fork Prompt with Text",
    run = function(ctx, args)
      args = args or {}
      local live_cfg = config.load(opts)
      local session_id = args.session_id or ctx.session_id or ""
      local block_id = args.block_id or ctx.block_id or ""
      local text = args.text or ""
      if session_id == "" or block_id == "" then
        return { ok = false, err = "session_id and block_id are required" }
      end

      -- Verify agent pane BEFORE writing any clipboard text to disk or spawning runner.
      local info = fork.inspect_agent(session_id, block_id, live_cfg)
      if not info then
        return { ok = false, err = "not_an_agent_pane" }
      end

      local text_file = nil
      if type(text) == "string" and text ~= "" then
        text_file = write_temp_text(live_cfg.state_dir, text)
      end

      spawn_local_runner(live_cfg, {
        session_id = session_id,
        block_id = block_id,
        client_id = args.client_id or ctx.client_id or "",
        text_file = text_file or "",
        delay_ms = 0,
      })
      return { ok = true }
    end,
  }

  -- Home-server native UI picker (`rex.ui.pick`) called by `rex-agent-fork route`.
  -- Running the picker on the home server guarantees Rex.app renders it even
  -- when targeting a remote host, and keeps clipboard text off the wire on Esc.
  rex.action{
    name = "agent_fork_pick",
    title = "Agent Fork: Show Native Picker",
    run = function(_ctx, args)
      args = args or {}
      local live_cfg = config.load(opts)
      if (live_cfg.prompt_ui or "picker") ~= "picker" then
        return { action = "fallback_float" }
      end
      if not (rex and rex.ui and type(rex.ui.pick) == "function") then
        return { action = "fallback_float", err = "picker_unavailable" }
      end
      local adapter = adapters.get(args.agent) or { name = args.agent_name or "Agent" }
      local spec, meta = fork.build_picker_spec(adapter, args.text or "", live_cfg)
      local ok_pick, picked, pick_err = pcall(rex.ui.pick, spec)
      if not ok_pick then
        log_error(live_cfg, "agent_fork_pick threw: " .. tostring(picked))
        return { action = "error", err = tostring(picked) }
      end
      if picked == nil then
        if pick_err == nil or pick_err == "cancelled" or pick_err == "timeout" then
          return { action = "copy_only" }
        end
        log_error(live_cfg, "agent_fork_pick returned err: " .. tostring(pick_err))
        return { action = "error", err = tostring(pick_err) }
      end
      local choice = fork.resolve_picker_choice(picked, meta, live_cfg)
      if not choice then
        return { action = "copy_only" }
      end
      return {
        action = "fork",
        split_dir = choice.split_dir,
        instruction = choice.instruction or "",
      }
    end,
  }

  -- Remote direct-fork entrypoint called by `rex-agent-fork route` after the
  -- user confirms in the home server's native `rex.ui.pick` modal.
  rex.action{
    name = "agent_fork_execute",
    title = "Agent Fork: Fork Pane Directly",
    run = function(ctx, args)
      args = args or {}
      local live_cfg = config.load(opts)
      local session_id = args.session_id or ctx.session_id or ""
      local block_id = args.block_id or ctx.block_id or ""
      if session_id == "" or block_id == "" then
        return { ok = false, err = "session_id and block_id are required" }
      end

      local info = fork.inspect_agent(session_id, block_id, live_cfg)
      if not info then
        return { ok = false, err = "not_an_agent_pane" }
      end

      local payload_file, perr = write_temp_json(live_cfg.state_dir, {
        text = type(args.text) == "string" and args.text or "",
        split_dir = type(args.split_dir) == "string" and args.split_dir or "",
        instruction = type(args.instruction) == "string" and args.instruction or "",
      })
      if not payload_file then
        return { ok = false, err = "failed to write payload: " .. tostring(perr) }
      end

      spawn_local_runner(live_cfg, {
        mode = "execute",
        session_id = session_id,
        block_id = block_id,
        payload_file = payload_file,
        delay_ms = 0,
      })
      return { ok = true }
    end,
  }

  if type(cfg.copy_keys) == "table" then
    for _, key in ipairs(cfg.copy_keys) do
      if type(key) == "string" and key ~= "" then
        rex.bind(key, "agent_fork_copy")
      end
    end
  elseif type(cfg.copy_keys) == "string" and cfg.copy_keys ~= "" then
    rex.bind(cfg.copy_keys, "agent_fork_copy")
  end

  if cfg.hotkey and type(cfg.hotkey) == "string" and cfg.hotkey ~= "" then
    rex.bind(cfg.hotkey, "agent_fork")
  end

  return cfg
end

return M
