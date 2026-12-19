local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  local msgs = h.messages(req)
  local last = msgs[#msgs]
  local text = tostring(last and last.content or "")
  if text == "first" then return h.reply("FIRST_OK") end
  if text == "second" then
    local saw_first, saw_reply = false, false
    for _, m in ipairs(msgs) do
      if m.role == "user" and m.content == "first" then saw_first = true end
      if m.role == "assistant" and m.content == "FIRST_OK" then saw_reply = true end
    end
    if saw_first and saw_reply then return h.reply("RESUME_OK") end
    return h.reply("RESUME_BAD")
  end
  if text == "third" then
    local saw_first = false
    for _, m in ipairs(msgs) do
      if m.role == "user" and m.content == "first" then saw_first = true end
    end
    if not saw_first and #msgs == 2 then return h.reply("FRESH_OK") end
    return h.reply("FRESH_BAD")
  end
  return h.reply("UNKNOWN")
end
