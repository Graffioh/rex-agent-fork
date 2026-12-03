-- Claude Code adapter: native non-destructive fork via `--fork-session`.

local M = {
  id = "claude",
  name = "Claude Code",
}

function M.build_launch(ctx)
  local bin = (ctx.binary and ctx.binary ~= "") and ctx.binary or "claude"
  local prompt = ctx.format_prompt(ctx.excerpt, ctx.instruction)

  -- `--` prevents a prompt starting with `-` (e.g. a markdown bullet) from being parsed as a flag.
  local cmd
  if ctx.session_id and ctx.session_id ~= "" then
    cmd = { bin, "--resume", ctx.session_id, "--fork-session", "--", prompt }
  else
    cmd = { bin, "--continue", "--fork-session", "--", prompt }
  end

  return {
    command = cmd,
    label = "claude (fork)",
  }
end

return M
