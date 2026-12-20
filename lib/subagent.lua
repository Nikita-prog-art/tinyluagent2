-- Asynchronous subagents: each subagent is a separate LuaJIT process that
-- communicates through an atomic file mailbox under .agent/subagents/<id>/.
local Agent = require("lib.agent")
local json = require("lib.json")
local llm = require("lib.llm")
local proc = require("lib.proc")
local prompts = require("lib.prompts")
local session = require("lib.session")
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

local function worker_pid_path(dir)
  return dir .. "/worker.pid"
end

local function lock_path(dir)
  return dir .. "/lock"
end

local function read_worker_pid(dir)
  local data = util.read_file(worker_pid_path(dir))
  if not data then return nil end
  return tonumber(tostring(data):match("^%s*(%-?%d+)%s*$"))
end

local function write_worker_pid(dir, pid)
  local ok, err = util.write_atomic(worker_pid_path(dir), tostring(pid))
  if not ok then util.warn("cannot write worker pid for %s: %s", tostring(dir), tostring(err)) end
  return ok
end

local function clear_worker_pid(dir, pid)
  local current = read_worker_pid(dir)
  if current and (not pid or current == pid) then
    os.remove(worker_pid_path(dir))
  end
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

local function normalize_chat_env(env)
  -- Subagents never inherit integration configuration. Scrub every inherited
  -- TELEGRAM_* variable, not just the ones currently read by the integration.
  local inherited = util.read_file("/proc/self/environ")
  if inherited then
    for entry in inherited:gmatch("[^%z]+") do
      local name = entry:match("^([^=]+)=")
      if name and name:match("^TELEGRAM_") then env[name] = false end
    end
  end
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

local function remove_tree(path)
  if not util.is_dir(path) then
    os.remove(path)
    return
  end
  for _, name in ipairs(util.list_dir(path) or {}) do
    remove_tree(util.join(path, name))
  end
  os.remove(path)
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
          wait_skipped = {},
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
        local live_pid = read_worker_pid(dir)
        if live_pid and proc.is_worker_pid(live_pid, dir) then
          sub.external_worker_pid = live_pid
        else
          if live_pid then clear_worker_pid(dir, live_pid) end
        end
        local cok, cerr = self:_ensure_config_file(sub)
        if not cok then
          util.warn("cannot update recovered subagent %s config: %s", id, tostring(cerr))
        end
        self.subs[id] = sub
        self.order[#self.order + 1] = id
        recovered = recovered + 1
        if needs_worker then
          local lock = util.lock_file(lock_path(dir), 5000)
          if lock then
            local pid = read_worker_pid(dir)
            if pid and proc.is_worker_pid(pid, dir) then
              sub.external_worker_pid = pid
              util.info("adopting live worker pid %s for recovered subagent %s", tostring(pid), id)
            else
              if pid then clear_worker_pid(dir, pid) end
              sub.external_worker_pid = nil
              local job, werr = self:_start_worker(sub)
              if not job then
                util.warn("cannot restart recovered subagent %s worker: %s", id, tostring(werr))
              end
            end
            util.unlock_file(lock)
          else
            -- If the mailbox lock is held, another parent/worker is likely
            -- already handling it. Starting a second worker here would risk
            -- duplicate processing; leave the pending message for later.
            util.warn("cannot lock recovered subagent %s mailbox: %s; not starting a duplicate worker",
              id, tostring(lock))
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
  local seq = sub.next_seq + 1
  local ok, err = util.write_json_file(inbox_path(sub.dir, seq), { seq = seq, text = text })
  if not ok then return nil, err end
  sub.next_seq = seq
  sub.pending[seq] = true
  sub.wait_skipped[seq] = nil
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
  sub.external_worker_pid = nil
  sub.worker_started_ms = util.now_ms()
  write_worker_pid(sub.dir, job.pid)
  util.debug("started subagent %s worker pid %s", sub.id, tostring(job.pid))
  return job
end

function Manager:_ensure_config_file(sub)
  local config = {
    base_url = self.llm_config.base_url,
    model = self.llm_config.model,
    timeout_ms = self.llm_config.timeout_ms,
    max_tokens = self.llm_config.max_tokens,
    read_images = self.config.read_images == true,
    background_wait_ms = self.config.background_wait_ms,
    subagent_wait_ms = self.config.subagent_wait_ms,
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
    wait_skipped = {},
    parent_notify_seen = 0,
    session_id = self.llm_config.session_id and (self.llm_config.session_id .. ":" .. id)
      or ("subagent:" .. id),
    started_ms = util.now_ms(),
  }
  self.subs[id] = sub
  self.order[#self.order + 1] = id
  local function fail_create(err)
    self.subs[id] = nil
    for idx = #self.order, 1, -1 do
      if self.order[idx] == id then table.remove(self.order, idx) end
    end
    remove_tree(dir)
    return nil, err
  end
  if fork == true and context ~= nil then
    local hok, herr = util.write_json_file(util.join(dir, "history.json"), context)
    if not hok then
      return fail_create("cannot save forked subagent history: " .. tostring(herr))
    end
  end
  local ok, err = self:_ensure_config_file(sub)
  if not ok then
    return fail_create(err)
  end
  local seq, werr = self:_write_message(sub, task)
  if not seq then
    return fail_create(werr)
  end
  local job, jerr = self:_start_worker(sub)
  if not job then
    return fail_create(jerr)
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
  sub.wait_skipped[seq] = nil
  sub.notified[seq] = true
end

function Manager:_fail_unanswered(sub, reason)
  local pending_seqs = {}
  for seq in pairs(sub.pending) do pending_seqs[#pending_seqs + 1] = seq end
  table.sort(pending_seqs)
  for _, seq in ipairs(pending_seqs) do
    if not self:_response_exists(sub, seq) then
      local ok = util.write_json_file(response_path(sub.dir, seq), {
        seq = seq,
        ok = false,
        error = reason,
      })
      if ok then
        util.warn("subagent %s worker exited without response for message %d", sub.id, seq)
      end
    end
  end
end

function Manager:_sync_worker(sub)
  if sub.job then
    local done = proc.check(sub.job)
    if done then
      local log_path = util.join(sub.dir, "worker.log")
      local pid = sub.job.pid
      sub.job = nil
      clear_worker_pid(sub.dir, pid)
      self:_fail_unanswered(sub, "subagent worker exited before replying; see " .. log_path)
    end
  end
  if not sub.job and sub.external_worker_pid then
    local pid = sub.external_worker_pid
    if not proc.is_worker_pid(pid, sub.dir) then
      sub.external_worker_pid = nil
      clear_worker_pid(sub.dir, pid)
      local log_path = util.join(sub.dir, "worker.log")
      self:_fail_unanswered(sub, "subagent worker exited before replying; see " .. log_path)
    end
  end
end

function Manager:_worker_running(sub)
  if sub.job then
    if not proc.check(sub.job) then return true end
    local pid = sub.job.pid
    sub.job = nil
    clear_worker_pid(sub.dir, pid)
  end
  if sub.external_worker_pid then
    if proc.is_worker_pid(sub.external_worker_pid, sub.dir) then return true end
    local pid = sub.external_worker_pid
    sub.external_worker_pid = nil
    clear_worker_pid(sub.dir, pid)
  end
  local pid = read_worker_pid(sub.dir)
  if pid and proc.is_worker_pid(pid, sub.dir) then
    sub.external_worker_pid = pid
    return true
  end
  if pid then clear_worker_pid(sub.dir, pid) end
  return false
end

function Manager:send_message(subagent_id, message)
  local sub = self.subs[subagent_id]
  if not sub then return nil, "unknown subagent id '" .. tostring(subagent_id) .. "'" end
  if type(message) ~= "string" or message == "" then
    return nil, "send_message requires a non-empty message"
  end
  local lock = util.lock_file(lock_path(sub.dir), 3000)
  if not lock then
    return nil, "cannot lock subagent mailbox for '" .. tostring(subagent_id) .. "'"
  end
  local call_ok, seq, werr = pcall(function()
    self:_sync_worker(sub)
    local written, err = self:_write_message(sub, message)
    if not written then return nil, "cannot queue subagent message: " .. tostring(err) end
    if not self:_worker_running(sub) then
      local job, jerr = self:_start_worker(sub)
      if not job then return nil, jerr end
    end
    return written, nil
  end)
  util.unlock_file(lock)
  if not call_ok then error(seq, 0) end
  if not seq then return nil, werr end
  return seq
end

function Manager:collect_notifications()
  local notifications = {}
  local ack = {}
  local ids = {}
  for id in pairs(self.subs) do ids[#ids + 1] = id end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local sub = self.subs[id]
    self:_sync_worker(sub)
    local nseq = sub.parent_notify_seen + 1
    while util.file_exists(notify_path(sub.dir, nseq)) do
      local path = notify_path(sub.dir, nseq)
      local msg, merr = util.read_json_file(path)
      ack[#ack + 1] = { sub = id, kind = "message", seq = nseq }
      if type(msg) == "table" then
        local from = type(msg.from) == "string" and msg.from or id
        local text = type(msg.text) == "string" and msg.text
        if text then
          notifications[#notifications + 1] = {
            kind = "message",
            from = from,
            seq = nseq,
            text = text,
          }
        else
          util.warn("invalid subagent message %s: missing text", path)
          notifications[#notifications + 1] = {
            kind = "message",
            from = from,
            seq = nseq,
            text = "Error: invalid subagent message file " .. path .. " (missing text)",
          }
        end
      else
        util.warn("cannot read subagent message %s: %s", path, tostring(merr))
        notifications[#notifications + 1] = {
          kind = "message",
          from = id,
          seq = nseq,
          text = "Error: cannot read subagent message file " .. path .. ": " .. tostring(merr or "invalid JSON"),
        }
      end
      nseq = nseq + 1
    end
    local pending_seqs = {}
    for seq in pairs(sub.pending) do
      if not sub.notified[seq] then pending_seqs[#pending_seqs + 1] = seq end
    end
    table.sort(pending_seqs)
    for _, seq in ipairs(pending_seqs) do
      if self:_response_exists(sub, seq) then
        local path = response_path(sub.dir, seq)
        local response, rerr = self:_read_response(sub, seq)
        local item
        if type(response) ~= "table" then
          util.warn("cannot read subagent response %s: %s", path, tostring(rerr or "invalid JSON"))
          item = {
            subagent_id = id,
            seq = seq,
            ok = false,
            error = "invalid subagent response file " .. path .. ": " .. tostring(rerr or "expected object"),
          }
        elseif response.ok == true then
          if type(response.content) == "string" then
            item = {
              subagent_id = id,
              seq = seq,
              ok = true,
              content = response.content,
            }
          else
            item = {
              subagent_id = id,
              seq = seq,
              ok = false,
              error = "invalid subagent response file " .. path .. ": content must be a string",
            }
          end
        elseif response.ok == false then
          item = {
            subagent_id = id,
            seq = seq,
            ok = false,
            error = type(response.error) == "string" and response.error or "subagent failed",
          }
        else
          item = {
            subagent_id = id,
            seq = seq,
            ok = false,
            error = "invalid subagent response file " .. path .. ": ok must be boolean",
          }
        end
        notifications[#notifications + 1] = item
        ack[#ack + 1] = { sub = id, kind = "response", seq = seq }
      end
    end
  end
  return notifications, ack
end

function Manager:ack_notifications(ack)
  local touched = {}
  for _, item in ipairs(ack or {}) do
    local sub = self.subs[item.sub]
    if sub then
      if item.kind == "message" then
        if item.seq > sub.parent_notify_seen then sub.parent_notify_seen = item.seq end
      elseif item.kind == "response" then
        self:_consume_response(sub, item.seq)
      end
      touched[sub] = true
    end
  end
  for sub in pairs(touched) do
    self:_save_parent_state(sub)
  end
end

function Manager:has_pending()
  for _, sub in pairs(self.subs) do
    for seq in pairs(sub.pending) do
      if not sub.wait_skipped[seq] then return true end
    end
  end
  return false
end

function Manager:mark_pending_skipped()
  for _, sub in pairs(self.subs) do
    for seq in pairs(sub.pending) do
      if not self:_response_exists(sub, seq) then
        sub.wait_skipped[seq] = true
      end
    end
  end
end

function Manager:wait_for_all(timeout_ms)
  local timeout = tonumber(timeout_ms) or self.timeout_ms
  local deadline = util.now_ms() + timeout
  while true do
    if util.shutdown_signal() ~= 0 then return false, "shutdown requested" end
    for _, sub in pairs(self.subs) do
      self:_sync_worker(sub)
    end
    local all_ready = true
    for _, sub in pairs(self.subs) do
      for seq in pairs(sub.pending) do
        if not sub.wait_skipped[seq] and not self:_response_exists(sub, seq) then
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
        proc.kill_tree(sub.job.pid, 15)
        proc.kill(sub.job.pid, 15, true)
        proc.wait(sub.job, 1000, { kill_on_timeout = true, grace_ms = 300, keep_files = true })
      end
      clear_worker_pid(sub.dir, sub.job.pid)
      sub.job = nil
    end
    if sub and sub.external_worker_pid then
      local pid = sub.external_worker_pid
      if proc.is_worker_pid(pid, sub.dir) then
        proc.kill(pid, 15, true)
        local deadline = util.now_ms() + 1000
        while proc.is_worker_pid(pid, sub.dir) and util.now_ms() < deadline do
          util.sleep(10)
        end
        if proc.is_worker_pid(pid, sub.dir) then
          proc.kill_tree(pid, 9)
          proc.kill(pid, 9, true)
        end
      end
      clear_worker_pid(sub.dir, pid)
      sub.external_worker_pid = nil
    end
  end
end

local function backup_corrupt_history(history_path)
  local base = history_path .. ".corrupt-" .. util.now_ms()
  local path = base
  local n = 1
  while util.file_exists(path) or util.is_dir(path) do
    n = n + 1
    path = base .. "-" .. tostring(n)
  end
  local renamed, err = os.rename(history_path, path)
  if renamed then
    return path
  end
  return nil, err
end

local function load_worker_history(history_path)
  local existed = util.file_exists(history_path)
  if not existed then
    return {}, false, false, nil
  end
  local messages, err = util.read_json_file(history_path)
  local valid = type(messages) == "table" and json.is_array(messages)
    and session.validate_messages(messages, { allow_pending = true })
  if not valid then
    local reason = err or "invalid history schema"
    local backup, berr = backup_corrupt_history(history_path)
    if backup then
      util.warn("subagent history %s is corrupt (%s); moved to %s",
        history_path, tostring(reason), backup)
    else
      util.warn("subagent history %s is corrupt (%s); cannot move it: %s",
        history_path, tostring(reason), tostring(berr))
    end
    return {}, true, true, reason
  end
  return messages, false, true, nil
end

local function normalize_active_seqs(seqs)
  if type(seqs) ~= "table" or not json.is_array(seqs) or #seqs == 0 then return nil end
  local out = {}
  local seen = {}
  for _, v in ipairs(seqs) do
    local n = tonumber(v)
    if not n or n < 1 or n ~= math.floor(n) or seen[n] then return nil end
    seen[n] = true
    out[#out + 1] = n
  end
  return out
end

local function repair_incomplete_tool_calls(messages)
  local out = {}
  local pending = nil
  local changed = false
  local function flush_pending()
    if not pending then return end
    for _, item in ipairs(pending) do
      if not item.done then
        out[#out + 1] = {
          role = "tool",
          tool_call_id = item.id,
          content = "[Tool call interrupted before completion; not automatically re-executed after subagent restart.]",
        }
        changed = true
      end
    end
    pending = nil
  end
  for _, msg in ipairs(messages) do
    if msg.role == "tool" then
      if pending then
        for _, item in ipairs(pending) do
          if item.id == msg.tool_call_id and not item.done then
            item.done = true
            break
          end
        end
      end
      out[#out + 1] = msg
    else
      if pending then flush_pending() end
      out[#out + 1] = msg
      if msg.role == "assistant" and type(msg.tool_calls) == "table" and #msg.tool_calls > 0 then
        pending = {}
        for _, tc in ipairs(msg.tool_calls) do
          pending[#pending + 1] = { id = tc.id, done = false }
        end
      end
    end
  end
  flush_pending()
  if not changed then return false end
  for i = 1, #messages do messages[i] = nil end
  for i = 1, #out do messages[i] = out[i] end
  return true
end

-- Worker entry point, invoked as: luajit agent.lua --subagent-worker <dir>
function Manager.worker_main(dir)
  util.install_shutdown_signals()
  local config, cerr = util.read_json_file(util.join(dir, "config.json"))
  if not config then
    util.error("subagent worker cannot read config: %s", tostring(cerr))
    return 1
  end
  local own_pid = util.getpid()
  write_worker_pid(dir, own_pid)
  local function cleanup_worker_pid()
    local current = read_worker_pid(dir)
    if current == own_pid then os.remove(worker_pid_path(dir)) end
  end
  local workspace = config.workspace or util.cwd()
  util.mkdir_p(util.join(dir, "inbox"))
  util.mkdir_p(util.join(dir, "responses"))
  local history_path = util.join(dir, "history.json")
  local state_path = util.join(dir, "worker_state.json")
  local saved_state, state_err = util.read_json_file(state_path)
  if util.is_file(state_path) and type(saved_state) ~= "table" then
    util.warn("cannot read subagent state %s: %s", state_path, tostring(state_err or "expected object"))
    saved_state = nil
  end
  local handoff_notified = type(saved_state) == "table" and saved_state.handoff_notified == true
  local inbox_cursor = 0
  if type(saved_state) == "table" then
    local c = tonumber(saved_state.inbox_cursor)
    if c and c >= 0 and c == math.floor(c) then inbox_cursor = c end
  end
  local messages, history_corrupt, history_existed, history_err =
    load_worker_history(history_path)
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
    read_images = config.read_images == true,
    integrations_enabled = false,
    parent_id = config.parent_id,
    subagent_id = config.subagent_id or util.basename(dir),
    parent_notify_dir = config.notify_dir,
    messages = messages,
    system_prompt = system.content,
    handoff_notified = handoff_notified,
  })
  local active_turn = nil
  local function save_worker_state()
    local state = {
      handoff_notified = agent.handoff_notified == true,
      inbox_cursor = inbox_cursor,
    }
    if active_turn then
      state.active_turn = { seqs = active_turn.seqs }
      if active_turn.pending_user then
        state.active_turn.pending_user = active_turn.pending_user
      end
    end
    local ok, err = util.write_json_file(state_path, state)
    if not ok then util.warn("cannot save subagent state: %s", tostring(err)) end
    return ok, err
  end
  local function checkpoint_history()
    local ok, err = util.write_json_file(history_path, agent.messages)
    if not ok then util.warn("cannot save subagent history: %s", tostring(err)) end
    return ok, err
  end
  agent.on_history_change = checkpoint_history
  agent.on_after_handoff = function()
    local ok, err = checkpoint_history()
    save_worker_state()
    return ok, err
  end
  local function append_turn_user_message(text)
    active_turn.pending_user = { after_index = #agent.messages, text = text }
    save_worker_state()
    agent:add_user(text)
    active_turn.pending_user = nil
    save_worker_state()
  end
  local function active_seq_set()
    local set = {}
    if active_turn then
      for _, n in ipairs(active_turn.seqs) do set[n] = true end
    end
    return set
  end
  local function pump_inbox()
    local consumed_set = active_seq_set()
    local extras = {}
    local n = inbox_cursor + 1
    while util.file_exists(inbox_path(dir, n)) do
      if not consumed_set[n] and not util.file_exists(response_path(dir, n)) then
        extras[#extras + 1] = n
      end
      n = n + 1
    end
    for _, extra_seq in ipairs(extras) do
      local p_in = inbox_path(dir, extra_seq)
      if util.file_exists(p_in) and not consumed_set[extra_seq] then
        local extra, xerr = util.read_json_file(p_in)
        if type(extra) ~= "table" or type(extra.text) ~= "string" then
          util.warn("invalid subagent inbox %s: %s", p_in,
            tostring(xerr or "expected object with text"))
          break
        end
        active_turn.seqs[#active_turn.seqs + 1] = extra_seq
        consumed_set[extra_seq] = true
        inbox_cursor = extra_seq
        append_turn_user_message(extra.text)
      end
    end
    return nil
  end
  local function write_turn_responses(final, err)
    if not active_turn then return true end
    local all_ok = true
    for _, seq in ipairs(active_turn.seqs) do
      local path = response_path(dir, seq)
      if not util.file_exists(path) then
        local response
        if final == nil then
          response = { seq = seq, ok = false, error = err or "subagent failed" }
        else
          response = { seq = seq, ok = true, content = final }
        end
        local rok, rerr = util.write_json_file(path, response)
        if not rok then
          util.warn("cannot write subagent response %d: %s", seq, tostring(rerr))
          all_ok = false
        end
      end
    end
    if all_ok then
      active_turn = nil
      save_worker_state()
    end
    return all_ok
  end
  local function recover_active_turn()
    local raw = type(saved_state) == "table" and saved_state.active_turn or nil
    if raw == nil then return true, false end
    local seqs = type(raw) == "table" and normalize_active_seqs(raw.seqs) or nil
    if not seqs then
      util.warn("invalid active_turn in subagent state; ignoring it")
      active_turn = nil
      save_worker_state()
      return true, false
    end
    local pending_user = nil
    if type(raw.pending_user) == "table" then
      local idx = tonumber(raw.pending_user.after_index)
      local text = raw.pending_user.text
      if idx and idx >= 0 and idx == math.floor(idx) and type(text) == "string" then
        pending_user = { after_index = idx, text = text }
      end
    end
    active_turn = { seqs = seqs, pending_user = pending_user }
    for _, n in ipairs(seqs) do
      if n > inbox_cursor then inbox_cursor = n end
    end
    if history_corrupt or not history_existed then
      if not history_corrupt and active_turn.pending_user
        and #agent.messages == active_turn.pending_user.after_index then
        util.warn("subagent history is missing; reconstructing active turn from pending user marker")
        agent:add_user(active_turn.pending_user.text)
        active_turn.pending_user = nil
        checkpoint_history()
        save_worker_state()
      else
        util.warn("cannot recover active subagent turn: history is missing or corrupt (%s)",
          tostring(history_err or "missing history"))
        local ok = write_turn_responses(nil, "subagent history is missing or corrupt; active turn aborted")
        return ok, true
      end
    end
    if active_turn.pending_user then
      local pu = active_turn.pending_user
      local idx = pu.after_index
      if #agent.messages == idx then
        agent:add_user(pu.text)
        active_turn.pending_user = nil
        save_worker_state()
      elseif #agent.messages > idx and agent.messages[idx + 1]
        and agent.messages[idx + 1].role == "user"
        and agent.messages[idx + 1].content == pu.text then
        active_turn.pending_user = nil
        save_worker_state()
      else
        util.warn("subagent pending user message does not match history; dropping pending marker")
        active_turn.pending_user = nil
        save_worker_state()
      end
    end
    if repair_incomplete_tool_calls(agent.messages) then
      checkpoint_history()
    end
    local last = agent.messages[#agent.messages]
    if last and last.role == "assistant"
      and (not last.tool_calls or #last.tool_calls == 0) then
      return write_turn_responses(last.content or "", nil), true
    end
    local final, err = agent:run_until_final({
      wait_subagents = false,
      wait_jobs = true,
      after_tool_calls = pump_inbox,
    })
    checkpoint_history()
    save_worker_state()
    return write_turn_responses(final, err), true
  end
  local recovered_active, recovered_processed = recover_active_turn()
  if not recovered_active then
    pcall(function() agent:shutdown(true) end)
    cleanup_worker_pid()
    return 1
  end
  -- Even without worker_state.json, never leave an assistant tool_call without
  -- tool results in history before adding a new user message.
  if repair_incomplete_tool_calls(agent.messages) then
    checkpoint_history()
  end
  local idle_ms = tonumber(config.idle_ms) or 120000
  local last_activity = util.now_ms()
  if recovered_processed then last_activity = util.now_ms() end
  local poll_ms = tonumber(os.getenv("AGENT_SUBAGENT_POLL_MS") or "50") or 50
  local exit_code = 0

  local inbox_cursor_fallback_done = false
  local function next_pending_inbox()
    local advanced = false
    while true do
      local n = inbox_cursor + 1
      if not util.file_exists(inbox_path(dir, n)) then
        -- One-time full scan for legacy state without a cursor or for a
        -- mailbox whose numbering does not start at 1. Normal polling never
        -- scans the whole directory.
        if inbox_cursor == 0 and not inbox_cursor_fallback_done then
          inbox_cursor_fallback_done = true
          local names = util.list_dir(util.join(dir, "inbox")) or {}
          local seqs = {}
          for _, name in ipairs(names) do
            local num = tonumber(name:match("^(%d+)%.json$"))
            if num then seqs[#seqs + 1] = num end
          end
          table.sort(seqs)
          local target, max_seq = nil, 0
          for _, seq in ipairs(seqs) do
            if seq > max_seq then max_seq = seq end
            if not target and not util.file_exists(response_path(dir, seq)) then
              target = seq
            end
          end
          if target then
            inbox_cursor = target - 1
            advanced = true
          else
            inbox_cursor = max_seq
            if max_seq > 0 then advanced = true end
            if advanced then save_worker_state() end
            return nil
          end
        else
          if advanced then save_worker_state() end
          return nil
        end
      elseif util.file_exists(response_path(dir, n)) then
        inbox_cursor = n
        advanced = true
      else
        if advanced then save_worker_state() end
        return n
      end
    end
  end

  local function read_parent_pid()
    local cfg = util.read_json_file(util.join(dir, "config.json"))
    if type(cfg) == "table" then
      local pid = tonumber(cfg.parent_pid)
      if pid then return pid end
    end
    return tonumber(config.parent_pid)
  end

  while util.shutdown_signal() == 0 do
    local processed = false
    local fatal = false
    local seq = next_pending_inbox()
    if seq then
      local in_path = inbox_path(dir, seq)
      local out_path = response_path(dir, seq)
      local msg, merr = util.read_json_file(in_path)
      if type(msg) ~= "table" or type(msg.text) ~= "string" then
        local reason = type(msg) ~= "table" and (merr or "expected object") or "missing text"
        util.warn("invalid subagent inbox %s: %s", in_path, tostring(reason))
        local rok, rerr = util.write_json_file(out_path, {
          seq = seq,
          ok = false,
          error = "invalid subagent inbox message " .. in_path .. ": " .. tostring(reason),
        })
        if not rok then
          util.warn("cannot write subagent response %d: %s", seq, tostring(rerr))
          fatal = true
        else
          inbox_cursor = seq
          save_worker_state()
          processed = true
        end
      else
        active_turn = { seqs = { seq } }
        inbox_cursor = seq
        append_turn_user_message(msg.text)
        local final, err = agent:run_until_final({
          wait_subagents = false,
          wait_jobs = true,
          after_tool_calls = pump_inbox,
        })
        checkpoint_history()
        save_worker_state()
        if util.shutdown_signal() ~= 0 then
          -- Leave active_turn checkpointed for the next worker; do not turn
          -- an intentional shutdown into a failed response.
          exit_code = 128 + util.shutdown_signal()
          break
        end
        if not write_turn_responses(final, err) then
          fatal = true
        end
        processed = true
      end
    end
    if fatal then
      exit_code = 1
      break
    end
    if processed then
      last_activity = util.now_ms()
    else
      local cur_parent = read_parent_pid()
      local parent_gone = cur_parent and not proc.is_alive(cur_parent)
      local idle_expired = (util.now_ms() - last_activity >= idle_ms)
      if parent_gone or idle_expired then
        local lock = util.lock_file(lock_path(dir), 5000)
        if lock then
          local has_unanswered = next_pending_inbox() ~= nil
          if has_unanswered then
            util.unlock_file(lock)
          else
            local cur_parent2 = read_parent_pid()
            local gone2 = cur_parent2 and not proc.is_alive(cur_parent2)
            if gone2 or (util.now_ms() - last_activity >= idle_ms) then
              if gone2 then
                util.info("subagent parent is gone; exiting")
              else
                util.info("subagent idle timeout; exiting")
              end
              -- Keep the mailbox lock held until this process exits so a
              -- concurrent send_message cannot observe a worker that is
              -- still alive but already committed to exiting.
              break
            end
            util.unlock_file(lock)
          end
        end
      end
      util.sleep(poll_ms)
    end
  end
  pcall(function() agent:shutdown(true) end)
  cleanup_worker_pid()
  if exit_code == 0 and util.shutdown_signal() ~= 0 then
    exit_code = 128 + util.shutdown_signal()
  end
  return exit_code
end

return Manager
