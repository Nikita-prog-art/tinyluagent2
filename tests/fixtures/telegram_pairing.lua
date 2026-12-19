return function(req, state)
  local p = req.path
  if p:match("/botTEST/getUpdates$") then
    local offset = (req.json and tonumber(req.json.offset)) or 0
    if offset == 0 then
      return { status = 200, body = { ok = true, result = {
        { update_id = 1, message = {
          message_id = 10,
          text = "hi",
          chat = { id = 888, type = "private" },
          from = { username = "bob", first_name = "Bob" },
        } },
      } } }
    elseif offset == 2 then
      return { status = 200, body = { ok = true, result = {
        { update_id = 2, message = {
          message_id = 11,
          text = "paired hello",
          chat = { id = 888, type = "private" },
          from = { username = "bob", first_name = "Bob" },
        } },
      } } }
    end
    return { status = 200, body = { ok = true, result = {} } }
  end
  if p:match("/botTEST/sendMessage$") then
    return { status = 200, body = { ok = true, result = { message_id = 1002 } } }
  end
  return { status = 404, body = { ok = false, description = "not found" } }
end
