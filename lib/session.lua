-- Persists the main agent conversation so a new process can continue it.

local proc = require("lib.proc")
local util = require("lib.util")

local M = {}

M.VERSION = 1

function M.path()
  return util.state_path("session.json")
end

local function session_data(agent)
  return {
    version = M.VERSION,
    session_id = agent.session_id,
    messages = agent.messages,
    handoff_notified = agent.handoff_notified == true,
  }
end

function M.load()
  local path = M.path()
  if not util.file_exists(path) then return nil, nil end
  local data, err = util.read_json_file(path)
  if not data then return nil, err end
  if type(data) ~= "table" or data.version ~= M.VERSION then
    return nil, "unsupported session file format in " .. path
  end
  if type(data.messages) ~= "table" then
    return nil, "session file has no messages: " .. path
  end
  return data
end

function M.save(agent)
  return util.write_json_file(M.path(), session_data(agent))
end

local function new_archive_path(session_id)
  local dir = util.state_path("archives")
  local ok, err = util.mkdir_p(dir)
  if not ok then return nil, err end
  local base = string.format("session-%s-%d",
    util.sanitize_name(session_id or "unknown"), util.now_ms())
  local path = util.join(dir, base .. ".json.gz")
  local n = 1
  while util.file_exists(path) do
    n = n + 1
    path = util.join(dir, string.format("%s-%d.json.gz", base, n))
  end
  return path
end

local function archive_file(path, session_id)
  local archive, err = new_archive_path(session_id)
  if not archive then return nil, err end
  local result, rerr = proc.run({ "gzip", "-c", path }, {
    timeout_ms = 30000,
    keep_files = true,
  })
  if not result then
    return nil, rerr or "cannot run gzip"
  end
  if not result.ok then
    local detail = tostring(result.stderr or ""):gsub("%s+$", "")
    return nil, string.format("gzip failed (exit %s): %s",
      tostring(result.exit_code or result.signal), detail)
  end
  local ok, werr = util.write_atomic(archive, result.stdout)
  if not ok then
    os.remove(archive)
    return nil, werr
  end
  return archive
end

function M.archive(agent)
  local ok, err = M.save(agent)
  if not ok then
    return nil, "cannot save session before archiving: " .. tostring(err)
  end
  return archive_file(M.path(), agent.session_id)
end

function M.archive_existing()
  local path = M.path()
  if not util.file_exists(path) then return true, nil end
  local data = util.read_json_file(path)
  local session_id = type(data) == "table" and data.session_id or "session"
  local archived, err = archive_file(path, session_id)
  if not archived then return nil, err end
  local removed, rerr = os.remove(path)
  if not removed then
    util.warn("cannot remove old session %s after archiving: %s", path, tostring(rerr))
  end
  return true, archived
end

return M
