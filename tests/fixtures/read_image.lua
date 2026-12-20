local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  local msgs = h.messages(req)
  local last = msgs[#msgs] or {}
  local content = type(last.content) == "string" and last.content or ""
  if last.role == "user" and content == "show image" then
    return h.tool_call("read_image", { path = "pic.png" })
  end
  local saw_placeholder, saw_image = false, false
  for _, m in ipairs(msgs) do
    if m.role == "tool" and type(m.content) == "string"
      and m.content:find("Image loaded:", 1, true)
      and m.content:find("pic.png", 1, true)
      and not m.content:find("base64", 1, true) then
      saw_placeholder = true
    end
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
  if saw_placeholder and saw_image then return h.reply("IMAGE_OK") end
  return h.reply("IMAGE_MISSING")
end
