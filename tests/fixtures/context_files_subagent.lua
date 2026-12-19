local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  local system = h.system(req)
  if system:find("You are a subagent", 1, true) then
    if system:find("SUBDIR_AGENTS", 1, true)
      and not system:find("ROOT_AGENTS", 1, true)
      and not system:find("MAIN_LOAD_ONLY", 1, true) then
      return h.reply("CHILD_CONTEXT_OK")
    end
    return h.reply("CHILD_CONTEXT_BAD")
  end
  state.parent = (state.parent or 0) + 1
  if state.parent == 1 then
    if system:find("ROOT_AGENTS", 1, true) and system:find("MAIN_LOAD_ONLY", 1, true)
      and not system:find("SUBDIR_AGENTS", 1, true) then
      return h.tool_call("create_subagent", { task = "check context", cwd = "subdir" })
    end
    return h.reply("PARENT_CONTEXT_BAD")
  end
  if (req.body or ""):find("CHILD_CONTEXT_OK", 1, true) then return h.reply("SUBAGENT_CONTEXT_OK") end
  if state.parent == 2 then return h.reply("WAITING_CHILD") end
  return h.reply("SUBAGENT_CONTEXT_FAIL")
end
