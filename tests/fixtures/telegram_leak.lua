return function(req, state)
  return { status = 500, body = "upstream error at " .. tostring(req.path) }
end
