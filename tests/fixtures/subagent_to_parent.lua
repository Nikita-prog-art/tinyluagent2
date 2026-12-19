local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  local system = h.system(req)
  if system:find("You are a subagent", 1, true) then
    state.child = (state.child or 0) + 1
    if state.child == 1 then
      local pid = system:match("Parent agent id: ([^\n]+)")
      if not pid then return h.reply("CHILD_NO_PARENT_ID") end
      state.child_parent_id = pid
      return h.tool_call("send_message", { subagent_id = pid, message = "child progress ping" })
    end
    local tool = h.last_tool_content(req) or ""
    if tool:find("Queued message", 1, true) then return h.reply("CHILD_FINAL") end
    return h.reply("CHILD_BAD:" .. tool)
  end
  state.parent = (state.parent or 0) + 1
  if state.parent == 1 then
    return h.tool_call("create_subagent", { task = "ping parent" })
  end
  local body = req.body or ""
  if body:find("child progress ping", 1, true) and body:find("CHILD_FINAL", 1, true) then
    return h.reply("PARENT_GOT_CHILD_MESSAGE")
  end
  if state.parent == 2 then return h.reply("WAITING_CHILD") end
  return h.reply("PARENT_MISSING")
end
