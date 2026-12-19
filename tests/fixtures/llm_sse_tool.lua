local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.requests = (state.requests or 0) + 1
  return h.sse({
    { choices = { { index = 0, delta = { role = "assistant", content = "" } } } },
    { choices = { { index = 0, delta = { tool_calls = { { index = 0, id = "call_sse_1", type = "function", ["function"] = { name = "sh", arguments = '{"comm' } } } } } } },
    { choices = { { index = 0, delta = { tool_calls = { { index = 0, ["function"] = { arguments = 'and":"echo sse-tool"}' } } } } } } },
    { choices = { { index = 0, delta = {}, finish_reason = "tool_calls" } } },
    "[DONE]",
  })
end
