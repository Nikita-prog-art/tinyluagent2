local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  local system = h.system(req)
  if system:find("You are a subagent", 1, true) then
    if not state.child_cwd then
      state.child_cwd = system:match("Working directory: ([^\n]+)")
      return h.tool_call("sh", { command = "pwd" })
    end
    local tool = h.last_tool_content(req) or ""
    if tool:find(state.child_cwd or "<none>", 1, true) and (state.child_cwd or ""):match("subdir$") then
      return h.reply("CHILD_CWD_OK")
    end
    return h.reply("CHILD_CWD_BAD:" .. tool)
  end
  state.parent = (state.parent or 0) + 1
  if state.parent == 1 then
    return h.tool_call("create_subagent", { task = "where am i", cwd = "subdir" })
  end
  local body = req.body or ""
  if body:find("CHILD_CWD_OK", 1, true) then return h.reply("CWD_OK") end
  if state.parent == 2 then return h.reply("WAITING_CWD") end
  return h.reply("CWD_MISSING")
end
