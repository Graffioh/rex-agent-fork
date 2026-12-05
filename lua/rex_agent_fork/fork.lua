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

  if default_split == "down" then
    table.insert(items, "Fork down")
    table.insert(items, "Fork right")
  else
    table.insert(items, "Fork right")
    table.insert(items, "Fork down")
  end

  if cfg and type(cfg.presets) == "table" then
    for _, preset in ipairs(cfg.presets) do
      if type(preset) == "string" then
        local trimmed = adapters.trim(preset)
        if trimmed ~= "" then
          table.insert(items, trimmed)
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
  if picked == "Fork right" then
    return { split_dir = "right", instruction = nil }
  end
  if picked == "Fork down" then
    return { split_dir = "down", instruction = nil }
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

-- Show the native Rex command-palette modal via `rex do agent_fork_pick`.
-- (Rex only allows `rex.ui.pick` inside a `rex.action` run block, not a standalone
-- `rex do` script, so `runner.lua` invokes the server's `agent_fork_pick` action.)
function M.prompt_via_picker_action(session_id, block_id, info, text, cfg)
  local rex_bin = util.resolve_rex_bin(cfg)
  local payload = rex.json.encode({
    agent = info and info.agent or "",
    text = text or "",
  })
  local timeout_s = (tonumber(cfg and cfg.prompt_timeout) or 300) + 15
  local r = rex.exec({ rex_bin, "do", "agent_fork_pick", "--args", "-", "--json" }, {
    stdin = payload,
    timeout = timeout_s,
  })
  if not r or not r.ok or type(r.stdout) ~= "string" or r.stdout == "" then
    local detail = r and ((r.stderr and r.stderr ~= "" and r.stderr) or r.stdout) or "exec failed"
    return nil, "agent_fork_pick failed: " .. adapters.trim(tostring(detail))
  end

  local ok_dec, res = pcall(rex.json.decode, r.stdout)
  if not ok_dec or type(res) ~= "table" then
    return nil, "agent_fork_pick returned invalid json"
  end

  if res.action == "copy_only" then
    return nil, "copy_only"
  end
  if res.action ~= "fork" then
    return nil, tostring(res.err or res.action or "picker_failed")
  end

  local instruction = (type(res.instruction) == "string" and res.instruction ~= "") and res.instruction or nil
  local split_dir = (type(res.split_dir) == "string" and res.split_dir ~= "")
      and res.split_dir
    or (cfg and cfg.default_split)
    or "right"

  return M.execute_fork(session_id, block_id, text or "", cfg, {
    info = info,
    split_dir = split_dir,
    instruction = instruction,
  })
end

return M
