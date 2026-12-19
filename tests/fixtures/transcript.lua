local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    local resp = h.tool_call("sh", { command = "printf hi" })
    resp.body.choices[1].message.reasoning_content = "THINK_TRANSCRIPT"
    return resp
  end
  local resp = h.reply("TRANSCRIPT_DONE")
  resp.body.choices[1].message.reasoning_content = "FINAL_REASONING"
  return resp
end
