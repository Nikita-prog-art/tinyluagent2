local function completion(message, finish_reason)
  return {
    status = 200,
    body = {
      id = "chatcmpl-reasoning",
      object = "chat.completion",
      created = 1,
      model = "mock-model",
      choices = {
        { index = 0, message = message, finish_reason = finish_reason },
      },
      usage = { prompt_tokens = 1, completion_tokens = 1, total_tokens = 2 },
    },
  }
end

return function(req, state)
  if not req.path:match("/chat/completions$") then
    return { status = 404, body = { error = "not found" } }
  end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return completion({
      role = "assistant",
      content = "",
      reasoning_content = "JSON_THINK",
      tool_calls = {
        {
          id = "call_reasoning_1",
          type = "function",
          ["function"] = { name = "sh", arguments = '{"command":"printf json-activity"}' },
        },
      },
    }, "tool_calls")
  end
  return completion({
    role = "assistant",
    content = "JSON_OK",
    reasoning_content = "JSON_FINAL_THINK",
  }, "stop")
end
