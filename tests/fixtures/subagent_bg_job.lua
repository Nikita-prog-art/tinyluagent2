local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  if h.system(req):find("You are a subagent", 1, true) then
    local msgs = h.messages(req)
    local last = msgs[#msgs] or {}
    local content = tostring(last.content or "")
    if last.role == "user" and content:find("[Background job", 1, true)
      and content:find("BG_JOB_VALUE", 1, true) then
      return h.reply("CHILD_BG_OK")
    end
    if last.role == "tool" and content:find("background job", 1, true) then
      return h.reply("CHILD_TOO_EARLY")
    end
    if last.role == "user" and content == "run bg" then
      return h.tool_call("sh", {
        command = "sleep 0.4; printf BG_JOB_VALUE",
        run_in_background = true,
      })
    end
    return h.reply("CHILD_BAD")
  end
  local msgs = h.messages(req)
  local last = msgs[#msgs] or {}
  local content = tostring(last.content or "")
  if last.role == "user" and content == "delegate bg" then
    return h.tool_call("create_subagent", { task = "run bg" })
  end
  if last.role == "tool" and content:find("Started subagent", 1, true) then
    return h.reply("WAITING_BG")
  end
  if last.role == "user" and content:find("[Subagent ", 1, true)
    and content:find("CHILD_BG_OK", 1, true) then
    return h.reply("PARENT_BG_OK")
  end
  return h.reply("PARENT_BAD")
end
