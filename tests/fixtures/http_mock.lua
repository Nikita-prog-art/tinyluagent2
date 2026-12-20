local json = require("lib.json")
return function(req, state)
  if req.path == "/chunked" then
    return { status = 200, chunked = true, chunks = { "hel", "lo ", "chunked" } }
  elseif req.path == "/status" then
    return { status = 503, body = "upstream down" }
  elseif req.path == "/echo" then
    return { status = 201, body = { method = req.method, body = req.body, json = req.json, auth = req.headers["authorization"] } }
  elseif req.path == "/headers" then
    return { status = 200, body = { host = req.headers["host"], ua = req.headers["user-agent"] } }
  elseif req.path == "/slow" then
    require("lib.util").sleep(500)
    return { status = 200, body = "late" }
  elseif req.path == "/large" then
    local chunks = {}
    for i = 1, 500 do chunks[i] = string.rep("x", 1024) end
    return { status = 200, chunked = true, chunks = chunks }
  elseif req.path == "/drip" then
    return { status = 200, chunked = true, chunk_delay_ms = 80,
      chunks = { "a", "b", "c", "d", "e", "f" } }
  end
  return { status = 200, body = { ok = true, path = req.path } }
end
