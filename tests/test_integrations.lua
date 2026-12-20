return function(T)
  local IntegrationManager = require("lib.integrations")
  local util = T.util

  T.section("integrations")
  T.test("loads, describes, calls and reloads a Lua integration", function()
    local ws = T.tmp_dir("integrations-ws")
    local state = util.join(ws, ".agent/integrations")
    local manager = IntegrationManager.new({ workspace = ws, state_dir = state })
    local v1 = util.join(T.root, "tests/fixtures/test_integration.lua")
    local v2 = util.join(T.root, "tests/fixtures/test_integration_v2.lua")
    local entry, err = manager:load_path(v1)
    T.assert_true(entry ~= nil, err)
    T.assert_eq(entry.name, "test")
    T.assert_contains(manager:describe(), "test: echo(text)")
    T.assert_eq(manager:call_tool("test", "echo", { text = "ping" }), "ping:ok")
    local missing, merr = manager:call_tool("test", "nope", {})
    T.assert_true(missing == nil)
    T.assert_contains(merr, "unknown tool")

    local entry2, err2 = manager:reload(v2)
    T.assert_true(entry2 ~= nil, err2)
    T.assert_eq(manager:call_tool("test", "echo", { text = "ping" }), "v2:ping")
    T.assert_eq(#manager:names(), 1)

    local bad_entry, bad_err = manager:load_path("does/not/exist")
    T.assert_true(bad_entry == nil)
    T.assert_contains(bad_err, "not found")

    manager:stop_all()
    T.assert_eq(#manager:names(), 0)
  end)

  T.test("reload stops old module before new init and validates parameters", function()
    local ws = T.tmp_dir("integrations-reload-order")
    local manager = IntegrationManager.new({
      workspace = ws,
      state_dir = util.join(ws, ".agent/integrations"),
    })
    local v1 = util.join(ws, "order_v1.lua")
    local v2 = util.join(ws, "order_v2.lua")
    assert(util.write_file(v1, [[
return {
  name = "order",
  init = function(ctx)
    ctx.write_json(ctx.state_path("state.json"), { value = "initial" })
  end,
  stop = function(ctx)
    ctx.write_json(ctx.state_path("state.json"), { value = "stopped" })
  end,
}
]]))
    assert(util.write_file(v2, [[
return {
  name = "order",
  init = function(ctx)
    ctx.write_json(ctx.state_path("state.json"), { value = "new" })
  end,
}
]]))
    local entry, err = manager:load_path(v1)
    T.assert_true(entry ~= nil, err)
    local ok, err2 = manager:reload(v2)
    T.assert_true(ok ~= nil, err2)
    local state = util.read_json_file(util.join(ws, ".agent/integrations/order/state.json"))
    T.assert_eq(state and state.value, "new")
    manager:stop_all()

    local bad = util.join(ws, "bad_params.lua")
    assert(util.write_file(bad, [[
return {
  name = "badparams",
  tools = {
    bad = {
      run = function() return "ok" end,
      parameters = { type = "object", required = "x" },
    },
  },
}
]]))
    local bad_entry, bad_err = manager:load_path(bad)
    T.assert_true(bad_entry == nil)
    T.assert_contains(bad_err, "required")
  end)

  T.test("reload stops old module before executing new top-level code", function()
    local ws = T.tmp_dir("integrations-top-level-order")
    local manager = IntegrationManager.new({
      workspace = ws,
      state_dir = util.join(ws, ".agent/integrations"),
    })
    local log_path = util.join(ws, "order.log")
    local integration_path = util.join(ws, "order.lua")
    local function source(tag)
      return string.format([[
local function append(v)
  local f = assert(io.open(%q, "ab"))
  f:write(v .. "\n")
  f:close()
end
append("top-%s")
return {
  name = "order",
  init = function() append("init-%s") end,
  stop = function() append("stop-%s") end,
}
]], log_path, tag, tag, tag)
    end
    assert(util.write_file(integration_path, source("1")))
    local entry, err = manager:load_path(integration_path)
    T.assert_true(entry ~= nil, err)
    assert(util.write_file(integration_path, source("2")))
    local entry2, err2 = manager:reload(integration_path)
    T.assert_true(entry2 ~= nil, err2)
    manager:stop_all()
    local events = {}
    for line in (util.read_file(log_path) or ""):gmatch("[^\n]+") do events[#events + 1] = line end
    T.assert_eq(table.concat(events, ","), "top-1,init-1,stop-1,top-2,init-2,stop-2")
  end)

  T.test("loads integration from a directory with integration.lua or init.lua", function()
    local ws = T.tmp_dir("integrations-directory")
    local manager = IntegrationManager.new({
      workspace = ws,
      state_dir = util.join(ws, ".agent/integrations"),
    })
    local source = assert(util.read_file(util.join(T.root, "tests/fixtures/test_integration.lua")))
    local dir1 = util.join(ws, "dir-integration")
    local dir2 = util.join(ws, "dir-init")
    assert(util.mkdir_p(dir1))
    assert(util.mkdir_p(dir2))
    assert(util.write_file(util.join(dir1, "integration.lua"), source))
    assert(util.write_file(util.join(dir2, "init.lua"), source))
    local entry, err = manager:load_path(dir1)
    T.assert_true(entry ~= nil, err)
    T.assert_eq(manager:call_tool("test", "echo", { text = "ping" }), "ping:ok")
    manager:stop_all()
    local entry2, err2 = manager:load_path(dir2)
    T.assert_true(entry2 ~= nil, err2)
    T.assert_eq(manager:call_tool("test", "echo", { text = "ping" }), "ping:ok")
    manager:stop_all()
  end)

  T.test("integration returning false, err becomes a tool error", function()
    local ws = T.tmp_dir("integrations-false-error")
    local manager = IntegrationManager.new({
      workspace = ws,
      state_dir = util.join(ws, ".agent/integrations"),
    })
    local path = util.join(ws, "false_err.lua")
    assert(util.write_file(path, [[
return {
  name = "failer",
  tools = {
    fail = { run = function() return false, "expected failure" end },
  },
}
]]))
    local entry, err = manager:load_path(path)
    T.assert_true(entry ~= nil, err)
    local result, rerr = manager:call_tool("failer", "fail", {})
    T.assert_true(result == nil)
    T.assert_contains(rerr, "expected failure")
    manager:stop_all()
  end)

  T.test("integrations load in the normal Lua environment", function()
    local ws = T.tmp_dir("integrations-full-env")
    local manager = IntegrationManager.new({
      workspace = ws,
      state_dir = util.join(ws, ".agent/integrations"),
    })
    local entry, err = manager:load_path(util.join(T.root, "tests/fixtures/full_env_integration.lua"))
    T.assert_true(entry ~= nil, err)
    local result, rerr = manager:call_tool("fullenv", "env", {})
    T.assert_true(result ~= nil, rerr)
    T.assert_eq(result, "true:true:true:true")
    manager:stop_all()
  end)

  T.test("telegram pairing, polling and send_message use integration_tool", function()
    local ws = T.tmp_dir("telegram-pairing-ws")
    local state = util.join(ws, ".agent/integrations")
    local old = {
      token = os.getenv("TELEGRAM_BOT_TOKEN"),
      base = os.getenv("TELEGRAM_API_BASE"),
      interval = os.getenv("TELEGRAM_POLL_INTERVAL_MS"),
      throttle = os.getenv("TELEGRAM_PAIR_THROTTLE_MS"),
    }
    util.setenv("TELEGRAM_BOT_TOKEN", "TEST")
    util.setenv("TELEGRAM_POLL_INTERVAL_MS", "0")
    util.setenv("TELEGRAM_PAIR_THROTTLE_MS", "0")
    util.setenv("TELEGRAM_TIMEOUT_MS", "2000")
    util.setenv("TELEGRAM_CONNECT_TIMEOUT_MS", "1000")
    local server = T.start_server("tests/fixtures/telegram_pairing.lua")
    util.setenv("TELEGRAM_API_BASE", server.url)
    local incoming = {}
    local manager = IntegrationManager.new({
      workspace = ws,
      state_dir = state,
      on_message = function(msg) incoming[#incoming + 1] = msg end,
    })
    local ok, err = pcall(function()
      local entry, lerr = manager:load_path(util.join(T.root, "integrations/telegram.lua"))
      T.assert_true(entry ~= nil, lerr)
      T.assert_contains(manager:describe(), "telegram: send_message(")

      manager:poll()
      T.assert_eq(#incoming, 0)

      local code
      T.assert_true(T.wait_until(function()
        local log = T.read_log(server.log)
        for i = #log, 1, -1 do
          local text = log[i].json and log[i].json.text
          if type(text) == "string" then
            local c = text:match("Pairing code: (%d+)")
            if c then code = c; return true end
          end
        end
        return false
      end, 2000, 20), "pairing code was not sent to Telegram")
      T.assert_true(code ~= nil)

      local pair_handled, pair_out = manager:handle_command("pair", code)
      T.assert_true(pair_handled)
      T.assert_contains(pair_out, "Paired Telegram chat 888")
      local saved, serr = util.read_json_file(util.join(state, "telegram/state.json"))
      T.assert_true(saved ~= nil, serr)
      T.assert_true(saved.paired["888"] ~= nil)
      T.assert_eq(next(saved.pending), nil)

      -- The next poll advances offset to the paired chat's message.
      manager:poll()
      T.assert_eq(#incoming, 1)
      T.assert_eq(incoming[1].source, "telegram")
      T.assert_eq(incoming[1].chat_id, "888")
      T.assert_eq(incoming[1].text, "paired hello")
      T.assert_eq(incoming[1].username, "bob")

      local sent, send_err = manager:call_tool("telegram", "send_message", {
        chat_id = "888",
        text = "reply from test",
        parse_mode = "HTML",
      })
      T.assert_true(sent ~= nil, send_err)
      T.assert_eq(sent.ok, true)
      T.assert_eq(sent.chat_id, "888")

      local denied, deny_err = manager:call_tool("telegram", "send_message", {
        chat_id = "999",
        text = "should fail",
      })
      T.assert_true(denied == nil)
      T.assert_contains(deny_err, "not paired")

      -- State survives reload/restart.
      manager:stop_all()
      local manager2 = IntegrationManager.new({
        workspace = ws,
        state_dir = state,
        on_message = function(msg) incoming[#incoming + 1] = msg end,
      })
      local entry2, lerr2 = manager2:load_path(util.join(T.root, "integrations/telegram.lua"))
      T.assert_true(entry2 ~= nil, lerr2)
      local sent2, send2_err = manager2:call_tool("telegram", "send_message", {
        chat_id = "888",
        text = "after restart",
      })
      T.assert_true(sent2 ~= nil, send2_err)

      local unpair_handled, unpair_out = manager2:handle_command("unpair", "888")
      T.assert_true(unpair_handled)
      T.assert_contains(unpair_out, "Unpaired Telegram chat 888")
      local denied2, deny2_err = manager2:call_tool("telegram", "send_message", {
        chat_id = "888",
        text = "after unpair",
      })
      T.assert_true(denied2 == nil)
      T.assert_contains(deny2_err, "not paired")
      local _, pairs_out = manager2:handle_command("pairs", "")
      T.assert_contains(pairs_out, "No paired Telegram chats")
      local _, bad_pair = manager2:handle_command("pair", "000000")
      T.assert_contains(bad_pair, "unknown pairing code")
      manager2:stop_all()
    end)
    manager:stop_all()
    server.stop()
    util.setenv("TELEGRAM_BOT_TOKEN", old.token)
    util.setenv("TELEGRAM_API_BASE", old.base)
    util.setenv("TELEGRAM_POLL_INTERVAL_MS", old.interval)
    util.setenv("TELEGRAM_PAIR_THROTTLE_MS", old.throttle)
    util.setenv("TELEGRAM_TIMEOUT_MS", nil)
    util.setenv("TELEGRAM_CONNECT_TIMEOUT_MS", nil)
    if not ok then error(err, 0) end
  end)

  T.test("telegram init fails without a token", function()
    util.setenv("TELEGRAM_BOT_TOKEN", nil)
    local ws = T.tmp_dir("telegram-no-token")
    local manager = IntegrationManager.new({
      workspace = ws,
      state_dir = util.join(ws, ".agent/integrations"),
    })
    local entry, err = manager:load_path(util.join(T.root, "integrations/telegram.lua"))
    T.assert_true(entry == nil)
    T.assert_contains(err, "TELEGRAM_BOT_TOKEN")
    manager:stop_all()
  end)

  T.test("telegram rejects invalid API base and redacts token from errors", function()
    local old = {
      token = os.getenv("TELEGRAM_BOT_TOKEN"),
      base = os.getenv("TELEGRAM_API_BASE"),
      any = os.getenv("TELEGRAM_ALLOW_ANY_CHAT"),
    }
    local token = "SECRET_TOKEN_XYZ"
    util.setenv("TELEGRAM_BOT_TOKEN", token)
    util.setenv("TELEGRAM_ALLOW_ANY_CHAT", "1")
    local ws = T.tmp_dir("telegram-redact")
    local state = util.join(ws, ".agent/integrations")
    local ok, test_err = pcall(function()
      util.setenv("TELEGRAM_API_BASE", "api.telegram.org")
      local manager = IntegrationManager.new({ workspace = ws, state_dir = state })
      local entry, err = manager:load_path(util.join(T.root, "integrations/telegram.lua"))
      T.assert_true(entry == nil)
      T.assert_contains(err, "TELEGRAM_API_BASE")
      T.assert_true(not tostring(err):find(token, 1, true), "token leaked in init error")
      manager:stop_all()

      T.with_server("tests/fixtures/telegram_leak.lua", {}, function(server)
        util.setenv("TELEGRAM_API_BASE", server.url)
        local manager2 = IntegrationManager.new({ workspace = ws, state_dir = state })
        local entry2, err2 = manager2:load_path(util.join(T.root, "integrations/telegram.lua"))
        T.assert_true(entry2 ~= nil, err2)
        local sent, serr = manager2:call_tool("telegram", "send_message", {
          chat_id = "1",
          text = "hi",
        })
        T.assert_true(sent == nil)
        T.assert_true(type(serr) == "string")
        T.assert_true(not serr:find(token, 1, true), "token leaked in transport error: " .. serr)
        T.assert_contains(serr, "<redacted>")
        manager2:stop_all()
      end)
    end)
    util.setenv("TELEGRAM_BOT_TOKEN", old.token)
    util.setenv("TELEGRAM_API_BASE", old.base)
    util.setenv("TELEGRAM_ALLOW_ANY_CHAT", old.any)
    if not ok then error(test_err, 0) end
  end)
end
