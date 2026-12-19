local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  if h.system(req):find("You are a subagent", 1, true) then
    local tool = h.last_tool_content(req)
    if tool and tool:find("child-wake-done", 1, true) then return h.reply("CHILD_DONE") end
    return h.tool_call("sh", { command = "sleep 0.7; printf child-wake-done" })
  end
  state.parent = (state.parent or 0) + 1
  if state.parent == 1 then
    return h.tool_call("create_subagent", { task = "finish later" })
  end
  if state.parent == 2 then return h.reply("DELEGATED") end
  if (req.body or ""):find("CHILD_DONE", 1, true) then return h.reply("PARENT_GOT_CHILD_DONE") end
  return h.reply("WAITING_CHILD")
end
