local context = require("lib.context")
local json = require("lib.json")
local llm = require("lib.llm")
local prompts = require("lib.prompts")
local tools = require("lib.tools")
local util = require("lib.util")

local Agent = {}
Agent.__index = Agent

local HANDOFF_NOTIFY_TOKENS = 256000

function Agent:_build_system_prompt()
  if self.system_prompt_base == nil then return nil end
  return context.build_system_prompt(self.system_prompt_base, self.workspace, self.main_load_files)
end

function Agent.new(opts)
  opts = opts or {}
  local self = setmetatable({}, Agent)
  self.workspace = opts.workspace or util.cwd()
  self.config = opts.config or {}
  self.llm_config = opts.llm_config or llm.defaults()
  self.max_iterations = tonumber(opts.max_iterations or util.getenv("AGENT_MAX_ITERATIONS", "100")) or 100
  self.enable_subagents = opts.enable_subagents == true
  self.read_images = opts.read_images == true
  self.integrations_enabled = opts.integrations_enabled == true
  self.integrations = opts.integrations
  -- Snapshot integration tool descriptions at startup so the request prefix
  -- (system prompt + tool definitions) stays stable for prompt caching.
  -- Later reloads report the updated list through integration_reload results.
  self.integration_tools_description = (self.integrations and self.integrations:describe())
    or "No integrations loaded."
  self.subagents = opts.subagents
  self.parent_id = opts.parent_id
  self.parent_notify_dir = opts.parent_notify_dir
  self.subagent_id = opts.subagent_id
  self.parent_out_seq = nil
  self.session_id = opts.session_id or util.unique_id("sess_")
  self.jobs = {}
  self.pending_images = {}
  self.images = {}
  self.handoff_pending = nil
  self.handoff_notify_tokens = tonumber(opts.handoff_notify_tokens) or HANDOFF_NOTIFY_TOKENS
  self.handoff_notified = opts.handoff_notified == true
  self.messages = opts.messages or {}
  self.system_prompt_base = opts.system_prompt
  self.main_load_files = opts.main_load_files or {}
  if opts.system_prompt then
    local prompt, lerr = self:_build_system_prompt()
    if not prompt then
      util.warn("cannot load context files: %s", tostring(lerr))
      prompt = opts.system_prompt
    end
    if #self.messages > 0 and self.messages[1].role == "system" then
      self.messages[1] = { role = "system", content = prompt }
    else
      table.insert(self.messages, 1, { role = "system", content = prompt })
    end
  end
  return self
end

function Agent:_history_changed()
  if self.on_history_change then
    local ok, err = pcall(self.on_history_change)
    if not ok then
      util.warn("history change callback failed: %s", tostring(err))
    end
  end
end

function Agent:clear_images()
  self.images = {}
  self.pending_images = {}
end

function Agent:add_user(content)
  self.messages[#self.messages + 1] = { role = "user", content = util.sanitize_utf8(tostring(content)) }
  self:_history_changed()
end

function Agent:tool_definitions()
  return tools.definitions(self)
end

local function stringify_result(result)
  if result == nil then return "ok" end
  local t = type(result)
  if t == "string" then return result end
  if t == "table" then
    local ok, encoded = pcall(json.encode, result)
    if ok then return encoded end
    return tostring(result)
  end
  return tostring(result)
end

local function merge_integration_args(args)
  local tool_args = {}
  local raw = args.arguments
  if type(raw) == "string" then
    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= "table" or decoded == json.null then
      return nil, "arguments string must contain a JSON object"
    end
    raw = decoded
  end
  if raw ~= nil and raw ~= json.null then
    if type(raw) ~= "table" or json.is_array(raw) then
      return nil, "arguments must be an object"
    end
    for k, v in pairs(raw) do tool_args[k] = v end
  end
  for k, v in pairs(args) do
    if k ~= "integration_name" and k ~= "tool_name" and k ~= "arguments" then
      tool_args[k] = v
    end
  end
  return tool_args
end

local function fork_history(messages)
  -- Copy the completed conversation before the in-flight assistant tool call.
  -- The current tool call (and any tool results already appended for it) is
  -- not part of the parent state the fork should inherit.
  local last_assistant_tool
  for i, m in ipairs(messages) do
    if m.role == "assistant" and type(m.tool_calls) == "table" and #m.tool_calls > 0 then
      last_assistant_tool = i
    end
  end
  local limit = #messages
  if last_assistant_tool then limit = last_assistant_tool - 1 end
  local out = {}
  for i = 1, limit do
    local m = messages[i]
    if m.role ~= "system" then
      local ok_copy, copy = pcall(function()
        return json.decode(json.encode(m))
      end)
      if ok_copy and type(copy) == "table" then out[#out + 1] = copy end
    end
  end
  return json.array(out)
end

function Agent:_send_to_parent(message)
  local dir = self.parent_notify_dir
  if not dir then return nil, "parent mailbox is not configured" end
  if not self.parent_out_seq then
    local data = util.read_file(util.join(dir, "next_seq"))
    local n = tonumber(data)
    self.parent_out_seq = (n and n > 0) and n or 1
  end
  local seq = self.parent_out_seq
  while util.file_exists(util.join(dir, string.format("%06d.json", seq))) do
    seq = seq + 1
  end
  local ok, err = util.write_json_file(util.join(dir, string.format("%06d.json", seq)), {
    seq = seq,
    from = self.subagent_id or self.session_id,
    text = message,
    sent_ms = util.now_ms(),
  })
  if not ok then return nil, err end
  self.parent_out_seq = seq + 1
  util.write_file(util.join(dir, "next_seq"), tostring(seq + 1))
  return seq
end

function Agent:execute_tool(name, args)
  args = args or {}
  if name == "sh" then
    return tools.sh(self, args)
  elseif name == "read_image" then
    if not self.read_images then
      return "Error: read_image is not enabled; start the agent with --read-images"
    end
    return tools.read_image(self, args)
  elseif name == "handoff" then
    local file_path = args.file_path
    if type(file_path) ~= "string" or file_path == "" then
      return "Error: handoff requires a non-empty 'file_path' string"
    end
    self.handoff_pending = file_path
    return "Handoff scheduled; the conversation will be replaced with the file contents after the current tool batch."
  elseif name == "create_subagent" then
    if not self.enable_subagents or not self.subagents then
      return "Error: subagents are not enabled"
    end
    local fork = args.fork == true
    if fork and (self.integrations_enabled or self.integrations ~= nil) then
      return "Error: create_subagent with fork=true is not supported when integrations are enabled; disable integrations or use fork=false"
    end
    local task = args.task or args.prompt
    if type(task) ~= "string" or task == "" then
      return "Error: create_subagent requires a non-empty 'task' string"
    end
    local cwd = args.cwd
    if cwd ~= nil and cwd ~= "" then
      if type(cwd) ~= "string" then
        return "Error: create_subagent cwd must be a string"
      end
      cwd = util.resolve_path(cwd, self.workspace)
      if not util.is_dir(cwd) then
        return "Error: create_subagent cwd is not a directory: " .. tostring(args.cwd)
      end
    else
      cwd = nil
    end
    local id, err = self.subagents:create(
      task,
      fork,
      fork and fork_history(self.messages) or nil,
      { cwd = cwd }
    )
    if not id then return "Error: " .. tostring(err) end
    return string.format(
      "Started subagent %s in the background%s. It will notify you when its initial task finishes; use send_message(subagent_id=\"%s\", message=\"...\") to send follow-ups.",
      id, fork and " with a copy of the current conversation context" or "", id
    )
  elseif name == "send_message" then
    local sid = args.subagent_id
    local message = args.message
    if type(message) ~= "string" or message == "" then return "Error: send_message requires a non-empty message" end
    if self.enable_subagents and self.subagents then
      if type(sid) ~= "string" or sid == "" then return "Error: send_message requires subagent_id" end
      local seq, err = self.subagents:send_message(sid, message)
      if not seq then return "Error: " .. tostring(err) end
      return string.format(
        "Queued message #%d for subagent %s. Its reply will arrive asynchronously as a notification; continue with other work.",
        seq, sid
      )
    elseif self.parent_id then
      if type(sid) ~= "string" or sid == "" then
        return "Error: send_message requires the parent agent id (" .. tostring(self.parent_id) .. ")"
      end
      if sid ~= self.parent_id then
        return "Error: subagents can only send messages to their parent agent (" .. tostring(self.parent_id) .. ")"
      end
      local seq, err = self:_send_to_parent(message)
      if not seq then return "Error: " .. tostring(err) end
      return string.format(
        "Queued message #%d for parent agent %s. It will be delivered asynchronously as a notification.",
        seq, sid
      )
    else
      return "Error: subagents are not enabled"
    end
  elseif name == "integration_tool" then
    if not self.integrations_enabled or not self.integrations then
      return "Error: integrations are not enabled"
    end
    local iname = args.integration_name
    local tname = args.tool_name
    if type(iname) ~= "string" or iname == "" then return "Error: integration_name is required" end
    if type(tname) ~= "string" or tname == "" then return "Error: tool_name is required" end
    local tool_args, aerr = merge_integration_args(args)
    if not tool_args then return "Error: " .. tostring(aerr) end
    local result, err = self.integrations:call_tool(iname, tname, tool_args)
    if result == nil then return "Error: " .. tostring(err) end
    return stringify_result(result)
  elseif name == "integration_reload" then
    if not self.integrations_enabled or not self.integrations then
      return "Error: integrations are not enabled"
    end
    local path = args.path
    if type(path) ~= "string" or path == "" then return "Error: path is required" end
    local entry, err = self.integrations:reload(path)
    if not entry then return "Error: " .. tostring(err) end
    return string.format(
      "Integration '%s' is loaded. %s",
      entry.name, self.integrations:describe()
    )
  end
  return "Error: unknown tool '" .. tostring(name) .. "'"
end

function Agent:absorb_notifications()
  local count = 0
  local jnotifs = tools.poll_jobs(self)
  for _, text in ipairs(jnotifs) do
    self.messages[#self.messages + 1] = { role = "user", content = text }
    count = count + 1
  end
  local ack = {}
  if self.subagents then
    local sno, sack = self.subagents:collect_notifications()
    ack = sack or {}
    for _, n in ipairs(sno or {}) do
      local content
      if n.kind == "message" then
        content = prompts.subagent_message_notification(n)
      else
        content = prompts.subagent_notification(n, n.subagent_id)
      end
      self.messages[#self.messages + 1] = { role = "user", content = content }
      count = count + 1
    end
  end
  if count > 0 then self:_history_changed() end
  local can_ack = true
  if count > 0 and self.on_notifications_pending then
    local ok, err = self.on_notifications_pending()
    if ok == false then
      can_ack = false
      util.warn("cannot persist session before acknowledging notifications: %s", tostring(err))
    end
  end
  if can_ack and self.subagents and #ack > 0 then
    self.subagents:ack_notifications(ack)
  end
  return count
end

function Agent:_maybe_notify_handoff(usage)
  local threshold = self.handoff_notify_tokens
  if not threshold or threshold <= 0 then return false end
  local total = usage and tonumber(usage.total_tokens)
  if not total then return false end
  if total < threshold then
    self.handoff_notified = false
    return false
  end
  if self.handoff_notified then return false end
  self.handoff_notified = true
  self.messages[#self.messages + 1] = {
    role = "user",
    content = string.format(
      "[Context usage reached %d total tokens (threshold %d). It is time to start preparing for handoff.]",
      math.floor(total), threshold),
  }
  self:_history_changed()
  util.info("handoff notification at %d total tokens", math.floor(total))
  return true
end

function Agent:handoff(file_path)
  if type(file_path) ~= "string" or file_path == "" then
    return nil, "handoff requires a non-empty file_path"
  end
  local path = util.resolve_path(file_path, self.workspace)
  local data, err = util.read_file(path)
  if not data then
    return nil, "cannot read handoff file " .. tostring(file_path) .. ": " .. tostring(err)
  end
  data = util.sanitize_utf8(data)
  if data == "" then
    return nil, "handoff file is empty: " .. tostring(file_path)
  end
  if self.on_before_handoff then
    local ok, aerr = self.on_before_handoff(file_path)
    if not ok then
      return nil, "cannot archive previous session before handoff: " .. tostring(aerr)
    end
  end
  local system = self.messages[1] and self.messages[1].role == "system"
    and self.messages[1]
    or { role = "system", content = "" }
  if self.system_prompt_base ~= nil then
    local prompt, lerr = self:_build_system_prompt()
    if prompt then
      system = { role = "system", content = prompt }
    else
      util.warn("cannot reload context files during handoff: %s", tostring(lerr))
    end
  end
  self.messages = {
    system,
    { role = "user", content = data },
  }
  self:clear_images()
  self.handoff_pending = nil
  self.handoff_notified = false
  if self.on_after_handoff then
    local ok, serr = self.on_after_handoff()
    if not ok then
      util.warn("cannot save session after handoff: %s", tostring(serr))
    end
  end
  util.info("handoff loaded from %s (%d bytes)", path, #data)
  return true
end

function Agent:run_until_final(opts)
  opts = opts or {}
  local max_iter = tonumber(opts.max_iterations) or self.max_iterations
  local llm_calls = 0
  local extra_used = false
  local allow_extra = false
  while true do
    if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
    if llm_calls >= max_iter then
      if not allow_extra or extra_used then break end
      extra_used = true
      allow_extra = false
    end
    llm_calls = llm_calls + 1
    local iter = llm_calls
    local handoff_applied = false
    local final_content = nil
    local waited = false
    self:absorb_notifications()
    local tools_defs = self:tool_definitions()
    local llm_opts = {}
    for k, v in pairs(opts) do llm_opts[k] = v end
    llm_opts.images = self.images
    local resp, err = llm.chat(self.llm_config, self.messages, tools_defs, llm_opts)
    if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
    if not resp then return nil, err end
    local msg = resp.message
    self.messages[#self.messages + 1] = msg
    self:_history_changed()
    if opts.on_llm_response then opts.on_llm_response(resp) end
    util.debug("LLM response iteration %d: %d tool call(s), %d bytes", iter,
      msg.tool_calls and #msg.tool_calls or 0, #(msg.content or ""))

    if msg.tool_calls and #msg.tool_calls > 0 then
      for _, tc in ipairs(msg.tool_calls) do
        local fn = tc["function"]
        local raw_args = fn.arguments
        local args = {}
        local parse_error
        if raw_args and raw_args ~= "" then
          local ok, decoded = pcall(json.decode, raw_args)
          if not ok then
            parse_error = "invalid JSON arguments: " .. tostring(decoded)
          elseif type(decoded) ~= "table" or decoded == json.null or json.is_array(decoded) then
            parse_error = "arguments must be a JSON object"
          else
            args = decoded
          end
        end
        local result
        if parse_error then
          result = "Error: " .. parse_error
        else
          local ok, value = pcall(self.execute_tool, self, fn.name, args)
          if ok then
            result = value
            if result == nil then result = "ok" end
          else
            result = "Error: tool '" .. tostring(fn.name) .. "' raised: " .. tostring(value)
          end
        end
        if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
        self.messages[#self.messages + 1] = {
          role = "tool",
          tool_call_id = tc.id,
          content = util.sanitize_utf8(tostring(result)),
        }
        self:_history_changed()
      end
      if self.pending_images and #self.pending_images > 0 then
        local images = self.pending_images
        self.pending_images = {}
        for _, image in ipairs(images) do
          self.images[image.id] = {
            path = image.path,
            mime = image.mime,
            data_url = image.data_url,
          }
          self.messages[#self.messages + 1] = {
            role = "user",
            content = string.format("[Image loaded: %s]", tostring(image.path)),
            image_path = image.path,
            image_id = image.id,
          }
          self:_history_changed()
        end
      end
      if self.handoff_pending then
        local hpath = self.handoff_pending
        self.handoff_pending = nil
        local ok, herr = self:handoff(hpath)
        if ok then
          handoff_applied = true
        else
          util.warn("handoff failed: %s", tostring(herr))
          self.messages[#self.messages + 1] = {
            role = "user",
            content = "[Handoff failed: " .. tostring(herr) .. "]",
          }
          self:_history_changed()
        end
      end
      if opts.after_tool_calls then
        local extra = opts.after_tool_calls()
        if type(extra) == "table" then
          for _, text in ipairs(extra) do
            if text ~= nil then
              self.messages[#self.messages + 1] = {
                role = "user",
                content = util.sanitize_utf8(tostring(text)),
              }
              self:_history_changed()
            end
          end
        end
      end
    else
      local content = msg.content or ""
      if opts.wait_jobs and tools.has_pending_jobs(self) then
        waited = true
        local timeout = tonumber(self.config.background_wait_ms) or 60000
        local deadline = util.now_ms() + timeout
        util.info("waiting for background jobs before finalizing")
        while tools.running_jobs(self) > 0 and util.now_ms() < deadline
          and util.shutdown_signal() == 0 do
          util.sleep(20)
        end
        if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
        if tools.running_jobs(self) > 0 then
          self.messages[#self.messages + 1] = {
            role = "user",
            content = string.format("[Background jobs are still running after %dms; not waiting further.]", timeout),
          }
          self:_history_changed()
          tools.mark_pending_jobs_skipped(self)
        end
        self:absorb_notifications()
      elseif opts.wait_subagents and self.enable_subagents and self.subagents
        and self.subagents:has_pending() then
        waited = true
        util.info("waiting for subagents before finalizing")
        local ok, werr = self.subagents:wait_for_all(tonumber(self.config.subagent_wait_ms) or 600000)
        if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
        if not ok then
          self.messages[#self.messages + 1] = {
            role = "user",
            content = "[Waiting for subagents failed: " .. tostring(werr) .. "]",
          }
          self:_history_changed()
          self.subagents:mark_pending_skipped()
        end
        self:absorb_notifications()
      end
      if not waited then final_content = content end
    end

    if (handoff_applied or waited) and llm_calls >= max_iter then
      allow_extra = true
    end

    local notified = false
    if not handoff_applied then
      if final_content ~= nil and iter >= max_iter then
        notified = false
      else
        notified = self:_maybe_notify_handoff(resp.usage)
      end
    end
    if final_content ~= nil then
      if not notified then
        return final_content, {
          iterations = llm_calls,
          usage = resp.usage,
          model = resp.model,
          streamed = resp.streamed == true,
        }
      end
      if not resp.streamed and opts.on_final_content then
        opts.on_final_content(final_content, resp)
      end
    end
  end
  return nil, string.format("agent exceeded max iterations (%d)", max_iter)
end

function Agent:run_turn(content, opts)
  if content ~= nil then self:add_user(content) end
  return self:run_until_final(opts)
end

function Agent:shutdown(kill_jobs)
  tools.cleanup_jobs(self, kill_jobs ~= false)
  if self.subagents then self.subagents:shutdown() end
end

return Agent
