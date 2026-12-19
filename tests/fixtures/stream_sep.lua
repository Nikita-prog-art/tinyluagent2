local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.sse({
      { choices = { { index = 0, delta = { content = "I'll check." } } } },
      { choices = { { index = 0, delta = { tool_calls = {
        { index = 0, id = "call_1", type = "function",
          ["function"] = { name = "sh", arguments = '{"command":"printf ok"}' } },
      } } } } },
      { choices = { { index = 0, delta = {}, finish_reason = "tool_calls" } } },
      "[DONE]",
    })
  end
  return h.sse({
    { choices = { { index = 0, delta = { content = "Result." } } } },
    { choices = { { index = 0, delta = {}, finish_reason = "stop" } } },
    "[DONE]",
  })
end
