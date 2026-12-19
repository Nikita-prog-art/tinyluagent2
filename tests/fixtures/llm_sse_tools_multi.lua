local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  return h.sse({
    { choices = { { index = 0, delta = { tool_calls = { { index = 0, id = "call_sse_a", type = "function", ["function"] = { name = "sh", arguments = '{"command":"echo a"}' } } } } } } },
    { choices = { { index = 0, delta = { tool_calls = { { index = 1, id = "call_sse_b", type = "function", ["function"] = { name = "sh", arguments = '{"command":"echo b"}' } } } } } } },
    { choices = { { index = 0, delta = {}, finish_reason = "tool_calls" } } },
    "[DONE]",
  })
end
