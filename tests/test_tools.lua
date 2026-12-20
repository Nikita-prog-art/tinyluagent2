return function(T)
  local Agent = require("lib.agent")
  local tools = require("lib.tools")
  local util = T.util

  T.section("tools")
  T.test("read_image registers when enabled and returns only a placeholder", function()
    local ws = T.tmp_dir("tools-read-image")
    local pic = util.join(ws, "pic.png")
    assert(util.write_file(pic, "\137PNG\r\n\26\nfake-png-data"))
    local agent = Agent.new({ workspace = ws, read_images = true, system_prompt = "test" })
    local disabled = Agent.new({ workspace = ws, read_images = false, system_prompt = "test" })
    local function tool_names(a)
      local names = {}
      for _, d in ipairs(tools.definitions(a)) do names[#names + 1] = d["function"].name end
      return table.concat(names, ",")
    end
    T.assert_contains(tool_names(agent), "read_image")
    T.assert_true(not tool_names(disabled):find("read_image", 1, true))
    local out = tools.read_image(agent, { path = "pic.png" })
    T.assert_contains(out, "Image loaded:")
    T.assert_contains(out, pic)
    T.assert_contains(out, "image/png")
    T.assert_true(not out:find("base64", 1, true))
    T.assert_true(not out:find("fake-png-data", 1, true))
    T.assert_eq(#agent.pending_images, 1)
    T.assert_eq(agent.pending_images[1].path, pic)
    T.assert_eq(agent.pending_images[1].mime, "image/png")
    T.assert_true(agent.pending_images[1].data_url:match("^data:image/png;base64,") ~= nil)
    T.assert_true(agent.pending_images[1].data_url:find(util.base64_encode("\137PNG\r\n\26\nfake-png-data"), 1, true) ~= nil)
    T.assert_contains(tools.read_image(agent, { path = "missing.png" }), "not found")
    local bad = util.join(ws, "bad.txt")
    assert(util.write_file(bad, "not an image"))
    T.assert_contains(tools.read_image(agent, { path = "bad.txt" }), "unsupported image format")
    T.assert_contains(disabled:execute_tool("read_image", { path = "pic.png" }), "not enabled")
    T.assert_eq(#agent.pending_images, 1)
  end)

  T.test("handoff clears in-memory images", function()
    local ws = T.tmp_dir("tools-handoff-images")
    local agent = Agent.new({ workspace = ws, read_images = true, system_prompt = "test" })
    agent.images["img_test"] = { data_url = "data:image/png;base64,AAAA" }
    agent.pending_images[#agent.pending_images + 1] = { id = "img_pending" }
    assert(util.write_file(util.join(ws, "handoff.md"), "new conversation"))
    local ok, err = agent:handoff("handoff.md")
    T.assert_true(ok, err)
    T.assert_eq(next(agent.images), nil)
    T.assert_eq(#agent.pending_images, 0)
  end)

  T.test("sh reports exit status and moves a timed-out foreground command to background", function()
    local ws = T.tmp_dir("tools-sh")
    local agent = Agent.new({ workspace = ws, system_prompt = "test" })
    local out = tools.sh(agent, { command = "printf 'hello'; exit 7", wait_ms = 1000 })
    T.assert_contains(out, "hello")
    T.assert_contains(out, "exit 7")
    local started = util.now_ms()
    local timed = tools.sh(agent, { command = "sleep 0.25; printf late-foreground", wait_ms = 50 })
    local elapsed = util.now_ms() - started
    T.assert_contains(timed, "background job")
    T.assert_contains(timed, "moved to background")
    T.assert_true(elapsed < 1500, "foreground timeout wait took too long: " .. tostring(elapsed))
    local ids = {}
    for id in pairs(agent.jobs) do ids[#ids + 1] = id end
    T.assert_eq(#ids, 1)
    local notification
    T.assert_true(T.wait_until(function()
      local notifications = tools.poll_jobs(agent)
      if #notifications > 0 then
        notification = notifications[1]
        return true
      end
      return false
    end, 3000, 20), "moved-to-background job did not notify")
    T.assert_contains(notification, "late-foreground")
    T.assert_contains(notification, "exit_code: 0")
    T.assert_eq(next(agent.jobs), nil)
  end)

  T.test("sh background job returns logs and completion notification", function()
    local ws = T.tmp_dir("tools-bg")
    local agent = Agent.new({ workspace = ws, system_prompt = "test" })
    local msg = tools.sh(agent, { command = "echo bg-started; sleep 0.1; echo bg-done", run_in_background = true })
    T.assert_contains(msg, "background job")
    local ids = {}
    for id in pairs(agent.jobs) do ids[#ids + 1] = id end
    T.assert_eq(#ids, 1)
    local notification
    T.assert_true(T.wait_until(function()
      local notifications = tools.poll_jobs(agent)
      if #notifications > 0 then
        notification = notifications[1]
        return true
      end
      return false
    end, 3000, 20), "background job notification did not arrive")
    T.assert_contains(notification, "bg-started")
    T.assert_contains(notification, "bg-done")
    T.assert_contains(notification, "exit_code: 0")
    T.assert_eq(next(agent.jobs), nil)
  end)

  T.test("sh background ignores wait_ms and returns immediately", function()
    local ws = T.tmp_dir("tools-bg-wait")
    local agent = Agent.new({ workspace = ws, system_prompt = "test" })
    local started = util.now_ms()
    local msg = tools.sh(agent, {
      command = "sleep 0.5; printf fast",
      run_in_background = true,
      wait_ms = 5000,
    })
    local elapsed = util.now_ms() - started
    T.assert_true(elapsed < 500, "background sh waited for wait_ms: " .. tostring(elapsed))
    T.assert_contains(msg, "background job")
    local job_count = 0
    for _ in pairs(agent.jobs) do job_count = job_count + 1 end
    T.assert_eq(job_count, 1)
    local notification
    T.assert_true(T.wait_until(function()
      local notifications = tools.poll_jobs(agent)
      if #notifications > 0 then
        notification = notifications[1]
        return true
      end
      return false
    end, 3000, 20), "background job notification did not arrive")
    T.assert_contains(notification, "fast")
    T.assert_eq(next(agent.jobs), nil)
  end)

  T.test("large foreground output keeps full file with path and offsets", function()
    local old = os.getenv("AGENT_OUTPUT_LIMIT_BYTES")
    util.setenv("AGENT_OUTPUT_LIMIT_BYTES", "100")
    local ok, err = pcall(function()
      local ws = T.tmp_dir("tools-big-foreground")
      local agent = Agent.new({ workspace = ws, system_prompt = "test" })
      local out = tools.sh(agent, {
        command = "head -c 300 /dev/zero | tr '\\0' z",
        wait_ms = 2000,
      })
      T.assert_contains(out, "output_truncated: true")
      T.assert_contains(out, "stdout_offset: 300")
      T.assert_contains(out, "stdout_returned_start: 200")
      local path = out:match("stdout_path: ([^\n]+)")
      T.assert_true(path ~= nil and util.file_exists(path), tostring(out))
      local data = util.read_file(path)
      T.assert_eq(#data, 300)
      T.assert_eq(data:gsub("[^z]", ""):len(), 300)
    end)
    util.setenv("AGENT_OUTPUT_LIMIT_BYTES", old)
    if not ok then error(err, 0) end
  end)

  T.test("large background notification keeps full file with path and offsets", function()
    local old = os.getenv("AGENT_OUTPUT_LIMIT_BYTES")
    util.setenv("AGENT_OUTPUT_LIMIT_BYTES", "100")
    local ok, err = pcall(function()
      local ws = T.tmp_dir("tools-big-background")
      local agent = Agent.new({ workspace = ws, system_prompt = "test" })
      local msg = tools.sh(agent, {
        command = "head -c 300 /dev/zero | tr '\\0' z",
        run_in_background = true,
      })
      T.assert_contains(msg, "stdout:")
      local notification
      T.assert_true(T.wait_until(function()
        local n = tools.poll_jobs(agent)
        if #n > 0 then notification = n[1]; return true end
        return false
      end, 3000, 20), "background job did not notify")
      T.assert_contains(notification, "output_truncated: true")
      T.assert_contains(notification, "stdout_offset: 300")
      T.assert_contains(notification, "stdout_returned_start: 200")
      local path = notification:match("stdout_path: ([^\n]+)")
      T.assert_true(path ~= nil and util.file_exists(path), tostring(notification))
      T.assert_eq(#(util.read_file(path) or ""), 300)
      agent:shutdown()
    end)
    util.setenv("AGENT_OUTPUT_LIMIT_BYTES", old)
    if not ok then error(err, 0) end
  end)

  T.test("running_jobs ignores jobs skipped after a background wait timeout", function()
    local ws = T.tmp_dir("tools-skip-running")
    local agent = Agent.new({ workspace = ws, system_prompt = "test" })
    tools.sh(agent, { command = "sleep 2", run_in_background = true })
    T.assert_true(tools.has_pending_jobs(agent))
    tools.mark_pending_jobs_skipped(agent)
    T.assert_true(not tools.has_pending_jobs(agent))
    T.assert_eq(tools.running_jobs(agent), 0)
    agent:shutdown()
  end)

  T.test("moved-to-background notification reports offset to new data", function()
    local old = os.getenv("AGENT_OUTPUT_LIMIT_BYTES")
    util.setenv("AGENT_OUTPUT_LIMIT_BYTES", "100")
    local ok, err = pcall(function()
      local ws = T.tmp_dir("tools-offset-new-data")
      local agent = Agent.new({ workspace = ws, system_prompt = "test" })
      local initial = tools.sh(agent, {
        command = "printf " .. string.rep("a", 150) .. "; sleep 0.5; printf " .. string.rep("b", 150),
        wait_ms = 200,
      })
      T.assert_contains(initial, "moved to background")
      T.assert_contains(initial, "output_truncated: true")
      T.assert_contains(initial, "stdout_offset: 150")
      local notification
      T.assert_true(T.wait_until(function()
        local n = tools.poll_jobs(agent)
        if #n > 0 then notification = n[1]; return true end
        return false
      end, 3000, 20), "background job did not notify")
      T.assert_contains(notification, "stdout_offset: 300")
      T.assert_contains(notification, "stdout_returned_start: 200")
      T.assert_contains(notification, "stdout_new_data_offset: 150")
    end)
    util.setenv("AGENT_OUTPUT_LIMIT_BYTES", old)
    if not ok then error(err, 0) end
  end)
end
