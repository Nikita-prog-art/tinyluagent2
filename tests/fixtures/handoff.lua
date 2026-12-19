local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    local resp = h.tool_calls({
      { id = "call_handoff_write", name = "sh", args = { command = "printf 'HANDOFF_BODY_123' > handoff.md" } },
      { id = "call_handoff_apply", name = "handoff", args = { file_path = "handoff.md" } },
    })
    resp.body.usage.total_tokens = 300000
    return resp
  end
  local msgs = h.messages(req)
  if #msgs == 2 and msgs[1].role == "system" and msgs[2].role == "user"
    and msgs[2].content == "HANDOFF_BODY_123" then
    return h.reply("HANDOFF_OK")
  end
  return h.reply("HANDOFF_BAD:#" .. tostring(#msgs) .. ":" .. tostring(msgs[2] and msgs[2].content))
end
