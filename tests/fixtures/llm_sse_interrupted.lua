local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.sse({
      { model = "mock-sse", choices = { { index = 0, delta = { reasoning_content = "PARTIAL_THINK " } } } },
      { model = "mock-sse", choices = { { index = 0, delta = { content = "PARTIAL" } } } },
    })
  end
  return h.sse({
    { model = "mock-sse", choices = { { index = 0, delta = { content = "FINAL" } } } },
    { choices = { { index = 0, delta = {}, finish_reason = "stop" } },
      usage = { prompt_tokens = 1, completion_tokens = 1, total_tokens = 2 } },
    "[DONE]",
  })
end
