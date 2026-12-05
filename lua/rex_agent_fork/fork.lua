-- Core agent inspection, floating prompt pane, and Rex split+launch orchestration.

local adapters = require("rex_agent_fork.adapters")
local detect = require("rex_agent_fork.detect")
local util = require("rex_agent_fork.util")

local M = {}

local TERMINAL = "com.superlogical.terminal"

local function ensure_attached(session_id)
  if session_id and session_id ~= "" then
    pcall(rex.call, "session.attach", { session_id = session_id })
  end
end

function M.inspect_agent(session_id, block_id, cfg, preloaded_proc)
  local proc = preloaded_proc
  local err = nil
  if not proc then
    ensure_attached(session_id)
    proc, err = rex.call(TERMINAL .. ".process", {
      session_id = session_id,
      block_id = block_id,
      args = {},
    })
  end
  if not proc then
    return nil, "terminal.process failed: " .. tostring(err)
  end

  local info = detect.from_process(proc, cfg.agents)
  if not info then
    return nil, nil
  end

  if not info.cwd or info.cwd == "" then
    local pwd_res = rex.call(TERMINAL .. ".pwd", {
      session_id = session_id,
      block_id = block_id,
      args = {},
    })
    if pwd_res and pwd_res.pwd then
      info.cwd = detect.normalize_pwd(pwd_res.pwd)
    end
  end

  -- 1. Live PID FD inspection (always reflects the active session, even after /resume or /fork).
  local live_sid = detect.resolve_live_session_id(info.agent, info.pid)
  if live_sid and live_sid ~= "" then
    info.session_id = live_sid
  end

  -- 2. Merge with SessionStart hook metadata for this block + agent.
  local tracked = detect.read_block_session(cfg.state_dir, block_id, info.agent)
  if tracked then
    if not info.session_id or info.session_id == "" then
      info.session_id = tracked.session_id
    end
    info.transcript_path = tracked.transcript_path
    if (not info.cwd or info.cwd == "") and tracked.cwd then
      info.cwd = tracked.cwd
    end
  end

  return info
end

local function read_screen_text(session_id, block_id)
  local res = rex.call(TERMINAL .. ".format", {
    session_id = session_id,
    block_id = block_id,
    args = { format = "text" },
  })
  if res then
    if type(res.content) == "string" then
      return res.content
    end
    if type(res.text) == "string" then
      return res.text
    end
  end
  return ""
end

local function wait_for_screen_nonempty(session_id, block_id, max_s, min_s)
  local deadline = os.time() + math.ceil(max_s or 0)
  if min_s and min_s > 0 and rex.sleep then
    rex.sleep(min_s)
  end
  while os.time() <= deadline do
    local txt = read_screen_text(session_id, block_id)
    if adapters.trim(txt) ~= "" then
      if rex.sleep then
        rex.sleep(0.15)
      end
      return txt
    end
    if rex.sleep then
      rex.sleep(0.05)
    end
  end
  return nil
end

local function count_occurrences(haystack, needle)
  local count = 0
  local start = 1
  while true do
    local s, e = haystack:find(needle, start, true)
    if not s then
      break
    end
    count = count + 1
    start = e + 1
  end
  return count
end

local function wait_for_screen_pattern(session_id, block_id, baseline, patterns, timeout_s)
  local base_lower = (baseline or ""):lower()
  local base_counts = {}
  for _, pat in ipairs(patterns or {}) do
    local lp = pat:lower()
    base_counts[lp] = count_occurrences(base_lower, lp)
  end

  local deadline = os.time() + math.ceil(timeout_s or 2)
  while os.time() <= deadline do
    if rex.sleep then
      rex.sleep(0.05)
    end
    local txt = read_screen_text(session_id, block_id)
    if txt ~= baseline then
      local lower = txt:lower()
      for _, pat in ipairs(patterns or {}) do
        local lp = pat:lower()
        if count_occurrences(lower, lp) > (base_counts[lp] or 0) then
          if rex.sleep then
            rex.sleep(0.08)
          end
          return true
        end
      end
    end
  end
  return false
end

function M.split_and_launch(opts)
  ensure_attached(opts.session_id)
  local split_dir = opts.split_dir or "right"
  local direction = (split_dir == "down") and "vertical" or "horizontal"

  local shell_options = {
    interactive = false,
    command = opts.launch.command,
    exit = {
      on_completion = opts.cfg.exit_on_completion ~= false,
    },
  }
  if opts.cwd and opts.cwd ~= "" then
    shell_options.cwd = opts.cwd
  end

  local res, err = rex.call("session.new_split", {
    session_id = opts.session_id,
    anchor_id = opts.block_id,
    direction = direction,
    side = "after",
    ratio = opts.cfg.split_ratio or 0.5,
    focus = true,
    layout = {
      block = {
        flavor = TERMINAL .. ".shell",
        label = opts.launch.label or (opts.agent .. " (fork)"),
        options = shell_options,
      },
    },
  })
  if not res then
    return nil, "session.new_split failed: " .. tostring(err)
  end

  local new_block_id = res.block_ids and res.block_ids[1]

  -- Optional post-launch terminal writes (used by agy native `/fork`).
  if new_block_id and type(opts.launch.post_launch) == "table" then
    local pl = opts.launch.post_launch
    if pl.wait_for_ready_s then
      local ready = wait_for_screen_nonempty(opts.session_id, new_block_id, pl.wait_for_ready_s, pl.min_delay_s)
      if not ready then
        -- Never type `/fork` or paste a prompt if the TUI never became ready.
        return new_block_id, "tui_not_ready"
      end
    end
    for _, step in ipairs(pl.writes or {}) do
      local baseline = step.wait_for_patterns and read_screen_text(opts.session_id, new_block_id) or ""
      if type(step.data) == "string" and step.data ~= "" then
        rex.call(TERMINAL .. ".write", {
          session_id = opts.session_id,
          block_id = new_block_id,
          args = { data = step.data },
        })
      end
      if step.wait_for_patterns then
        local matched = wait_for_screen_pattern(
          opts.session_id,
          new_block_id,
          baseline,
          step.wait_for_patterns,
          step.wait_timeout_s
        )
        if not matched and step.abort_on_timeout then
          -- Never paste into an unconfirmed fork (would mutate the parent session).
          return new_block_id, "fork_unconfirmed"
        end
      elseif step.delay_after_s and step.delay_after_s > 0 and rex.sleep then
        rex.sleep(step.delay_after_s)
      end
    end
  end

  return new_block_id
end

function M.execute_fork(session_id, block_id, text, cfg, opts)
  opts = opts or {}
  local info = opts.info
  local err
  if not info then
    info, err = M.inspect_agent(session_id, block_id, cfg)
  end
  if not info then
    return nil, err or "focused pane is not running a supported agent CLI"
  end

  local adapter = adapters.get(info.agent)
  if not adapter then
    return nil, "no adapter registered for agent: " .. tostring(info.agent)
  end

  local excerpt, truncated = util.truncate_utf8(text or "", cfg.max_selection_bytes or 32768)
  if truncated then
    excerpt = excerpt .. "\n... [truncated]"
  end

  local launch = adapter.build_launch({
    agent = info.agent,
    binary = info.binary,
    cwd = info.cwd,
    session_id = info.session_id,
    transcript_path = info.transcript_path,
    excerpt = excerpt,
    instruction = opts.instruction,
    config = cfg,
    format_prompt = adapters.format_prompt,
  })

  return M.split_and_launch({
    session_id = session_id,
    block_id = block_id,
    agent = info.agent,
    cwd = info.cwd,
    split_dir = opts.split_dir or cfg.default_split or "right",
    launch = launch,
    cfg = cfg,
  })
end

-- Atomic directory lock (`mkdir` is atomic on POSIX) preventing stacked floating panes.
local function acquire_lock(state_dir, max_age_s)
  util.ensure_dir_0700(state_dir)
  local lock_dir = state_dir .. "/float.lock.d"
  local ts_file = lock_dir .. "/ts"

  local r = rex.exec({ "mkdir", "-m", "700", lock_dir })
  if r and r.ok then
    local f = io.open(ts_file, "w")
    if f then
      f:write(tostring(os.time()))
      f:close()
    end
    return lock_dir
  end

  -- Check whether an existing lock is stale (process crashed).
  local f = io.open(ts_file, "r")
  local ts = f and tonumber(f:read("*a")) or 0
  if f then
    f:close()
  end
  if ts > 0 and (os.time() - ts) > (max_age_s or 90) then
    rex.exec({ "rm", "-rf", lock_dir })
    local r2 = rex.exec({ "mkdir", "-m", "700", lock_dir })
    if r2 and r2.ok then
      local f2 = io.open(ts_file, "w")
      if f2 then
        f2:write(tostring(os.time()))
        f2:close()
      end
      return lock_dir
    end
  end
  return nil
end

local function release_lock(lock_dir)
  if lock_dir and rex and rex.exec then
    rex.exec({ "rm", "-rf", lock_dir })
  end
end

local float_seq = 0

local function picker_preview(text, max_bytes)
  local s = adapters.trim((text or ""):gsub("%s+", " "))
  if s == "" then
    return ""
  end
  local cut, truncated = util.truncate_utf8(s, max_bytes or 44)
  if truncated then
    return cut .. "…"
  end
  return cut
end

function M.build_picker_spec(adapter, text, cfg)
  local default_split = (cfg and cfg.default_split == "down") and "down" or "right"
  local items = {}
  local preset_map = {}

  local right_item = {
    id = "__fork_right__",
    title = "Fork right",
    subtitle = "Split right with excerpt",
  }
  local down_item = {
    id = "__fork_down__",
    title = "Fork down",
    subtitle = "Split down with excerpt",
  }
  if default_split == "down" then
    table.insert(items, down_item)
    table.insert(items, right_item)
  else
    table.insert(items, right_item)
    table.insert(items, down_item)
  end

  if cfg and type(cfg.presets) == "table" then
    for i, preset in ipairs(cfg.presets) do
      if type(preset) == "string" then
        local trimmed = adapters.trim(preset)
        if trimmed ~= "" then
          local id = "preset:" .. tostring(i)
          preset_map[id] = trimmed
          table.insert(items, {
            id = id,
            title = trimmed,
            subtitle = "Fork " .. default_split .. " with this prompt",
          })
        end
      end
    end
  end

  local prev = picker_preview(text, 44)
  local placeholder
  if prev ~= "" then
    placeholder = "“" .. prev .. "” — pick or type a prompt"
  else
    placeholder = "Pick an action or type a prompt (Esc cancels)"
  end

  return {
    title = "Fork " .. (adapter and adapter.name or "Agent"),
    placeholder = placeholder,
    items = items,
    allow_other = true,
  }, {
    default_split = default_split,
    presets = preset_map,
  }
end

function M.resolve_picker_choice(picked, meta, cfg)
  if picked == nil then
    return nil
  end
  local default_split = (meta and meta.default_split) or (cfg and cfg.default_split) or "right"
  if type(picked) == "table" then
    local custom = adapters.trim(tostring(picked.text or ""))
    return {
      split_dir = default_split,
      instruction = (custom ~= "" and custom or nil),
    }
  end
  if picked == "__fork_right__" then
    return { split_dir = "right", instruction = nil }
  end
  if picked == "__fork_down__" then
    return { split_dir = "down", instruction = nil }
  end
  if meta and meta.presets and meta.presets[picked] then
    return { split_dir = default_split, instruction = meta.presets[picked] }
  end
  if type(picked) == "string" then
    local custom = adapters.trim(picked)
    return {
      split_dir = default_split,
      instruction = (custom ~= "" and custom or nil),
    }
  end
  return nil
end

-- Native Rex command-palette prompt (`rex.ui.pick`, rex-annotate style).
function M.prompt_via_picker(session_id, block_id, info, adapter, text, cfg)
  if not (rex and rex.ui and type(rex.ui.pick) == "function") then
    return nil, "picker_unavailable"
  end

  local timeout = tonumber(cfg.prompt_timeout) or 60
  local lock_dir = acquire_lock(cfg.state_dir, timeout + 20)
  if not lock_dir then
    return nil, "already_open"
  end

  local ok_run, ret_block, ret_err = pcall(function()
    local spec, meta = M.build_picker_spec(adapter, text, cfg)
    local ok_pick, picked, pick_err = pcall(rex.ui.pick, spec)
    if not ok_pick then
      return nil, "picker_error: " .. tostring(picked)
    end
    if picked == nil and pick_err ~= nil then
      return nil, "picker_error: " .. tostring(pick_err)
    end
    local choice = M.resolve_picker_choice(picked, meta, cfg)
    if not choice then
      return nil, "copy_only"
    end
    return M.execute_fork(session_id, block_id, text or "", cfg, {
      info = info,
      split_dir = choice.split_dir,
      instruction = choice.instruction,
    })
  end)

  release_lock(lock_dir)

  if not ok_run then
    return nil, tostring(ret_block)
  end
  return ret_block, ret_err
end

-- Open a centered floating Rex pane (`session.new_layer`) with excerpt preview
-- and a multi-line prompt editor.
function M.prompt_via_float(session_id, block_id, info, adapter, text, cfg, opts)
  opts = opts or {}
  local cli_bin = util.resolve_cli_bin(cfg)
  if not cli_bin then
    return nil, "cli_bin_missing"
  end

  local timeout = tonumber(cfg.prompt_timeout) or 60
  local lock_dir = acquire_lock(cfg.state_dir, timeout + 20)
  if not lock_dir then
    return nil, "already_open"
  end

  local ok_run, ret_block, ret_err = pcall(function()
    float_seq = float_seq + 1
    local tmp_dir = cfg.state_dir .. "/tmp"
    util.ensure_dir_0700(tmp_dir)
    local nonce = tostring(os.time()) .. "-" .. tostring(float_seq)
    local req_path = tmp_dir .. "/req-" .. nonce .. ".json"
    local res_path = tmp_dir .. "/res-" .. nonce .. ".json"
    local ready_path = tmp_dir .. "/ready-" .. nonce

    local use_client_paste = (not text or text == "")
      and opts.paste_from_client_id
      and opts.paste_from_client_id ~= ""

    local ok_w, werr = util.write_json_file(req_path, {
      agent = info.agent,
      agent_name = adapter.name,
      session_id = info.session_id,
      excerpt = text or "",
      default_split = cfg.default_split or "right",
    })
    if not ok_w then
      return nil, "failed to write prompt request: " .. tostring(werr)
    end

    local cmd = {}
    if cfg.python_bin and util.file_exists(cfg.python_bin) then
      table.insert(cmd, cfg.python_bin)
    end
    table.insert(cmd, cli_bin)
    table.insert(cmd, "prompt")
    table.insert(cmd, "--request")
    table.insert(cmd, req_path)
    table.insert(cmd, "--result")
    table.insert(cmd, res_path)
    if use_client_paste then
      table.insert(cmd, "--read-paste")
      table.insert(cmd, "--ready")
      table.insert(cmd, ready_path)
    end

    ensure_attached(session_id)
    local bounds = cfg.float_bounds or { 0.18, 0.22, 0.64, 0.46 }
    local layer_res, lerr = rex.call("session.new_layer", {
      session_id = session_id,
      bounds = bounds,
      focus = true,
      layout = {
        block = {
          flavor = TERMINAL .. ".shell",
          label = "Fork " .. adapter.name,
          options = {
            shell = "none",
            command = cmd,
            exit = {
              on_completion = true,
              quick_exit_threshold_ms = 0,
            },
          },
        },
      },
    })
    if not layer_res then
      os.remove(req_path)
      return nil, "session.new_layer failed: " .. tostring(lerr)
    end

    local layer_id = layer_res.layer_id
    local float_block_id = layer_res.block_ids and layer_res.block_ids[1]

    if use_client_paste and float_block_id then
      local ready_deadline = os.time() + 2
      while os.time() <= ready_deadline do
        if util.file_exists(ready_path) then
          break
        end
        if rex.sleep then
          rex.sleep(0.03)
        end
      end
      if rex.sleep then
        rex.sleep(0.06)
      end
      pcall(rex.call, "client.perform", {
        client_id = opts.paste_from_client_id,
        action = "pane.paste",
        session_id = session_id,
        block_id = float_block_id,
        timeout_ms = 3000,
      })
    end

    -- Wait with wall-clock deadline until the TUI writes its result or exits.
    local deadline = os.time() + math.ceil(timeout)
    while os.time() <= deadline do
      if util.file_exists(res_path) then
        if rex.sleep then
          rex.sleep(0.05)
        end
        break
      end
      if float_block_id then
        local proc_res = rex.call(TERMINAL .. ".process", {
          session_id = session_id,
          block_id = float_block_id,
          args = {},
        })
        if not proc_res or proc_res.last_exit ~= nil then
          break
        end
      end
      if rex.sleep then
        rex.sleep(0.05)
      end
    end

    if layer_id then
      pcall(rex.call, "session.close_layer", {
        session_id = session_id,
        layer_id = layer_id,
      })
    end

    local result = util.read_json_file(res_path)
    os.remove(req_path)
    os.remove(res_path)
    os.remove(ready_path)

    if not result or result.action ~= "fork" then
      pcall(rex.call, "session.focus_block", {
        session_id = session_id,
        block_id = block_id,
      })
      return nil, "copy_only"
    end

    local final_excerpt = (type(result.excerpt) == "string" and result.excerpt ~= "")
      and result.excerpt
      or (text or "")

    return M.execute_fork(session_id, block_id, final_excerpt, cfg, {
      info = info,
      split_dir = result.split_dir or cfg.default_split or "right",
      instruction = result.instruction,
    })
  end)

  release_lock(lock_dir)

  if not ok_run then
    return nil, tostring(ret_block)
  end
  return ret_block, ret_err
end

function M.prompt_and_fork(session_id, block_id, info, adapter, text, cfg, opts)
  local ui_mode = (cfg and cfg.prompt_ui) or "picker"
  if ui_mode == "picker" then
    local new_block, err = M.prompt_via_picker(session_id, block_id, info, adapter, text, cfg)
    if new_block ~= nil then
      return new_block, nil
    end
    if err == "copy_only" or err == "already_open" then
      return nil, err
    end
    if
      err == "picker_unavailable"
      or (type(err) == "string" and (err:find("not_supported", 1, true) or err:find("unsupported", 1, true)))
    then
      return M.prompt_via_float(session_id, block_id, info, adapter, text, cfg, opts)
    end
    return nil, err
  end
  return M.prompt_via_float(session_id, block_id, info, adapter, text, cfg, opts)
end

function M.resolve_app_client_id(explicit_id)
  if type(explicit_id) == "string" and explicit_id ~= "" then
    return explicit_id
  end
  local list = rex.call("client.list", {})
  if list and type(list.clients) == "table" then
    for _, c in ipairs(list.clients) do
      if c.info and c.info.kind == "app" and c.connection_state == "connected" then
        return c.client_id
      end
    end
  end
  return nil
end

return M
