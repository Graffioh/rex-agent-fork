-- Shared filesystem, binary-resolution, and UTF-8 helpers for rex-agent-fork.

local M = {}

function M.getenv_nonempty(name)
  local v = os.getenv(name)
  if v ~= nil and v ~= "" then
    return v
  end
  return nil
end

function M.home_dir()
  return M.getenv_nonempty("HOME") or M.getenv_nonempty("USERPROFILE") or "."
end

function M.file_exists(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local f = io.open(path, "r")
  if f then
    f:close()
    return true
  end
  return false
end

function M.sanitize_id(id)
  if type(id) ~= "string" or id == "" then
    return "unknown"
  end
  return (id:gsub("[^%w%-%._]", "_"))
end

function M.ensure_dir_0700(path)
  if rex and rex.exec then
    rex.exec({ "mkdir", "-p", "-m", "700", path })
  end
end

function M.module_dir()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then
    src = src:sub(2)
  end
  return src:match("^(.*)[/\\][^/\\]+$") or "."
end

function M.resolve_rex_bin(cfg)
  if cfg and M.file_exists(cfg.rex_bin) then
    return cfg.rex_bin
  end
  local dir = M.getenv_nonempty("REX_BIN_DIR")
  if dir and M.file_exists(dir .. "/rex") then
    return dir .. "/rex"
  end
  local home = M.home_dir()
  local candidates = {
    home .. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
    "/Applications/Rex.app/Contents/MacOS/rex",
    "/usr/bin/rex",
    "/usr/local/bin/rex",
    "/opt/homebrew/bin/rex",
    home .. "/.local/bin/rex",
  }
  for _, p in ipairs(candidates) do
    if M.file_exists(p) then
      return p
    end
  end
  return "rex"
end

function M.resolve_cli_bin(cfg)
  if cfg and M.file_exists(cfg.cli_bin) then
    return cfg.cli_bin
  end
  local home = M.home_dir()
  local installed = home .. "/.local/bin/rex-agent-fork"
  if M.file_exists(installed) then
    return installed
  end
  local repo_bin = M.module_dir():gsub("[/\\]lua[/\\]rex_agent_fork$", "") .. "/bin/rex-agent-fork"
  if M.file_exists(repo_bin) then
    return repo_bin
  end
  return nil
end

-- Truncate a UTF-8 string cleanly without splitting or leaving a dangling lead byte.
function M.truncate_utf8(s, max_bytes)
  if type(s) ~= "string" or not max_bytes or #s <= max_bytes then
    return s, false
  end
  local i = max_bytes
  -- Back up across any continuation bytes (10xxxxxx = 0x80..0xBF).
  while i > 0 do
    local b = string.byte(s, i)
    if b < 0x80 or b >= 0xC0 then
      break
    end
    i = i - 1
  end
  -- If we landed on a multi-byte lead byte (>= 0xC0), drop it too so the cut is valid UTF-8.
  if i > 0 and string.byte(s, i) >= 0xC0 then
    i = i - 1
  end
  return s:sub(1, i), true
end

function M.read_json_file(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local raw = f:read("*a")
  f:close()
  if not raw or raw == "" then
    return nil
  end
  local ok, parsed = pcall(rex.json.decode, raw)
  if ok and type(parsed) == "table" then
    return parsed
  end
  return nil
end

function M.write_json_file(path, tbl)
  local f, err = io.open(path, "w")
  if not f then
    return false, err
  end
  f:write(rex.json.encode(tbl))
  f:close()
  return true
end

return M
