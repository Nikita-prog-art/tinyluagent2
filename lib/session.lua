-- Persists the main agent conversation so a new process can continue it.

local util = require("lib.util")

local M = {}

M.VERSION = 1

function M.path()
  return util.state_path("session.json")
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
  local data = {
    version = M.VERSION,
    session_id = agent.session_id,
    messages = agent.messages,
    handoff_notified = agent.handoff_notified == true,
  }
  return util.write_json_file(M.path(), data)
end

return M
