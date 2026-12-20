local http = require("lib.http")
local json = require("lib.json")
local util = require("lib.util")

local M = {}

function M.defaults()
  local stream_env = tostring(util.getenv("AGENT_STREAM", "1")):lower()
  return {
    base_url = util.getenv("OPENAI_BASE_URL", "http://127.0.0.1:8787/v1"),
    api_key = util.getenv("OPENAI_API_KEY", "unused"),
    model = util.getenv("OPENAI_MODEL", util.getenv("AGENT_MODEL", "deepseek-chat")),
    timeout_ms = tonumber(util.getenv("AGENT_LLM_TIMEOUT_MS", "120000")) or 120000,
    max_tokens = tonumber(util.getenv("AGENT_MAX_TOKENS", "")),
    stream = not (stream_env == "0" or stream_env == "false" or stream_env == "no" or stream_env == "off"),
    retries = tonumber(util.getenv("AGENT_LLM_RETRIES", "2")) or 2,
    retry_delay_ms = tonumber(util.getenv("AGENT_LLM_RETRY_DELAY_MS", "200")) or 200,
  }
end

local function api_error_message(err)
  if err == nil or err == json.null then return nil end
  if type(err) == "table" then
    local etype = type(err.type) == "string" and err.type or nil
    local msg = type(err.message) == "string" and err.message or nil
    if etype and msg then return etype .. ": " .. msg end
    if msg then return msg end
    if etype then return etype end
    return "unknown API error"
  end
  return tostring(err)
end

local function transport_retryable(err)
  local msg = tostring(err or "")
  for _, needle in ipairs({
    "invalid URL", "unsupported URL", "missing host in URL", "invalid port in URL",
    "newline in URL", "http method must", "certificate verification failed",
    "TLS handshake failed", "cannot enable TLS", "header names and values",
    "invalid character in header", "cannot load libcrypto", "cannot load libssl",
    "cannot load default CA certificates", "OpenSSL libraries are unavailable",
    "SSL_CTX_new failed", "TLS_client_method failed", "SSL_new failed",
    "SSL_set_fd failed", "cannot enable TLS IP verification", "response too large",
  }) do
    if msg:find(needle, 1, true) then return false end
  end
  return true
end

local function endpoint(base_url)
  local url = (base_url or ""):gsub("/+$", "")
  if url:match("/chat/completions$") then return url end
  return url .. "/chat/completions"
end

local function normalize_message(msg)
  if type(msg) ~= "table" then return nil, "LLM returned no message object" end
  local content = msg.content
  if content == json.null or content == nil then content = "" end
  if type(content) ~= "string" then
    return nil, "LLM message.content is not a string"
  end
  local out = { role = "assistant", content = content }
  if type(msg.reasoning_content) == "string" then
    out.reasoning_content = msg.reasoning_content
  end
  local tcs = msg.tool_calls
  if tcs and tcs ~= json.null then
    if type(tcs) ~= "table" or not json.is_array(tcs) or #tcs == 0 then
      return nil, "LLM message.tool_calls must be a non-empty array"
    end
    local normalized = {}
    local seen_ids = {}
    for i, tc in ipairs(tcs) do
      if type(tc) ~= "table" or json.is_array(tc) then
        return nil, "invalid tool_call entry"
      end
      local fn = tc["function"]
      if type(fn) ~= "table" or json.is_array(fn) then
        return nil, "tool_call has no function"
      end
      local name = fn.name
      if type(name) ~= "string" or name == "" then return nil, "tool_call has no name" end
      local args = fn.arguments
      if args == nil or args == json.null then
        args = "{}"
      elseif type(args) == "table" then
        args = json.encode(args)
      elseif type(args) ~= "string" then
        return nil, "tool_call arguments is not a string"
      end
      local provided_id = tc.id
      if provided_id ~= nil and provided_id ~= json.null then
        if type(provided_id) ~= "string" or provided_id == "" then
          return nil, "tool_call id must be a non-empty string"
        end
      else
        provided_id = nil
      end
      local id = provided_id
      if id then
        if seen_ids[id] then
          return nil, "LLM response has duplicate tool_call id: " .. id
        end
      else
        id = "call_" .. tostring(i)
        local suffix = 1
        while seen_ids[id] do
          suffix = suffix + 1
          id = "call_" .. tostring(i) .. "_" .. tostring(suffix)
        end
      end
      seen_ids[id] = true
      normalized[#normalized + 1] = {
        id = id,
        type = "function",
        ["function"] = { name = name, arguments = args },
      }
    end
    if #normalized > 0 then out.tool_calls = normalized end
  end
  return out
end

local function new_sse_parser(on_delta)
  local parser = {
    buf = "",
    data_lines = {},
    event = nil,
    saw_event = false,
    saw_choice = false,
    done = false,
    error = nil,
    content = "",
    reasoning = "",
    tool_calls = {},
    finish_reason = nil,
    usage = nil,
    model = nil,
    on_delta = on_delta,
  }

  function parser:_object(obj)
    if obj.error ~= nil and obj.error ~= json.null then
      self.error = "API error event: " .. tostring(api_error_message(obj.error))
      return
    end
    if type(obj.model) == "string" then self.model = obj.model end
    if type(obj.usage) == "table" and obj.usage ~= json.null then self.usage = obj.usage end
    local choices = obj.choices
    if type(choices) ~= "table" or choices == json.null then return end
    for _, choice in ipairs(choices) do
      if type(choice) == "table" and choice ~= json.null then
        if choice.finish_reason ~= nil and choice.finish_reason ~= json.null then
          self.finish_reason = choice.finish_reason
        end
        local delta = choice.delta
        if type(delta) ~= "table" or delta == json.null then
          if type(choice.message) == "table" and choice.message ~= json.null then
            delta = choice.message
          else
            delta = nil
          end
        end
        if delta then
          self.saw_choice = true
          if type(delta.content) == "string" and delta.content ~= "" then
            self.content = self.content .. delta.content
            if self.on_delta then self.on_delta("content", delta.content) end
          end
          if type(delta.reasoning_content) == "string" and delta.reasoning_content ~= "" then
            self.reasoning = self.reasoning .. delta.reasoning_content
            if self.on_delta then self.on_delta("reasoning", delta.reasoning_content) end
          end
          if type(delta.tool_calls) == "table" and delta.tool_calls ~= json.null then
            for i, tc in ipairs(delta.tool_calls) do
              if type(tc) == "table" then
                local idx = tonumber(tc.index) or (i - 1)
                local entry = self.tool_calls[idx]
                if not entry then
                  entry = { id = "", type = "function", name = "", arguments = "" }
                  self.tool_calls[idx] = entry
                end
                if type(tc.id) == "string" and tc.id ~= "" then entry.id = tc.id end
                if type(tc.type) == "string" and tc.type ~= "" then entry.type = tc.type end
                local fn = tc["function"]
                if type(fn) == "table" then
                  if type(fn.name) == "string" then entry.name = entry.name .. fn.name end
                  if type(fn.arguments) == "string" then
                    entry.arguments = entry.arguments .. fn.arguments
                  end
                end
              end
            end
          end
        end
      end
    end
  end

  function parser:_dispatch()
    if #self.data_lines == 0 then return end
    local data = table.concat(self.data_lines, "\n")
    self.data_lines = {}
    if data == "" then return end
    if data == "[DONE]" or data:match("^%[DONE%]%s*$") then
      self.done = true
      return
    end
    local ok, obj = pcall(json.decode, data)
    if not ok or type(obj) ~= "table" or obj == json.null then
      self.error = "invalid SSE event JSON"
      return
    end
    self.saw_event = true
    self:_object(obj)
  end

  function parser:_line(line)
    if line == "" then
      self:_dispatch()
      return
    end
    if line:sub(1, 1) == ":" then return end
    local field, value = line:match("^([^:]+):%s?(.*)$")
    if not field then return end
    if field == "data" then
      self.data_lines[#self.data_lines + 1] = value
    elseif field == "event" then
      self.event = value
    end
  end

  function parser:feed(chunk)
    if self.error or self.done then return end
    self.buf = self.buf .. chunk
    while true do
      local nl = self.buf:find("\n", 1, true)
      if not nl then break end
      local line = self.buf:sub(1, nl - 1)
      self.buf = self.buf:sub(nl + 1)
      if line:sub(-1) == "\r" then line = line:sub(1, -2) end
      self:_line(line)
      if self.error or self.done then break end
    end
  end

  function parser:finish()
    if self.error then return end
    if self.buf ~= "" then
      local line = self.buf
      self.buf = ""
      if line:sub(-1) == "\r" then line = line:sub(1, -2) end
      self:_line(line)
    end
    if not self.error and not self.done then self:_dispatch() end
  end

  return parser
end

local function parser_message(parser)
  local msg = { role = "assistant", content = parser.content }
  if parser.reasoning ~= "" then msg.reasoning_content = parser.reasoning end
  local indexes = {}
  for idx in pairs(parser.tool_calls) do indexes[#indexes + 1] = idx end
  table.sort(indexes)
  if #indexes > 0 then
    local tcs = {}
    for i, idx in ipairs(indexes) do
      local tc = parser.tool_calls[idx]
      tcs[#tcs + 1] = {
        id = tc.id ~= "" and tc.id or ("call_sse_" .. tostring(i)),
        type = tc.type ~= "" and tc.type or "function",
        ["function"] = {
          name = tc.name,
          arguments = tc.arguments ~= "" and tc.arguments or "{}",
        },
      }
    end
    msg.tool_calls = tcs
  end
  return normalize_message(msg)
end

local function retryable_status(status)
  return status == 408 or status == 409 or status == 425 or status == 429 or status >= 500
end

local function prepare_messages(messages, images)
  local out = {}
  for i = 1, #messages do
    local m = messages[i]
    if type(m) == "table" and (m.image_id ~= nil or m.image_path ~= nil) then
      local img = m.image_id and type(images) == "table" and images[m.image_id] or nil
      if type(img) == "table" and type(img.data_url) == "string" then
        out[#out + 1] = {
          role = "user",
          content = {
            { type = "text", text = tostring(m.content or "") },
            { type = "image_url", image_url = { url = img.data_url } },
          },
        }
      else
        -- Image bytes live only in RAM. After handoff/reset or a process
        -- restart, report the placeholder as unloaded and never re-read the
        -- (possibly changed) file from disk.
        local path = type(m.image_path) == "string" and m.image_path ~= "" and m.image_path or nil
        local text
        if path then
          text = string.format("[Image was unloaded: %s]", path)
        else
          text = tostring(m.content or "")
        end
        out[#out + 1] = { role = "user", content = text }
      end
    else
      out[#out + 1] = m
    end
  end
  return out
end

-- Calls an OpenAI-compatible /chat/completions endpoint via safeproxy.
-- Uses SSE streaming when the server returns text/event-stream, and falls back
-- to a normal JSON completion response otherwise.
function M.chat(config, messages, tools, opts)
  opts = opts or {}
  local use_stream = config.stream ~= false
  local prepared = prepare_messages(messages, opts.images)
  local payload = {
    model = config.model,
    messages = prepared,
    stream = use_stream,
  }
  if use_stream then
    payload.stream_options = { include_usage = true }
  end
  if config.max_tokens then payload.max_tokens = config.max_tokens end
  if tools and #tools > 0 then
    payload.tools = tools
    payload.tool_choice = "auto"
  end
  local ok_encode, body = pcall(json.encode, payload)
  if not ok_encode then return nil, "cannot encode LLM request: " .. tostring(body) end

  local headers = {
    ["Content-Type"] = "application/json",
    ["Accept"] = "application/json, text/event-stream",
  }
  if config.api_key and config.api_key ~= "" then
    headers["Authorization"] = "Bearer " .. config.api_key
  end
  if config.session_id and config.session_id ~= "" then
    headers["x-safeproxy-session"] = config.session_id
  end

  local live_delta = opts.live_delta == true
  local current_deltas = {}
  local function delta_handler()
    if not opts.on_delta then return nil end
    if live_delta then return opts.on_delta end
    return function(kind, text)
      current_deltas[#current_deltas + 1] = { kind, text }
    end
  end

  local retries = tonumber(opts.retries) or tonumber(config.retries)
  if retries == nil then retries = 2 end
  if retries < 0 then retries = 0 end
  local attempts = math.floor(retries) + 1
  local retry_delay_ms = math.max(0, tonumber(opts.retry_delay_ms) or tonumber(config.retry_delay_ms) or 200)

  local function attempt_request()
    if util.shutdown_signal() ~= 0 then return nil, "shutdown requested", false end
    local parser = new_sse_parser(delta_handler())
    local sse_mode = false
    local res, err = http.request({
      method = "POST",
      url = endpoint(config.base_url),
      headers = headers,
      body = body,
      timeout_ms = opts.timeout_ms or config.timeout_ms,
      connect_timeout_ms = opts.connect_timeout_ms or math.min(tonumber(config.timeout_ms) or 120000, 5000),
      on_headers = function(resp_headers, status)
        if status >= 200 and status < 300 then
          local ctype = tostring(resp_headers["content-type"] or ""):lower()
          if ctype:find("text/event-stream", 1, true) then sse_mode = true end
        end
      end,
      on_body_chunk = function(chunk)
        if sse_mode and not parser.error then parser:feed(chunk) end
      end,
    })
    if util.shutdown_signal() ~= 0 then return nil, "shutdown requested", false end
    if not res then
      return nil, "LLM request failed: " .. tostring(err), transport_retryable(err)
    end
    if res.status < 200 or res.status >= 300 then
      local detail = util.truncate(res.body or "", 2000)
      return nil, string.format("LLM HTTP %d: %s", res.status, detail), retryable_status(res.status)
    end

    if not sse_mode and type(res.body) == "string" and res.body:match("^%s*data:") then
      parser:feed(res.body)
      sse_mode = true
    end
    if sse_mode then
      parser:finish()
      if parser.error then
        return nil, "LLM SSE error: " .. tostring(parser.error), true
      end
      if not parser.saw_event then
        return nil, "LLM SSE response contained no data events", true
      end
      if not parser.saw_choice then
        return nil, "LLM SSE response contained no valid choices", true
      end
      if not parser.done then
        return nil, "LLM SSE stream ended before [DONE]", true
      end
      if parser.finish_reason == "length" then
        return nil, "LLM response truncated (finish_reason=length)", false
      end
      local message, merr = parser_message(parser)
      if not message then return nil, "LLM response: " .. tostring(merr), false end
      return {
        message = message,
        finish_reason = parser.finish_reason,
        usage = parser.usage,
        model = parser.model,
        streamed = true,
        raw = { sse = true, done = parser.done },
      }, nil, false
    end

    local ok, decoded = pcall(json.decode, res.body)
    if not ok then return nil, "LLM returned invalid JSON: " .. tostring(decoded), false end
    if type(decoded) ~= "table" or decoded == json.null then return nil, "LLM returned non-object JSON", false end
    if decoded.error ~= nil and decoded.error ~= json.null then
      return nil, "LLM API error: " .. tostring(api_error_message(decoded.error)), true
    end
    local choices = decoded.choices
    if type(choices) ~= "table" or #choices == 0 then
      return nil, "LLM response has no choices: " .. util.truncate(res.body or "", 1000), false
    end
    local choice = choices[1]
    if type(choice) ~= "table" then return nil, "LLM response has malformed choice", false end
    if choice.finish_reason == "length" then
      return nil, "LLM response truncated (finish_reason=length)", false
    end
    local message, merr = normalize_message(choice.message)
    if not message then return nil, "LLM response: " .. tostring(merr), false end
    return {
      message = message,
      finish_reason = choice.finish_reason,
      usage = decoded.usage,
      model = decoded.model,
      streamed = false,
      raw = decoded,
    }, nil, false
  end

  local last_result, last_err
  for attempt = 1, attempts do
    if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
    current_deltas = {}
    if opts.on_attempt_start then opts.on_attempt_start(attempt) end
    local started = util.now_ms()
    local result, err, retryable = attempt_request()
    if result then
      if opts.on_attempt_success then opts.on_attempt_success(attempt) end
      if not live_delta and opts.on_delta then
        for _, delta in ipairs(current_deltas) do
          opts.on_delta(delta[1], delta[2])
        end
      end
      result.elapsed_ms = util.now_ms() - started
      return result
    end
    if opts.on_attempt_failed then opts.on_attempt_failed(attempt) end
    last_err = err
    last_result = nil
    if not retryable or attempt >= attempts then break end
    local delay = math.min(retry_delay_ms * attempt, 5000)
    util.warn("LLM request attempt %d/%d failed: %s; retrying in %dms",
      attempt, attempts, tostring(err), delay)
    if delay > 0 then util.sleep(delay) end
    if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
  end
  return last_result, last_err
end

return M
