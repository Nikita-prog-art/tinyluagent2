local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  if h.system(req):find("You are a subagent", 1, true) then
    if (req.body or ""):find("FOLLOWUP_MSG", 1, true) then return h.reply("CHILD_FOLLOWUP_OK") end
    return h.reply("CHILD_INITIAL")
  end
  local msgs = h.messages(req)
  local last = msgs[#msgs] or {}
  local content = tostring(last.content or "")
  if last.role == "tool" then
    if content:find("Started subagent", 1, true) then return h.reply("INITIAL_DONE") end
    if content:find("Queued message", 1, true) then return h.reply("WAIT_FOLLOWUP") end
  end
  if last.role == "user" then
    if content == "delegate" then
      return h.tool_call("create_subagent", { task = "initial task" })
    end
    if content == "followup" then
      local sid
      for _, m in ipairs(msgs) do
        if m.role == "tool" and type(m.content) == "string" then
          sid = sid or m.content:match("(sa_[%w_]+)")
        end
      end
      if not sid then return h.reply("NO_OLD_SID") end
      return h.tool_call("send_message", { subagent_id = sid, message = "FOLLOWUP_MSG" })
    end
    if content:find("CHILD_INITIAL", 1, true) then return h.reply("INITIAL_DONE") end
    if content:find("CHILD_FOLLOWUP_OK", 1, true) then return h.reply("PARENT_FOLLOWUP_OK") end
  end
  return h.reply("UNEXPECTED")
end
