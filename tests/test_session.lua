return function(T)
  local session = require("lib.session")
  local proc = require("lib.proc")
  local json = T.json
  local util = T.util

  T.section("session")

  local original_state = util.state_dir()
  local function with_state(fn)
    local dir = T.tmp_dir("session-state")
    util.set_state_dir(dir)
    local ok, err = pcall(fn, dir)
    util.set_state_dir(original_state)
    if not ok then error(err, 0) end
  end

  local function valid_session()
    return {
      version = 1,
      session_id = "main_valid",
      messages = {
        { role = "system", content = "sys" },
        { role = "user", content = "hi" },
        {
          role = "assistant",
          content = "",
          tool_calls = {
            {
              id = "call_1",
              type = "function",
              ["function"] = { name = "sh", arguments = "{}" },
            },
          },
        },
        { role = "tool", tool_call_id = "call_1", content = "ok" },
        { role = "assistant", content = "done" },
      },
      handoff_notified = false,
    }
  end

  local function write_session(value)
    assert(util.write_file(session.path(), type(value) == "string" and value or json.encode(value)))
  end

  T.test("valid session loads and malformed schema is rejected", function()
    with_state(function()
      write_session(valid_session())
      local data, err = session.load()
      T.assert_true(data ~= nil, err)
      T.assert_eq(data.session_id, "main_valid")

      local invalid = {
        { "messages object", '{"version":1,"session_id":"main_x","messages":{}}' },
        { "invalid role", { version = 1, session_id = "main_x", messages = { { role = "evil", content = "x" } } } },
        { "user without content", { version = 1, session_id = "main_x", messages = { { role = "user" } } } },
        { "tool without tool_call_id", { version = 1, session_id = "main_x", messages = { { role = "tool", content = "x" } } } },
        {
          "tool_calls object",
          '{"version":1,"session_id":"main_x","messages":[{"role":"assistant","content":"","tool_calls":{}}]}',
        },
        {
          "tool call without id",
          '{"version":1,"session_id":"main_x","messages":[{"role":"assistant","content":"","tool_calls":[{"type":"function","function":{"name":"sh","arguments":"{}"}}]}]}',
        },
        {
          "tool result without assistant call",
          { version = 1, session_id = "main_x", messages = { { role = "tool", tool_call_id = "call_1", content = "x" } } },
        },
        {
          "unanswered tool call",
          {
            version = 1,
            session_id = "main_x",
            messages = {
              {
                role = "assistant",
                content = "",
                tool_calls = {
                  { id = "call_1", type = "function", ["function"] = { name = "sh", arguments = "{}" } },
                },
              },
            },
          },
        },
        { "session_id newline", '{"version":1,"session_id":"main\\n_x","messages":[]}' },
        { "session_id missing", '{"version":1,"messages":[]}' },
        { "top-level array", '[]' },
        { "bad handoff flag", '{"version":1,"session_id":"main_x","messages":[],"handoff_notified":"yes"}' },
      }
      for _, case in ipairs(invalid) do
        write_session(case[2])
        local d, derr = session.load()
        T.assert_true(d == nil, "should reject session: " .. case[1])
        T.assert_true(derr ~= nil, "missing error for: " .. case[1])
      end
    end)
  end)

  T.test("archive keeps complete gzip beyond output limit and cleans temp files", function()
    with_state(function(dir)
      local bytes = util.random_bytes(700000)
      local hex = bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end)
      local value = valid_session()
      value.messages[2].content = hex
      assert(util.write_json_file(session.path(), value))
      local original = util.read_file(session.path())
      T.assert_true(#original > 1000000)

      local ok_archive, archived = session.archive_existing()
      T.assert_true(ok_archive, archived)
      T.assert_true(type(archived) == "string", archived)
      T.assert_true(not util.file_exists(session.path()), "old session should be removed after verified archive")
      T.assert_true(util.file_exists(archived))

      local f = assert(io.open(archived, "rb"))
      local size = f:seek("end")
      f:close()
      T.assert_true(size > 200000, "archive was truncated to " .. tostring(size) .. " bytes")

      local verify = proc.run({ "gzip", "-t", archived }, { timeout_ms = 10000 })
      T.assert_true(verify ~= nil and verify.ok == true, verify and verify.stderr or "gzip -t failed")
      local unpacked = util.join(dir, "unpacked.json")
      local un = proc.run({ "/bin/sh", "-c",
        "gzip -dc " .. util.shell_quote(archived) .. " > " .. util.shell_quote(unpacked) }, { timeout_ms = 10000 })
      T.assert_eq(un.exit_code, 0, un.stderr)
      T.assert_eq(util.read_file(unpacked), original)

      for _, name in ipairs(util.list_dir(util.join(dir, "tmp")) or {}) do
        T.assert_true(not name:match("^out%-") and not name:match("^err%-"),
          "temporary output left behind: " .. name)
      end
      for _, name in ipairs(util.list_dir(util.join(dir, "archives")) or {}) do
        T.assert_true(not name:match("%.tmp$") and not name:match("%.err$"),
          "archive temporary file left behind: " .. name)
      end
    end)
  end)

  T.test("overlong session_id is rejected and still archives safely", function()
    with_state(function()
      local value = valid_session()
      value.session_id = string.rep("x", 400)
      write_session(value)
      local data, err = session.load()
      T.assert_true(data == nil)
      T.assert_contains(err, "session_id")
      local ok_archive, archived = session.archive_existing()
      T.assert_true(ok_archive, archived)
      T.assert_true(util.file_exists(archived))
      T.assert_true(#util.basename(archived) < 200)
    end)
  end)

  T.test("image_path placeholders round-trip only on user messages", function()
    with_state(function()
      local value = valid_session()
      value.messages[#value.messages + 1] = {
        role = "user",
        content = "[Image loaded: /tmp/x.png]",
        image_path = "/tmp/x.png",
        image_id = "img_test",
      }
      write_session(value)
      local data, err = session.load()
      T.assert_true(data ~= nil, err)
      T.assert_eq(data.messages[#data.messages].image_path, "/tmp/x.png")
      T.assert_eq(data.messages[#data.messages].image_id, "img_test")

      local bad_cases = {
        { "assistant image_path", { role = "assistant", content = "x", image_path = "/tmp/x.png" } },
        { "empty image_path", { role = "user", content = "x", image_path = "" } },
        { "non-string image_path", { role = "user", content = "x", image_path = 42 } },
        { "nul image_path", { role = "user", content = "x", image_path = "/tmp/a\0b.png" } },
        { "assistant image_id", { role = "assistant", content = "x", image_id = "img_x" } },
        { "empty image_id", { role = "user", content = "x", image_id = "" } },
        { "non-string image_id", { role = "user", content = "x", image_id = 42 } },
      }
      for _, case in ipairs(bad_cases) do
        write_session({ version = 1, session_id = "main_x", messages = { case[2] } })
        local d, derr = session.load()
        T.assert_true(d == nil, "should reject: " .. case[1])
        T.assert_true(derr ~= nil)
      end
    end)
  end)

  T.test("session_id with control characters is rejected", function()
    with_state(function()
      write_session({ version = 1, session_id = "bad\r\nid", messages = {} })
      local data, err = session.load()
      T.assert_true(data == nil)
      T.assert_contains(err, "session_id")
    end)
  end)
end
