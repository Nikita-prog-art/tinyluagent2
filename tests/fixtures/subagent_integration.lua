local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  if h.system(req):find("You are a subagent", 1, true) then
    local marker = os.getenv("MOCK_MARKER")
    if marker then
      local f = io.open(marker, "wb")
      if f then f:write("1"); f:close() end
    end
    return h.reply("42")
  end
  state.parent = (state.parent or 0) + 1
  if state.parent == 1 then
    return h.tool_call("create_subagent", { task = "say 42", fork = false })
  end
  local body = req.body or ""
  if body:find("Subagent sa_", 1, true) and body:find("42", 1, true) then
    return h.reply("DONE")
  end
  return h.reply("WAITING")
end
