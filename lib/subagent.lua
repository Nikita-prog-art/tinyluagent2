-- Asynchronous subagents: each subagent is a separate LuaJIT process that
-- communicates through an atomic file mailbox under .agent/subagents/<id>/.
local Agent = require("lib.agent")
local json = require("lib.json")
local llm = require("lib.llm")
local proc = require("lib.proc")
local prompts = require("lib.prompts")
local transcript = require("lib.transcript")
local util = require("lib.util")

local Manager = {}
Manager.__index = Manager

local function response_path(dir, seq)
  return dir .. "/" .. string.format("responses/%06d.json", seq)
end

local function inbox_path(dir, seq)
  return dir .. "/" .. string.format("inbox/%06d.json", seq)
end

local function notify_path(dir, seq)
  return dir .. "/" .. string.format("notify/%06d.json", seq)
end

local function max_seq_in_dir(dir)
  local names = util.list_dir(dir)
  local max = 0
  for _, name in ipairs(names or {}) do
    local n = tonumber(name:match("^(%d+)%.json$"))
    if n and n > max then max = n end
  end
  return max
end

local function write_transcript(dir, id, parent_id, session_id, workspace, messages)
  local ok, err = transcript.write(util.join(dir, "transcript.md"), messages, {
    kind = "subagent",
    id = id,
    parent_id = parent_id,
    session_id = session_id,
    workspace = workspace,
  })
  if not ok then
    util.warn("cannot write subagent %s transcript: %s", tostring(id), tostring(err))
  end
  return ok
end

local function normalize_chat_env(env)
  -- Subagents never inherit integration configuration. The integration also
  -- has no tools in a subagent, but scrubbing tokens is defense in depth.
  for _, name in ipairs({
    "TELEGRAM_BOT_TOKEN",
    "TELEGRAM_API_BASE",
    "TELEGRAM_ALLOWED_CHATS",
    "TELEGRAM_ALLOW_ANY_CHAT",
    "TELEGRAM_PAIR_TTL_SECONDS",
    "TELEGRAM_PAIR_THROTTLE_MS",
  }) do
    env[name] = false
  end
  return env
end

function Manager.new(opts)
  opts = opts or {}
  local self = setmetatable({}, Manager)
  self.workspace = opts.workspace or util.cwd()
  self.root = opts.state_dir or util.state_path("subagents")
  self.llm_config = opts.llm_config or llm.defaults()
  self.config = opts.config or {}
  self.agent_script = opts.agent_script
  self.luajit = opts.luajit or "luajit"
  self.max_iterations = tonumber(opts.max_iterations or self.config.max_iterations or 100) or 100
  self.timeout_ms = tonumber(opts.timeout_ms or self.config.subagent_wait_ms or 600000) or 600000
  self.idle_ms = tonumber(opts.idle_ms or self.config.subagent_idle_ms or 120000) or 120000
  self.parent_id = opts.parent_id or self.llm_config.session_id or util.unique_id("main_")
  self.subs = {}
  self.order = {}
  util.mkdir_p(self.root)
  self:_recover()
  return self
end

function Manager:_parent_state_path(sub)
  return util.join(sub.dir, "parent_state.json")
end

function Manager:_load_parent_state(sub)
  local state = util.read_json_file(self:_parent_state_path(sub))
  if type(state) ~= "table" then return end
  if type(state.parent_notify_seen) == "number" then
    sub.parent_notify_seen = math.floor(state.parent_notify_seen)
  end
  if type(state.notified) == "table" then
    for key, value in pairs(state.notified) do
      local seq = tonumber(key)
      if seq and value then sub.notified[seq] = true end
    end
  end
end

function Manager:_save_parent_state(sub)
  local notified = {}
  for seq, seen in pairs(sub.notified) do
    if seen then notified[#notified + 1] = seq end
  end
  table.sort(notified)
  local ok, err = util.write_json_file(self:_parent_state_path(sub), {
    notified = notified,
    parent_notify_seen = sub.parent_notify_seen or 0,
  })
  if not ok then
    util.warn("cannot save subagent %s parent state: %s", tostring(sub.id), tostring(err))
  end
  return ok
end

function Manager:_recover()
  local names = util.list_dir(self.root) or {}
  local recovered = 0
  for _, id in ipairs(names) do
    local dir = util.join(self.root, id)
    if util.is_dir(dir) then
      local config = util.read_json_file(util.join(dir, "config.json"))
      if type(config) == "table" and config.parent_id == self.parent_id then
        util.mkdir_p(util.join(dir, "inbox"))
        util.mkdir_p(util.join(dir, "responses"))
        util.mkdir_p(util.join(dir, "notify"))
        local sub = {
          id = id,
          dir = dir,
          workspace = config.workspace or self.workspace,
          next_seq = 0,
          pending = {},
          notified = {},
          parent_notify_seen = 0,
          session_id = config.session_id
            or (self.llm_config.session_id and (self.llm_config.session_id .. ":" .. id))
            or ("subagent:" .. id),
          started_ms = util.now_ms(),
          recovered = true,
        }
        self:_load_parent_state(sub)
        local inbox_max = max_seq_in_dir(util.join(dir, "inbox"))
        local response_max = max_seq_in_dir(util.join(dir, "responses"))
        sub.next_seq = math.max(inbox_max, response_max)
        local needs_worker = false
        for seq = 1, inbox_max do
          if util.file_exists(inbox_path(dir, seq)) and not sub.notified[seq] then
            sub.pending[seq] = true
            if not util.file_exists(response_path(dir, seq)) then
              needs_worker = true
            end
          end
        end
        local cok, cerr = self:_ensure_config_file(sub)
        if not cok then
          util.warn("cannot update recovered subagent %s config: %s", id, tostring(cerr))
        end
        local history = util.read_json_file(util.join(dir, "history.json"))
        if type(history) == "table" then
          write_transcript(
            dir,
            config.subagent_id or id,
            config.parent_id,
            config.session_id or sub.session_id,
            sub.workspace,
            history
          )
        end
        self.subs[id] = sub
        self.order[#self.order + 1] = id
        recovered = recovered + 1
        if needs_worker then
          local job, werr = self:_start_worker(sub)
          if not job then
            util.warn("cannot restart recovered subagent %s worker: %s", id, tostring(werr))
          end
        end
      end
    end
  end
  if recovered > 0 then
    util.info("recovered %d subagent(s) for parent %s", recovered, tostring(self.parent_id))
  end
end

function Manager:_write_message(sub, text)
  sub.next_seq = sub.next_seq + 1
  local seq = sub.next_seq
  local ok, err = util.write_json_file(inbox_path(sub.dir, seq), { seq = seq, text = text })
  if not ok then return nil, err end
  sub.pending[seq] = true
  return seq
end

function Manager:_start_worker(sub)
  if not self.agent_script then
    return nil, "subagent agent script path is not configured"
  end
  local env = normalize_chat_env({
    OPENAI_API_KEY = self.llm_config.api_key or "unused",
    AGENT_LOG_LEVEL = os.getenv("AGENT_LOG_LEVEL") or "info",
    AGENT_STATE_DIR = util.state_dir(),
  })
  local log_path = util.join(sub.dir, "worker.log")
  local job, err = proc.spawn({
    self.luajit,
    self.agent_script,
    "--subagent-worker",
    sub.dir,
  }, {
    cwd = sub.workspace or self.workspace,
    new_pgroup = true,
    env = env,
    stdout_path = log_path,
    stderr_path = log_path,
    keep_files = true,
  })
  if not job then return nil, err end
  sub.job = job
  sub.worker_pid = job.pid
  sub.worker_started_ms = util.now_ms()
  util.debug("started subagent %s worker pid %s", sub.id, tostring(job.pid))
  return job
end

function Manager:_ensure_config_file(sub)
  local config = {
    base_url = self.llm_config.base_url,
    model = self.llm_config.model,
    timeout_ms = self.llm_config.timeout_ms,
    max_tokens = self.llm_config.max_tokens,
    stream = self.llm_config.stream,
    retries = self.llm_config.retries,
    retry_delay_ms = self.llm_config.retry_delay_ms,
    max_iterations = self.max_iterations,
    idle_ms = self.idle_ms,
    parent_pid = util.getpid(),
    parent_id = self.parent_id,
    subagent_id = sub.id,
    notify_dir = util.join(sub.dir, "notify"),
    session_id = sub.session_id,
    workspace = sub.workspace or self.workspace,
    parent_workspace = self.workspace,
  }
  return util.write_json_file(util.join(sub.dir, "config.json"), config)
end

function Manager:create(task, fork, context, opts)
  opts = opts or {}
  if fork ~= nil and fork ~= true and fork ~= false then
    return nil, "create_subagent fork must be a boolean"
  end
  if type(task) ~= "string" or task == "" then
    return nil, "create_subagent requires a non-empty task"
  end
  if fork == true and context ~= nil and type(context) ~= "table" then
    return nil, "forked subagent context must be a table"
  end
  local cwd = self.workspace
  if opts.cwd ~= nil and opts.cwd ~= "" then
    if type(opts.cwd) ~= "string" then
      return nil, "create_subagent cwd must be a string"
    end
    cwd = util.resolve_path(opts.cwd, self.workspace)
    if not util.is_dir(cwd) then
      return nil, "create_subagent cwd is not a directory: " .. tostring(opts.cwd)
    end
  end
  local id
  repeat
    id = util.unique_id("sa_")
  until self.subs[id] == nil
  local dir = util.join(self.root, id)
  util.mkdir_p(util.join(dir, "inbox"))
  util.mkdir_p(util.join(dir, "responses"))
  util.mkdir_p(util.join(dir, "notify"))
  local sub = {
    id = id,
    dir = dir,
    workspace = cwd,
    next_seq = 0,
    pending = {},
    notified = {},
    parent_notify_seen = 0,
    session_id = self.llm_config.session_id and (self.llm_config.session_id .. ":" .. id)
      or ("subagent:" .. id),
    started_ms = util.now_ms(),
  }
  self.subs[id] = sub
  self.order[#self.order + 1] = id
  if fork == true and context ~= nil then
    local hok, herr = util.write_json_file(util.join(dir, "history.json"), context)
    if not hok then
      self.subs[id] = nil
      return nil, "cannot save forked subagent history: " .. tostring(herr)
    end
  end
  local ok, err = self:_ensure_config_file(sub)
  if not ok then
    self.subs[id] = nil
    return nil, err
  end
  local initial_messages = {
    { role = "system", content = prompts.subagent(cwd, self.parent_id, self.workspace) },
  }
  if fork == true and context ~= nil then
    for _, message in ipairs(context) do initial_messages[#initial_messages + 1] = message end
  end
  write_transcript(dir, id, self.parent_id, sub.session_id, cwd, initial_messages)
  local seq, werr = self:_write_message(sub, task)
  if not seq then
    self.subs[id] = nil
    return nil, werr
  end
  local job, jerr = self:_start_worker(sub)
  if not job then
    self.subs[id] = nil
    return nil, jerr
  end
  util.info("created subagent %s (pid %s)", id, tostring(job.pid))
  return id
end

function Manager:_response_exists(sub, seq)
  return util.file_exists(response_path(sub.dir, seq))
end

function Manager:_read_response(sub, seq)
  return util.read_json_file(response_path(sub.dir, seq))
end

function Manager:_consume_response(sub, seq, response)
  sub.pending[seq] = nil
  sub.notified[seq] = true
end

-- Reaps a finished worker and synthesizes failures for any messages it never
-- answered, so callers never wait forever on a crashed worker.
function Manager:_sync_worker(sub)
  if not sub.job then return end
  local done = proc.check(sub.job)
  if not done then return end
  local log_path = util.join(sub.dir, "worker.log")
  sub.job = nil
  local pending_seqs = {}
  for seq in pairs(sub.pending) do pending_seqs[#pending_seqs + 1] = seq end
  table.sort(pending_seqs)
  for _, seq in ipairs(pending_seqs) do
    if not self:_response_exists(sub, seq) then
      local ok = util.write_json_file(response_path(sub.dir, seq), {
        seq = seq,
        ok = false,
        error = "subagent worker exited before replying; see " .. log_path,
      })
      if ok then
        util.warn("subagent %s worker exited without response for message %d", sub.id, seq)
      end
    end
  end
end

function Manager:send_message(subagent_id, message)
  local sub = self.subs[subagent_id]
  if not sub then return nil, "unknown subagent id '" .. tostring(subagent_id) .. "'" end
  if type(message) ~= "string" or message == "" then
    return nil, "send_message requires a non-empty message"
  end
  -- Reap a finished worker before queueing a new message, so the worker's
  -- exit cannot be mistaken for a failure of this new message.
  self:_sync_worker(sub)
  local seq, werr = self:_write_message(sub, message)
  if not seq then return nil, "cannot queue subagent message: " .. tostring(werr) end
  if sub.job and proc.check(sub.job) then sub.job = nil end
  if not sub.job then
    local job, err = self:_start_worker(sub)
    if not job then return nil, err end
  end
  -- The message is now queued; the worker continues independently and the
  -- parent will receive the reply through collect_notifications().
  return seq
end

function Manager:collect_notifications()
  local notifications = {}
  local ids = {}
  for id in pairs(self.subs) do ids[#ids + 1] = id end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local sub = self.subs[id]
    self:_sync_worker(sub)
    local state_changed = false
    -- Messages that the subagent sent to its parent asynchronously.
    while true do
      local seq = sub.parent_notify_seen + 1
      local path = notify_path(sub.dir, seq)
      if not util.file_exists(path) then break end
      local msg, merr = util.read_json_file(path)
      sub.parent_notify_seen = seq
      state_changed = true
      if msg then
        notifications[#notifications + 1] = {
          kind = "message",
          from = msg.from or id,
          seq = seq,
          text = msg.text or "",
        }
      else
        util.warn("cannot read subagent message %s: %s", path, tostring(merr))
      end
    end
    for seq = 1, sub.next_seq do
      if sub.pending[seq] and not sub.notified[seq] and self:_response_exists(sub, seq) then
        local response = self:_read_response(sub, seq)
        if response then
          self:_consume_response(sub, seq, response)
          state_changed = true
          notifications[#notifications + 1] = {
            subagent_id = id,
            seq = seq,
            ok = response.ok == true,
            content = response.content,
            error = response.error,
          }
        end
      end
    end
    if state_changed then self:_save_parent_state(sub) end
  end
  return notifications
end

function Manager:has_pending()
  for _, sub in pairs(self.subs) do
    for _ in pairs(sub.pending) do return true end
  end
  return false
end

function Manager:wait_for_all(timeout_ms)
  local timeout = tonumber(timeout_ms) or self.timeout_ms
  local deadline = util.now_ms() + timeout
  while true do
    for _, sub in pairs(self.subs) do
      self:_sync_worker(sub)
    end
    local all_ready = true
    for _, sub in pairs(self.subs) do
      for seq in pairs(sub.pending) do
        if not self:_response_exists(sub, seq) then
          all_ready = false
          break
        end
      end
      if not all_ready then break end
    end
    if all_ready then return true end
    if util.now_ms() >= deadline then
      return false, string.format("timed out waiting for subagents after %dms", timeout)
    end
    util.sleep(50)
  end
end

function Manager:shutdown()
  for _, id in ipairs(self.order) do
    local sub = self.subs[id]
    if sub and sub.job then
      if not proc.check(sub.job) then
        proc.kill(sub.job.pid, 15, true)
        proc.wait(sub.job, 500, { kill_on_timeout = true, grace_ms = 300, keep_files = true })
      end
      sub.job = nil
    end
  end
end

-- Worker entry point, invoked as: luajit agent.lua --subagent-worker <dir>
function Manager.worker_main(dir)
  local config, cerr = util.read_json_file(util.join(dir, "config.json"))
  if not config then
    util.error("subagent worker cannot read config: %s", tostring(cerr))
    return 1
  end
  local workspace = config.workspace or util.cwd()
  util.mkdir_p(util.join(dir, "inbox"))
  util.mkdir_p(util.join(dir, "responses"))
  local history_path = util.join(dir, "history.json")
  local messages = util.read_json_file(history_path) or {}
  if type(messages) ~= "table" then messages = {} end
  local system = { role = "system", content = prompts.subagent(workspace, config.parent_id, config.parent_workspace) }
  if messages[1] and messages[1].role == "system" then
    messages[1] = system
  else
    table.insert(messages, 1, system)
  end
  local api_key = os.getenv("OPENAI_API_KEY") or "unused"
  local agent = Agent.new({
    workspace = workspace,
    config = config,
    llm_config = {
      base_url = config.base_url or llm.defaults().base_url,
      api_key = api_key,
      model = config.model or llm.defaults().model,
      timeout_ms = tonumber(config.timeout_ms) or 120000,
      max_tokens = config.max_tokens,
      stream = config.stream,
      retries = config.retries,
      retry_delay_ms = config.retry_delay_ms,
      session_id = config.session_id or ("subagent:" .. util.basename(dir)),
    },
    max_iterations = tonumber(config.max_iterations) or 100,
    enable_subagents = false,
    integrations_enabled = false,
    parent_id = config.parent_id,
    subagent_id = config.subagent_id or util.basename(dir),
    parent_notify_dir = config.notify_dir,
    messages = messages,
    system_prompt = system.content,
  })
  local parent_pid = tonumber(config.parent_pid)
  local idle_ms = tonumber(config.idle_ms) or 120000
  local last_activity = util.now_ms()
  local poll_ms = tonumber(os.getenv("AGENT_SUBAGENT_POLL_MS") or "50") or 50

  while true do
    local processed = false
    local seq = 1
    while true do
      local in_path = inbox_path(dir, seq)
      if not util.file_exists(in_path) then break end
      local out_path = response_path(dir, seq)
      if not util.file_exists(out_path) then
        local msg, merr = util.read_json_file(in_path)
        if not msg then
          util.warn("cannot read subagent inbox %s: %s", in_path, tostring(merr))
        else
          local text = type(msg.text) == "string" and msg.text or ""
          local consumed = { seq }
          local function pump_inbox()
            local texts = {}
            local next_seq = seq + 1
            while true do
              local p_in = inbox_path(dir, next_seq)
              if not util.file_exists(p_in) then break end
              local p_out = response_path(dir, next_seq)
              if not util.file_exists(p_out) then
                local extra, xerr = util.read_json_file(p_in)
                if not extra then
                  util.warn("cannot read subagent inbox %s: %s", p_in, tostring(xerr))
                  break
                end
                consumed[#consumed + 1] = next_seq
                texts[#texts + 1] = type(extra.text) == "string" and extra.text or ""
              end
              next_seq = next_seq + 1
            end
            return texts
          end
          agent:add_user(text)
          local final, err = agent:run_until_final({
            wait_subagents = false,
            after_tool_calls = pump_inbox,
          })
          local hok, herr = util.write_json_file(history_path, agent.messages)
          if not hok then util.warn("cannot save subagent history: %s", tostring(herr)) end
          write_transcript(
            dir,
            config.subagent_id or util.basename(dir),
            config.parent_id,
            config.session_id or agent.session_id,
            workspace,
            agent.messages
          )
          for _, consumed_seq in ipairs(consumed) do
            local response
            if final == nil then
              response = { seq = consumed_seq, ok = false, error = err or "subagent failed" }
            else
              response = { seq = consumed_seq, ok = true, content = final }
            end
            local rok, rerr = util.write_json_file(response_path(dir, consumed_seq), response)
            if not rok then util.warn("cannot write subagent response: %s", tostring(rerr)) end
          end
          processed = true
        end
      end
      seq = seq + 1
    end
    if processed then
      last_activity = util.now_ms()
    else
      if parent_pid and not proc.is_alive(parent_pid) then
        util.info("subagent parent is gone; exiting")
        break
      end
      if util.now_ms() - last_activity >= idle_ms then
        -- Re-check the mailbox once before exiting to avoid racing with the
        -- parent writing a new message at the idle boundary.
        local has_unanswered = false
        local seq = 1
        while util.file_exists(inbox_path(dir, seq)) do
          if not util.file_exists(response_path(dir, seq)) then
            has_unanswered = true
            break
          end
          seq = seq + 1
        end
        if not has_unanswered then
          util.info("subagent idle timeout; exiting")
          break
        end
      end
      util.sleep(poll_ms)
    end
  end
  return 0
end

return Manager
