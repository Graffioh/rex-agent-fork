-- OpenAI Codex CLI adapter: native non-destructive fork via `codex fork`.

local M = {
  id = "codex",
  name = "Codex",
}

function M.build_launch(ctx)
  local bin = (ctx.binary and ctx.binary ~= "") and ctx.binary or "codex"
  local prompt = ctx.format_prompt(ctx.excerpt, ctx.instruction)

  local cmd
  if ctx.session_id and ctx.session_id ~= "" then
    cmd = { bin, "fork", "--", ctx.session_id, prompt }
  else
    cmd = { bin, "fork", "--last", "--", prompt }
  end

  return {
    command = cmd,
    label = "codex (fork)",
  }
end

return M
