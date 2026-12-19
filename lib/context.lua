-- Loads context files (AGENTS.md and --main-agent-load) into system prompts.
local util = require("lib.util")

local M = {}

local function with_entries(base, entries)
  if #entries == 0 then return base or "" end
  local parts = { base or "" }
  for _, entry in ipairs(entries) do
    parts[#parts + 1] = string.format("## File: %s\n%s", entry.path, entry.content or "")
  end
  return table.concat(parts, "\n\n")
end

-- Builds a system prompt from a base prompt, the workspace AGENTS.md (if
-- present), and the extra files in the given order. Returns nil, err if one of
-- the extra files cannot be read.
function M.build_system_prompt(base, workspace, load_files)
  local entries = {}
  local agents_path = util.join(workspace, "AGENTS.md")
  if util.file_exists(agents_path) then
    local data, err = util.read_file(agents_path)
    if not data then
      util.warn("cannot read %s: %s", agents_path, tostring(err))
    else
      entries[#entries + 1] = { path = agents_path, content = util.sanitize_utf8(data) }
    end
  end
  for _, path in ipairs(load_files or {}) do
    local data, err = util.read_file(path)
    if not data then
      return nil, "cannot read " .. tostring(path) .. ": " .. tostring(err)
    end
    entries[#entries + 1] = { path = path, content = util.sanitize_utf8(data) }
  end
  return with_entries(base, entries)
end

return M
