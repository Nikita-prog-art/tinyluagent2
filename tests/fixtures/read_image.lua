local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  local msgs = h.messages(req)
  local last = msgs[#msgs] or {}
  local text = type(last.content) == "string" and last.content or ""
  if last.role == "user" and text == "show image" then
    return h.tool_call("read_image", { path = "pic.png" })
  end
  if last.role == "user" and text == "again" then
    return h.reply("RESUMED_NO_IMAGE")
  end
  local saw_image = false
  for _, m in ipairs(msgs) do
    if m.role == "user" and type(m.content) == "table" then
      for _, part in ipairs(m.content) do
        if type(part) == "table" and part.type == "image_url"
          and type(part.image_url) == "table"
          and tostring(part.image_url.url):match("^data:image/png;base64,") then
          saw_image = true
        end
      end
    end
  end
  if last.role == "user" and type(last.content) == "table" then
    if saw_image then
      return h.tool_call("sh", { command = "cp changed.png pic.png" })
    end
    return h.reply("IMAGE_MISSING")
  end
  if last.role == "tool" then
    if saw_image then return h.reply("IMAGE_OK") end
    return h.reply("IMAGE_MISSING")
  end
  return h.reply("IMAGE_MISSING")
end
