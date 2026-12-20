local proc = require("lib.proc")
local util = require("lib.util")
local prompts = require("lib.prompts")

local M = {}

local function function_schema(name, description, parameters)
  return {
    type = "function",
    ["function"] = {
      name = name,
      description = description,
      parameters = parameters,
    },
  }
end

function M.definitions(agent)
  local defs = {}

  defs[#defs + 1] = function_schema(
    "sh",
    "Run a shell command. Returns stdout/stderr and exit status. "
      .. "A foreground command that times out keeps running in the background (logs under .agent/jobs/) and notifies on completion.",
    {
      type = "object",
      properties = {
        command = { type = "string", description = "Shell command." },
        wait_ms = {
          type = "integer",
          description = "Foreground wait in ms (default 10000); ignored when run_in_background=true.",
        },
        run_in_background = {
          type = "boolean",
          description = "Start in background immediately and return a job id (default false).",
        },
      },
      required = { "command" },
    }
  )

  defs[#defs + 1] = function_schema(
    "handoff",
    "Replace the conversation with the system prompt and the contents of file_path. "
      .. "Write the handoff file first using ordinary tools (for example sh).",
    {
      type = "object",
      properties = {
        file_path = {
          type = "string",
          description = "Handoff file path, relative to the workspace or absolute.",
        },
      },
      required = { "file_path" },
    }
  )

  if agent.read_images then
    defs[#defs + 1] = function_schema(
      "read_image",
      "Load a local image file (PNG, JPEG, GIF or WebP) from the workspace or an absolute path "
        .. "and attach it to the conversation so you can inspect it. "
        .. "The image bytes are not stored in session history; only a placeholder with the file path is saved.",
      {
        type = "object",
        properties = {
          path = {
            type = "string",
            description = "Image file path, relative to workspace or absolute.",
          },
        },
        required = { "path" },
      }
    )
  end

  if agent.enable_subagents then
    defs[#defs + 1] = function_schema(
      "create_subagent",
      "Start an asynchronous subagent with its own context and the sh/handoff/send_message tools. "
        .. "It does not inherit integrations. Returns a subagent_id immediately.",
      {
        type = "object",
        properties = {
          task = { type = "string", description = "Initial task for the subagent." },
          fork = {
            type = "boolean",
            description = "Copy the current conversation context; allowed only when integrations are disabled (default false).",
          },
          cwd = {
            type = "string",
            description = "Subagent working directory, relative to the parent workspace or absolute (default: parent workspace).",
          },
        },
        required = { "task" },
      }
    )
  end

  if agent.enable_subagents or agent.parent_id then
    local desc
    if agent.enable_subagents then
      desc = "Queue a message for an existing subagent and return immediately. "
        .. "Replies arrive later as subagent notifications; a message sent while the subagent is busy "
        .. "is injected after its current tool calls, or handled as the next turn if it is finishing its reply."
    else
      desc = "Queue a message for your parent agent and return immediately. "
        .. "Its reply or follow-up arrives later as a notification."
    end
    defs[#defs + 1] = function_schema(
      "send_message",
      desc,
      {
        type = "object",
        properties = {
          subagent_id = {
            type = "string",
            description = agent.enable_subagents and "Id returned by create_subagent." or "Parent agent id.",
          },
          message = { type = "string", description = "Message text." },
        },
        required = { "subagent_id", "message" },
      }
    )
  end

  if agent.integrations_enabled then
    local desc = "Invoke a tool from a loaded integration.\n"
      .. (agent.integration_tools_description or "No integrations loaded.")
    defs[#defs + 1] = function_schema(
      "integration_tool",
      desc,
      {
        type = "object",
        properties = {
          integration_name = { type = "string", description = "Integration name." },
          tool_name = { type = "string", description = "Tool name." },
          arguments = {
            type = "object",
            description = "Tool-specific arguments object; top-level extra fields are also accepted.",
            additionalProperties = true,
          },
        },
        required = { "integration_name", "tool_name" },
        additionalProperties = true,
      }
    )

    defs[#defs + 1] = function_schema(
      "integration_reload",
      "Load a new integration or restart a loaded one; path resolves relative to the workspace.",
      {
        type = "object",
        properties = {
          path = { type = "string", description = "Path to integration.lua or a directory containing it." },
        },
        required = { "path" },
      }
    )
  end

  return defs
end

local function combined_body(result)
  local out = result.stdout or ""
  local err = result.stderr or ""
  local body = out
  if err ~= "" then
    if body ~= "" and body:sub(-1) ~= "\n" then body = body .. "\n" end
    if out ~= "" then body = body .. "[stderr]\n" .. err else body = err end
  end
  return body
end

local function combine_output(result)
  return util.truncate_tail(combined_body(result), util.output_limit())
end

local function output_meta_lines(result)
  local limit = util.output_limit()
  local raw = combined_body(result)
  local out_info = result.stdout_info or {}
  local err_info = result.stderr_info or {}
  local out_size = tonumber(out_info.size) or #(result.stdout or "")
  local err_size = tonumber(err_info.size) or #(result.stderr or "")
  local out_offset = tonumber(out_info.offset) or 0
  local err_offset = tonumber(err_info.offset) or 0
  local truncated = out_info.truncated == true or err_info.truncated == true or #raw > limit
  if not truncated then return {} end
  local lines = { "output_truncated: true" }
  local function add_stream(label, path, size, offset, info)
    if path and (size > 0 or info.truncated == true) then
      lines[#lines + 1] = label .. "_path: " .. path
      lines[#lines + 1] = string.format("%s_offset: %d", label, size)
      lines[#lines + 1] = string.format("%s_returned_start: %d", label, offset)
    end
  end
  if result.stdout_path then
    add_stream("stdout", result.stdout_path, out_size, out_offset, out_info)
  end
  if result.stderr_path and result.stderr_path ~= result.stdout_path then
    add_stream("stderr", result.stderr_path, err_size, err_offset, err_info)
  end
  return lines
end

local function status_line(result)
  local parts = {}
  if result.timed_out then
    if result.done then
      parts[#parts + 1] = string.format("timed out after %dms; process killed", result.duration_ms or 0)
    else
      parts[#parts + 1] = string.format("still running after %dms; moved to background", result.duration_ms or 0)
    end
  end
  if result.exit_code ~= nil then
    parts[#parts + 1] = "exit " .. tostring(result.exit_code)
  elseif result.signal ~= nil then
    parts[#parts + 1] = "signal " .. tostring(result.signal)
  end
  if #parts == 0 then parts[1] = "finished" end
  return "[" .. table.concat(parts, "; ") .. "]"
end

local function job_info(agent, rec, result, extra)
  local t = {
    string.format("background job %s (pid %s)", rec.id, tostring(rec.job.pid)),
  }
  if extra then t[#t + 1] = extra end
  t[#t + 1] = "stdout: " .. rec.job.stdout_path
  t[#t + 1] = "stderr: " .. rec.job.stderr_path
  if result then
    if result.stdout_info then rec.received_stdout = result.stdout_info.size end
    if result.stderr_info then rec.received_stderr = result.stderr_info.size end
    t[#t + 1] = "status: " .. status_line(result)
    if result.duration_ms then
      t[#t + 1] = "elapsed: " .. util.format_duration(result.duration_ms)
    end
    local body = combine_output(result)
    if body ~= "" then
      t[#t + 1] = "output:"
      t[#t + 1] = body
    end
    local meta = output_meta_lines(result)
    for _, line in ipairs(meta) do t[#t + 1] = line end
  end
  return table.concat(t, "\n")
end

function M.sh(agent, args)
  if type(args) ~= "table" then return "Error: sh arguments must be an object" end
  local command = args.command
  if type(command) ~= "string" then return "Error: sh requires a string 'command' argument" end
  if command:find("\0", 1, true) then return "Error: command contains NUL byte" end
  local run_bg = args.run_in_background == true
  local wait_ms = 10000
  if not run_bg and args.wait_ms ~= nil then
    wait_ms = tonumber(args.wait_ms)
    if not wait_ms or wait_ms < 1 then return "Error: wait_ms must be a positive integer" end
    if wait_ms > 3600000 then wait_ms = 3600000 end
  end

  local id = util.unique_id("job_")
  local script = util.join(util.tmp_dir(), "sh-" .. id .. ".sh")
  local ok, err = util.write_file(script, command)
  if not ok then return "Error: cannot write shell script: " .. tostring(err) end

  local jobs_dir = util.join(util.state_dir(), "jobs")
  util.mkdir_p(jobs_dir)
  local stdout_path = util.join(jobs_dir, id .. ".out")
  local stderr_path = util.join(jobs_dir, id .. ".err")
  local job, jerr = proc.spawn({ "/bin/sh", script }, {
    cwd = agent.workspace,
    new_pgroup = true,
    stdout_path = stdout_path,
    stderr_path = stderr_path,
    keep_files = true,
  })
  if not job then
    os.remove(script)
    os.remove(stdout_path)
    os.remove(stderr_path)
    return "Error: cannot start shell job: " .. tostring(jerr)
  end
  local rec = {
    id = id,
    job = job,
    script = script,
    notified = false,
    started_ms = util.now_ms(),
  }

  if run_bg then
    agent.jobs[id] = rec
    return job_info(agent, rec, nil)
  end

  local result = proc.wait(job, wait_ms, { kill_on_timeout = false, keep_files = true })
  if result.done then
    local meta = output_meta_lines(result)
    os.remove(script)
    if #meta == 0 then
      os.remove(stdout_path)
      os.remove(stderr_path)
    end
    local pieces = {}
    local body = combine_output(result)
    if body ~= "" then pieces[#pieces + 1] = body end
    for _, line in ipairs(meta) do pieces[#pieces + 1] = line end
    pieces[#pieces + 1] = status_line(result)
    return table.concat(pieces, "\n")
  end

  -- The foreground wait expired. Keep the process running as a background job
  -- instead of killing it; the completion notification will be delivered later.
  agent.jobs[id] = rec
  return job_info(agent, rec, result,
    string.format("foreground wait timed out after %dms; moved to background", wait_ms))
end

function M.read_image(agent, args)
  if type(args) ~= "table" then return "Error: read_image arguments must be an object" end
  local raw = args.path
  if type(raw) ~= "string" or raw == "" then
    return "Error: read_image requires a non-empty 'path' string"
  end
  if raw:find("\0", 1, true) then
    return "Error: image path contains NUL byte"
  end
  local path = util.resolve_path(raw, agent.workspace)
  if not util.is_file(path) then
    return "Error: image file not found: " .. tostring(raw)
  end
  local max_bytes = tonumber(util.getenv("AGENT_IMAGE_MAX_BYTES", "10485760"))
  if not max_bytes or max_bytes < 1 then max_bytes = 10485760 end
  max_bytes = math.floor(max_bytes)
  local f, ferr = io.open(path, "rb")
  if not f then return "Error: cannot open image '" .. raw .. "': " .. tostring(ferr) end
  local size = f:seek("end")
  if not size then
    f:close()
    return "Error: cannot determine image size: " .. raw
  end
  if size <= 0 then
    f:close()
    return "Error: image is empty: " .. raw
  end
  if size > max_bytes then
    f:close()
    return string.format("Error: image is too large (%d bytes; max %d): %s", size, max_bytes, raw)
  end
  f:seek("set", 0)
  local data = f:read("*a") or ""
  f:close()
  if #data ~= size then return "Error: cannot read full image: " .. raw end
  local mime = util.image_mime(data)
  if not mime then
    return "Error: unsupported image format (expected PNG, JPEG, GIF or WebP): " .. raw
  end
  local ext = mime == "image/png" and "png"
    or mime == "image/jpeg" and "jpg"
    or mime == "image/gif" and "gif"
    or "webp"
  local snapshot_path = util.join(
    util.state_path("images"),
    util.unique_id("img_") .. "." .. ext
  )
  local wok, werr = util.write_atomic(snapshot_path, data)
  if not wok then
    return "Error: cannot save image snapshot: " .. tostring(werr)
  end
  agent.pending_images = agent.pending_images or {}
  agent.pending_images[#agent.pending_images + 1] = {
    path = snapshot_path,
    source_path = path,
    mime = mime,
    size = size,
  }
  return string.format(
    "Image loaded: %s (%s, %d bytes). Image data is attached to the conversation and is not stored in session.json.",
    path, mime, size)
end

function M.poll_jobs(agent)
  local notifications = {}
  local ids = {}
  for id in pairs(agent.jobs) do ids[#ids + 1] = id end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local rec = agent.jobs[id]
    if rec and not rec.notified then
      local done = proc.check(rec.job)
      if done then
        local result = proc.wait(rec.job, 1, { kill_on_timeout = false, keep_files = true })
        result.previous_stdout_offset = rec.received_stdout
        result.previous_stderr_offset = rec.received_stderr
        rec.notified = true
        rec.result = result
        os.remove(rec.script)
        agent.jobs[id] = nil
        notifications[#notifications + 1] = prompts.job_notification(id, result)
      end
    end
  end
  return notifications
end

function M.has_pending_jobs(agent)
  for _, rec in pairs(agent.jobs) do
    if not rec.wait_skipped then return true end
  end
  return false
end

function M.mark_pending_jobs_skipped(agent)
  for _, rec in pairs(agent.jobs) do
    if not proc.check(rec.job) then rec.wait_skipped = true end
  end
end

function M.running_jobs(agent)
  local n = 0
  for _, rec in pairs(agent.jobs) do
    if not rec.notified and not rec.wait_skipped and not proc.check(rec.job) then n = n + 1 end
  end
  return n
end

function M.cleanup_jobs(agent, kill)
  for id, rec in pairs(agent.jobs) do
    if kill then
      local done = proc.check(rec.job)
      if not done then
        proc.kill(rec.job.pid, 15, rec.job.new_pgroup)
        proc.wait(rec.job, 500, { kill_on_timeout = true, grace_ms = 300, keep_files = true })
      end
      if rec.script then os.remove(rec.script) end
    end
    agent.jobs[id] = nil
  end
end

return M
