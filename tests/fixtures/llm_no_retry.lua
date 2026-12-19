local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.requests = (state.requests or 0) + 1
  return { status = 400, body = { error = "bad request" } }
end
