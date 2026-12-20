-- Persists the main agent conversation so a new process can continue it.

local json = require("lib.json")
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

local VALID_ROLES = {
  system = true,
  user = true,
  assistant = true,
  tool = true,
}

local function valid_tool_calls(tool_calls)
  if type(tool_calls) ~= "table" or not json.is_array(tool_calls) or #tool_calls == 0 then
    return false, "tool_calls must be a non-empty array"
  end
  local seen = {}
  for _, call in ipairs(tool_calls) do
    if type(call) ~= "table" or json.is_array(call) then
      return false, "tool_call must be an object"
    end
    if type(call.id) ~= "string" or call.id == "" then
      return false, "tool_call has no id"
    end
    if seen[call.id] then return false, "duplicate tool_call id" end
    seen[call.id] = true
    if call.type ~= "function" then
      return false, "tool_call type must be 'function'"
    end
    local fn = call["function"]
    if type(fn) ~= "table" or json.is_array(fn) then
      return false, "tool_call has no function object"
    end
    if type(fn.name) ~= "string" or fn.name == "" then
      return false, "tool_call has no name"
    end
    if type(fn.arguments) ~= "string" then
      return false, "tool_call arguments must be a string"
    end
  end
  return true
end

local function valid_message(message)
  if type(message) ~= "table" or json.is_array(message) then return false end
  if type(message.role) ~= "string" or not VALID_ROLES[message.role] then return false end
  if message.content ~= nil and type(message.content) ~= "string" then return false end
  if message.reasoning_content ~= nil and type(message.reasoning_content) ~= "string" then return false end
  if message.image_path ~= nil then
    if message.role ~= "user" then return false end
    if type(message.image_path) ~= "string" or message.image_path == "" then return false end
    if message.image_path:find("\0", 1, true) then return false end
  end
  if message.image_id ~= nil then
    if message.role ~= "user" then return false end
    if type(message.image_id) ~= "string" or message.image_id == "" then return false end
    if message.image_id:find("\0", 1, true) then return false end
  end
  if message.role == "tool" then
    if type(message.tool_call_id) ~= "string" or message.tool_call_id == "" then return false end
    if type(message.content) ~= "string" then return false end
    if message.tool_calls ~= nil then return false end
    return true
  end
  if message.tool_call_id ~= nil then return false end
  if type(message.content) ~= "string" then return false end
  if message.role == "assistant" and message.tool_calls ~= nil then
    local ok = valid_tool_calls(message.tool_calls)
    if not ok then return false end
  elseif message.tool_calls ~= nil then
    return false
  end
  return true
end

local function valid_messages(messages, opts)
  opts = opts or {}
  if type(messages) ~= "table" or not json.is_array(messages) then return false end
  local count, max_index = 0, 0
  for key in pairs(messages) do
    if type(key) ~= "number" or key < 1 or key ~= math.floor(key) then return false end
    count = count + 1
    if key > max_index then max_index = key end
  end
  if count ~= max_index then return false end
  local pending_tool_ids = nil
  for i = 1, count do
    local message = messages[i]
    if not valid_message(message) then return false end
    if message.role == "tool" then
      if not pending_tool_ids or not pending_tool_ids[message.tool_call_id] then
        return false
      end
      pending_tool_ids[message.tool_call_id] = nil
    else
      if pending_tool_ids then
        for _ in pairs(pending_tool_ids) do return false end
        pending_tool_ids = nil
      end
      if message.role == "assistant" and message.tool_calls then
        pending_tool_ids = {}
        for _, call in ipairs(message.tool_calls) do
          pending_tool_ids[call.id] = true
        end
      end
    end
  end
  if pending_tool_ids then
    if opts.allow_pending then return true end
    for _ in pairs(pending_tool_ids) do return false end
  end
  return true
end

function M.validate_messages(messages, opts)
  return valid_messages(messages, opts)
end

function M.load()
  local path = M.path()
  if not util.path_exists(path) then return nil, nil end
  local data, err = util.read_json_file(path)
  if not data then return nil, err end
  if type(data) ~= "table" or json.is_array(data) then
    return nil, "invalid session file format in " .. path
  end
  if data.version ~= M.VERSION then
    return nil, "unsupported session file format in " .. path
  end
  if type(data.session_id) ~= "string" or data.session_id == ""
    or #data.session_id > 128
    or data.session_id:find("[%c]")
    or util.sanitize_utf8(data.session_id) ~= data.session_id then
    return nil, "invalid session_id in " .. path
  end
  if not valid_messages(data.messages) then
    return nil, "session file has invalid messages: " .. path
  end
  if data.handoff_notified ~= nil and type(data.handoff_notified) ~= "boolean" then
    return nil, "invalid handoff_notified in " .. path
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
  local safe_id = util.sanitize_name(session_id or "unknown")
  if #safe_id > 80 then safe_id = safe_id:sub(1, 80) end
  local base = string.format("session-%s-%d", safe_id, util.now_ms())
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
  local tmp = archive .. ".tmp"
  local err_path = archive .. ".err"
  os.remove(tmp)
  os.remove(err_path)
  local function cleanup()
    os.remove(tmp)
    os.remove(err_path)
  end

  local job, jerr = proc.spawn({ "gzip", "-c", path }, {
    stdout_path = tmp,
    stderr_path = err_path,
    keep_files = true,
    new_pgroup = true,
  })
  if not job then
    cleanup()
    return nil, jerr or "cannot start gzip"
  end
  local result = proc.wait(job, 30000, {
    kill_on_timeout = true,
    grace_ms = 500,
    keep_files = true,
  })
  if not result or not result.ok then
    local detail = tostring((result and result.stderr) or ""):gsub("%s+$", "")
    cleanup()
    return nil, string.format("gzip failed (exit %s): %s",
      tostring(result and (result.exit_code or result.signal) or "error"), detail)
  end

  -- Verify the complete compressed stream before exposing/removing anything.
  local verify_result, verr = proc.run({ "gzip", "-t", tmp }, {
    timeout_ms = 10000,
    kill_on_timeout = true,
  })
  if not verify_result then
    cleanup()
    return nil, "cannot verify archive: " .. tostring(verr)
  end
  if not verify_result.ok then
    local detail = tostring(verify_result.stderr or ""):gsub("%s+$", "")
    cleanup()
    return nil, "archive verification failed: " .. detail
  end
  local renamed, rerr = os.rename(tmp, archive)
  if not renamed then
    cleanup()
    return nil, "cannot finalize archive: " .. tostring(rerr)
  end
  os.remove(err_path)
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
  if not util.path_exists(path) then return true, nil end
  local data = util.read_json_file(path)
  local session_id = type(data) == "table" and data.session_id or "session"
  local archived, err = archive_file(path, session_id)
  if not archived then return nil, err end
  local removed, rerr = os.remove(path)
  if not removed then
    return nil, "cannot remove old session after archiving: " .. tostring(rerr)
  end
  return true, archived
end

return M
