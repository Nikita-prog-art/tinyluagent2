local h = require("tests.fixtures.helper")

local function has_notification(req)
  for _, m in ipairs(h.messages(req)) do
    if m.role == "user" and type(m.content) == "string"
      and m.content:find("Subagent ", 1, true)
      and m.content:find("notification:", 1, true)
      and m.content:find("42", 1, true) then
      return true
    end
  end
  return false
end

return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  if h.system(req):find("You are a subagent", 1, true) then
    return h.reply("42")
  end
  if has_notification(req) then
    return h.reply("GOT_ASYNC_42")
  end
  state.parent = (state.parent or 0) + 1
  if state.parent == 1 then
    return h.tool_call("create_subagent", { task = "say 42", fork = false })
  elseif state.parent == 2 then
    local tool = h.last_tool_content(req) or ""
    local sid = tool:match("(sa_[%w_]+)")
    if not sid then return h.reply("NO_SID:" .. tool) end
    return h.tool_call("send_message", { subagent_id = sid, message = "please report" })
  end
  return h.reply("SENT_ASYNC")
end
