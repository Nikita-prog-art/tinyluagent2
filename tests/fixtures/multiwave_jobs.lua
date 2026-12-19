local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  local c = state.calls
  if c == 1 then
    return h.tool_call("sh", {
      command = "sleep 0.3; printf JOB1",
      run_in_background = true,
    })
  elseif c == 2 then
    return h.reply("FIRST_DONE")
  elseif c == 3 then
    return h.tool_call("sh", {
      command = "sleep 0.3; printf JOB2",
      run_in_background = true,
    })
  elseif c == 4 then
    return h.reply("SECOND_FINAL")
  end
  return h.reply("ALL_JOBS_DONE")
end
