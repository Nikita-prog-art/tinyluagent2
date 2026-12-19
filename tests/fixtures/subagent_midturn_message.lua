local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  local system = h.system(req)
  if system:find("You are a subagent", 1, true) then
    state.child = (state.child or 0) + 1
    if state.child == 1 then
      return h.tool_call("sh", { command = "sleep 0.5; printf child-tool-done" })
    end
    local msgs = h.messages(req)
    local tool_idx, msg_idx
    for i, m in ipairs(msgs) do
      if m.role == "tool" and type(m.content) == "string"
        and m.content:find("child-tool-done", 1, true) then
        tool_idx = i
      end
      if m.role == "user" and type(m.content) == "string"
        and m.content:find("MIDTURN_MSG", 1, true) then
        msg_idx = i
      end
    end
    if tool_idx and msg_idx and tool_idx < msg_idx then
      return h.reply("CHILD_SAW_MIDTURN")
    end
    return h.reply("CHILD_NO_MIDTURN")
  end
  state.parent = (state.parent or 0) + 1
  if state.parent == 1 then
    return h.tool_call("create_subagent", { task = "run slow tool" })
  end
  if state.parent == 2 then
    local tool = h.last_tool_content(req) or ""
    local sid = tool:match("(sa_[%w_]+)")
    if not sid then return h.reply("NO_SID") end
    return h.tool_call("send_message", { subagent_id = sid, message = "MIDTURN_MSG" })
  end
  local body = req.body or ""
  if body:find("CHILD_SAW_MIDTURN", 1, true) then return h.reply("MIDTURN_OK") end
  if state.parent == 3 then return h.reply("WAITING_CHILD") end
  return h.reply("MIDTURN_BAD")
end
