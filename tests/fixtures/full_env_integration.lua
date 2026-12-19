return {
  name = "fullenv",
  tools = {
    env = {
      description = "Check the Lua environment available to integrations",
      parameters = { type = "object", properties = {} },
      run = function(args, ctx)
        return tostring(io ~= nil) .. ":" .. tostring(os.execute ~= nil)
          .. ":" .. tostring(require ~= nil) .. ":" .. tostring(loadfile ~= nil)
      end,
    },
  },
}
