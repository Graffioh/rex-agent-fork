-- Google Antigravity CLI (`agy`) adapter.
--
-- Defaults to `agy`'s native `/fork` (`agy_fork_mode = "slash_fork"`):
-- opens `agy --resume <id>` (fallback `--continue`) in the split pane, waits
-- for the TUI to render, runs `/fork` to clone the conversation into an
-- independent branch, waits for confirmation (aborting prompt paste if `/fork`
-- does not confirm so the parent conversation is never mutated), and submits
-- the sanitized prompt via bracketed paste.

local util = require("rex_agent_fork.util")

local M = {
  id = "agy",
  name = "Antigravity",
}

local function resolve_transcript_path(ctx)
  if ctx.transcript_path and ctx.transcript_path ~= "" then
    return ctx.transcript_path
  end
  if ctx.session_id and ctx.session_id ~= "" then
    local app_data = util.getenv_nonempty("ANTIGRAVITY_APP_DATA_DIR")
      or (util.home_dir() .. "/.gemini/antigravity-cli")
    return app_data .. "/brain/" .. ctx.session_id .. "/.system_generated/logs/transcript.jsonl"
  end
  return nil
end

function M.build_launch(ctx)
  local bin = (ctx.binary and ctx.binary ~= "") and ctx.binary or "agy"
  local mode = (ctx.config and ctx.config.agy_fork_mode) or "slash_fork"

  if mode == "context" then
    local extra = {}
    local transcript = resolve_transcript_path(ctx)
    if ctx.session_id and ctx.session_id ~= "" then
      table.insert(extra, "Parent conversation ID: " .. ctx.session_id)
    end
    if transcript then
      table.insert(extra, "Parent transcript (read if you need prior context): " .. transcript)
    end

    local prompt = ctx.format_prompt(ctx.excerpt, ctx.instruction, extra)
    return {
      command = { bin, "-i", prompt },
      label = "agy (fork)",
    }
  end

  local cmd
  if ctx.session_id and ctx.session_id ~= "" then
    cmd = { bin, "--resume", ctx.session_id }
  else
    cmd = { bin, "--continue" }
  end

  local prompt = ctx.format_prompt(ctx.excerpt, ctx.instruction)
  return {
    command = cmd,
    label = "agy (fork)",
    post_launch = {
      wait_for_ready_s = 6.0,
      min_delay_s = 0.15,
      writes = {
        {
          data = "/fork\r",
          wait_for_patterns = { "forked conversation", "/resume" },
          wait_timeout_s = 5.0,
          abort_on_timeout = true,
        },
        {
          data = "\27[200~" .. prompt .. "\27[201~",
          delay_after_s = 0.08,
        },
        {
          data = "\r",
          delay_after_s = 0,
        },
      },
    },
  }
end

return M
