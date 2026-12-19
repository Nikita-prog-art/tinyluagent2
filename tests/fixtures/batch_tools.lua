local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.tool_calls({
      { id = "call_batch_a", name = "sh", args = { command = "printf one" } },
      { id = "call_batch_b", name = "sh", args = { command = "printf two" } },
    })
  end
  local results = {}
  for _, m in ipairs(h.messages(req)) do
    if m.role == "tool" then
      results[m.tool_call_id] = (results[m.tool_call_id] or "") .. (m.content or "")
    end
  end
  local a = results.call_batch_a or ""
  local b = results.call_batch_b or ""
  if a:find("one", 1, true) and b:find("two", 1, true) then return h.reply("BATCH_OK") end
  return h.reply("BATCH_BAD")
end
