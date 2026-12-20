local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.sse({
      { error = { message = "boom", type = "server_error" } },
      "[DONE]",
    })
  end
  return h.sse({
    { model = "mock-sse", choices = { { index = 0, delta = { content = "FINAL" } } } },
    { choices = { { index = 0, delta = {}, finish_reason = "stop" } } },
    "[DONE]",
  })
end
