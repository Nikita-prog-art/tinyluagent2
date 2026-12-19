local json = require("lib.json")

local M = {}

local function completion(message, finish_reason)
  return {
    status = 200,
    body = {
      id = "chatcmpl-test",
      object = "chat.completion",
      created = 1,
      model = "mock-model",
      choices = {
        { index = 0, message = message, finish_reason = finish_reason or "stop" },
      },
      usage = { prompt_tokens = 1, completion_tokens = 1, total_tokens = 2 },
    },
  }
end

function M.reply(content)
  return completion({ role = "assistant", content = content }, "stop")
end

function M.tool_call(name, args, id)
  return completion({
    role = "assistant",
    content = "",
    tool_calls = {
      {
        id = id or "call_test_1",
        type = "function",
        ["function"] = { name = name, arguments = json.encode(args or {}) },
      },
    },
  }, "tool_calls")
end

function M.tool_calls(list)
  local tcs = {}
  for i, item in ipairs(list) do
    tcs[#tcs + 1] = {
      id = item.id or ("call_test_" .. i),
      type = "function",
      ["function"] = { name = item.name, arguments = json.encode(item.args or {}) },
    }
  end
  return completion({ role = "assistant", content = "", tool_calls = tcs }, "tool_calls")
end

function M.sse(events)
  local chunks = {}
  for _, ev in ipairs(events) do
    local data = type(ev) == "string" and ev or json.encode(ev)
    chunks[#chunks + 1] = "data: " .. data .. "\n\n"
  end
  return {
    status = 200,
    headers = { ["Content-Type"] = "text/event-stream" },
    chunked = true,
    chunks = chunks,
  }
end

function M.messages(req)
  return (req.json and req.json.messages) or {}
end

function M.system(req)
  local msgs = M.messages(req)
  if msgs[1] and msgs[1].role == "system" then return msgs[1].content or "" end
  return ""
end

function M.last_message(req)
  local msgs = M.messages(req)
  return msgs[#msgs]
end

function M.last_tool_content(req)
  local msgs = M.messages(req)
  for i = #msgs, 1, -1 do
    if msgs[i].role == "tool" then return msgs[i].content or "" end
  end
  return nil
end

function M.last_assistant_tool_result(req)
  -- Tool result immediately after the last assistant tool call.
  return M.last_tool_content(req)
end

return M
