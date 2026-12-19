local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    local resp = h.tool_call("sh", { command = "printf hi" })
    resp.body.usage.total_tokens = 300000
    return resp
  end
  local msgs = h.messages(req)
  local tool_idx, notice_idx
  for i, m in ipairs(msgs) do
    if m.role == "tool" then tool_idx = i end
    if m.role == "user" and tostring(m.content or ""):find("preparing for handoff", 1, true) then
      notice_idx = i
    end
  end
  local resp
  if tool_idx and notice_idx and notice_idx > tool_idx and notice_idx == #msgs then
    resp = h.reply("NOTIFY_TOOL_OK")
  else
    resp = h.reply("NOTIFY_TOOL_BAD")
  end
  resp.body.usage.total_tokens = 2
  return resp
end
