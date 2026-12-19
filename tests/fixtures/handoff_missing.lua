local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.tool_call("handoff", { file_path = "missing.md" })
  end
  local msgs = h.messages(req)
  local last = msgs[#msgs]
  if last and last.role == "user" and type(last.content) == "string"
    and last.content:find("Handoff failed", 1, true)
    and last.content:find("missing.md", 1, true) then
    return h.reply("HANDOFF_FAILED_OK")
  end
  return h.reply("HANDOFF_FAILED_BAD")
end
