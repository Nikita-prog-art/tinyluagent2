local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.tool_call("integration_reload", { path = os.getenv("TEST_INTEGRATION_V2") })
  elseif state.calls == 2 then
    return h.tool_call("integration_tool", {
      integration_name = "test",
      tool_name = "echo",
      arguments = { text = "ping" },
    })
  end
  local tool = h.last_tool_content(req) or ""
  if tool:find("v2:ping", 1, true) then return h.reply("RELOAD_OK") end
  return h.reply("RELOAD_BAD:" .. tool)
end
