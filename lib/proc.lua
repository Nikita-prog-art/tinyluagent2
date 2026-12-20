-- Process spawning with fork/exec, timeouts, and background job polling.
local ffi = require("lib.cdefs")
local C = ffi.C
local bit = require("bit")
local util = require("lib.util")

local M = {}

local O_RDONLY = 0
local O_WRONLY = 1
local O_CREAT = 64
local O_TRUNC = 512

local WNOHANG = 1
local SIGTERM = 15
local SIGKILL = 9

local function decode_status(status)
  local sig = bit.band(status, 0x7f)
  if sig == 0 then
    return bit.band(bit.rshift(status, 8), 0xff), nil
  end
  return nil, sig
end

local function open_fd(path, flags)
  return C.open(path, flags, 420) -- 0644
end

local function redirect_child(argv, opts)
  -- This runs in the forked child. Any error must end the child, never
  -- continue into the parent's Lua state.
  if opts.new_pgroup then C.setpgid(0, 0) end
  -- exec preserves ignored signals; give children normal Unix defaults.
  C.signal(13, ffi.cast("sighandler_t", 0)) -- SIGPIPE
  C.signal(2, ffi.cast("sighandler_t", 0)) -- SIGINT
  C.signal(15, ffi.cast("sighandler_t", 0)) -- SIGTERM
  if opts.env then
    for k, v in pairs(opts.env) do
      if v == false or v == nil then
        C.unsetenv(k)
      else
        C.setenv(k, tostring(v), 1)
      end
    end
  end
  local in_fd
  if opts.stdin_path then
    in_fd = open_fd(opts.stdin_path, O_RDONLY)
  else
    in_fd = open_fd("/dev/null", O_RDONLY)
  end
  local out_fd = open_fd(opts.stdout_path, bit.bor(O_WRONLY, bit.bor(O_CREAT, O_TRUNC)))
  local err_fd
  if opts.stderr_path == opts.stdout_path then
    err_fd = out_fd
  else
    err_fd = open_fd(opts.stderr_path, bit.bor(O_WRONLY, bit.bor(O_CREAT, O_TRUNC)))
  end
  if in_fd < 0 or out_fd < 0 or err_fd < 0 then C._exit(126) end
  if C.dup2(in_fd, 0) < 0 then C._exit(126) end
  if C.dup2(out_fd, 1) < 0 then C._exit(126) end
  if C.dup2(err_fd, 2) < 0 then C._exit(126) end
  if in_fd > 2 then C.close(in_fd) end
  if out_fd > 2 then C.close(out_fd) end
  if err_fd ~= out_fd and err_fd > 2 then C.close(err_fd) end
  -- Do not leak parent descriptors (locks, sockets, logs) across exec.
  local closed_via_proc = false
  local dirp = C.opendir("/proc/self/fd")
  if dirp ~= nil then
    local fds = {}
    while true do
      local ent = C.readdir(dirp)
      if ent == nil then break end
      local n = tonumber(ffi.string(ent.d_name))
      if n and n > 2 then fds[#fds + 1] = n end
    end
    C.closedir(dirp)
    for _, fd in ipairs(fds) do C.close(fd) end
    closed_via_proc = true
  end
  if not closed_via_proc then
    for fd = 3, 1023 do C.close(fd) end
  end
  if opts.cwd then
    if C.chdir(opts.cwd) ~= 0 then
      local e = ffi.errno()
      local msg = "proc: chdir " .. tostring(opts.cwd) .. " failed: " .. ffi.string(C.strerror(e)) .. "\n"
      C.write(2, msg, #msg)
      C._exit(126)
    end
  end

  local argc = #argv
  local cargv = ffi.new("char *[?]", argc + 1)
  local keep = {}
  for i = 1, argc do
    local s = tostring(argv[i])
    local b = ffi.new("char[?]", #s + 1)
    ffi.copy(b, s, #s)
    keep[i] = b
    cargv[i - 1] = b
  end
  cargv[argc] = nil
  C.execvp(argv[1], cargv)
  local msg = "proc: execvp failed: " .. tostring(argv[1]) .. "\n"
  C.write(2, msg, #msg)
  C._exit(127)
end

local function temp_path(prefix)
  return util.join(util.tmp_dir(), prefix .. "-" .. util.unique_id(""))
end

local function ensure_file(path)
  local f = io.open(path, "wb")
  if f then f:close() else
    util.mkdir_p(util.dirname(path))
    f = io.open(path, "wb")
    if f then f:close() end
  end
end

-- Starts a process and returns a job handle immediately. Output is written to
-- files so the caller can read partial output while the process runs.
local function parent_abs_path(path)
  if type(path) ~= "string" or path == "" or path:sub(1, 1) == "/" then return path end
  return util.abs_path(path, util.cwd() or ".")
end

function M.spawn(argv, opts)
  opts = opts or {}
  if type(argv) ~= "table" or #argv < 1 then
    return nil, "proc.spawn: argv must be a non-empty table"
  end
  local generated_out, generated_err = false, false
  local stdout_path = parent_abs_path(opts.stdout_path)
  if not stdout_path then
    stdout_path = temp_path("out")
    generated_out = true
  end
  local stderr_path = parent_abs_path(opts.stderr_path)
  if not stderr_path then
    stderr_path = opts.stderr_path == nil and (opts.combine and stdout_path or temp_path("err")) or stdout_path
    generated_err = not opts.combine and stderr_path ~= stdout_path
  end
  local stdin_path = parent_abs_path(opts.stdin_path)
  util.mkdir_p(util.dirname(stdout_path))
  util.mkdir_p(util.dirname(stderr_path))
  ensure_file(stdout_path)
  if stderr_path ~= stdout_path then ensure_file(stderr_path) end

  local child_opts = {
    cwd = opts.cwd,
    env = opts.env,
    new_pgroup = opts.new_pgroup ~= false,
    stdin_path = stdin_path,
    stdout_path = stdout_path,
    stderr_path = opts.combine and stdout_path or stderr_path,
  }

  local pid = C.fork()
  if pid < 0 then
    return nil, "fork failed: " .. ffi.string(C.strerror(ffi.errno()))
  end
  if pid == 0 then
    local ok, err = pcall(redirect_child, argv, child_opts)
    if not ok then
      local msg = "proc: child setup failed: " .. tostring(err) .. "\n"
      C.write(2, msg, #msg)
    end
    C._exit(127)
  end
  if child_opts.new_pgroup then
    -- Also set the group in the parent to close the race where an immediate
    -- timeout kills -pid before the child has executed setpgid(0, 0).
    C.setpgid(pid, pid)
  end

  return {
    pid = pid,
    argv = argv,
    stdout_path = stdout_path,
    stderr_path = child_opts.stderr_path,
    new_pgroup = child_opts.new_pgroup,
    generated_out = generated_out and not opts.keep_files,
    generated_err = generated_err and not opts.keep_files,
    done = false,
    started_ms = util.now_ms(),
  }
end

local function read_tail_info(path)
  local limit = util.output_limit()
  local data, size = util.read_file_tail(path, limit)
  if data == nil then
    return { data = "", size = 0, offset = 0, truncated = false }
  end
  size = tonumber(size) or #data
  local offset = math.max(0, size - #data)
  return {
    data = data,
    size = size,
    offset = offset,
    truncated = offset > 0,
  }
end

function M.read_output(job)
  local out_info = read_tail_info(job.stdout_path)
  local err_info = { data = "", size = 0, offset = 0, truncated = false }
  if job.stderr_path and job.stderr_path ~= job.stdout_path then
    err_info = read_tail_info(job.stderr_path)
  end
  return out_info.data, err_info.data, out_info, err_info
end

function M.is_worker_pid(pid, dir)
  pid = tonumber(pid)
  if not pid or pid <= 0 or not M.is_alive(pid) then return false end
  local f = io.open("/proc/" .. tostring(pid) .. "/cmdline", "rb")
  if not f then return true end
  local data = f:read("*a") or ""
  f:close()
  if data == "" then return false end -- zombie
  return data:find("%-%-subagent%-worker") ~= nil
    and (not dir or data:find(dir, 1, true) ~= nil)
end

function M.cleanup_output(job)
  if job.generated_out and job.stdout_path then
    os.remove(job.stdout_path)
    job.generated_out = false
  end
  if job.generated_err and job.stderr_path then
    os.remove(job.stderr_path)
    job.generated_err = false
  end
end

function M.check(job)
  if job.done then return job end
  local status = ffi.new("int[1]")
  local pid = C.waitpid(job.pid, status, WNOHANG)
  if pid == 0 then return nil end
  if pid < 0 then
    local e = ffi.errno()
    if e == 10 then -- ECHILD: already reaped
      job.done = true
      job.exit_code = nil
      job.signal = nil
      job.ok = false
      return job
    end
    return nil
  end
  local exit_code, sig = decode_status(status[0])
  job.done = true
  job.exit_code = exit_code
  job.signal = sig
  job.ok = (not sig) and exit_code == 0
  job.finished_ms = util.now_ms()
  return job
end

function M.kill(pid, sig, group)
  sig = sig or SIGTERM
  if group then
    if C.kill(-pid, sig) == 0 then return true end
  end
  return C.kill(pid, sig) == 0
end

function M.descendants(pid)
  pid = tonumber(pid)
  if not pid or pid <= 0 then return {} end
  local children = {}
  for _, name in ipairs(util.list_dir("/proc") or {}) do
    local n = tonumber(name)
    if n and n ~= pid then
      local data = util.read_file("/proc/" .. name .. "/stat")
      if data then
        local close = data:find(")", 1, true)
        if close then
          local ppid = tonumber(data:sub(close + 2):match("^%S+%s+(%d+)"))
          if ppid == pid then children[#children + 1] = n end
        end
      end
    end
  end
  return children
end

function M.kill_tree(pid, sig)
  sig = sig or SIGTERM
  for _, child in ipairs(M.descendants(pid)) do
    M.kill_tree(child, sig)
    M.kill(child, sig, true)
    M.kill(child, sig, false)
  end
  return true
end

function M.is_alive(pid)
  if not pid or pid <= 0 then return false end
  if C.kill(pid, 0) == 0 then return true end
  return ffi.errno() == 1 -- EPERM
end

-- Waits for a job. If timeout_ms is reached the process group is terminated
-- (TERM, then KILL) when opts.kill_on_timeout is true.
local function kill_job_tree(job, sig, grace_ms)
  M.kill(job.pid, sig, job.new_pgroup)
  local grace = util.now_ms() + (grace_ms or 200)
  while util.now_ms() < grace do
    if M.check(job) then return true end
    util.sleep(10)
  end
  if not job.done then
    M.kill(job.pid, SIGKILL, job.new_pgroup)
    local status = ffi.new("int[1]")
    C.waitpid(job.pid, status, 0)
    local exit_code, sigcode = decode_status(status[0])
    job.done = true
    job.exit_code = exit_code
    job.signal = sigcode
    job.ok = false
    job.finished_ms = util.now_ms()
  end
  return job.done
end

function M.wait(job, timeout_ms, opts)
  opts = opts or {}
  local deadline = timeout_ms and (util.now_ms() + timeout_ms) or nil
  local timed_out = false
  while true do
    if M.check(job) then break end
    if util.shutdown_signal() ~= 0 then
      kill_job_tree(job, SIGTERM, 200)
      timed_out = true
      break
    end
    if deadline and util.now_ms() >= deadline then
      timed_out = true
      if opts.kill_on_timeout ~= false then
        M.kill(job.pid, SIGTERM, job.new_pgroup)
        local grace = util.now_ms() + (opts.grace_ms or 1000)
        while util.now_ms() < grace do
          if M.check(job) then break end
          util.sleep(10)
        end
        if not job.done then
          M.kill(job.pid, SIGKILL, job.new_pgroup)
          -- Block until reaped so no zombie remains.
          local status = ffi.new("int[1]")
          C.waitpid(job.pid, status, 0)
          local exit_code, sig = decode_status(status[0])
          job.done = true
          job.exit_code = exit_code
          job.signal = sig
          job.ok = false
          job.finished_ms = util.now_ms()
        end
      end
      break
    end
    util.sleep(5)
  end
  local out, err, out_info, err_info = M.read_output(job)
  local result = {
    pid = job.pid,
    done = job.done,
    ok = job.ok == true,
    exit_code = job.exit_code,
    signal = job.signal,
    timed_out = timed_out,
    stdout = out,
    stderr = err,
    stdout_info = out_info,
    stderr_info = err_info,
    stdout_path = job.stdout_path,
    stderr_path = job.stderr_path,
    duration_ms = (job.finished_ms or util.now_ms()) - job.started_ms,
  }
  if not opts.keep_files then M.cleanup_output(job) end
  return result
end

function M.run(argv, opts)
  opts = opts or {}
  local job, err = M.spawn(argv, opts)
  if not job then return nil, err end
  return M.wait(job, opts.timeout_ms or 30000, {
    kill_on_timeout = opts.kill_on_timeout ~= false,
    grace_ms = opts.grace_ms,
    keep_files = opts.keep_files,
  })
end

return M
