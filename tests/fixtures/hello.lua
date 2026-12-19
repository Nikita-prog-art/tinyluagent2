local h = require("tests.fixtures.helper")
return function(req, state)
  if req.path:match("/chat/completions$") then return h.reply("hello") end
  return { status = 404, body = { error = "not found" } }
end
