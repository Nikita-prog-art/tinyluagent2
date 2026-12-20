local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  if h.system(req):find("You are a subagent", 1, true) then
    local tool = h.last_tool_content(req)
    if tool and tool:find("interrupted", 1, true) then return h.reply("CHILD_RECOVERED") end
    if tool and tool:find("child-done", 1, true) then return h.reply("CHILD_DONE") end
    return h.tool_call("sh", {
      command = "echo x >> side_effect.log; sleep 2; printf child-done",
    })
  end
  local msgs = h.messages(req)
  local last = msgs[#msgs] or {}
  local content = tostring(last.content or "")
  if last.role == "user" and content == "delegate" then
    return h.tool_call("create_subagent", { task = "checkpoint child" })
  end
  if last.role == "tool" and content:find("Started subagent", 1, true) then
    return h.reply("PARENT_STARTED")
  end
  if last.role == "user" and content == "continue" then
    if (req.body or ""):find("CHILD_RECOVERED", 1, true) then return h.reply("PARENT_RECOVERED") end
    return h.reply("WAITING_CHILD")
  end
  if (req.body or ""):find("CHILD_RECOVERED", 1, true) then return h.reply("PARENT_RECOVERED") end
  return h.reply("UNEXPECTED")
end
