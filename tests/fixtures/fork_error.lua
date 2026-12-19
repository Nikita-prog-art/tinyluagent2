local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  if h.system(req):find("You are a subagent", 1, true) then
    return h.reply("UNEXPECTED_SUBAGENT")
  end
  state.parent = (state.parent or 0) + 1
  if state.parent == 1 then
    return h.tool_call("create_subagent", { task = "should not start", fork = true })
  end
  local tool = h.last_tool_content(req) or ""
  if tool:find("fork=true is not supported", 1, true) then return h.reply("FORK_REJECTED") end
  return h.reply("FORK_BAD:" .. tool)
end
