local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  if state.calls == 1 then
    return h.tool_calls({
      { id = "call_hf_write", name = "sh", args = { command = "printf 'PERSISTED_HANDOFF' > handoff.md" } },
      { id = "call_hf_apply", name = "handoff", args = { file_path = "handoff.md" } },
    })
  end
  return { status = 400, body = { error = { message = "forced failure" } } }
end
