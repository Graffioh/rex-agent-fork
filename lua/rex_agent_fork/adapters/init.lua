-- Adapter registry and shared prompt formatting helpers.

local M = {}

local registry = {}

function M.register(adapter)
  assert(type(adapter) == "table" and type(adapter.id) == "string", "adapter must have string id")
  assert(type(adapter.build_launch) == "function", "adapter must define build_launch(ctx)")
  registry[adapter.id] = adapter
  return adapter
end

function M.get(id)
  return registry[id]
end

function M.trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Strip C0 control bytes (including NUL and ESC) while keeping newline and tab.
-- Prevents bracketed-paste escape breakouts (`ESC[201~`) and NUL bytes in CLI argv.
function M.sanitize_text(s)
  if type(s) ~= "string" then
    return ""
  end
  s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
  return (s:gsub("[%z\1-\8\11\12\14-\31\127]", ""))
end

-- Build the prompt sent to the forked agent session.
function M.format_prompt(excerpt, instruction, extra_lines)
  local parts = {}
  local clean_instruction = M.trim(M.sanitize_text(instruction or ""))
  local clean_excerpt = M.trim(M.sanitize_text(excerpt or ""))

  if clean_excerpt ~= "" then
    if clean_instruction ~= "" then
      table.insert(parts, clean_instruction)
      table.insert(parts, "")
      table.insert(parts, "Focused excerpt from the parent session:")
    else
      table.insert(parts, "Forked from the parent session to focus on this excerpt in parallel:")
    end
    table.insert(parts, "```")
    table.insert(parts, clean_excerpt)
    table.insert(parts, "```")
  elseif clean_instruction ~= "" then
    table.insert(parts, clean_instruction)
  else
    table.insert(parts, "Forked from the parent session. Wait for my next instruction.")
  end

  if type(extra_lines) == "table" and #extra_lines > 0 then
    table.insert(parts, "")
    for _, line in ipairs(extra_lines) do
      table.insert(parts, M.sanitize_text(line))
    end
  end

  if clean_instruction == "" and clean_excerpt ~= "" then
    table.insert(parts, "")
    table.insert(parts, "Wait for my next instruction or suggest next steps based on this excerpt.")
  end

  return table.concat(parts, "\n")
end

M.register(require("rex_agent_fork.adapters.claude"))
M.register(require("rex_agent_fork.adapters.codex"))
M.register(require("rex_agent_fork.adapters.agy"))

return M
