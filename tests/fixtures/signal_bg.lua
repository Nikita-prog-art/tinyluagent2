local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  local msgs = h.messages(req)
  local last = msgs[#msgs] or {}
  if last.role == "user" then
    return h.tool_call("sh", { command = "echo $$ > job.pid; sleep 30", run_in_background = true })
  end
  if last.role == "tool" then return h.reply("BG_STARTED") end
  return h.reply("BG_WAIT")
end
