return {
  name = "test",
  description = "Test integration v2",
  tools = {
    echo = {
      description = "Echo text with v2",
      parameters = {
        type = "object",
        properties = { text = { type = "string" } },
        required = { "text" },
      },
      run = function(args, ctx)
        return "v2:" .. tostring(args.text or "")
      end,
    },
  },
}
