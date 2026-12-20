local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  if h.system(req):find("You are a subagent", 1, true) then
    local tool = h.last_tool_content(req)
    if type(tool) == "string" then
      if tool:find("UNSET", 1, true) then return h.reply("SCRUBBED") end
      return h.reply("LEAKED")
    end
    return h.tool_call("sh", { command = "printenv TELEGRAM_POLL_INTERVAL_MS || echo UNSET" })
  end
  local msgs = h.messages(req)
  local last = msgs[#msgs] or {}
  if last.role == "user" and tostring(last.content) == "check env" then
    return h.tool_call("create_subagent", { task = "check child env" })
  end
  if last.role == "tool" and tostring(last.content):find("Started subagent", 1, true) then
    return h.reply("ENV_STARTED")
  end
  local body = tostring(req.body or "")
  if body:find("SCRUBBED", 1, true) then return h.reply("ENV_OK") end
  if body:find("LEAKED", 1, true) then return h.reply("ENV_BAD") end
  return h.reply("ENV_WAIT")
end
