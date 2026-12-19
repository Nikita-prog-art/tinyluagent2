local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.requests = (state.requests or 0) + 1
  if state.requests == 1 then
    return { status = 503, body = { error = "temporary" } }
  end
  return h.reply("retried")
end
