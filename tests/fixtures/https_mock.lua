return function(req, state)
  return { status = 200, body = { ok = true, tls = true, path = req.path } }
end
