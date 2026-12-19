return function(T)
  local Agent = require("lib.agent")
  local tools = require("lib.tools")
  local util = T.util

  T.section("tools")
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
end
