-- Telegram integration: send_message tool, long-polling hook, and /pair flow.
local M = {}

M.name = "telegram"
M.description = "Telegram Bot API integration with send_message, polling and chat pairing."

local function now()
  return os.time()
end

local function trim(s)
  return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function load_state(ctx)
  local path = ctx.state_path("state.json")
  local state, serr = ctx.read_json(path)
  if type(state) ~= "table" then
    if ctx.file_exists and ctx.file_exists(path) then
      ctx.warn("cannot read Telegram state %s: %s", path, tostring(serr or "not a table"))
    end
    state = {}
  end
  state.offset = tonumber(state.offset) or 0
  if type(state.paired) ~= "table" then state.paired = {} end
  if type(state.pending) ~= "table" then state.pending = {} end
  return state
end

local function save_state(ctx)
  local t = ctx._telegram
  local ok, err = ctx.write_json(ctx.state_path("state.json"), t.state, true)
  if not ok then
    ctx.warn("cannot save state: %s", tostring(err))
  end
  return ok
end

local function redact_token(text, token)
  text = tostring(text or "")
  if type(token) ~= "string" or token == "" then return text end
  local out = {}
  local pos = 1
  while true do
    local i = text:find(token, pos, true)
    if not i then
      out[#out + 1] = text:sub(pos)
      break
    end
    out[#out + 1] = text:sub(pos, i - 1)
    out[#out + 1] = "<redacted>"
    pos = i + #token
  end
  return table.concat(out)
end

local function api_call(ctx, method, payload)
  local t = ctx._telegram
  local base = t.base or (ctx.env("TELEGRAM_API_BASE", "https://api.telegram.org") or "https://api.telegram.org"):gsub("/+$", "")
  local url = base .. "/bot" .. t.token .. "/" .. method
  local timeout_ms = tonumber(ctx.env("TELEGRAM_TIMEOUT_MS", "15000")) or 15000
  local body = ctx.json.encode(payload or {})
  local ok, res, err = pcall(function()
    return ctx.http.request({
      method = "POST",
      url = url,
      headers = { ["Content-Type"] = "application/json", ["Accept"] = "application/json" },
      body = body,
      timeout_ms = timeout_ms,
      connect_timeout_ms = tonumber(ctx.env("TELEGRAM_CONNECT_TIMEOUT_MS", "5000")) or 5000,
    })
  end)
  if not ok then
    return nil, redact_token("telegram transport error: " .. tostring(res), t.token)
  end
  if not res then
    return nil, redact_token("telegram transport error: " .. tostring(err), t.token)
  end
  if res.status < 200 or res.status >= 300 then
    local detail = res.body or ""
    if #detail > 500 then detail = detail:sub(1, 500) .. "..." end
    return nil, redact_token(string.format("telegram HTTP %d: %s", res.status, detail), t.token)
  end
  local dok, decoded = pcall(ctx.json.decode, res.body)
  if not dok or type(decoded) ~= "table" then
    return nil, "telegram returned invalid JSON"
  end
  if decoded.ok == false then
    return nil, redact_token("telegram: " .. tostring(decoded.description or "API error"), t.token)
  end
  return decoded.result
end

local function send_text(ctx, chat_id, text, extra)
  local payload = { chat_id = chat_id, text = text }
  if type(extra) == "table" then
    for k, v in pairs(extra) do payload[k] = v end
  end
  local result, err = api_call(ctx, "sendMessage", payload)
  if not result then return nil, err end
  return result
end

local function is_paired(ctx, chat_id)
  local t = ctx._telegram
  return t.state.paired[tostring(chat_id)] ~= nil
end

local function find_pending_for_chat(state, chat_id)
  chat_id = tostring(chat_id)
  local found_code, found
  for code, rec in pairs(state.pending) do
    if type(rec) == "table" and tostring(rec.chat_id) == chat_id then
      found_code, found = code, rec
    end
  end
  return found_code, found
end

local function issue_pairing_code(ctx, chat_id, meta)
  local t = ctx._telegram
  local state = t.state
  local current = now()
  local ttl = tonumber(ctx.env("TELEGRAM_PAIR_TTL_SECONDS", "600")) or 600
  local throttle = tonumber(ctx.env("TELEGRAM_PAIR_THROTTLE_MS", "30000")) or 30000
  local code, rec = find_pending_for_chat(state, chat_id)
  if code and rec and (tonumber(rec.expires_at) or 0) <= current then
    state.pending[code] = nil
    code, rec = nil, nil
  end
  if not code then
    -- Remove expired codes.
    for c, r in pairs(state.pending) do
      if type(r) ~= "table" or (tonumber(r.expires_at) or 0) <= current then
        state.pending[c] = nil
      end
    end
    repeat
      code = string.format("%06d", ctx.random_int(0, 999999))
    until not state.pending[code]
    rec = {
      chat_id = tostring(chat_id),
      username = meta.username or "",
      chat_type = meta.chat_type or "",
      created_at = current,
      expires_at = current + ttl,
      last_sent_at = 0,
    }
    state.pending[code] = rec
  end
  local last_sent = tonumber(rec.last_sent_at) or 0
  local current_ms = ctx.now_ms()
  if last_sent > current_ms then last_sent = 0 end
  if last_sent > 0 and (current_ms - last_sent) < throttle then
    return code, false
  end
  rec.last_sent_at = current_ms
  return code, true
end

local function handle_unpaired_message(ctx, chat_id, meta)
  local t = ctx._telegram
  local code, should_send = issue_pairing_code(ctx, chat_id, meta)
  if should_send then
    local ttl_min = math.floor((tonumber(ctx.env("TELEGRAM_PAIR_TTL_SECONDS", "600")) or 600) / 60)
    local text = string.format(
      "This bot is not paired.\nPairing code: %s\nAsk the operator to enter /pair %s in the agent console. The code expires in %d minutes.",
      code, code, ttl_min
    )
    local _, err = send_text(ctx, chat_id, text)
    if err then ctx.warn("cannot send pairing code: %s", tostring(err)) end
    ctx.log("pairing code issued to chat %s%s", tostring(chat_id),
      meta.username and meta.username ~= "" and (" (@" .. meta.username .. ")") or "")
  end
  save_state(ctx)
end

function M.init(ctx)
  local token = ctx.env("TELEGRAM_BOT_TOKEN")
  if not token or token == "" then
    return false, "TELEGRAM_BOT_TOKEN is required for the telegram integration"
  end
  local base = (ctx.env("TELEGRAM_API_BASE", "https://api.telegram.org")
    or "https://api.telegram.org"):gsub("/+$", "")
  local parsed, uerr = ctx.http.parse_url(base .. "/")
  if not parsed then
    return false, redact_token("invalid TELEGRAM_API_BASE: " .. tostring(uerr), token)
  end
  ctx._telegram = {
    token = token,
    base = base,
    state = load_state(ctx),
    last_poll_ms = nil,
    last_error_log_ms = nil,
  }
  return true
end

function M.poll(ctx)
  local t = ctx._telegram
  if not t then return end
  local interval = tonumber(ctx.env("TELEGRAM_POLL_INTERVAL_MS", "750")) or 750
  local current_ms = ctx.now_ms()
  if t.last_poll_ms and (current_ms - t.last_poll_ms) < interval then
    return
  end
  t.last_poll_ms = current_ms

  local state = t.state
  local result, err = api_call(ctx, "getUpdates", {
    offset = state.offset,
    timeout = 0,
    limit = 20,
    allowed_updates = { "message" },
  })
  if not result then
    if not t.last_error_log_ms or current_ms - t.last_error_log_ms >= 10000 then
      t.last_error_log_ms = current_ms
      ctx.warn("getUpdates failed: %s", tostring(err))
    end
    return
  end
  if type(result) ~= "table" then return end

  local changed = false
  for _, update in ipairs(result) do
    local uid = tonumber(update.update_id)
    local msg = update.message
    local text = msg and (msg.text or msg.caption)
    if msg and msg.chat and text then
      local chat_id = tostring(msg.chat.id)
      local meta = {
        username = msg.from and msg.from.username or "",
        first_name = msg.from and msg.from.first_name or "",
        chat_type = msg.chat.type or "",
        message_id = msg.message_id,
      }
      if is_paired(ctx, chat_id) then
        local trimmed = trim(text)
        if trimmed == "/start" then
          send_text(ctx, chat_id, "Paired and ready.")
        elseif trimmed == "/unpair" then
          send_text(ctx, chat_id, "Ask the operator to unpair this chat in the agent console.")
        else
          ctx.emit({
            source = "telegram",
            text = text,
            chat_id = chat_id,
            chat_type = meta.chat_type,
            username = meta.username,
            first_name = meta.first_name,
            message_id = meta.message_id,
          })
        end
      else
        handle_unpaired_message(ctx, chat_id, meta)
      end
      changed = true
    end
    if uid and uid >= state.offset then
      state.offset = uid + 1
      changed = true
    end
  end
  if changed then save_state(ctx) end
end

local function tool_send_message(args, ctx)
  if type(args) ~= "table" then return nil, "arguments must be an object" end
  local chat_id = args.chat_id
  local text = args.text
  if chat_id == nil or tostring(chat_id) == "" then return nil, "chat_id is required" end
  if type(text) ~= "string" or text == "" then return nil, "text must be a non-empty string" end
  chat_id = tostring(chat_id)
  if not is_paired(ctx, chat_id) and ctx.env("TELEGRAM_ALLOW_ANY_CHAT") ~= "1" then
    return nil, "chat " .. chat_id .. " is not paired; only paired chats can receive messages"
  end
  local extra = {}
  if type(args.parse_mode) == "string" and args.parse_mode ~= "" then
    extra.parse_mode = args.parse_mode
  end
  if args.reply_to_message_id ~= nil then
    extra.reply_to_message_id = tonumber(args.reply_to_message_id) or args.reply_to_message_id
  end
  if args.disable_notification ~= nil then
    extra.disable_notification = args.disable_notification == true
  end
  local result, err = send_text(ctx, chat_id, text, extra)
  if not result then return nil, err end
  return { ok = true, chat_id = chat_id, message_id = result.message_id }
end

local function command_pair(arg, ctx)
  local code = trim(arg)
  if code == "" then return "Usage: /pair <code>" end
  local t = ctx._telegram
  local state = t.state
  local rec = state.pending[code]
  if type(rec) ~= "table" then
    return "Error: unknown pairing code"
  end
  if (tonumber(rec.expires_at) or 0) <= now() then
    state.pending[code] = nil
    save_state(ctx)
    return "Error: pairing code expired"
  end
  local chat_id = tostring(rec.chat_id)
  state.paired[chat_id] = {
    paired_at = now(),
    username = rec.username or "",
    chat_type = rec.chat_type or "",
  }
  state.pending[code] = nil
  for c, r in pairs(state.pending) do
    if type(r) == "table" and tostring(r.chat_id) == chat_id then state.pending[c] = nil end
  end
  save_state(ctx)
  local _, err = send_text(ctx, chat_id, "Pairing complete. You can now send messages to the agent.")
  local label = chat_id
  if rec.username and rec.username ~= "" then label = label .. " (@" .. rec.username .. ")" end
  if err then
    return "Paired Telegram chat " .. label .. " (confirmation message failed: " .. tostring(err) .. ")"
  end
  return "Paired Telegram chat " .. label .. "."
end

local function command_unpair(arg, ctx)
  local chat_id = trim(arg)
  if chat_id == "" then return "Usage: /unpair <chat_id>" end
  local t = ctx._telegram
  local state = t.state
  if state.paired[chat_id] == nil then
    return "Error: chat " .. chat_id .. " is not paired"
  end
  state.paired[chat_id] = nil
  for c, r in pairs(state.pending) do
    if type(r) == "table" and tostring(r.chat_id) == chat_id then state.pending[c] = nil end
  end
  save_state(ctx)
  local _, err = send_text(ctx, chat_id, "This chat has been unpaired.")
  if err then
    return "Unpaired Telegram chat " .. chat_id .. " (notification failed: " .. tostring(err) .. ")"
  end
  return "Unpaired Telegram chat " .. chat_id .. "."
end

local function command_pairs(arg, ctx)
  local t = ctx._telegram
  local ids = {}
  for id in pairs(t.state.paired) do ids[#ids + 1] = id end
  table.sort(ids)
  if #ids == 0 then return "No paired Telegram chats." end
  local lines = { "Paired Telegram chats:" }
  for _, id in ipairs(ids) do
    local rec = t.state.paired[id]
    local line = "- " .. id
    if type(rec) == "table" and rec.username and rec.username ~= "" then
      line = line .. " (@" .. rec.username .. ")"
    end
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n")
end

M.tools = {
  send_message = {
    description = "Send a Telegram message to a paired chat. Use the chat_id from the incoming Telegram message metadata.",
    parameters = {
      type = "object",
      properties = {
        chat_id = { type = "string", description = "Target chat id from the incoming Telegram message." },
        text = { type = "string", description = "Message text." },
        parse_mode = { type = "string", description = "Optional Telegram parse_mode (HTML or MarkdownV2)." },
        reply_to_message_id = { type = "integer", description = "Optional message id to reply to." },
        disable_notification = { type = "boolean", description = "Optional silent send." },
      },
      required = { "chat_id", "text" },
    },
    run = tool_send_message,
  },
}

M.commands = {
  pair = {
    description = "Approve a Telegram pairing code (code is sent to the user in Telegram).",
    run = command_pair,
  },
  unpair = {
    description = "Remove a Telegram chat from paired chats.",
    run = command_unpair,
  },
  pairs = {
    description = "List paired Telegram chats.",
    run = command_pairs,
  },
}

function M.stop(ctx)
  local t = ctx._telegram
  if t then save_state(ctx) end
end

return M
