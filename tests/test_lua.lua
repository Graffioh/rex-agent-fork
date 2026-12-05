-- Hermetic pure-Lua test suite executed directly inside Rex's Lua 5.1 runtime:
--   REX_AGENT_FORK_CONFIG=/nonexistent rex do tests/test_lua.lua --json

local function script_dir()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then
    src = src:sub(2)
  end
  return src:match("^(.*)[/\\][^/\\]+$") or "."
end

local repo_root = script_dir():gsub("[/\\]tests$", "")
package.path = repo_root .. "/lua/?.lua;" .. repo_root .. "/lua/?/init.lua;" .. package.path

local adapters = require("rex_agent_fork.adapters")
local config = require("rex_agent_fork.config")
local detect = require("rex_agent_fork.detect")
local fork_mod = require("rex_agent_fork.fork")
local util = require("rex_agent_fork.util")

local passed = 0
local function check(cond, msg)
  if not cond then
    error("ASSERT FAILED: " .. tostring(msg), 2)
  end
  passed = passed + 1
end

local function has_arg(argv, expected)
  for _, v in ipairs(argv or {}) do
    if v == expected then
      return true
    end
  end
  return false
end

-- 1. Agent detection: foreground agy
local info = detect.from_process({
  foreground = {
    name = "agy",
    argv0 = "agy",
    invoked_path = "/home/dev/.local/bin/agy",
    path = "/home/dev/.local/bin/agy",
    cwd = "/work/project",
    pid = 123,
  },
  child = { name = "bash", cwd = "/work/project", pid = 100 },
})
check(info ~= nil and info.agent == "agy", "should detect foreground agy")
check(info.binary == "/home/dev/.local/bin/agy", "should keep invoked_path")
check(info.cwd == "/work/project", "should read foreground cwd")

-- 2. Agent detection: claude in ancestors while running a child tool call
local mid_tool = detect.from_process({
  foreground = { name = "pytest", cwd = "/work/project", pid = 500 },
  ancestors = {
    {
      name = "node",
      script = "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js",
      cwd = "/work/project",
      pid = 400,
    },
    { name = "zsh", cwd = "/work/project", pid = 300 },
  },
  child = { name = "zsh", cwd = "/work/project", pid = 300 },
})
check(mid_tool ~= nil and mid_tool.agent == "claude", "should detect claude in ancestors via script")
check(mid_tool.binary == "claude", "node script should launch via claude binary name")

-- 3. Agent detection: non-agent panes and similarly named repos must NOT false-match
local plain = detect.from_process({
  foreground = { name = "nvim", cwd = "/work/project", pid = 700 },
  child = { name = "zsh", cwd = "/work/project", pid = 600 },
})
check(plain == nil, "should ignore nvim")

local false_pos = detect.from_process({
  foreground = {
    name = "node",
    script = "/work/claude-code-router/index.js",
    cwd = "/work/claude-code-router",
    pid = 701,
  },
})
check(false_pos == nil, "should not false-match claude-code-router")

-- 4. OSC 7 pwd normalization
check(detect.normalize_pwd("file://myhost/home/dev/my%20repo") == "/home/dev/my repo", "normalize OSC 7")

-- 5. Sanitization strips ESC/bracketed-paste breakouts and NUL while keeping newlines/tabs
local sanitized = adapters.format_prompt("ok\27[201~evil\0text", "- bullet instruction\n\tindented")
check(sanitized:find("\27", 1, true) == nil, "format_prompt strips ESC")
check(sanitized:find("\0", 1, true) == nil, "format_prompt strips NUL")
check(sanitized:find("- bullet instruction\n\tindented", 1, true) ~= nil, "format_prompt keeps newlines and tabs")

-- 6. Adapters build native fork commands with `--` option terminator
local claude_launch = adapters.get("claude").build_launch({
  agent = "claude",
  binary = "claude",
  session_id = "sess-abc",
  excerpt = "panic: nil pointer",
  instruction = "- investigate root cause",
  format_prompt = adapters.format_prompt,
})
check(claude_launch.command[1] == "claude", "claude bin")
check(claude_launch.command[2] == "--resume" and claude_launch.command[3] == "sess-abc", "claude --resume")
check(claude_launch.command[4] == "--fork-session" and claude_launch.command[5] == "--", "claude --fork-session --")
check(claude_launch.command[6]:find("- investigate root cause", 1, true) ~= nil, "claude prompt")

local codex_fallback = adapters.get("codex").build_launch({
  agent = "codex",
  binary = "/home/dev/.local/bin/codex",
  session_id = nil,
  excerpt = "test failure",
  format_prompt = adapters.format_prompt,
})
check(
  codex_fallback.command[2] == "fork"
    and codex_fallback.command[3] == "--last"
    and codex_fallback.command[4] == "--",
  "codex fallback uses --last --"
)

local agy_default = adapters.get("agy").build_launch({
  agent = "agy",
  binary = "agy",
  session_id = "conv-123",
  excerpt = "check rex api",
  format_prompt = adapters.format_prompt,
})
check(agy_default.command[2] == "--resume" and agy_default.command[3] == "conv-123", "agy default uses --resume")
check(agy_default.post_launch and agy_default.post_launch.writes[1].data == "/fork\r", "agy default writes /fork")
check(agy_default.post_launch.writes[1].abort_on_timeout == true, "agy aborts paste if /fork unconfirmed")
check(agy_default.post_launch.writes[2].data:find("\27[200~", 1, true) == 1, "agy prompt uses bracketed paste")

-- 7. UTF-8 truncation never leaves a dangling lead byte
local trunc, did_cut = util.truncate_utf8("a\195\169", 2)
check(did_cut == true and trunc == "a", "truncate_utf8 drops incomplete multi-byte char")
local full, did_cut2 = util.truncate_utf8("a\195\169", 3)
check(did_cut2 == false and full == "a\195\169", "truncate_utf8 keeps intact string")

-- 8. Live session ID extraction from open FDs
check(
  detect.session_id_from_paths("agy", {
    "/home/dev/.gemini/antigravity-cli/conversations/11111111-2222-3333-4444-555555555555.db",
    "/home/dev/.gemini/antigravity-cli/presence/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.lock",
  }) == "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
  "agy prefers presence lock over db"
)
check(
  detect.session_id_from_paths("claude", {
    "/home/dev/.claude/projects/-work-repo/99999999-aaaa-bbbb-cccc-dddddddddddd.jsonl",
  }) == "99999999-aaaa-bbbb-cccc-dddddddddddd",
  "claude extracts project jsonl session id"
)

-- 9. Config deep_merge replaces arrays and empty tables instead of keeping defaults
local cfg_empty = config.load({ copy_keys = {} })
check(type(cfg_empty.copy_keys) == "table" and #cfg_empty.copy_keys == 0, "copy_keys = {} clears default cmd+c")
local cfg_custom = config.load({ copy_keys = { "ctrl+shift+c" } })
check(#cfg_custom.copy_keys == 1 and cfg_custom.copy_keys[1] == "ctrl+shift+c", "copy_keys array replaces default")

-- 10. Remote vs local trigger routing (100% pure Lua via runner.lua)
local orig_rex = _G.rex
local registered_actions = {}
local spawned_argvs = {}
local queued_client = {}
local mock_proc = nil

_G.rex = {
  action = function(spec)
    registered_actions[spec.name] = spec
  end,
  bind = function() end,
  client = {
    queue = function(act)
      table.insert(queued_client, act)
    end,
  },
  call = function(method)
    if method == "com.superlogical.terminal.process" then
      return mock_proc
    end
    return nil
  end,
  exec = {
    start = function(argv)
      table.insert(spawned_argvs, argv)
      return true
    end,
  },
}

local init_mod = require("rex_agent_fork")
init_mod.setup({})

-- 10a. Remote agent pane (`ctx.server` set): spawns `runner.lua mode=remote server=remote-box`
mock_proc = { foreground = { name = "agy", invoked_path = "/usr/bin/agy", cwd = "/work", pid = 42 } }
registered_actions.agent_fork_copy.run({
  server = "remote-box",
  session_id = "session:remote-1",
  block_id = "block:remote-1",
})
check(queued_client[#queued_client] == "pane.copy", "agent_fork_copy queues pane.copy")
check(#spawned_argvs == 1, "remote agent pane spawns 1 runner subprocess")
check(has_arg(spawned_argvs[1], "mode=remote"), "remote agent pane uses mode=remote")
check(has_arg(spawned_argvs[1], "server=remote-box"), "remote agent pane passes server=remote-box")
check(has_arg(spawned_argvs[1], "session_id=session:remote-1"), "remote agent pane passes session_id")
check(has_arg(spawned_argvs[1], "agent=agy"), "remote agent pane passes detected agent")

-- 10b. Remote non-agent pane (`ctx.server` set, plain shell): zero subprocesses
spawned_argvs = {}
mock_proc = { foreground = { name = "zsh", cwd = "/work", pid = 43 } }
registered_actions.agent_fork_copy.run({
  server = "remote-box",
  session_id = "session:remote-1",
  block_id = "block:remote-2",
})
check(#spawned_argvs == 0, "remote non-agent pane spawns zero subprocesses")

-- 10c. Local agent pane (`ctx.server` nil): invokes `runner.lua mode=prompt`
spawned_argvs = {}
mock_proc = { foreground = { name = "claude", invoked_path = "/usr/bin/claude", cwd = "/work", pid = 44 } }
registered_actions.agent_fork_copy.run({
  session_id = "session:local-1",
  block_id = "block:local-1",
})
check(#spawned_argvs == 1, "local agent pane spawns 1 local runner subprocess")
check(has_arg(spawned_argvs[1], "mode=prompt"), "local agent pane uses mode=prompt")

_G.rex = orig_rex

-- 11. Native Rex picker (`rex.ui.pick` / `rex.ui.input`) spec and choice resolution
local cfg_picker = config.load({})
check(type(cfg_picker.presets) == "table" and #cfg_picker.presets == 2, "default presets has 2 items")

local spec, meta = fork_mod.build_picker_spec(
  { name = "Claude Code" },
  "Error:   connection\nrefused on port 8080",
  cfg_picker
)
check(spec.title == "Fork Claude Code", "picker title uses adapter name")
check(spec.allow_other == true, "picker enables custom typed prompts")
check(spec.placeholder:find("Error: connection refused", 1, true) ~= nil, "picker placeholder previews excerpt")
check(spec.items[1] == "Explain this", "first item is Explain this")
check(spec.items[2] == "Review this", "second item is Review this")
check(#spec.items == 2, "only presets in picker items")

check(fork_mod.resolve_picker_choice(nil, meta, cfg_picker) == nil, "Esc returns nil (copy_only)")
local c_preset = fork_mod.resolve_picker_choice("Explain this", meta, cfg_picker)
check(c_preset.split_dir == "right" and c_preset.instruction == "Explain this", "preset resolves instruction")
local c_custom = fork_mod.resolve_picker_choice({ text = "  check race condition  " }, meta, cfg_picker)
check(c_custom.split_dir == "right" and c_custom.instruction == "check race condition", "custom typed prompt trimmed")
local c_empty = fork_mod.resolve_picker_choice("", meta, cfg_picker)
check(c_empty.split_dir == "right" and c_empty.instruction == nil, "empty input forks with excerpt only")

local cfg_down = config.load({ default_split = "down", presets = {} })
local spec_down, meta_down = fork_mod.build_picker_spec({ name = "agy" }, "hi", cfg_down)
check(#spec_down.items == 0 and meta_down.default_split == "down", "presets={} clears items and keeps default_split=down")

-- 12. Home-server `agent_fork_pick` handles cancelled, busy, unsupported, fork, and empty-presets input
local orig_rex2 = _G.rex
local pick_actions = {}
local pick_return_val, pick_return_err = nil, nil
local input_called = false
_G.rex = {
  action = function(s)
    pick_actions[s.name] = s
  end,
  bind = function() end,
  ui = {
    pick = function()
      return pick_return_val, pick_return_err
    end,
    input = function()
      input_called = true
      return "custom input", nil
    end,
  },
}
init_mod.setup({})

pick_return_val, pick_return_err = nil, "unsupported"
local r_unsup = pick_actions.agent_fork_pick.run({}, { agent = "agy", text = "hi" })
check(r_unsup.action == "error", "nil + unsupported returns error")

pick_return_val, pick_return_err = nil, "cancelled"
local r_esc = pick_actions.agent_fork_pick.run({}, { agent = "agy", text = "hi" })
check(r_esc.action == "copy_only", "nil + cancelled means user cancelled with Esc")

pick_return_val, pick_return_err = nil, "busy"
local r_busy = pick_actions.agent_fork_pick.run({}, { agent = "agy", text = "hi" })
check(r_busy.action == "copy_only", "nil + busy exits quietly")

pick_return_val, pick_return_err = { text = "explain this" }, nil
local r_fork = pick_actions.agent_fork_pick.run({}, { agent = "agy", text = "hi" })
check(r_fork.action == "fork" and r_fork.split_dir == "right" and r_fork.instruction == "explain this", "custom prompt returns fork payload")

init_mod.setup({ presets = {} })
local r_input = pick_actions.agent_fork_pick.run({}, { agent = "agy", text = "hi" })
check(input_called and r_input.action == "fork" and r_input.instruction == "custom input", "empty presets uses rex.ui.input")

_G.rex = orig_rex2

-- 13. Pure-Lua hook.lua end-to-end test in an isolated temp dir
local rex_bin = util.resolve_rex_bin({})
local tmp_root = "/tmp/rex-agent-fork-test-" .. tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))
rex.exec({ "mkdir", "-p", tmp_root .. "/state", tmp_root .. "/home/.claude", tmp_root .. "/home/.gemini/config" })

local hook_lua = repo_root .. "/lua/rex_agent_fork/hook.lua"
local r_noop = rex.exec({
  "env",
  "-u",
  "REX_BLOCK",
  "REX_AGENT_FORK_STATE_DIR=" .. tmp_root .. "/state",
  rex_bin,
  "do",
  hook_lua,
  "agent=claude",
}, { stdin = '{"session_id":"should-not-write"}' })
check(r_noop and r_noop.ok, "hook.lua exits 0 outside Rex")
check(not util.file_exists(tmp_root .. "/state/blocks"), "hook.lua writes nothing outside Rex")

local r_cl = rex.exec({
  "env",
  "REX_BLOCK=block:test-1",
  "REX_AGENT_FORK_STATE_DIR=" .. tmp_root .. "/state",
  rex_bin,
  "do",
  hook_lua,
  "agent=claude",
}, { stdin = '{"session_id":"cl-sess-1","cwd":"/tmp/proj","transcript_path":"/tmp/cl.jsonl"}' })
check(r_cl and r_cl.ok, "hook.lua records claude session")

local r_ag = rex.exec({
  "env",
  "REX_BLOCK=block:test-1",
  "REX_AGENT_FORK_STATE_DIR=" .. tmp_root .. "/state",
  rex_bin,
  "do",
  hook_lua,
  "agent=agy",
}, { stdin = '{"conversationId":"ag-conv-1","workspacePaths":["/tmp/proj"]}' })
check(r_ag and r_ag.ok, "hook.lua records agy session separately in same block")

local rec_cl = detect.read_block_session(tmp_root .. "/state", "block:test-1", "claude")
local rec_ag = detect.read_block_session(tmp_root .. "/state", "block:test-1", "agy")
check(rec_cl and rec_cl.session_id == "cl-sess-1" and rec_cl.transcript_path == "/tmp/cl.jsonl", "claude hook metadata readable")
check(rec_ag and rec_ag.session_id == "ag-conv-1" and rec_ag.cwd == "/tmp/proj", "agy hook metadata readable")

-- 14. Pure-Lua install.lua end-to-end test (install, symlink preservation, idempotency, corrupt guard, uninstall)
local dotfiles = tmp_root .. "/dotfiles"
rex.exec({ "mkdir", "-p", dotfiles })
local real_settings = dotfiles .. "/settings.json"
util.write_json_file(real_settings, { model = "opus" })
rex.exec({ "ln", "-s", real_settings, tmp_root .. "/home/.claude/settings.json" })

local install_lua = repo_root .. "/lua/rex_agent_fork/install.lua"
local r_inst = rex.exec({
  "env",
  "HOME=" .. tmp_root .. "/home",
  "XDG_CONFIG_HOME=" .. tmp_root .. "/home/.config",
  "XDG_STATE_HOME=" .. tmp_root .. "/home/.local/state",
  rex_bin,
  "do",
  install_lua,
  "all_hooks=true",
  "no_reload=true",
})
check(r_inst and r_inst.ok, "install.lua succeeds in temp HOME")
check(util.file_exists(tmp_root .. "/home/.config/rex/init.lua"), "install.lua creates init.lua")
check(util.file_exists(tmp_root .. "/home/.config/rex/rex_agent_fork_config.lua"), "install.lua creates user config")
local r_sym = rex.exec({ "test", "-L", tmp_root .. "/home/.claude/settings.json" })
check(r_sym and r_sym.ok, "install.lua preserves settings.json symlink")
local settings_after = util.read_json_file(real_settings)
check(settings_after and settings_after.model == "opus" and settings_after.hooks and settings_after.hooks.SessionStart, "install.lua adds claude hook without losing existing keys")

-- Corrupt init.lua guard
local f_bad = io.open(tmp_root .. "/home/.config/rex/init.lua", "w")
f_bad:write("-- >>> rex-agent-fork >>>\n-- truncated\n")
f_bad:close()
local r_bad = rex.exec({
  "env",
  "HOME=" .. tmp_root .. "/home",
  "XDG_CONFIG_HOME=" .. tmp_root .. "/home/.config",
  "XDG_STATE_HOME=" .. tmp_root .. "/home/.local/state",
  rex_bin,
  "do",
  install_lua,
  "no_reload=true",
})
check(not (r_bad and r_bad.ok), "install.lua refuses corrupt init.lua without end marker")

-- Restore valid init.lua and test uninstall
local f_ok = io.open(tmp_root .. "/home/.config/rex/init.lua", "w")
f_ok:write("-- custom\n-- >>> rex-agent-fork >>>\nrequire('rex_agent_fork').setup()\n-- <<< rex-agent-fork <<<\n")
f_ok:close()
local r_un = rex.exec({
  "env",
  "HOME=" .. tmp_root .. "/home",
  "XDG_CONFIG_HOME=" .. tmp_root .. "/home/.config",
  "XDG_STATE_HOME=" .. tmp_root .. "/home/.local/state",
  rex_bin,
  "do",
  install_lua,
  "action=uninstall",
  "no_reload=true",
})
check(r_un and r_un.ok, "install.lua uninstall succeeds")
local settings_un = util.read_json_file(real_settings)
check(settings_un and settings_un.model == "opus" and settings_un.hooks == nil, "uninstall removes claude hook cleanly")

rex.exec({ "rm", "-rf", tmp_root })

return { ok = true, checks_passed = passed }
