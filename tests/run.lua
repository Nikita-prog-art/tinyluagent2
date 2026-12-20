-- Test runner: luajit tests/run.lua
local function script_dir()
  local src = debug and debug.getinfo(1, "S").source
  local p = src and src:sub(1, 1) == "@" and src:sub(2) or "tests/run.lua"
  return p:match("^(.*)[/\\][^/\\]+$") or "."
end
local tests_dir = script_dir()
local root = tests_dir .. "/.."
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path

local ffi = require("lib.cdefs")
local C = ffi.C
if not os.getenv("AGENT_LOG_LEVEL") then C.setenv("AGENT_LOG_LEVEL", "error", 1) end

local json = require("lib.json")
local util = require("lib.util")
local proc = require("lib.proc")
local http = require("lib.http")

local root_abs = util.resolve_path(root, util.cwd())
util.set_state_dir(util.join(root_abs, ".tmp/test-agent"))

local interp = arg[-1] or "luajit"
if interp:find("/", 1, true) and not interp:match("^/") then
  interp = util.resolve_path(interp, util.cwd())
end
local agent_script = util.join(root_abs, "agent.lua")
local mock_script = util.join(root_abs, "tests/mock_server.lua")

local T = {}
T.root = root_abs
T.tests_dir = tests_dir
T.interp = interp
T.agent_script = agent_script
T.json = json
T.util = util
T.proc = proc
T.ffi = ffi
T.C = C

local tests = {}
local current_section = "tests"

function T.section(name)
  current_section = name
end

function T.test(name, fn)
  tests[#tests + 1] = { section = current_section, name = name, fn = fn }
end

local function fail(msg)
  error(msg, 2)
end

function T.assert_true(v, msg)
  if not v then fail(msg or ("expected truthy, got " .. tostring(v))) end
end

function T.assert_eq(a, b, msg)
  if a ~= b then
    fail((msg or "values differ") .. string.format(": expected %s, got %s", tostring(b), tostring(a)))
  end
end

function T.assert_contains(haystack, needle, msg)
  haystack = tostring(haystack or "")
  needle = tostring(needle or "")
  if not haystack:find(needle, 1, true) then
    fail((msg or "substring not found") .. string.format(": expected %q in %q", needle, util.truncate(haystack, 800)))
  end
end

function T.assert_match(haystack, pattern, msg)
  if not tostring(haystack or ""):match(pattern) then
    fail((msg or "pattern not found") .. string.format(": expected /%s/ in %q", pattern, util.truncate(haystack, 800)))
  end
end

local tmp_counter = 0
function T.tmp_dir(label)
  tmp_counter = tmp_counter + 1
  local dir = util.join(util.tmp_dir(), string.format("%s-%s-%d", util.sanitize_name(label), util.unique_id(""), tmp_counter))
  util.mkdir_p(dir)
  return dir
end

function T.read_log(path)
  local data = util.read_file(path)
  if not data or data == "" then return {} end
  local out = {}
  for line in data:gmatch("[^\r\n]+") do
    local ok, val = pcall(json.decode, line)
    if ok then out[#out + 1] = val end
  end
  return out
end

function T.wait_until(pred, timeout_ms, interval_ms)
  timeout_ms = timeout_ms or 5000
  interval_ms = interval_ms or 20
  local deadline = util.now_ms() + timeout_ms
  while true do
    local ok, res = pcall(pred)
    if ok and res then return true end
    if util.now_ms() >= deadline then return false end
    util.sleep(interval_ms)
  end
end

local function stop_server(server)
  if not server or not server.job then return end
  if not proc.check(server.job) then
    proc.kill(server.job.pid, 15, true)
    proc.wait(server.job, 1000, { kill_on_timeout = true, grace_ms = 300, keep_files = true })
  else
    proc.check(server.job)
  end
  server.job = nil
end

function T.start_server(handler, opts)
  opts = opts or {}
  local dir = T.tmp_dir("server")
  local port_file = util.join(dir, "port")
  local log_path = util.join(dir, "requests.jsonl")
  local handler_path = handler
  if not handler_path:match("^/") then handler_path = util.join(root_abs, handler_path) end
  local argv = { interp, mock_script, "--port-file", port_file, "--log", log_path, "--handler", handler_path }
  if opts.tls then
    argv[#argv + 1] = "--tls"
    argv[#argv + 1] = util.join(root_abs, opts.tls.cert)
    argv[#argv + 1] = util.join(root_abs, opts.tls.key)
  end
  local env = {}
  for k, v in pairs(opts.env or {}) do env[k] = v end
  if env.MOCK_MARKER == nil then env.MOCK_MARKER = util.join(dir, "marker") end
  local out_path = util.join(dir, "server.log")
  local job, err = proc.spawn(argv, {
    cwd = root_abs,
    env = env,
    new_pgroup = true,
    stdout_path = out_path,
    stderr_path = out_path,
    keep_files = true,
  })
  if not job then error("cannot start mock server: " .. tostring(err)) end
  local server = {
    job = job,
    dir = dir,
    port_file = port_file,
    log = log_path,
    out = out_path,
    marker = util.join(dir, "marker"),
    stop = function() stop_server(server) end,
  }
  local ready = T.wait_until(function()
    if util.file_exists(port_file) then
      local p = util.read_file(port_file)
      local n = tonumber(p)
      if n then
        server.port = n
        server.url = "http://127.0.0.1:" .. tostring(n)
        server.base_url = server.url .. "/v1"
        return true
      end
    end
    if proc.check(job) then
      error("mock server exited early: " .. tostring(util.read_file(out_path)))
    end
    return false
  end, opts.timeout_ms or 5000, 20)
  if not ready then
    stop_server(server)
    error("mock server did not start: " .. tostring(util.read_file(out_path)))
  end
  return server
end

function T.with_server(handler, opts, fn)
  local server = T.start_server(handler, opts)
  local ok, res = xpcall(function() return fn(server) end, debug.traceback)
  server.stop()
  if not ok then error(res, 0) end
  return res
end

function T.agent_env(server, extra)
  local env = {
    OPENAI_BASE_URL = server and server.base_url or "http://127.0.0.1:1/v1",
    OPENAI_API_KEY = "unused",
    AGENT_LOG_LEVEL = "error",
  }
  for k, v in pairs(extra or {}) do env[k] = v end
  return env
end

function T.run_agent(args, opts)
  opts = opts or {}
  local argv = { interp, agent_script }
  for _, a in ipairs(args or {}) do argv[#argv + 1] = a end
  if opts.workspace then
    argv[#argv + 1] = "--cwd"
    argv[#argv + 1] = opts.workspace
  end
  local env = opts.env or {}
  local result, err = proc.run(argv, {
    cwd = root_abs,
    env = env,
    timeout_ms = opts.timeout_ms or 15000,
    new_pgroup = true,
    stdin_path = opts.stdin_path,
    keep_files = opts.keep_files == true,
    grace_ms = 300,
  })
  if not result then return nil, err end
  return result
end

function T.run_shell(cmd, opts)
  opts = opts or {}
  return proc.run({ "/bin/sh", "-c", cmd }, {
    cwd = opts.cwd or root_abs,
    env = opts.env or {},
    timeout_ms = opts.timeout_ms or 15000,
    new_pgroup = true,
    keep_files = opts.keep_files == true,
    grace_ms = 300,
  })
end

function T.write_stdin_file(dir, text)
  local path = util.join(dir, "stdin.txt")
  assert(util.write_file(path, text))
  return path
end

-- Load all test modules.
local files = {
  "tests/test_util.lua",
  "tests/test_json.lua",
  "tests/test_proc.lua",
  "tests/test_http.lua",
  "tests/test_llm.lua",
  "tests/test_tools.lua",
  "tests/test_session.lua",
  "tests/test_subagent.lua",
  "tests/test_integrations.lua",
  "tests/test_e2e.lua",
}
for _, f in ipairs(files) do
  local chunk, err = loadfile(util.join(root_abs, f))
  if not chunk then error("cannot load " .. f .. ": " .. tostring(err)) end
  chunk()(T)
end

local filter = os.getenv("TEST_FILTER")
local passed, failed = 0, 0
local last_section = nil
for _, t in ipairs(tests) do
  if filter and filter ~= "" and not t.name:find(filter, 1, true) then
    goto continue_test
  end
  if t.section ~= last_section then
    io.write("\n== " .. t.section .. " ==\n")
    last_section = t.section
  end
  io.write("  " .. t.name .. " ... ")
  io.flush()
  local ok, err = xpcall(t.fn, debug.traceback)
  if ok then
    passed = passed + 1
    io.write("ok\n")
  else
    failed = failed + 1
    io.write("FAIL\n")
    io.write("    " .. tostring(err):gsub("\n", "\n    ") .. "\n")
  end
  ::continue_test::
end
io.write(string.format("\n%d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
