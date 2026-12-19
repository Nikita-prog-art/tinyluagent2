local h = require("tests.fixtures.helper")
local util = require("lib.util")

return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  state.calls = (state.calls or 0) + 1
  local system = h.system(req)
  if state.calls == 1 then
    local a = system:find("AGENTS_V1", 1, true)
    local b = system:find("FIRST_V1", 1, true)
    local c = system:find("SECOND_V1", 1, true)
    if a and b and c and a < b and b < c then
      local ws = os.getenv("CONTEXT_TEST_WS")
      if ws then
        util.write_file(util.join(ws, "AGENTS.md"), "AGENTS_V2")
        util.write_file(util.join(ws, "first.md"), "FIRST_V2")
        util.write_file(util.join(ws, "second.md"), "SECOND_V2")
      end
      return h.tool_calls({
        { id = "call_ctx_write", name = "sh", args = { command = "printf 'CTX_HANDOFF' > handoff.md" } },
        { id = "call_ctx_handoff", name = "handoff", args = { file_path = "handoff.md" } },
      })
    end
    return h.reply("BAD_INITIAL")
  end
  local msgs = h.messages(req)
  if #msgs == 2 and msgs[2].role == "user" and msgs[2].content == "CTX_HANDOFF"
    and system:find("AGENTS_V2", 1, true) and system:find("FIRST_V2", 1, true)
    and system:find("SECOND_V2", 1, true)
    and not system:find("AGENTS_V1", 1, true)
    and not system:find("FIRST_V1", 1, true)
    and not system:find("SECOND_V1", 1, true) then
    return h.reply("RELOADED_OK")
  end
  return h.reply("NOT_RELOADED")
end
