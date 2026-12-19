local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    local resp = h.reply("FIRST")
    resp.body.usage.total_tokens = 256000
    return resp
  end
  local notices = 0
  for _, m in ipairs(h.messages(req)) do
    if m.role == "user" and tostring(m.content or ""):find("preparing for handoff", 1, true) then
      notices = notices + 1
    end
  end
  if notices ~= 1 then
    local resp = h.reply("NOTIFY_BAD:" .. notices)
    resp.body.usage.total_tokens = 2
    return resp
  end
  local resp = h.reply("NOTIFY_OK")
  resp.body.usage.total_tokens = 260000
  return resp
end
