local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.tool_call("sh", {
      command = "sleep 0.5; printf late-timeout-output",
      wait_ms = 50,
    })
  end
  if state.calls == 2 then
    local tool = h.last_tool_content(req) or ""
    if tool:find("background job", 1, true) and tool:find("moved to background", 1, true) then
      return h.reply("JOB_MOVED")
    end
    return h.reply("NOT_MOVED:" .. tool)
  end
  local body = req.body or ""
  if body:find("late-timeout-output", 1, true) then return h.reply("BG_TIMEOUT_OK") end
  return h.reply("NO_NOTIFICATION")
end
