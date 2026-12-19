local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.requests = (state.requests or 0) + 1
  return h.sse({
    { id = "chatcmpl-sse", model = "mock-sse", choices = { { index = 0, delta = { role = "assistant", content = "hel" } } } },
    { model = "mock-sse", choices = { { index = 0, delta = { content = "lo" } } } },
    { model = "mock-sse", choices = { { index = 0, delta = {}, finish_reason = "stop" } }, usage = { prompt_tokens = 1, completion_tokens = 2, total_tokens = 3 } },
    "[DONE]",
  })
end
