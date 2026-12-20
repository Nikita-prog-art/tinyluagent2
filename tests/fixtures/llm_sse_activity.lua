local h = require("tests.fixtures.helper")

return function(req, state)
  if not req.path:match("/chat/completions$") then
    return { status = 404, body = { error = "not found" } }
  end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.sse({
      { model = "mock-sse", choices = { { index = 0, delta = { reasoning_content = "THINK " } } } },
      { choices = { { index = 0, delta = { reasoning_content = "MORE" } } } },
      { choices = { { index = 0, delta = { content = "CHECKING." } } } },
      { choices = { { index = 0, delta = { tool_calls = {
        { index = 0, id = "call_activity_1", type = "function",
          ["function"] = { name = "sh", arguments = '{"command":"printf activity"}' } },
      } } } } },
      { choices = { { index = 0, delta = {}, finish_reason = "tool_calls" } } },
      "[DONE]",
    })
  end
  return h.sse({
    { model = "mock-sse", choices = { { index = 0, delta = { reasoning_content = "FINAL_THINK" } } } },
    { choices = { { index = 0, delta = { content = "ACTIVITY_OK" } } } },
    { choices = { { index = 0, delta = {}, finish_reason = "stop" } },
      usage = { prompt_tokens = 1, completion_tokens = 2, total_tokens = 3 } },
    "[DONE]",
  })
end
