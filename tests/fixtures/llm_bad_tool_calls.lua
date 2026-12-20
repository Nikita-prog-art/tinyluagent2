local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  local msgs = h.messages(req)
  local last = msgs[#msgs] or {}
  local content = tostring(last.content or "")
  if content:find("object", 1, true) then
    return {
      status = 200,
      body = {
        id = "chatcmpl-bad-object",
        object = "chat.completion",
        created = 1,
        model = "mock-model",
        choices = {
          {
            index = 0,
            finish_reason = "tool_calls",
            message = {
              role = "assistant",
              content = "",
              tool_calls = {
                bad = {
                  id = "call_bad_obj",
                  type = "function",
                  ["function"] = { name = "sh", arguments = "{}" },
                },
              },
            },
          },
        },
        usage = { prompt_tokens = 1, completion_tokens = 1, total_tokens = 2 },
      },
    }
  end
  return h.tool_calls({
    { name = "sh", args = { command = "echo A" }, id = "call_dup" },
    { name = "sh", args = { command = "echo B" }, id = "call_dup" },
  })
end
