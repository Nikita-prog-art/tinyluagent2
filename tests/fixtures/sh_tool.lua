local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.tool_call("sh", { command = "printf 'from-sh'" })
  end
  local tool = h.last_tool_content(req) or ""
  if tool:find("from-sh", 1, true) then return h.reply("SH_OK") end
  return h.reply("SH_BAD:" .. tool)
end
