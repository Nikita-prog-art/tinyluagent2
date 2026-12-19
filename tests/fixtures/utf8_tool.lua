local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.tool_call("sh", { command = "printf 'bad\\377'" })
  end
  return h.reply("UTF8_OK")
end
