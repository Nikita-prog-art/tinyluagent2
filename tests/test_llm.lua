return function(T)
  local llm = require("lib.llm")
  local util = T.util

  T.section("llm")

  local function config(server, overrides)
    local c = {
      base_url = server.base_url,
      api_key = "unused",
      model = "mock-model",
      timeout_ms = 1000,
      stream = true,
      retries = 0,
      retry_delay_ms = 1,
      session_id = "test-session",
    }
    for k, v in pairs(overrides or {}) do c[k] = v end
    return c
  end

  T.test("SSE content deltas are accumulated and forwarded", function()
    T.with_server("tests/fixtures/llm_sse.lua", {}, function(server)
      local deltas = {}
      local r, err = llm.chat(config(server), {
        { role = "user", content = "hi" },
      }, nil, {
        on_delta = function(kind, text)
          deltas[#deltas + 1] = kind .. ":" .. text
        end,
      })
      T.assert_true(r ~= nil, err)
      T.assert_eq(r.message.content, "hello")
      T.assert_eq(r.finish_reason, "stop")
      T.assert_eq(r.streamed, true)
      T.assert_eq(r.usage.total_tokens, 3)
      T.assert_eq(table.concat(deltas, "|"), "content:hel|content:lo")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 1)
      T.assert_eq(log[1].json.stream, true)
      T.assert_eq(log[1].headers["x-safeproxy-session"], "test-session")
    end)
  end)

  T.test("SSE tool call deltas are merged across events", function()
    T.with_server("tests/fixtures/llm_sse_tool.lua", {}, function(server)
      local r, err = llm.chat(config(server), {
        { role = "user", content = "run shell" },
      }, nil, {})
      T.assert_true(r ~= nil, err)
      T.assert_eq(r.finish_reason, "tool_calls")
      T.assert_true(type(r.message.tool_calls) == "table")
      T.assert_eq(#r.message.tool_calls, 1)
      local tc = r.message.tool_calls[1]
      T.assert_eq(tc.id, "call_sse_1")
      T.assert_eq(tc["function"].name, "sh")
      T.assert_eq(tc["function"].arguments, '{"command":"echo sse-tool"}')
    end)
  end)

  T.test("SSE merges multiple tool calls in one response", function()
    T.with_server("tests/fixtures/llm_sse_tools_multi.lua", {}, function(server)
      local r, err = llm.chat(config(server), {
        { role = "user", content = "run two" },
      }, nil, {})
      T.assert_true(r ~= nil, err)
      T.assert_eq(r.finish_reason, "tool_calls")
      T.assert_eq(#r.message.tool_calls, 2)
      T.assert_eq(r.message.tool_calls[1].id, "call_sse_a")
      T.assert_eq(r.message.tool_calls[1]["function"].name, "sh")
      T.assert_eq(r.message.tool_calls[2].id, "call_sse_b")
      T.assert_eq(r.message.tool_calls[2]["function"].arguments, '{"command":"echo b"}')
    end)
  end)

  T.test("SSE error event is an error and retried", function()
    T.with_server("tests/fixtures/llm_sse_error.lua", {}, function(server)
      local r, err = llm.chat(config(server, { retries = 0 }), {
        { role = "user", content = "hi" },
      }, nil, {})
      T.assert_true(r == nil)
      T.assert_contains(err, "boom")
      T.assert_eq(#T.read_log(server.log), 1)
    end)
    T.with_server("tests/fixtures/llm_sse_error.lua", {}, function(server)
      local r, err = llm.chat(config(server, { retries = 1 }), {
        { role = "user", content = "hi" },
      }, nil, {})
      T.assert_true(r ~= nil, err)
      T.assert_eq(r.message.content, "FINAL")
      T.assert_eq(#T.read_log(server.log), 2)
    end)
  end)

  T.test("SSE null choices are rejected and retried", function()
    T.with_server("tests/fixtures/llm_sse_null_choice.lua", {}, function(server)
      local r, err = llm.chat(config(server, { retries = 1 }), {
        { role = "user", content = "hi" },
      }, nil, {})
      T.assert_true(r ~= nil, err)
      T.assert_eq(r.message.content, "FINAL")
      T.assert_eq(#T.read_log(server.log), 2)
    end)
  end)

  T.test("rejects duplicate tool_call ids and non-array tool_calls", function()
    T.with_server("tests/fixtures/llm_bad_tool_calls.lua", {}, function(server)
      local r1, err1 = llm.chat(config(server), {
        { role = "user", content = "duplicate" },
      }, nil, {})
      T.assert_true(r1 == nil)
      T.assert_contains(err1, "duplicate tool_call id")
      local r2, err2 = llm.chat(config(server), {
        { role = "user", content = "object" },
      }, nil, {})
      T.assert_true(r2 == nil)
      T.assert_contains(err2, "non-empty array")
    end)
  end)

  T.test("partial SSE stream is retried without duplicate deltas", function()
    T.with_server("tests/fixtures/llm_sse_interrupted.lua", {}, function(server)
      local deltas = {}
      local r, err = llm.chat(config(server, { retries = 1, retry_delay_ms = 1 }), {
        { role = "user", content = "hi" },
      }, nil, {
        on_delta = function(kind, text)
          deltas[#deltas + 1] = kind .. ":" .. text
        end,
      })
      T.assert_true(r ~= nil, err)
      T.assert_eq(r.message.content, "FINAL")
      T.assert_eq(table.concat(deltas, "|"), "content:FINAL")
      T.assert_eq(#T.read_log(server.log), 2)
    end)
  end)

  T.test("LLM retries a transient HTTP error and then succeeds", function()
    T.with_server("tests/fixtures/llm_retry.lua", {}, function(server)
      local r, err = llm.chat(config(server, { retries = 2, retry_delay_ms = 1 }), {
        { role = "user", content = "retry" },
      }, nil, {})
      T.assert_true(r ~= nil, err)
      T.assert_eq(r.message.content, "retried")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 2)
    end)
  end)

  T.test("LLM does not retry a non-retryable 400 response", function()
    T.with_server("tests/fixtures/llm_no_retry.lua", {}, function(server)
      local r, err = llm.chat(config(server, { retries = 5, retry_delay_ms = 1 }), {
        { role = "user", content = "bad" },
      }, nil, {})
      T.assert_true(r == nil)
      T.assert_contains(err, "LLM HTTP 400")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 1)
    end)
  end)

  T.test("stream=false still accepts a JSON completion response", function()
    T.with_server("tests/fixtures/hello.lua", {}, function(server)
      local r, err = llm.chat(config(server, { stream = false }), {
        { role = "user", content = "hi" },
      }, nil, {})
      T.assert_true(r ~= nil, err)
      T.assert_eq(r.message.content, "hello")
      T.assert_eq(r.streamed, false)
      local log = T.read_log(server.log)
      T.assert_eq(log[1].json.stream, false)
    end)
  end)
end
