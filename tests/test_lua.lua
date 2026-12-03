-- Hermetic Lua unit tests executed directly inside Rex's Lua 5.1 runtime:
--   REX_AGENT_FORK_CONFIG=/nonexistent rex do tests/test_lua.lua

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
local util = require("rex_agent_fork.util")

local passed = 0
local function check(cond, msg)
  if not cond then
    error("ASSERT FAILED: " .. tostring(msg), 2)
  end
  passed = passed + 1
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
local trunc, did_cut = util.truncate_utf8("a\195\169", 2) -- "aé" (3 bytes: 'a' + 0xC3 0xA9)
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

local cli_bin = util.resolve_cli_bin(config.defaults)
check(cli_bin ~= nil and cli_bin:find("rex-agent-fork", 1, true) ~= nil, "resolves unified rex-agent-fork CLI")

return { ok = true, checks_passed = passed }
