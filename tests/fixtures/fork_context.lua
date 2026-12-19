local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  if h.system(req):find("You are a subagent", 1, true) then
    local body = req.body or ""
    if body:find("SECRET_CTX", 1, true) and body:find("child task", 1, true) then
      return h.reply("CHILD_SAW_CTX")
    end
    return h.reply("CHILD_NO_CTX")
  end
  state.parent = (state.parent or 0) + 1
  if state.parent == 1 then
    return h.tool_call("create_subagent", { task = "child task", fork = true })
  end
  local body = req.body or ""
  if body:find("Subagent sa_", 1, true) and body:find("CHILD_SAW_CTX", 1, true) then
    return h.reply("FORK_OK")
  end
  return h.reply("FORK_BAD")
end
