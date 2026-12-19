return {
  name = "test",
  description = "Test integration",
  tools = {
    echo = {
      description = "Echo text with :ok",
      parameters = {
        type = "object",
        properties = { text = { type = "string" } },
        required = { "text" },
      },
      run = function(args, ctx)
        return tostring(args.text or "") .. ":ok"
      end,
    },
  },
}
