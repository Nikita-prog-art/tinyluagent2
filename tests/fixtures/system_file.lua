local h = require("tests.fixtures.helper")
return function(req, state)
  if not req.path:match("/chat/completions$") then return { status = 404, body = { error = "not found" } } end
  if h.system(req):find("SYSFILE_WS_OK", 1, true) then return h.reply("SYSTEM_FILE_OK") end
  return h.reply("SYSTEM_FILE_MISSING")
end
