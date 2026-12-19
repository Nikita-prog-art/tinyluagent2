local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.tool_call("sh", {
      command = "echo bg-done",
      run_in_background = true,
    })
  end
  local body = req.body or ""
  if body:find("Background job", 1, true) and body:find("bg-done", 1, true) then
    return h.reply("BG_OK")
  end
  return h.reply("WAITING")
end
