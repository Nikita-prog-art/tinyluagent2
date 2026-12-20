return function(T)
  local proc = T.proc
  local util = T.util

  T.section("proc")
  T.test("runs a command and captures stdout, stderr and exit code", function()
    local r = proc.run({ "/bin/sh", "-c", "printf out; printf err >&2; exit 3" }, { timeout_ms = 1000 })
    T.assert_true(r ~= nil)
    T.assert_eq(r.exit_code, 3)
    T.assert_true(r.ok == false)
    T.assert_true(r.timed_out == false)
    T.assert_eq(r.stdout, "out")
    T.assert_eq(r.stderr, "err")
  end)

  T.test("kills a timed-out process group quickly", function()
    local started = util.now_ms()
    local r = proc.run({ "/bin/sh", "-c", "sleep 5" }, { timeout_ms = 100, grace_ms = 100 })
    local elapsed = util.now_ms() - started
    T.assert_eq(r.timed_out, true)
    T.assert_true(elapsed < 2000, "timeout took too long: " .. tostring(elapsed))
  end)

  T.test("honours cwd and env overrides/unset", function()
    local dir = T.tmp_dir("proc-cwd")
    util.write_file(util.join(dir, "marker.txt"), "x")
    local r = proc.run({ "/bin/sh", "-c", 'pwd; printf "%s|%s" "$FOO" "${REMOVE:-unset}"' }, {
      cwd = dir,
      env = { FOO = "bar", REMOVE = false },
      timeout_ms = 1000,
    })
    T.assert_eq(r.exit_code, 0)
    T.assert_contains(r.stdout, dir)
    T.assert_contains(r.stdout, "bar|unset")
  end)

  T.test("combines stdout and stderr into one file when requested", function()
    local dir = T.tmp_dir("proc-combine")
    local path = util.join(dir, "both.log")
    local r = proc.run({ "/bin/sh", "-c", "echo out; echo err >&2" }, {
      stdout_path = path,
      stderr_path = path,
      combine = true,
      timeout_ms = 1000,
      keep_files = true,
    })
    T.assert_eq(r.exit_code, 0)
    local data = util.read_file(path)
    T.assert_contains(data, "out")
    T.assert_contains(data, "err")
  end)

  T.test("open creates files with requested permissions", function()
    local bit = require("bit")
    local dir = T.tmp_dir("proc-open-mode")
    local path = util.join(dir, "mode.txt")
    local fd = T.C.open(path, bit.bor(1, 64, 512), 420)
    T.assert_true(fd >= 0)
    T.C.close(fd)
    local r = T.run_shell("stat -c %a " .. util.shell_quote(path))
    T.assert_eq(r.exit_code, 0, r.stderr)
    local mode = r.stdout:match("%d%d%d")
    T.assert_true(mode ~= nil)
    T.assert_true(mode ~= "000", "mode was " .. tostring(mode))
  end)

  T.test("read_output only reads the tail of large output files", function()
    local dir = T.tmp_dir("proc-big-output")
    local out = util.join(dir, "out")
    local err = util.join(dir, "err")
    local job = proc.spawn({ "/bin/sh", "-c", "printf BEGIN; head -c 300000 /dev/zero | tr '\\0' a" }, {
      stdout_path = out,
      stderr_path = err,
      keep_files = true,
    })
    T.assert_true(job ~= nil)
    local result = proc.wait(job, 3000, { kill_on_timeout = true, keep_files = true })
    T.assert_eq(result.exit_code, 0)
    T.assert_true(#result.stdout <= 200000)
    T.assert_true(not result.stdout:find("BEGIN", 1, true))
  end)

  T.test("relative redirect paths are resolved in parent cwd, not child cwd", function()
    local child_dir = T.tmp_dir("proc-relative-cwd")
    local rel = ".tmp/proc-relative-" .. util.unique_id("") .. ".out"
    local abs = util.join(T.root, rel)
    util.mkdir_p(util.dirname(abs))
    os.remove(abs)
    local job = proc.spawn({ "/bin/sh", "-c", "pwd" }, {
      cwd = child_dir,
      stdout_path = rel,
      stderr_path = rel,
      keep_files = true,
    })
    T.assert_true(job ~= nil)
    local result = proc.wait(job, 1000, { kill_on_timeout = true, keep_files = true })
    T.assert_eq(result.exit_code, 0, result.stderr)
    local data = util.read_file(abs)
    T.assert_true(data ~= nil, "redirect file missing at parent-relative path " .. abs)
    T.assert_contains(data, child_dir)
    os.remove(abs)
  end)

  T.test("child reports chdir failure to captured stderr", function()
    local dir = T.tmp_dir("proc-chdir-fail")
    local out = util.join(dir, "out")
    local err = util.join(dir, "err")
    local r = proc.run({ "/bin/sh", "-c", "true" }, {
      cwd = util.join(dir, "missing"),
      stdout_path = out,
      stderr_path = err,
      keep_files = true,
      timeout_ms = 1000,
    })
    T.assert_eq(r.exit_code, 126)
    T.assert_contains(r.stderr, "chdir")
  end)

  T.test("lock fd is not inherited by spawned children", function()
    local dir = T.tmp_dir("proc-lock-inherit")
    local lock_path = util.join(dir, "lock")
    local lock = util.lock_file(lock_path, 1000)
    T.assert_true(lock ~= nil)
    local job = proc.spawn({ "/bin/sh", "-c", "sleep 0.4" }, { new_pgroup = true })
    T.assert_true(job ~= nil)
    util.unlock_file(lock)
    util.sleep(50)
    local started = util.now_ms()
    local second, err = util.lock_file(lock_path, 200)
    local elapsed = util.now_ms() - started
    if second then util.unlock_file(second) end
    proc.wait(job, 2000, { kill_on_timeout = true })
    T.assert_true(second ~= nil, "child inherited lock fd: " .. tostring(err))
    T.assert_true(elapsed < 150, "lock acquisition blocked for " .. tostring(elapsed) .. "ms")
  end)

  T.test("spawned children restore default SIGPIPE", function()
    local r = proc.run({ "/bin/sh", "-c", "seq 1 100000 | head -n 1 >/dev/null" }, {
      timeout_ms = 3000,
    })
    T.assert_true(r ~= nil)
    T.assert_eq(r.exit_code, 0, r.stderr)
    T.assert_true(not tostring(r.stderr):find("Broken pipe", 1, true),
      "child inherited ignored SIGPIPE: " .. tostring(r.stderr))
  end)

  T.test("polls a background job and reads its output", function()
    local dir = T.tmp_dir("proc-bg")
    local out = util.join(dir, "out")
    local err = util.join(dir, "err")
    local job = proc.spawn({ "/bin/sh", "-c", "echo started; sleep 0.1; echo done" }, {
      stdout_path = out,
      stderr_path = err,
      keep_files = true,
    })
    T.assert_true(job ~= nil)
    T.assert_true(proc.is_alive(job.pid))
    local done = nil
    T.assert_true(T.wait_until(function()
      done = proc.check(job)
      return done ~= nil
    end, 3000, 20), "background job did not finish")
    T.assert_eq(done.exit_code, 0)
    T.assert_contains(proc.read_output(job), "done")
  end)
end
