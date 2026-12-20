return function(T)
  local util = T.util
  local json = T.json

  T.section("e2e")

  local function trim(s)
    s = tostring(s or "")
    local kept = {}
    for line in (s .. "\n"):gmatch("(.-)\n") do
      if not line:match("^%[tool call%] ") then
        kept[#kept + 1] = line
      end
    end
    s = table.concat(kept, "\n")
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
  end

  T.test("one-shot calls safeproxy-compatible chat completions", function()
    T.with_server("tests/fixtures/hello.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-hello")
      local r = T.run_agent({ "-p", "hi" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 5000 })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "hello")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 1)
      local req = log[1]
      T.assert_eq(req.path, "/v1/chat/completions")
      T.assert_eq(req.json.stream, true)
      T.assert_eq(req.json.model, "deepseek-chat")
      T.assert_eq(req.json.messages[1].role, "system")
      T.assert_eq(req.json.messages[1].content, "You are an agent.\nWorking directory: " .. ws)
      T.assert_eq(#req.json.tools, 2)
      T.assert_eq(req.json.tools[1]["function"].name, "sh")
      T.assert_eq(req.json.tools[2]["function"].name, "handoff")
    end)
  end)

  T.test("one-shot streams SSE content without duplicating it", function()
    T.with_server("tests/fixtures/llm_sse.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-sse")
      local r = T.run_agent({ "-p", "hi" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 5000 })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "hello")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 1)
      T.assert_eq(log[1].json.stream, true)
    end)
  end)

  T.test("REPL streams SSE content without duplicating it", function()
    T.with_server("tests/fixtures/llm_sse.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-repl-sse")
      local stdin = T.write_stdin_file(ws, "hi\n/exit\n")
      local r = T.run_agent({}, {
        env = T.agent_env(server),
        workspace = ws,
        stdin_path = stdin,
        timeout_ms = 5000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "hello")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 1)
      T.assert_eq(log[1].json.stream, true)
    end)
  end)

  T.test("one-shot prints reasoning_content and tool calls to stdout", function()
    T.with_server("tests/fixtures/llm_sse_activity.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-activity")
      local r = T.run_agent({ "-p", "hi" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      local out = r.stdout or ""
      T.assert_contains(out, "[reasoning] THINK MORE")
      T.assert_contains(out, "[tool call] sh ")
      T.assert_contains(out, '"command":"printf activity"')
      T.assert_contains(out, "[reasoning] FINAL_THINK")
      T.assert_contains(out, "ACTIVITY_OK")
      local first_reasoning = out:find("[reasoning] THINK MORE", 1, true)
      local tool_call = out:find("[tool call] sh ", 1, true)
      local final_reasoning = out:find("[reasoning] FINAL_THINK", 1, true)
      local final_content = out:find("ACTIVITY_OK", 1, true)
      T.assert_true(first_reasoning < tool_call, "reasoning must precede the tool call")
      T.assert_true(tool_call < final_reasoning, "tool call must precede the next response")
      T.assert_true(final_reasoning < final_content, "final reasoning must precede final content")
    end)
  end)

  T.test("non-streamed reasoning_content and tool calls are printed to stdout", function()
    T.with_server("tests/fixtures/reasoning_json.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-reasoning-json")
      local r = T.run_agent({ "--no-stream", "-p", "hi" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      local out = r.stdout or ""
      T.assert_contains(out, "[reasoning] JSON_THINK")
      T.assert_contains(out, "[tool call] sh ")
      T.assert_contains(out, '"command":"printf json-activity"')
      T.assert_contains(out, "[reasoning] JSON_FINAL_THINK")
      T.assert_contains(out, "JSON_OK")
    end)
  end)

  T.test("read_image keeps images in RAM only and clears them on restart", function()
    T.with_server("tests/fixtures/read_image.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-read-image")
      local original = "\137PNG\r\n\26\nfake-png-data"
      local changed = "\137PNG\r\n\26\nCHANGED-on-disk"
      assert(util.write_file(util.join(ws, "pic.png"), original))
      assert(util.write_file(util.join(ws, "changed.png"), changed))
      local r = T.run_agent({ "--read-images", "-p", "show image" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "IMAGE_OK")
      local saved = util.read_file(util.join(ws, ".agent/session.json")) or ""
      T.assert_contains(saved, "Image loaded:")
      T.assert_contains(saved, "pic.png")
      T.assert_contains(saved, "\"image_path\"")
      T.assert_contains(saved, "\"image_id\"")
      T.assert_true(not saved:find("base64", 1, true), "session contains image data URL")
      T.assert_true(not saved:find("iVBORw0KGgo", 1, true), "session contains base64 image bytes")
      T.assert_true(not util.is_dir(util.join(ws, ".agent/images")), "images must not be stored on disk")

      local expected_url = "data:image/png;base64," .. util.base64_encode(original)
      local changed_url = "data:image/png;base64," .. util.base64_encode(changed)
      local log = T.read_log(server.log)
      T.assert_true(#log >= 3)
      local seen_original, seen_changed = 0, 0
      for _, entry in ipairs(log) do
        local encoded = T.json.encode(entry.json or {})
        if encoded:find(expected_url, 1, true) then seen_original = seen_original + 1 end
        if encoded:find(changed_url, 1, true) then seen_changed = seen_changed + 1 end
      end
      T.assert_true(seen_original >= 2, "image was not reused from RAM after file changed")
      T.assert_eq(seen_changed, 0, "changed image leaked into the conversation")

      local r2 = T.run_agent({ "-p", "again" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r2 ~= nil)
      T.assert_eq(r2.exit_code, 0, r2.stderr)
      T.assert_eq(trim(r2.stdout), "RESUMED_NO_IMAGE")
      local log2 = T.read_log(server.log)
      local last_request = log2[#log2].json or {}
      local saw_image_part = false
      local saw_placeholder = false
      for _, m in ipairs(last_request.messages or {}) do
        if type(m.content) == "table" then
          for _, part in ipairs(m.content) do
            if part.type == "image_url" then saw_image_part = true end
          end
        elseif m.role == "user" and type(m.content) == "string"
          and m.content:find("[Image was unloaded:", 1, true) then
          saw_placeholder = true
        end
      end
      T.assert_true(saw_placeholder, "placeholder was not preserved after resume")
      T.assert_true(not saw_image_part, "image bytes were rebuilt from disk after restart")
      T.assert_true(not T.json.encode(last_request):find("base64", 1, true))
      local tools_names = {}
      for _, def in ipairs(last_request.tools or {}) do
        tools_names[def["function"].name] = true
      end
      T.assert_true(tools_names.read_image == nil, "read_image tool should be off without --read-images")
    end)
  end)

  T.test("partial SSE failure rolls back stdout and retries in one-shot", function()
    T.with_server("tests/fixtures/llm_sse_interrupted.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-sse-interrupted")
      local r = T.run_agent({ "--llm-retries", "1", "--llm-retry-delay-ms", "1", "-p", "hi" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "FINAL")
      T.assert_true(not r.stdout:find("PARTIAL", 1, true))
      T.assert_true(not r.stdout:find("PARTIAL_THINK", 1, true))
      T.assert_eq(#T.read_log(server.log), 2)
      local saved = util.read_file(util.join(ws, ".agent/session.json")) or ""
      T.assert_true(not saved:find("PARTIAL", 1, true))
      T.assert_contains(saved, "FINAL")
    end)
  end)

  T.test("partial SSE failure rolls back buffered output when stdout is a pipe", function()
    T.with_server("tests/fixtures/llm_sse_interrupted.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-sse-interrupted-pipe")
      local cmd = string.format(
        "%s %s --llm-retries 1 --llm-retry-delay-ms 1 --cwd %s -p hi | cat",
        util.shell_quote(T.interp),
        util.shell_quote(T.agent_script),
        util.shell_quote(ws)
      )
      local r = T.run_shell(cmd, {
        env = T.agent_env(server),
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "FINAL")
      T.assert_true(not r.stdout:find("PARTIAL", 1, true))
      T.assert_eq(#T.read_log(server.log), 2)
    end)
  end)

  T.test("partial SSE failure with >> preserves existing log content", function()
    T.with_server("tests/fixtures/llm_sse_interrupted.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-sse-interrupted-append")
      local logfile = util.join(ws, "out.log")
      assert(util.write_file(logfile, "OLD_LOG\n"))
      local cmd = string.format(
        "%s %s --llm-retries 1 --llm-retry-delay-ms 1 --cwd %s -p hi >> %s",
        util.shell_quote(T.interp),
        util.shell_quote(T.agent_script),
        util.shell_quote(ws),
        util.shell_quote(logfile)
      )
      local r = T.run_shell(cmd, {
        env = T.agent_env(server),
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      local content = util.read_file(logfile) or ""
      T.assert_contains(content, "OLD_LOG")
      T.assert_contains(content, "FINAL")
      T.assert_true(not content:find("PARTIAL", 1, true), "partial output leaked: " .. content)
      T.assert_eq(#T.read_log(server.log), 2)
    end)
  end)

  T.test("numeric options reject non-positive and fractional values", function()
    local ws = T.tmp_dir("e2e-invalid-numbers")
    local cases = {
      { "--llm-timeout-ms", "0" },
      { "--llm-timeout-ms", "-1" },
      { "--llm-timeout-ms", "1.5" },
      { "--llm-retries", "-1" },
      { "--llm-retries", "1.5" },
      { "--llm-retry-delay-ms", "-1" },
      { "--max-iterations", "0" },
      { "--max-iterations", "1.5" },
      { "--background-wait-ms", "0" },
      { "--subagent-wait-ms", "-5" },
      { "--subagent-idle-ms", "0" },
      { "--llm-timeout-ms", "1e309" },
      { "--llm-retries", "1e309" },
      { "--max-iterations", "1e309" },
    }
    for _, case in ipairs(cases) do
      local r = T.run_agent({ case[1], case[2], "-p", "hi" }, {
        workspace = ws,
        timeout_ms = 3000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 2, r.stderr)
      T.assert_contains(r.stderr, "integer")
    end
  end)

  T.test("--system-file resolves relative to workspace", function()
    T.with_server("tests/fixtures/system_file.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-system-file")
      assert(util.write_file(util.join(ws, "sys.txt"), "SYSFILE_WS_OK"))
      local r = T.run_agent({ "--cwd", ws, "--system-file", "sys.txt", "-p", "hi" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 5000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "SYSTEM_FILE_OK")
    end)
  end)

  T.test("session history and session id survive process restarts", function()
    T.with_server("tests/fixtures/resume.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-resume")
      local r1 = T.run_agent({ "-p", "first" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 5000 })
      T.assert_true(r1 ~= nil)
      T.assert_eq(r1.exit_code, 0, r1.stderr)
      T.assert_eq(trim(r1.stdout), "FIRST_OK")
      T.assert_true(util.file_exists(util.join(ws, ".agent/session.json")))
      local r2 = T.run_agent({ "-p", "second" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 5000 })
      T.assert_true(r2 ~= nil)
      T.assert_eq(r2.exit_code, 0, r2.stderr)
      T.assert_eq(trim(r2.stdout), "RESUME_OK")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 2)
      T.assert_eq(log[1].headers["x-safeproxy-session"], log[2].headers["x-safeproxy-session"])
      local msgs = log[2].json.messages
      T.assert_eq(#msgs, 4)
      T.assert_eq(msgs[2].role, "user")
      T.assert_eq(msgs[2].content, "first")
      T.assert_eq(msgs[3].role, "assistant")
      T.assert_eq(msgs[3].content, "FIRST_OK")
      T.assert_eq(msgs[4].role, "user")
      T.assert_eq(msgs[4].content, "second")
    end)
  end)

  T.test("--no-resume starts a fresh session", function()
    T.with_server("tests/fixtures/resume.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-no-resume")
      local r1 = T.run_agent({ "-p", "first" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 5000 })
      T.assert_true(r1 ~= nil)
      T.assert_eq(r1.exit_code, 0, r1.stderr)
      local r2 = T.run_agent({ "--no-resume", "-p", "third" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 5000,
      })
      T.assert_true(r2 ~= nil)
      T.assert_eq(r2.exit_code, 0, r2.stderr)
      T.assert_eq(trim(r2.stdout), "FRESH_OK")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 2)
      T.assert_eq(#log[2].json.messages, 2)
      local archives = util.list_dir(util.join(ws, ".agent/archives")) or {}
      T.assert_eq(#archives, 1)
      T.assert_true(archives[1]:match("%.json%.gz$") ~= nil)
      local res = T.proc.run({
        "gzip", "-dc", util.join(ws, ".agent/archives/" .. archives[1]),
      }, { timeout_ms = 5000 })
      T.assert_true(res ~= nil and res.ok, res and res.stderr)
      T.assert_contains(res.stdout, "first")
      T.assert_contains(res.stdout, "FIRST_OK")
      local current = util.read_file(util.join(ws, ".agent/session.json")) or ""
      T.assert_true(not current:find("first", 1, true))
      T.assert_contains(current, "third")
    end)
  end)

  T.test("/reset archives the previous session before clearing it", function()
    T.with_server("tests/fixtures/resume.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-reset-archive")
      local r1 = T.run_agent({ "-p", "first" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 5000 })
      T.assert_true(r1 ~= nil)
      T.assert_eq(r1.exit_code, 0, r1.stderr)
      T.assert_eq(trim(r1.stdout), "FIRST_OK")
      local stdin = T.write_stdin_file(ws, "/reset\n/exit\n")
      local r2 = T.run_agent({}, { env = T.agent_env(server), workspace = ws, stdin_path = stdin, timeout_ms = 5000 })
      T.assert_true(r2 ~= nil)
      T.assert_eq(r2.exit_code, 0, r2.stderr)
      T.assert_eq(trim(r2.stdout), "Conversation reset.")
      local archives = util.list_dir(util.join(ws, ".agent/archives")) or {}
      T.assert_eq(#archives, 1)
      local res = T.proc.run({
        "gzip", "-dc", util.join(ws, ".agent/archives/" .. archives[1]),
      }, { timeout_ms = 5000 })
      T.assert_true(res ~= nil and res.ok, res and res.stderr)
      T.assert_contains(res.stdout, "first")
      T.assert_contains(res.stdout, "FIRST_OK")
      local current = util.read_file(util.join(ws, ".agent/session.json")) or ""
      T.assert_true(not current:find("first", 1, true))
    end)
  end)

  T.test("/handoff archives the previous session before replacing it", function()
    T.with_server("tests/fixtures/resume.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-repl-handoff-archive")
      local r1 = T.run_agent({ "-p", "first" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 5000 })
      T.assert_true(r1 ~= nil)
      T.assert_eq(r1.exit_code, 0, r1.stderr)
      T.assert_eq(trim(r1.stdout), "FIRST_OK")
      assert(util.write_file(util.join(ws, "handoff.md"), "NEW_HANDOFF_BODY"))
      local stdin = T.write_stdin_file(ws, "/handoff handoff.md\n/exit\n")
      local r2 = T.run_agent({}, { env = T.agent_env(server), workspace = ws, stdin_path = stdin, timeout_ms = 5000 })
      T.assert_true(r2 ~= nil)
      T.assert_eq(r2.exit_code, 0, r2.stderr)
      T.assert_eq(trim(r2.stdout), "Handoff loaded.")
      local archives = util.list_dir(util.join(ws, ".agent/archives")) or {}
      T.assert_eq(#archives, 1)
      local res = T.proc.run({
        "gzip", "-dc", util.join(ws, ".agent/archives/" .. archives[1]),
      }, { timeout_ms = 5000 })
      T.assert_true(res ~= nil and res.ok, res and res.stderr)
      T.assert_contains(res.stdout, "first")
      T.assert_contains(res.stdout, "FIRST_OK")
      local current = util.read_file(util.join(ws, ".agent/session.json")) or ""
      T.assert_true(not current:find("first", 1, true))
      T.assert_contains(current, "NEW_HANDOFF_BODY")
    end)
  end)

  T.test("invalid saved session is archived and a fresh session works", function()
    T.with_server("tests/fixtures/resume.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-invalid-session")
      util.mkdir_p(util.join(ws, ".agent"))
      util.write_file(util.join(ws, ".agent/session.json"),
        '{"version":1,"session_id":"main_bad","messages":[123]}')
      local r = T.run_agent({ "-p", "first" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 5000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "FIRST_OK")
      local archives = util.list_dir(util.join(ws, ".agent/archives")) or {}
      T.assert_eq(#archives, 1)
      local res = T.proc.run({
        "gzip", "-dc", util.join(ws, ".agent/archives/" .. archives[1]),
      }, { timeout_ms = 5000 })
      T.assert_true(res ~= nil and res.ok, res and res.stderr)
      T.assert_contains(res.stdout, '"messages":[123]')
      local current = util.read_file(util.join(ws, ".agent/session.json")) or ""
      T.assert_contains(current, "first")
    end)
  end)

  T.test("--cwd must name an existing non-empty directory", function()
    local base = T.tmp_dir("e2e-bad-cwd")
    local missing = util.join(base, "missing")
    local r = T.run_agent({ "--cwd", missing, "-p", "hi" }, {
      env = T.agent_env(nil),
      timeout_ms = 5000,
    })
    T.assert_true(r ~= nil)
    T.assert_true(r.exit_code ~= 0)
    T.assert_contains(r.stderr, "not a directory")
    T.assert_true(not util.file_exists(missing))
    local r2 = T.run_agent({ "--cwd", "", "-p", "hi" }, {
      env = T.agent_env(nil),
      timeout_ms = 5000,
    })
    T.assert_true(r2 ~= nil)
    T.assert_true(r2.exit_code ~= 0)
    T.assert_contains(r2.stderr, "non-empty directory")
  end)

  T.test("--no-resume validates other options before archiving the old session", function()
    T.with_server("tests/fixtures/resume.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-no-resume-order")
      local r1 = T.run_agent({ "-p", "first" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 5000,
      })
      T.assert_true(r1 ~= nil)
      T.assert_eq(r1.exit_code, 0, r1.stderr)
      local session_path = util.join(ws, ".agent/session.json")
      local before = util.read_file(session_path)
      T.assert_true(before ~= nil)
      local r2 = T.run_agent({
        "--no-resume", "--main-agent-load", "does-not-exist.md", "-p", "second",
      }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 5000,
      })
      T.assert_true(r2 ~= nil)
      T.assert_true(r2.exit_code ~= 0)
      T.assert_contains(r2.stderr, "main-agent-load")
      T.assert_eq(util.read_file(session_path), before)
      local archives = util.list_dir(util.join(ws, ".agent/archives")) or {}
      T.assert_eq(#archives, 0)
      local r3 = T.run_agent({
        "--no-resume", "--system-file", "does-not-exist.txt", "-p", "second",
      }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 5000,
      })
      T.assert_true(r3 ~= nil)
      T.assert_true(r3.exit_code ~= 0)
      T.assert_contains(r3.stderr, "system-file")
      T.assert_eq(util.read_file(session_path), before)
      T.assert_eq(#(util.list_dir(util.join(ws, ".agent/archives")) or {}), 0)
      local r4 = T.run_agent({ "--no-resume", "-p", "second" }, {
        env = T.agent_env(server, { AGENT_LLM_RETRIES = "-1" }),
        workspace = ws,
        timeout_ms = 5000,
      })
      T.assert_true(r4 ~= nil)
      T.assert_eq(r4.exit_code, 2, r4.stderr)
      T.assert_contains(r4.stderr, "integer")
      T.assert_eq(util.read_file(session_path), before)
      T.assert_eq(#(util.list_dir(util.join(ws, ".agent/archives")) or {}), 0)
      local r5 = T.run_agent({ "--no-resume", "-p", "second" }, {
        env = T.agent_env(server, { AGENT_MAX_ITERATIONS = "1e309" }),
        workspace = ws,
        timeout_ms = 5000,
      })
      T.assert_true(r5 ~= nil)
      T.assert_eq(r5.exit_code, 2, r5.stderr)
      T.assert_contains(r5.stderr, "integer")
      T.assert_eq(util.read_file(session_path), before)
      T.assert_eq(#(util.list_dir(util.join(ws, ".agent/archives")) or {}), 0)
    end)
  end)

  T.test("invalid bytes in shell output are sanitized before the next request", function()
    T.with_server("tests/fixtures/utf8_tool.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-utf8-tool")
      local r = T.run_agent({ "-p", "run bad bytes" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "UTF8_OK")
      local log = T.read_log(server.log)
      local tool_content
      for _, m in ipairs(log[2].json.messages) do
        if m.role == "tool" then tool_content = m.content end
      end
      T.assert_true(tool_content ~= nil)
      T.assert_contains(tool_content, "bad")
      T.assert_true(not tool_content:find("\255", 1, true))
      T.assert_eq(util.sanitize_utf8(tool_content), tool_content)
    end)
  end)

  T.test("REPL session is saved and resumed after exit", function()
    T.with_server("tests/fixtures/resume.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-repl-resume")
      local stdin1 = T.write_stdin_file(ws, "first\n/exit\n")
      local r1 = T.run_agent({}, { env = T.agent_env(server), workspace = ws, stdin_path = stdin1, timeout_ms = 5000 })
      T.assert_true(r1 ~= nil)
      T.assert_eq(r1.exit_code, 0, r1.stderr)
      T.assert_eq(trim(r1.stdout), "FIRST_OK")
      local stdin2 = T.write_stdin_file(ws, "second\n/exit\n")
      local r2 = T.run_agent({}, { env = T.agent_env(server), workspace = ws, stdin_path = stdin2, timeout_ms = 5000 })
      T.assert_true(r2 ~= nil)
      T.assert_eq(r2.exit_code, 0, r2.stderr)
      T.assert_eq(trim(r2.stdout), "RESUME_OK")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 2)
      T.assert_eq(log[1].headers["x-safeproxy-session"], log[2].headers["x-safeproxy-session"])
    end)
  end)

  T.test("sh tool runs a foreground command and returns output plus status", function()
    T.with_server("tests/fixtures/sh_tool.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-sh")
      local r = T.run_agent({ "-p", "run sh" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 6000 })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "SH_OK")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 2)
      local last_tool
      for _, m in ipairs(log[2].json.messages) do
        if m.role == "tool" then last_tool = m.content end
      end
      T.assert_contains(last_tool, "from-sh")
      T.assert_contains(last_tool, "[exit 0]")
    end)
  end)

  T.test("waiting for background jobs on the last LLM iteration gets an extra call", function()
    T.with_server("tests/fixtures/sh_background.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-sh-bg-maxiter")
      local r = T.run_agent({ "--max-iterations", "2", "-p", "run in background" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "BG_OK")
      T.assert_eq(#T.read_log(server.log), 3)
    end)
  end)

  T.test("one-shot waits for background sh job notifications", function()
    T.with_server("tests/fixtures/sh_background.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-sh-bg")
      local r = T.run_agent({ "-p", "run in background" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "BG_OK")
    end)
  end)

  T.test("sh foreground timeout moves the command to background and notifies later", function()
    T.with_server("tests/fixtures/sh_timeout.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-sh-timeout")
      local r = T.run_agent({ "-p", "run long shell" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "BG_TIMEOUT_OK")
    end)
  end)

  T.test("multiple tool calls in one LLM response are executed as a batch", function()
    T.with_server("tests/fixtures/batch_tools.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-batch-tools")
      local r = T.run_agent({ "-p", "run two commands" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "BATCH_OK")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 2)
      local tool_ids = {}
      for _, m in ipairs(log[2].json.messages) do
        if m.role == "tool" then tool_ids[#tool_ids + 1] = m.tool_call_id end
      end
      T.assert_eq(table.concat(tool_ids, ","), "call_batch_a,call_batch_b")
    end)
  end)

  T.test("handoff replaces the conversation with the handoff file written by tools", function()
    T.with_server("tests/fixtures/handoff.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-handoff")
      local r = T.run_agent({ "-p", "write handoff and switch" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 6000 })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "HANDOFF_OK")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 2)
      local final_req = log[2].json
      T.assert_eq(#final_req.messages, 2)
      T.assert_eq(final_req.messages[1].role, "system")
      T.assert_eq(final_req.messages[2].role, "user")
      T.assert_eq(final_req.messages[2].content, "HANDOFF_BODY_123")
      T.assert_eq(final_req.tools[2]["function"].name, "handoff")
      local archives = util.list_dir(util.join(ws, ".agent/archives")) or {}
      T.assert_eq(#archives, 1)
      local res = T.proc.run({
        "gzip", "-dc", util.join(ws, ".agent/archives/" .. archives[1]),
      }, { timeout_ms = 5000 })
      T.assert_true(res ~= nil and res.ok, res and res.stderr)
      T.assert_contains(res.stdout, "write handoff and switch")
      T.assert_contains(res.stdout, "HANDOFF_BODY_123")
      local current = util.read_file(util.join(ws, ".agent/session.json")) or ""
      T.assert_true(not current:find("write handoff and switch", 1, true))
    end)
  end)

  T.test("handoff on the last LLM iteration gets an extra call", function()
    T.with_server("tests/fixtures/handoff.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-handoff-maxiter")
      local r = T.run_agent({ "--max-iterations", "1", "-p", "write handoff and switch" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "HANDOFF_OK")
      T.assert_eq(#T.read_log(server.log), 2)
    end)
  end)

  T.test("tool handoff persists the new history before the next LLM call fails", function()
    T.with_server("tests/fixtures/handoff_tool_fail.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-handoff-persist")
      local r = T.run_agent({ "--llm-retries", "0", "-p", "switch now" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_true(r.exit_code ~= 0)
      local current = util.read_file(util.join(ws, ".agent/session.json")) or ""
      T.assert_contains(current, "PERSISTED_HANDOFF")
      T.assert_true(not current:find("switch now", 1, true))
    end)
  end)

  T.test("usage.total_tokens at 256000 injects a handoff preparation notice once", function()
    T.with_server("tests/fixtures/handoff_notify.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-handoff-notify")
      local r = T.run_agent({ "-p", "continue" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 6000 })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "FIRST\nNOTIFY_OK")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 2)
      local msgs = log[2].json.messages
      local last = msgs[#msgs]
      T.assert_eq(last.role, "user")
      T.assert_contains(last.content, "preparing for handoff")
      T.assert_contains(last.content, "256000")
    end)
  end)

  T.test("handoff notice does not lose a non-stream final answer at max iterations", function()
    T.with_server("tests/fixtures/handoff_notify.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-handoff-notify-maxiter")
      local r = T.run_agent({ "--max-iterations", "1", "-p", "continue" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "FIRST")
      T.assert_eq(#T.read_log(server.log), 1)
    end)
  end)

  T.test("streamed responses are separated between LLM iterations", function()
    T.with_server("tests/fixtures/stream_sep.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-stream-sep")
      local r = T.run_agent({ "-p", "check" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "I'll check.\nResult.")
      T.assert_true(not r.stdout:find("I'll check.Result.", 1, true))
    end)
  end)

  T.test("one-shot waits for background jobs created in multiple waves", function()
    T.with_server("tests/fixtures/multiwave_jobs.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-multiwave-jobs")
      local r = T.run_agent({ "--background-wait-ms", "3000", "-p", "go" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 10000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "ALL_JOBS_DONE")
      T.assert_eq(#T.read_log(server.log), 5)
    end)
  end)

  T.test("handoff notice is injected after tool results", function()
    T.with_server("tests/fixtures/handoff_notify_tools.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-handoff-notify-tools")
      local r = T.run_agent({ "-p", "continue" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 6000 })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "NOTIFY_TOOL_OK")
    end)
  end)

  T.test("handoff reports a missing file without replacing the conversation", function()
    T.with_server("tests/fixtures/handoff_missing.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-handoff-missing")
      local r = T.run_agent({ "-p", "switch" }, { env = T.agent_env(server), workspace = ws, timeout_ms = 6000 })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "HANDOFF_FAILED_OK")
    end)
  end)

  T.test("SIGTERM gracefully shuts down background shell jobs", function()
    T.with_server("tests/fixtures/signal_bg.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-signal-bg")
      local out = util.join(ws, "agent.out")
      local err = util.join(ws, "agent.err")
      local job = T.proc.spawn({
        T.interp, T.agent_script, "--cwd", ws, "--background-wait-ms", "30000", "-p", "start",
      }, {
        cwd = T.root,
        env = T.agent_env(server),
        stdout_path = out,
        stderr_path = err,
        keep_files = true,
        new_pgroup = true,
      })
      T.assert_true(job ~= nil)
      local pid_file = util.join(ws, "job.pid")
      T.assert_true(T.wait_until(function()
        return util.file_exists(pid_file)
      end, 5000, 20), "background sh job did not start")
      local child_pid = tonumber(util.read_file(pid_file) or "")
      T.assert_true(child_pid ~= nil and child_pid > 0)
      T.assert_true(T.proc.is_alive(child_pid))
      T.proc.kill(job.pid, 15, false)
      local result = T.proc.wait(job, 3000, { kill_on_timeout = true, grace_ms = 500, keep_files = true })
      T.assert_true(result ~= nil)
      T.assert_eq(result.exit_code, 128 + 15, util.read_file(err))
      T.assert_true(T.wait_until(function()
        return not T.proc.is_alive(child_pid)
      end, 2000, 20), "background sh process survived agent SIGTERM")
    end)
  end)

  T.test("subagent runs asynchronously and parent collects notification", function()
    T.with_server("tests/fixtures/subagent.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent")
      util.write_file(util.join(ws, "AGENTS.md"), "ROOT_SUBAGENT_AGENTS")
      local r = T.run_agent({ "--enable-subagents", "-p", "delegate" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 12000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "PARENT_DONE_42")
      local log = T.read_log(server.log)
      local parent_requests, sub_requests = 0, 0
      local sub_req
      for _, req in ipairs(log) do
        local system = req.json.messages[1].content or ""
        if system:find("You are a subagent", 1, true) then
          sub_requests = sub_requests + 1
          sub_req = req
        else
          parent_requests = parent_requests + 1
        end
      end
      T.assert_eq(sub_requests, 1)
      T.assert_true(parent_requests >= 2)
      T.assert_true(sub_req ~= nil)
      local names = {}
      for _, tool in ipairs(sub_req.json.tools or {}) do names[#names + 1] = tool["function"].name end
      table.sort(names)
      T.assert_eq(table.concat(names, ","), "handoff,send_message,sh")
      T.assert_contains(sub_req.json.messages[#sub_req.json.messages].content, "say 42")
      T.assert_contains(sub_req.json.messages[1].content, "Share the workspace with the parent agent")
      T.assert_contains(sub_req.json.messages[1].content, "ROOT_SUBAGENT_AGENTS")
      local sub_ids = util.list_dir(util.join(ws, ".agent/subagents")) or {}
      T.assert_eq(#sub_ids, 1)
      local worker_log = util.join(ws, ".agent/subagents/" .. sub_ids[1] .. "/worker.log")
      T.assert_true(util.file_exists(worker_log))
    end)
  end)

  T.test("send_message sent while a subagent is busy is injected after its tool calls", function()
    T.with_server("tests/fixtures/subagent_midturn_message.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent-midturn")
      local r = T.run_agent({ "--enable-subagents", "-p", "delegate and steer" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 12000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "MIDTURN_OK")
      local log = T.read_log(server.log)
      local child_requests = 0
      local saw_injected_after_tool = false
      for _, req in ipairs(log) do
        if (req.json.messages[1].content or ""):find("You are a subagent", 1, true) then
          child_requests = child_requests + 1
          local tool_idx, msg_idx
          for i, m in ipairs(req.json.messages) do
            if m.role == "tool" and type(m.content) == "string"
              and m.content:find("child-tool-done", 1, true) then
              tool_idx = i
            end
            if m.role == "user" and type(m.content) == "string"
              and m.content:find("MIDTURN_MSG", 1, true) then
              msg_idx = i
            end
          end
          if tool_idx and msg_idx and tool_idx < msg_idx then
            saw_injected_after_tool = true
          end
        end
      end
      T.assert_eq(child_requests, 2)
      T.assert_true(saw_injected_after_tool, "mid-turn message was not injected after tool calls")
    end)
  end)

  T.test("recovered subagent finishes pending work and delivers its notification", function()
    T.with_server("tests/fixtures/subagent_resume.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent-resume")
      local stdin = T.write_stdin_file(ws, "delegate\n")
      local r1 = T.run_agent({ "--enable-subagents" }, {
        env = T.agent_env(server),
        workspace = ws,
        stdin_path = stdin,
        timeout_ms = 6000,
      })
      T.assert_true(r1 ~= nil)
      T.assert_eq(r1.exit_code, 0, r1.stderr)
      T.assert_eq(trim(r1.stdout), "DELEGATED")
      local r2 = T.run_agent({ "--enable-subagents", "--subagent-wait-ms", "3000", "-p", "continue" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 10000,
      })
      T.assert_true(r2 ~= nil)
      T.assert_eq(r2.exit_code, 0, r2.stderr)
      T.assert_eq(trim(r2.stdout), "PARENT_GOT_CHILD_DONE")
    end)
  end)

  T.test("send_message to a recovered subagent works and notifications are not duplicated", function()
    T.with_server("tests/fixtures/subagent_resume_send.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent-resume-send")
      local r1 = T.run_agent({ "--enable-subagents", "-p", "delegate" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 10000,
      })
      T.assert_true(r1 ~= nil)
      T.assert_eq(r1.exit_code, 0, r1.stderr)
      T.assert_eq(trim(r1.stdout), "INITIAL_DONE")
      local r2 = T.run_agent({ "--enable-subagents", "--subagent-wait-ms", "3000", "-p", "followup" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 10000,
      })
      T.assert_true(r2 ~= nil)
      T.assert_eq(r2.exit_code, 0, r2.stderr)
      T.assert_eq(trim(r2.stdout), "PARENT_FOLLOWUP_OK")
      local log = T.read_log(server.log)
      local first_followup_req
      for _, req in ipairs(log) do
        local msgs = (req.json and req.json.messages) or {}
        local last = msgs[#msgs] or {}
        if last.role == "user" and last.content == "followup" then
          first_followup_req = req
          break
        end
      end
      T.assert_true(first_followup_req ~= nil, "follow-up parent request not logged")
      local notices = 0
      for _, m in ipairs(first_followup_req.json.messages) do
        if m.role == "user" and type(m.content) == "string"
          and m.content:find("[Subagent ", 1, true) then
          notices = notices + 1
        end
      end
      T.assert_eq(notices, 1)
    end)
  end)

  T.test("subagent waits for its background sh job before replying", function()
    T.with_server("tests/fixtures/subagent_bg_job.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent-bg-job")
      local r = T.run_agent({ "--enable-subagents", "--subagent-wait-ms", "6000", "--background-wait-ms", "4000", "-p", "delegate bg" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 12000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "PARENT_BG_OK")
    end)
  end)

  T.test("recovery adopts a live old worker instead of starting a second one", function()
    T.with_server("tests/fixtures/subagent_crash_recovery.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent-crash-recovery")
      local setup = T.run_agent({ "-p", "setup" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 5000,
      })
      T.assert_true(setup ~= nil)
      T.assert_eq(setup.exit_code, 0, setup.stderr)
      T.assert_eq(trim(setup.stdout), "SETUP_OK")
      local parent_out = util.join(ws, "parent.out")
      local parent_err = util.join(ws, "parent.err")
      local parent, perr = T.proc.spawn({
        T.interp, T.agent_script, "--enable-subagents", "--cwd", ws, "-p", "delegate",
      }, {
        cwd = T.root,
        env = T.agent_env(server),
        new_pgroup = true,
        stdout_path = parent_out,
        stderr_path = parent_err,
        keep_files = true,
      })
      T.assert_true(parent ~= nil, perr)
      local marker = util.join(ws, "side_effect.log")
      T.assert_true(T.wait_until(function()
        return util.file_exists(marker)
      end, 6000, 20), "subagent tool did not start")
      T.proc.kill(parent.pid, 9, false)
      T.proc.wait(parent, 2000, { kill_on_timeout = false, keep_files = true })
      local r2 = T.run_agent({
        "--enable-subagents", "--subagent-wait-ms", "6000", "-p", "continue",
      }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 12000,
      })
      T.assert_true(r2 ~= nil)
      T.assert_eq(r2.exit_code, 0, r2.stderr)
      T.assert_eq(trim(r2.stdout), "PARENT_RECOVERED")
      local side = util.read_file(marker) or ""
      local _, count = side:gsub("x", "")
      T.assert_eq(count, 1)
    end)
  end)

  T.test("subagent checkpoint avoids repeating interrupted tool after shutdown", function()
    T.with_server("tests/fixtures/subagent_shutdown_checkpoint.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent-shutdown-checkpoint")
      local marker = util.join(ws, "side_effect.log")
      local cmd = string.format(
        "( printf 'delegate\\n'; while [ ! -f %s ]; do sleep 0.05; done; printf '/exit\\n' ) | %s %s --enable-subagents --cwd %s",
        util.shell_quote(marker),
        util.shell_quote(T.interp),
        util.shell_quote(T.agent_script),
        util.shell_quote(ws)
      )
      local r1 = T.run_shell(cmd, {
        env = T.agent_env(server),
        timeout_ms = 8000,
      })
      T.assert_true(r1 ~= nil)
      T.assert_eq(r1.exit_code, 0, r1.stderr)
      T.assert_contains(r1.stdout, "PARENT_STARTED")
      T.assert_true(util.file_exists(marker), "subagent tool did not start")
      local side1 = util.read_file(marker) or ""
      local _, count1 = side1:gsub("x", "")
      T.assert_eq(count1, 1)

      local r2 = T.run_agent({
        "--enable-subagents", "--subagent-wait-ms", "6000", "-p", "continue",
      }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 10000,
      })
      T.assert_true(r2 ~= nil)
      T.assert_eq(r2.exit_code, 0, r2.stderr)
      T.assert_eq(trim(r2.stdout), "PARENT_RECOVERED")
      local side2 = util.read_file(marker) or ""
      local _, count2 = side2:gsub("x", "")
      T.assert_eq(count2, 1)
      local sub_root = util.join(ws, ".agent/subagents")
      local history
      for _, id in ipairs(util.list_dir(sub_root) or {}) do
        local p = util.join(sub_root, id .. "/history.json")
        if util.file_exists(p) then history = util.read_file(p) end
      end
      T.assert_true(history ~= nil, "subagent history missing")
      T.assert_contains(history, "Tool call interrupted")
    end)
  end)

  T.test("create_subagent with fork=true returns an error when integrations are enabled", function()
    T.with_server("tests/fixtures/fork_error.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-fork")
      local stdin = T.write_stdin_file(ws, "fork\n/exit\n")
      local r = T.run_agent({ "--enable-subagents", "--integrations" }, {
        env = T.agent_env(server),
        workspace = ws,
        stdin_path = stdin,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_contains(r.stdout, "FORK_REJECTED")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 2)
      for _, req in ipairs(log) do
        T.assert_true(not (req.json.messages[1].content or ""):find("You are a subagent", 1, true))
      end
    end)
  end)

  T.test("create_subagent with fork=true copies parent context when integrations are disabled", function()
    T.with_server("tests/fixtures/fork_context.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-fork-context")
      local r = T.run_agent({ "--enable-subagents", "-p", "remember SECRET_CTX" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 12000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "FORK_OK")
      local log = T.read_log(server.log)
      local sub_requests = 0
      for _, req in ipairs(log) do
        if (req.json.messages[1].content or ""):find("You are a subagent", 1, true) then
          sub_requests = sub_requests + 1
          T.assert_eq(req.json.messages[2].role, "user")
          T.assert_contains(req.json.messages[2].content, "SECRET_CTX")
          T.assert_contains(req.json.messages[#req.json.messages].content, "child task")
        end
      end
      T.assert_eq(sub_requests, 1)
    end)
  end)

  T.test("send_message queues a follow-up and the reply arrives asynchronously", function()
    T.with_server("tests/fixtures/send_message.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-send-message")
      local r = T.run_agent({ "--enable-subagents", "-p", "delegate then ask" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 12000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "GOT_ASYNC_42")
      local log = T.read_log(server.log)
      local saw_ack = false
      for _, req in ipairs(log) do
        if not (req.json.messages[1].content or ""):find("You are a subagent", 1, true) then
          for _, m in ipairs(req.json.messages) do
            if m.role == "tool" and type(m.content) == "string"
              and m.content:find("Queued message #", 1, true) then
              saw_ack = true
            end
          end
        end
      end
      T.assert_true(saw_ack, "send_message should return a queued acknowledgement")
    end)
  end)

  T.test("create_subagent cwd sets the subagent working directory", function()
    T.with_server("tests/fixtures/subagent_cwd.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent-cwd")
      util.mkdir_p(util.join(ws, "subdir"))
      local r = T.run_agent({ "--enable-subagents", "-p", "delegate in subdir" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 12000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "CWD_OK")
      local log = T.read_log(server.log)
      local child_reqs = 0
      for _, req in ipairs(log) do
        local system = req.json.messages[1].content or ""
        if system:find("You are a subagent", 1, true) then
          child_reqs = child_reqs + 1
          T.assert_contains(system, "Working directory: " .. util.join(ws, "subdir"))
          T.assert_contains(system, "share the filesystem with the parent agent")
          T.assert_true(not system:find("Share the workspace", 1, true))
        end
      end
      T.assert_eq(child_reqs, 2)
    end)
  end)

  T.test("subagents have send_message and know the parent id", function()
    T.with_server("tests/fixtures/subagent_to_parent.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent-to-parent")
      local r = T.run_agent({ "--enable-subagents", "-p", "delegate and ping" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 12000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "PARENT_GOT_CHILD_MESSAGE")
      local log = T.read_log(server.log)
      local child_req
      for _, req in ipairs(log) do
        if (req.json.messages[1].content or ""):find("You are a subagent", 1, true) then
          child_req = req
          break
        end
      end
      T.assert_true(child_req ~= nil, "no subagent request logged")
      T.assert_match(child_req.json.messages[1].content, "Parent agent id: %S+")
      local saw_send_message = false
      for _, tool in ipairs(child_req.json.tools or {}) do
        if tool["function"].name == "send_message" then
          saw_send_message = true
          T.assert_contains(tool["function"].description, "parent agent")
        end
      end
      T.assert_true(saw_send_message, "subagent is missing send_message tool")
    end)
  end)

  T.test("AGENTS.md and --main-agent-load files are loaded in order and re-read after handoff", function()
    local ws = T.tmp_dir("e2e-context-files")
    util.write_file(util.join(ws, "AGENTS.md"), "AGENTS_V1")
    util.write_file(util.join(ws, "first.md"), "FIRST_V1")
    util.write_file(util.join(ws, "second.md"), "SECOND_V1")
    T.with_server("tests/fixtures/context_files_handoff.lua", { env = { CONTEXT_TEST_WS = ws } }, function(server)
      local r = T.run_agent({ "--main-agent-load=first.md,second.md", "-p", "handoff" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 6000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "RELOADED_OK")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 2)
      local first = log[1].json.messages[1].content
      local after = log[2].json.messages[1].content
      T.assert_contains(first, "AGENTS_V1")
      T.assert_contains(first, "FIRST_V1")
      T.assert_contains(first, "SECOND_V1")
      T.assert_contains(after, "AGENTS_V2")
      T.assert_contains(after, "FIRST_V2")
      T.assert_contains(after, "SECOND_V2")
      T.assert_true(not after:find("AGENTS_V1", 1, true))
    end)
  end)

  T.test("AGENTS.md applies to all agents while --main-agent-load only applies to the main agent", function()
    local ws = T.tmp_dir("e2e-context-subagent")
    util.mkdir_p(util.join(ws, "subdir"))
    util.write_file(util.join(ws, "AGENTS.md"), "ROOT_AGENTS")
    util.write_file(util.join(ws, "subdir/AGENTS.md"), "SUBDIR_AGENTS")
    util.write_file(util.join(ws, "main_only.md"), "MAIN_LOAD_ONLY")
    T.with_server("tests/fixtures/context_files_subagent.lua", {}, function(server)
      local r = T.run_agent({ "--enable-subagents", "--main-agent-load", "main_only.md", "-p", "delegate" }, {
        env = T.agent_env(server),
        workspace = ws,
        timeout_ms = 12000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "SUBAGENT_CONTEXT_OK")
    end)
  end)

  T.test("--main-agent-load rejects a missing file at startup", function()
    local ws = T.tmp_dir("e2e-context-missing")
    local r = T.run_agent({ "--main-agent-load=missing.md", "-p", "hi" }, {
      env = { OPENAI_BASE_URL = "http://127.0.0.1:1/v1", OPENAI_API_KEY = "unused", AGENT_LOG_LEVEL = "error" },
      workspace = ws,
      timeout_ms = 3000,
    })
    T.assert_true(r ~= nil)
    T.assert_eq(r.exit_code, 2)
    T.assert_contains(r.stderr, "cannot read --main-agent-load")
  end)

  T.test("integration_reload and integration_tool work in REPL", function()
    local v1 = util.join(T.root, "tests/fixtures/test_integration.lua")
    local v2 = util.join(T.root, "tests/fixtures/test_integration_v2.lua")
    T.with_server("tests/fixtures/integration_reload.lua", { env = { TEST_INTEGRATION_V2 = v2 } }, function(server)
      local ws = T.tmp_dir("e2e-integration")
      local stdin = T.write_stdin_file(ws, "hi\n/exit\n")
      local r = T.run_agent({ "--integrations", "--integration=" .. v1 }, {
        env = T.agent_env(server),
        workspace = ws,
        stdin_path = stdin,
        timeout_ms = 8000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_contains(r.stdout, "RELOAD_OK")
      local log = T.read_log(server.log)
      T.assert_eq(#log, 3)
      local names = {}
      for _, tool in ipairs(log[1].json.tools or {}) do names[#names + 1] = tool["function"].name end
      T.assert_true(#names >= 4)
      local reload_desc
      for _, tool in ipairs(log[1].json.tools or {}) do
        if tool["function"].name == "integration_reload" then reload_desc = tool["function"].description end
      end
      T.assert_true(reload_desc ~= nil)
      -- Tool definitions stay static (stable prefix for prompt caching);
      -- the reload result carries the updated integration list.
      local first_desc
      for i, req in ipairs(log) do
        local desc
        for _, tool in ipairs(req.json.tools or {}) do
          if tool["function"].name == "integration_tool" then
            desc = tool["function"].description
          end
        end
        T.assert_true(desc ~= nil, "integration_tool description missing")
        if i == 1 then
          first_desc = desc
        else
          T.assert_eq(desc, first_desc, "integration_tool description changed after reload")
        end
        T.assert_true(not desc:find("v2", 1, true),
          "integration_tool description must not change after reload")
      end
      local reload_result
      for _, m in ipairs(log[2].json.messages) do
        if m.role == "tool" and type(m.content) == "string" and m.content:find("loaded", 1, true) then
          reload_result = m.content
        end
      end
      T.assert_true(reload_result ~= nil, "integration_reload tool result missing")
      T.assert_contains(reload_result, "v2")
    end)
  end)

  T.test("LLM request prefix stays stable across tool calls and integration_reload", function()
    local v1 = util.join(T.root, "tests/fixtures/test_integration.lua")
    local v2 = util.join(T.root, "tests/fixtures/test_integration_v2.lua")
    T.with_server("tests/fixtures/integration_reload.lua", { env = { TEST_INTEGRATION_V2 = v2 } }, function(server)
      local ws = T.tmp_dir("e2e-prefix-stable")
      local stdin = T.write_stdin_file(ws, "hi\n/exit\n")
      local r = T.run_agent({ "--enable-subagents", "--integrations", "--integration=" .. v1 }, {
        env = T.agent_env(server),
        workspace = ws,
        stdin_path = stdin,
        timeout_ms = 8000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_contains(r.stdout, "RELOAD_OK")
      local log = T.read_log(server.log)
      T.assert_true(#log >= 3, "expected at least 3 LLM requests, got " .. tostring(#log))
      local first_tools = json.encode(log[1].json.tools)
      local first_system = log[1].json.messages[1].content
      for i, req in ipairs(log) do
        local label = "request " .. tostring(i)
        T.assert_eq(json.encode(req.json.tools), first_tools, label .. " changed tool definitions")
        T.assert_eq(req.json.messages[1].role, "system", label .. " changed system role")
        T.assert_eq(req.json.messages[1].content, first_system, label .. " changed system prompt")
        if i > 1 then
          local prev = log[i - 1].json.messages
          local cur = req.json.messages
          T.assert_true(#cur >= #prev, label .. " shrank message history")
          for j = 1, #prev do
            T.assert_eq(json.encode(cur[j]), json.encode(prev[j]),
              string.format("%s changed message prefix at index %d", label, j))
          end
        end
      end
    end)
  end)

  T.test("integrations are rejected in one-shot mode at startup", function()
    local ws = T.tmp_dir("e2e-integration-guard")
    local r = T.run_agent({ "--integrations", "-p", "hi" }, {
      env = { OPENAI_BASE_URL = "http://127.0.0.1:1/v1", OPENAI_API_KEY = "unused", AGENT_LOG_LEVEL = "error" },
      workspace = ws,
      timeout_ms = 3000,
    })
    T.assert_true(r ~= nil)
    T.assert_eq(r.exit_code, 2)
    T.assert_contains(r.stderr, "integrations only work in REPL")
  end)

  T.test("REPL handles /help and /exit without calling the LLM", function()
    local ws = T.tmp_dir("e2e-repl-help")
    local stdin = T.write_stdin_file(ws, "/help\n/exit\n")
    local r = T.run_agent({}, {
      env = { OPENAI_BASE_URL = "http://127.0.0.1:1/v1", OPENAI_API_KEY = "unused", AGENT_LOG_LEVEL = "error" },
      workspace = ws,
      stdin_path = stdin,
      timeout_ms = 3000,
    })
    T.assert_true(r ~= nil)
    T.assert_eq(r.exit_code, 0, r.stderr)
    T.assert_contains(r.stdout, "REPL commands")
  end)

  T.test("paired Telegram chat drives the agent and send_message replies", function()
    T.with_server("tests/fixtures/telegram_handler.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-telegram")
      util.write_json_file(util.join(ws, ".agent/integrations/telegram/state.json"), {
        offset = 0,
        paired = {
          ["777"] = { paired_at = 1, username = "alice", chat_type = "private" },
        },
        pending = {},
      })
      local telegram_path = util.join(T.root, "integrations/telegram.lua")
      local env = T.agent_env(server, {
        TELEGRAM_BOT_TOKEN = "TEST",
        TELEGRAM_API_BASE = server.url,
        TELEGRAM_POLL_INTERVAL_MS = "0",
        TELEGRAM_PAIR_THROTTLE_MS = "0",
        TELEGRAM_TIMEOUT_MS = "2000",
        TELEGRAM_CONNECT_TIMEOUT_MS = "1000",
      })
      local cmd = string.format(
        "( while [ ! -f %s ]; do sleep 0.05; done; printf '/exit\\n' ) | %s %s --cwd %s --integration %s",
        util.shell_quote(server.marker),
        util.shell_quote(T.interp),
        util.shell_quote(T.agent_script),
        util.shell_quote(ws),
        util.shell_quote(telegram_path)
      )
      local r = T.run_shell(cmd, { env = env, timeout_ms = 10000 })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_contains(r.stdout, "SENT")
      T.assert_true(T.wait_until(function()
        local log = T.read_log(server.log)
        local saw_update, saw_reply, saw_chat = false, false, false
        for _, req in ipairs(log) do
          if req.path:match("/botTEST/getUpdates$") then
            if req.json and req.json.offset == 0 then saw_update = true end
          elseif req.path:match("/botTEST/sendMessage$") then
            if req.json and req.json.text == "reply from agent" then saw_reply = true end
          elseif req.path:match("/chat/completions$") then
            saw_chat = true
            local body = req.body or ""
            assert(body:find("hello telegram", 1, true) and body:find("chat_id: 777", 1, true))
          end
        end
        return saw_update and saw_reply and saw_chat
      end, 2000, 20), "expected Telegram update, reply and chat request in mock log")
      local log = T.read_log(server.log)
      local found_chat_metadata = false
      for _, req in ipairs(log) do
        if req.path:match("/chat/completions$") then
          local body = req.body or ""
          if body:find("hello telegram", 1, true) and body:find("chat_id: 777", 1, true) then
            found_chat_metadata = true
          end
        end
      end
      T.assert_true(found_chat_metadata)
    end)
  end)

  T.test("subagents do not inherit integrations", function()
    T.with_server("tests/fixtures/subagent_integration.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent-integration")
      local integration = util.join(T.root, "tests/fixtures/test_integration.lua")
      local env = T.agent_env(server)
      local cmd = string.format(
        "( printf 'hi\\n'; while [ ! -f %s ]; do sleep 0.05; done; printf '/exit\\n' ) | %s %s --cwd %s --enable-subagents --integrations --integration %s",
        util.shell_quote(server.marker),
        util.shell_quote(T.interp),
        util.shell_quote(T.agent_script),
        util.shell_quote(ws),
        util.shell_quote(integration)
      )
      local r = T.run_shell(cmd, { env = env, timeout_ms = 10000 })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_true(T.wait_until(function()
        local log = T.read_log(server.log)
        for _, req in ipairs(log) do
          if (req.json.messages[1].content or ""):find("You are a subagent", 1, true) then
            return true
          end
        end
        return false
      end, 2000, 20), "subagent request was not logged")
      local log = T.read_log(server.log)
      local sub_req, parent_has_integration = nil, false
      for _, req in ipairs(log) do
        local system = req.json.messages[1].content or ""
        if system:find("You are a subagent", 1, true) then
          sub_req = req
        else
          for _, tool in ipairs(req.json.tools or {}) do
            if tool["function"].name == "integration_tool" then parent_has_integration = true end
          end
        end
      end
      T.assert_true(parent_has_integration)
      T.assert_true(sub_req ~= nil)
      local names = {}
      for _, tool in ipairs(sub_req.json.tools or {}) do names[#names + 1] = tool["function"].name end
      table.sort(names)
      T.assert_eq(table.concat(names, ","), "handoff,send_message,sh")
      T.assert_true(not (sub_req.json.messages[1].content or ""):find("Integrations:", 1, true))
    end)
  end)
  T.test("subagents scrub all inherited TELEGRAM_* environment variables", function()
    T.with_server("tests/fixtures/subagent_env.lua", {}, function(server)
      local ws = T.tmp_dir("e2e-subagent-env")
      local r = T.run_agent({ "--enable-subagents", "-p", "check env" }, {
        env = T.agent_env(server, { TELEGRAM_POLL_INTERVAL_MS = "leak-me" }),
        workspace = ws,
        timeout_ms = 10000,
      })
      T.assert_true(r ~= nil)
      T.assert_eq(r.exit_code, 0, r.stderr)
      T.assert_eq(trim(r.stdout), "ENV_OK")
    end)
  end)
end
