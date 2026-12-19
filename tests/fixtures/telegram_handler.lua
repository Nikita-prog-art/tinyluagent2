local h = require("tests.fixtures.helper")
local json = require("lib.json")
local function write_marker(path)
  if not path then return end
  local f = io.open(path, "wb")
  if f then f:write("1"); f:close() end
end
return function(req, state)
  local p = req.path
  if p:match("/chat/completions$") then
    state.chat = (state.chat or 0) + 1
    if state.chat == 1 then
      return h.tool_call("integration_tool", {
        integration_name = "telegram",
        tool_name = "send_message",
        arguments = { chat_id = "777", text = "reply from agent" },
      })
    end
    return h.reply("SENT")
  end
  if p:match("/botTEST/getUpdates$") then
    local offset = (req.json and tonumber(req.json.offset)) or 0
    if offset < 2 then
      return { status = 200, body = { ok = true, result = {
        { update_id = 1, message = {
          message_id = 10,
          text = "hello telegram",
          chat = { id = 777, type = "private" },
          from = { username = "alice", first_name = "Alice" },
        } },
      } } }
    end
    return { status = 200, body = { ok = true, result = {} } }
  end
  if p:match("/botTEST/sendMessage$") then
    local text = req.json and req.json.text or ""
    if text == "reply from agent" then write_marker(os.getenv("MOCK_MARKER")) end
    return { status = 200, body = { ok = true, result = { message_id = 1001 } } }
  end
  return { status = 404, body = { ok = false, description = "not found" } }
end
