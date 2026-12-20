#!/usr/bin/env luajit
-- tinyluagent2 entry point: one-shot, REPL, and internal subagent worker.

local function script_dir_from_arg0()
  local p = arg[0]
  if not p or p == "" or p == "-" then
    local src = debug and debug.getinfo(1, "S").source
    if src and src:sub(1, 1) == "@" then p = src:sub(2) end
  end
  if not p then return "." end
  local dir = p:match("^(.*)[/\\][^/\\]+$")
  return dir or "."
end

local script_dir = script_dir_from_arg0()
package.path = script_dir .. "/?.lua;" .. script_dir .. "/?/init.lua;" .. package.path

local ffi = require("lib.cdefs")
local C = ffi.C
local bit = require("bit")
local util = require("lib.util")
local llm = require("lib.llm")
local prompts = require("lib.prompts")
local Agent = require("lib.agent")
local IntegrationManager = require("lib.integrations")
local SubagentManager = require("lib.subagent")
local session = require("lib.session")

local VERSION = "tinyluagent2 0.1.0"

local function eprint(fmt, ...)
  io.stderr:write(string.format(fmt, ...), "\n")
  io.stderr:flush()
end

local function die(msg, code)
  eprint("error: %s", tostring(msg))
  os.exit(code or 2)
end

local function print_help()
  print([[
tinyluagent2 - tiny LuaJIT agent

Usage:
  luajit agent.lua [options] -p 'task'     one-shot
  luajit agent.lua [options]               REPL (default)

Options:
  -p, --prompt TEXT          Run one task and exit. Use "-p -" to read stdin.
  --model NAME               LLM model (env OPENAI_MODEL, default deepseek-chat)
  --base-url URL             OpenAI-compatible base URL (env OPENAI_BASE_URL)
  --api-key KEY              Bearer token for the proxy (env OPENAI_API_KEY)
  --llm-timeout-ms N         LLM request timeout (env AGENT_LLM_TIMEOUT_MS)
  --llm-retries N            Retries for failed LLM requests (env AGENT_LLM_RETRIES, default 2)
  --llm-retry-delay-ms N     Base delay between LLM retries (env AGENT_LLM_RETRY_DELAY_MS, default 200)
  --stream / --no-stream     Enable/disable SSE streaming (default enabled; env AGENT_STREAM=0 disables)
  --max-iterations N         Max agent loop iterations (default 100)
  --enable-subagents         Add create_subagent and send_message tools
  --read-images              Add the read_image tool (attach local images to the conversation)
  --integrations             Add integration_tool and integration_reload tools
  --integration PATH         Load an integration at startup (implies --integrations)
  --cwd DIR                  Workspace directory (default current directory)
  --system-prompt TEXT       Extra instructions appended to the system prompt
  --system-file FILE         Read extra instructions from a file
  --main-agent-load LIST     Comma-separated files read only by the main agent, in order (re-read after handoff)
  --resume                   Resume the saved session in .agent/session.json (default when present)
  --no-resume                Start a fresh session even if a saved one exists
  --background-wait-ms N     One-shot wait for background sh jobs (default 60000)
  --subagent-wait-ms N       One-shot wait for async subagents (default 600000)
  --subagent-idle-ms N       Subagent worker idle timeout
  --log-level LEVEL          debug|info|warn|error (env AGENT_LOG_LEVEL)
  --log-file FILE            Append logs to a file instead of stderr
  -h, --help                 Show this help
  --version                  Show version

Integrations only work in REPL mode. Unknown arguments are errors.
]])
end

local function read_all_stdin()
  return io.read("*a")
end

local function parse_args(argv)
  local opts = {
    integration_paths = {},
    integrations_enabled = false,
    enable_subagents = false,
    main_agent_load = {},
  }
  local function add_main_agent_load(value, flag)
    if not value or value == "" then die("missing value for " .. flag) end
    local n = 0
    for part in value:gmatch("[^,]+") do
      local trimmed = part:match("^%s*(.-)%s*$")
      if trimmed ~= "" then
        opts.main_agent_load[#opts.main_agent_load + 1] = trimmed
        n = n + 1
      end
    end
    if n == 0 then die(flag .. " requires at least one file") end
  end
  local i = 1
  local function need(flag)
    local v = argv[i + 1]
    if v == nil then die("missing value for " .. flag) end
    i = i + 1
    return v
  end
  local function int_option(flag, raw, min)
    local n = tonumber(raw)
    if not n or n ~= n or n == math.huge or n == -math.huge
      or n ~= math.floor(n) or n < min or n > 2147483647 then
      if min == 1 then
        die(flag .. " must be a positive integer")
      else
        die(flag .. " must be a non-negative integer")
      end
    end
    return n
  end
  while i <= #argv do
    local a = argv[i]
    if a == "-h" or a == "--help" then
      print_help()
      os.exit(0)
    elseif a == "--version" then
      print(VERSION)
      os.exit(0)
    elseif a == "-p" or a == "--prompt" then
      opts.prompt = need(a)
    elseif a:match("^%-%-prompt=") then
      opts.prompt = a:sub(#"--prompt=" + 1)
    elseif a == "--model" then
      opts.model = need(a)
    elseif a:match("^%-%-model=") then
      opts.model = a:sub(#"--model=" + 1)
    elseif a == "--base-url" then
      opts.base_url = need(a)
    elseif a:match("^%-%-base%-url=") then
      opts.base_url = a:sub(#"--base-url=" + 1)
    elseif a == "--api-key" then
      opts.api_key = need(a)
    elseif a:match("^%-%-api%-key=") then
      opts.api_key = a:sub(#"--api-key=" + 1)
    elseif a == "--llm-timeout-ms" then
      opts.llm_timeout_ms = int_option("--llm-timeout-ms", need(a), 1)
    elseif a == "--llm-retries" then
      opts.llm_retries = int_option("--llm-retries", need(a), 0)
    elseif a == "--llm-retry-delay-ms" then
      opts.llm_retry_delay_ms = int_option("--llm-retry-delay-ms", need(a), 0)
    elseif a == "--stream" then
      opts.stream = true
    elseif a == "--no-stream" then
      opts.stream = false
    elseif a == "--max-iterations" then
      opts.max_iterations = int_option("--max-iterations", need(a), 1)
    elseif a == "--enable-subagents" then
      opts.enable_subagents = true
    elseif a == "--read-images" then
      opts.read_images = true
    elseif a == "--integrations" then
      opts.integrations_enabled = true
    elseif a == "--integration" then
      opts.integrations_enabled = true
      local p = need(a)
      if p == "" then die("--integration requires a path") end
      opts.integration_paths[#opts.integration_paths + 1] = p
    elseif a:match("^%-%-integration=") then
      opts.integrations_enabled = true
      local p = a:sub(#"--integration=" + 1)
      if p == "" then die("--integration requires a path") end
      opts.integration_paths[#opts.integration_paths + 1] = p
    elseif a == "--cwd" then
      opts.cwd = need(a)
    elseif a == "--system-prompt" then
      opts.system_prompt = need(a)
      opts.system_file = nil
    elseif a == "--system-file" then
      opts.system_file = need(a)
      opts.system_prompt = nil
    elseif a == "--main-agent-load" then
      add_main_agent_load(need(a), a)
    elseif a:match("^%-%-main%-agent%-load=") then
      add_main_agent_load(a:sub(#"--main-agent-load=" + 1), "--main-agent-load")
    elseif a == "--resume" then
      opts.resume = true
    elseif a == "--no-resume" then
      opts.resume = false
    elseif a == "--background-wait-ms" then
      opts.background_wait_ms = int_option("--background-wait-ms", need(a), 1)
    elseif a == "--subagent-wait-ms" then
      opts.subagent_wait_ms = int_option("--subagent-wait-ms", need(a), 1)
    elseif a == "--subagent-idle-ms" then
      opts.subagent_idle_ms = int_option("--subagent-idle-ms", need(a), 1)
    elseif a == "--log-level" then
      opts.log_level = need(a)
    elseif a == "--log-file" then
      opts.log_file = need(a)
    elseif a:sub(1, 1) == "-" then
      die("unknown option: " .. a)
    else
      die("unexpected argument: " .. a .. " (use -p for a one-shot prompt)")
    end
    i = i + 1
  end
  return opts
end

-- Internal subagent worker mode. Handled before normal CLI validation so the
-- worker receives no integrations or subagent flags.
if arg[1] == "--subagent-worker" or (arg[1] and arg[1]:match("^%-%-subagent%-worker=")) then
  local dir
  if arg[1] == "--subagent-worker" then
    dir = arg[2]
  else
    dir = arg[1]:sub(#"--subagent-worker=" + 1)
  end
  if not dir or dir == "" then die("--subagent-worker requires a directory") end
  local code = SubagentManager.worker_main(dir)
  os.exit(code or 0)
end

local opts = parse_args(arg)
util.install_shutdown_signals()
if opts.cwd ~= nil and opts.cwd == "" then
  die("--cwd requires a non-empty directory")
end
local workspace = util.resolve_path(opts.cwd or util.cwd(), util.cwd())
if not util.is_dir(workspace) then
  die("workspace is not a directory: " .. tostring(opts.cwd or workspace))
end
local state_dir = os.getenv("AGENT_STATE_DIR")
if state_dir and state_dir ~= "" then
  state_dir = util.resolve_path(state_dir, workspace)
else
  state_dir = util.join(workspace, ".agent")
end
util.set_state_dir(state_dir)

local main_load_files = {}
for _, raw in ipairs(opts.main_agent_load or {}) do
  local path = util.resolve_path(raw, workspace)
  local data, rerr = util.read_file(path)
  if not data then
    die("cannot read --main-agent-load file '" .. raw .. "': " .. tostring(rerr))
  end
  main_load_files[#main_load_files + 1] = path
end
if opts.system_file then
  local raw = opts.system_file
  if raw == "" then die("--system-file requires a file path") end
  local path = util.resolve_path(raw, workspace)
  local data, rerr = util.read_file(path)
  if not data then
    die("cannot read --system-file file '" .. raw .. "': " .. tostring(rerr))
  end
  opts.system_prompt = data
  opts.system_file = nil
end
if opts.log_level then util.set_log_level(opts.log_level) end
if opts.log_file then
  local ok, err = pcall(util.set_log_file, opts.log_file)
  if not ok then die("cannot open log file: " .. tostring(err)) end
end

local defaults = llm.defaults()
local function checked_int(value, name, min)
  local n = tonumber(value)
  if not n or n ~= n or n == math.huge or n == -math.huge
    or n ~= math.floor(n) or n < min or n > 2147483647 then
    if min == 1 then die(name .. " must be a positive integer") end
    die(name .. " must be a non-negative integer")
  end
  return n
end
local llm_config = {
  base_url = opts.base_url or defaults.base_url,
  api_key = opts.api_key or defaults.api_key,
  model = opts.model or defaults.model,
  timeout_ms = checked_int(opts.llm_timeout_ms or defaults.timeout_ms, "LLM timeout", 1),
  max_tokens = defaults.max_tokens,
  stream = opts.stream,
  retries = checked_int(opts.llm_retries or defaults.retries, "LLM retries", 0),
  retry_delay_ms = checked_int(opts.llm_retry_delay_ms or defaults.retry_delay_ms, "LLM retry delay", 0),
  session_id = nil,
}
if llm_config.stream == nil then llm_config.stream = defaults.stream end
local agent_config = {
  read_images = opts.read_images == true,
  background_wait_ms = checked_int(
    opts.background_wait_ms or util.getenv("AGENT_BACKGROUND_WAIT_MS", "60000"),
    "--background-wait-ms", 1),
  subagent_wait_ms = checked_int(
    opts.subagent_wait_ms or util.getenv("AGENT_SUBAGENT_WAIT_MS", "600000"),
    "--subagent-wait-ms", 1),
  subagent_idle_ms = checked_int(
    opts.subagent_idle_ms or util.getenv("AGENT_SUBAGENT_IDLE_MS", "120000"),
    "--subagent-idle-ms", 1),
}
local max_iterations = checked_int(
  opts.max_iterations or util.getenv("AGENT_MAX_ITERATIONS", "100"),
  "--max-iterations", 1)

local is_one_shot = opts.prompt ~= nil
if is_one_shot and (opts.integrations_enabled or #opts.integration_paths > 0) then
  die("integrations only work in REPL mode; remove -p/--prompt")
end
if is_one_shot and opts.prompt == "-" then
  opts.prompt = read_all_stdin()
end

local incoming = {}
local integration_manager
if opts.integrations_enabled then
  integration_manager = IntegrationManager.new({
    workspace = workspace,
    state_dir = util.join(state_dir, "integrations"),
    on_message = function(msg)
      incoming[#incoming + 1] = msg
    end,
  })
  for _, path in ipairs(opts.integration_paths) do
    local entry, err = integration_manager:reload(path)
    if not entry then
      integration_manager:stop_all()
      die("cannot load integration: " .. tostring(err))
    end
  end
end

local saved_session
if opts.resume == false then
  local ok, archived = session.archive_existing()
  if not ok then
    die("cannot archive previous session: " .. tostring(archived))
  end
  if archived then util.info("archived previous session to %s", archived) end
else
  local data, serr = session.load()
  if data then
    saved_session = data
  elseif serr then
    util.warn("cannot load session: %s; archiving it", tostring(serr))
    local ok, archived = session.archive_existing()
    if not ok then
      die("cannot archive invalid session: " .. tostring(archived))
    end
    if archived then util.warn("archived invalid session to %s", archived) end
  end
end

llm_config.session_id = (saved_session and type(saved_session.session_id) == "string"
  and saved_session.session_id ~= "" and saved_session.session_id)
  or util.unique_id("main_")

local subagent_manager
if opts.enable_subagents then
  local agent_script = util.resolve_path(arg[0] or "agent.lua", util.cwd())
  subagent_manager = SubagentManager.new({
    workspace = workspace,
    state_dir = util.join(state_dir, "subagents"),
    llm_config = llm_config,
    config = agent_config,
    agent_script = agent_script,
    luajit = (arg[-1] and arg[-1]:find("/", 1, true))
      and util.resolve_path(arg[-1], util.cwd()) or (arg[-1] or "luajit"),
    max_iterations = max_iterations,
    idle_ms = agent_config.subagent_idle_ms,
  })
end

local system_prompt = prompts.main({
  workspace = workspace,
  enable_subagents = opts.enable_subagents,
  integrations_enabled = opts.integrations_enabled,
  integrations_description = integration_manager and integration_manager:describe() or nil,
})
if opts.system_prompt and opts.system_prompt ~= "" then
  system_prompt = system_prompt .. "\n\nAdditional instructions:\n" .. opts.system_prompt
end

local agent = Agent.new({
  workspace = workspace,
  llm_config = llm_config,
  config = agent_config,
  max_iterations = max_iterations,
  enable_subagents = opts.enable_subagents,
  read_images = opts.read_images,
  integrations_enabled = opts.integrations_enabled,
  integrations = integration_manager,
  subagents = subagent_manager,
  session_id = llm_config.session_id,
  system_prompt = system_prompt,
  main_load_files = main_load_files,
  messages = saved_session and saved_session.messages or nil,
})
local function archive_current_session()
  local archived, aerr = session.archive(agent)
  if not archived then return nil, aerr end
  util.info("archived previous session to %s", archived)
  return archived
end
agent.on_before_handoff = archive_current_session
if saved_session then
  agent.handoff_notified = saved_session.handoff_notified == true
  util.info("resumed session %s (%d messages)", tostring(agent.session_id), #agent.messages)
end

local function persist_session()
  local ok, err = session.save(agent)
  if not ok then util.warn("cannot save session: %s", tostring(err)) end
  return ok, err
end
agent.on_notifications_pending = persist_session
agent.on_after_handoff = persist_session

local function cleanup()
  if integration_manager then
    pcall(function() integration_manager:stop_all() end)
  end
  pcall(function() agent:shutdown(true) end)
end

local streamed_chars = 0
local streamed_last = ""
local stream_mode = nil
local stream_attempt = nil
local reasoning_open = false

local function reset_stream_output()
  streamed_chars = 0
  streamed_last = ""
  reasoning_open = false
end

local function detect_stream_mode()
  if stream_mode then return stream_mode end
  if util.is_tty(1) then
    stream_mode = "tty"
  else
    io.stdout:flush()
    local pos = tonumber(C.lseek(1, 0, 1))
    if pos and pos >= 0 then
      local flags = tonumber(C.fcntl(1, 3, 0)) -- F_GETFL
      if flags and bit.band(flags, 1024) ~= 0 then
        -- O_APPEND: a partial file rollback with ftruncate could erase old
        -- log content and concurrent writes. Buffer each attempt instead.
        stream_mode = "buffer"
      else
        stream_mode = "file"
      end
    else
      stream_mode = "buffer"
    end
  end
  return stream_mode
end

local function stream_attempt_start()
  local mode = detect_stream_mode()
  reasoning_open = false
  local state = {
    mode = mode,
    base_chars = streamed_chars,
    base_last = streamed_last,
    chunks = {},
    chars = 0,
    last = "",
    start_pos = nil,
    cursor_saved = false,
  }
  if mode == "file" then
    io.stdout:flush()
    state.start_pos = tonumber(C.lseek(1, 0, 1))
  end
  stream_attempt = state
end

local function stream_attempt_success()
  local state = stream_attempt
  stream_attempt = nil
  if not state then return end
  if state.mode == "buffer" and state.chars > 0 then
    io.stdout:write(table.concat(state.chunks))
    io.stdout:flush()
    streamed_chars = streamed_chars + state.chars
    streamed_last = state.last
  end
end

local function stream_attempt_failed()
  local state = stream_attempt
  stream_attempt = nil
  if not state then return end
  if state.mode == "buffer" then
    return
  elseif state.mode == "tty" then
    if state.cursor_saved then
      io.stdout:write("\27[u\27[J")
      io.stdout:flush()
    end
  elseif state.mode == "file" then
    io.stdout:flush()
    if state.start_pos and state.start_pos >= 0 then
      C.lseek(1, state.start_pos, 0)
      C.ftruncate(1, state.start_pos)
    end
  end
  streamed_chars = state.base_chars
  streamed_last = state.base_last
  reasoning_open = false
end

local function stream_write(text)
  local state = stream_attempt
  if not state then
    io.stdout:write(text)
    io.stdout:flush()
    streamed_chars = streamed_chars + #text
    streamed_last = text:sub(-1)
    return
  end
  if state.mode == "buffer" then
    state.chunks[#state.chunks + 1] = text
    state.chars = state.chars + #text
    state.last = text:sub(-1)
    return
  end
  if state.mode == "tty" and not state.cursor_saved then
    io.stdout:write("\27[s")
    state.cursor_saved = true
  end
  io.stdout:write(text)
  io.stdout:flush()
  streamed_chars = streamed_chars + #text
  streamed_last = text:sub(-1)
end

local function stream_delta(kind, text)
  if type(text) ~= "string" or text == "" then return end
  if kind == "reasoning" then
    if not reasoning_open then
      if streamed_chars > 0 and streamed_last ~= "\n" then stream_write("\n") end
      reasoning_open = true
      stream_write("[reasoning] ")
    end
    stream_write(text)
  elseif kind == "content" then
    if reasoning_open then
      reasoning_open = false
      if streamed_last ~= "\n" then stream_write("\n") end
    end
    stream_write(text)
  end
end

local function finish_stream_output()
  if streamed_chars > 0 then
    if streamed_last ~= "\n" then
      io.stdout:write("\n")
      io.stdout:flush()
    end
    streamed_chars = 0
    streamed_last = ""
  end
  reasoning_open = false
end

local function emit_final_text(text)
  finish_stream_output()
  text = tostring(text or "")
  io.stdout:write(text)
  if text == "" or text:sub(-1) ~= "\n" then io.stdout:write("\n") end
  io.stdout:flush()
end

local function finish_streamed_response(resp)
  if resp and resp.streamed then finish_stream_output() end
end

local function write_activity_line(line)
  finish_stream_output()
  io.stdout:write(line)
  if line:sub(-1) ~= "\n" then io.stdout:write("\n") end
  io.stdout:flush()
end

local function emit_tool_calls(msg)
  if type(msg) ~= "table" or type(msg.tool_calls) ~= "table" then return end
  for _, tc in ipairs(msg.tool_calls) do
    local fn = type(tc) == "table" and tc["function"] or nil
    if type(fn) == "table" then
      local args = fn.arguments
      if args == nil then args = "{}" end
      write_activity_line("[tool call] " .. tostring(fn.name or "?") .. " " .. tostring(args))
    end
  end
end

local function handle_llm_response(resp)
  if not resp then return end
  local msg = resp.message
  if not resp.streamed and type(msg) == "table"
    and type(msg.reasoning_content) == "string" and msg.reasoning_content ~= "" then
    stream_delta("reasoning", msg.reasoning_content)
    finish_stream_output()
  end
  finish_streamed_response(resp)
  if type(msg) == "table" then emit_tool_calls(msg) end
end

local function run_one_shot()
  reset_stream_output()
  local final, meta = agent:run_turn(opts.prompt, {
    wait_subagents = true,
    wait_jobs = true,
    on_delta = stream_delta,
    live_delta = true,
    on_attempt_start = stream_attempt_start,
    on_attempt_success = stream_attempt_success,
    on_attempt_failed = stream_attempt_failed,
    on_llm_response = handle_llm_response,
    on_final_content = emit_final_text,
  })
  if final == nil then
    finish_stream_output()
    local sig = util.shutdown_signal()
    if sig ~= 0 then
      cleanup()
      os.exit(128 + sig)
    end
    eprint("error: %s", tostring(meta))
    cleanup()
    os.exit(1)
  end
  if meta and meta.streamed then
    finish_stream_output()
  else
    emit_final_text(final)
  end
  local sig = util.shutdown_signal()
  if sig ~= 0 then
    cleanup()
    os.exit(128 + sig)
  end
  local saved, serr = persist_session()
  cleanup()
  if not saved then
    eprint("error: cannot save session: %s", tostring(serr))
    os.exit(1)
  end
  os.exit(0)
end

if is_one_shot then
  run_one_shot()
end

-- ------------------------------- REPL ----------------------------------
local stdin_buf = ""
local stdin_eof = false
local running = true
local need_prompt = true
local stdin_tty = util.is_tty(0)

local function write_out(text)
  if text == nil then return end
  io.stdout:write(tostring(text))
  if tostring(text):sub(-1) ~= "\n" then io.stdout:write("\n") end
  io.stdout:flush()
end

local function assistant_turn(content, turn_opts)
  local o = {}
  for k, v in pairs(turn_opts or { wait_subagents = false }) do o[k] = v end
  o.on_delta = stream_delta
  o.live_delta = true
  o.on_attempt_start = stream_attempt_start
  o.on_attempt_success = stream_attempt_success
  o.on_attempt_failed = stream_attempt_failed
  o.on_llm_response = finish_streamed_response
  o.on_final_content = emit_final_text
  reset_stream_output()
  local final, meta = agent:run_turn(content, o)
  if final == nil then
    finish_stream_output()
    eprint("error: %s", tostring(meta))
    return nil
  end
  if meta and meta.streamed then
    finish_stream_output()
  else
    emit_final_text(final)
  end
  persist_session()
  return final
end

local function poll_stdin()
  local pfd = ffi.new("struct pollfd")
  pfd.fd = 0
  pfd.events = 1 -- POLLIN
  pfd.revents = 0
  local n = C.poll(pfd, 1, 50)
  if n > 0 then
    local buf = ffi.new("uint8_t[4096]")
    local r = C.read(0, buf, 4096)
    if r > 0 then
      stdin_buf = stdin_buf .. ffi.string(buf, r)
    elseif r == 0 then
      stdin_eof = true
    end
  elseif n < 0 then
    local e = ffi.errno()
    if e ~= 4 then util.sleep(10) end -- EINTR
  end
end

local function drain_stdin_lines()
  local lines = {}
  while true do
    local nl = stdin_buf:find("\n", 1, true)
    if not nl then break end
    local line = stdin_buf:sub(1, nl - 1):gsub("\r$", "")
    stdin_buf = stdin_buf:sub(nl + 1)
    lines[#lines + 1] = line
  end
  if stdin_eof and stdin_buf ~= "" then
    lines[#lines + 1] = stdin_buf:gsub("\r$", "")
    stdin_buf = ""
  end
  return lines
end

local function help_text()
  local t = {
    "REPL commands:",
    "  /help              show this help",
    "  /exit, /quit       leave the REPL",
    "  /handoff FILE      replace conversation with FILE contents",
    "  /reset             clear conversation history (keeps the system prompt)",
    "  /integrations      list loaded integrations and their tools",
  }
  if integration_manager then
    local extra = integration_manager:commands_help()
    if extra ~= "" then
      t[#t + 1] = "Integration commands:"
      t[#t + 1] = extra
    end
  end
  return table.concat(t, "\n")
end

local function reset_agent_messages()
  local archived, aerr = archive_current_session()
  if not archived then
    write_out("Reset failed: " .. tostring(aerr))
    return
  end
  local system = agent.messages[1] and agent.messages[1].role == "system"
    and agent.messages[1]
    or { role = "system", content = system_prompt }
  agent.messages = { system }
  agent:clear_images()
  agent.handoff_pending = nil
  agent.handoff_notified = false
  persist_session()
  write_out("Conversation reset.")
end

local function handle_repl_line(line)
  if line:match("^%s*$") then return end
  if line:sub(1, 1) ~= "/" then
    assistant_turn(line, { wait_subagents = false })
    return
  end
  local cmd, arg = line:match("^/(%S+)%s*(.-)%s*$")
  cmd = cmd and cmd:lower() or ""
  if cmd == "exit" or cmd == "quit" then
    running = false
  elseif cmd == "help" then
    write_out(help_text())
  elseif cmd == "handoff" then
    local ok, err = agent:handoff(arg)
    if ok then
      persist_session()
      write_out("Handoff loaded.")
    else
      write_out("Handoff failed: " .. tostring(err))
    end
  elseif cmd == "reset" then
    reset_agent_messages()
  elseif cmd == "integrations" then
    if integration_manager then write_out(integration_manager:describe())
    else write_out("Integrations are not enabled.") end
  else
    local handled, result
    if integration_manager then
      handled, result = integration_manager:handle_command(cmd, arg)
    end
    if handled then
      write_out(result or "ok")
    else
      write_out("Unknown command: /" .. cmd .. " (try /help)")
    end
  end
end

local function deliver_incoming(msg)
  local content
  if msg.source == "telegram" then
    content = prompts.telegram_message(msg)
  else
    content = string.format("[Integration message source=%s]\n%s",
      tostring(msg.source or "unknown"), tostring(msg.text or ""))
  end
  util.info("incoming message from %s (chat %s)", tostring(msg.source or "unknown"), tostring(msg.chat_id or "-"))
  assistant_turn(content, { wait_subagents = false })
end

local function background_step()
  local n = agent:absorb_notifications()
  if n > 0 then
    util.info("processing %d background notification(s)", n)
    assistant_turn(nil, { wait_subagents = false })
    return true
  end
  return false
end

if stdin_tty then
  util.info("tinyluagent REPL (%s). /help for commands, /exit to quit.", VERSION)
end

while running and util.shutdown_signal() == 0 do
  if need_prompt and stdin_tty then
    io.stdout:write("> ")
    io.stdout:flush()
    need_prompt = false
  end

  local did_work = false

  if integration_manager then
    integration_manager:poll()
    if #incoming > 0 then
      local msg = table.remove(incoming, 1)
      deliver_incoming(msg)
      did_work = true
      need_prompt = true
    end
  end

  if not did_work then
    poll_stdin()
    local lines = drain_stdin_lines()
    if #lines > 0 then
      for _, line in ipairs(lines) do
        handle_repl_line(line)
        if not running then break end
      end
      did_work = true
      need_prompt = true
    end
  end

  if not did_work then
    if background_step() then
      did_work = true
      need_prompt = true
    end
  end

  if not did_work and stdin_eof and #incoming == 0 then
    -- Piped input ended without /exit; leave cleanly after processing what
    -- was queued.
    running = false
  end
end

cleanup()
local final_sig = util.shutdown_signal()
if final_sig ~= 0 then
  os.exit(128 + final_sig)
end
os.exit(0)
