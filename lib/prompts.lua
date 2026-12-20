local util = require("lib.util")

local M = {}

local function lines(t)
  return table.concat(t, "\n")
end

function M.main(opts)
  opts = opts or {}
  return lines({
    "You are an agent.",
    "Working directory: " .. (opts.workspace or "."),
  })
end

function M.subagent(workspace, parent_id, parent_workspace)
  local t = {
    "You are a subagent.",
    "Working directory: " .. (workspace or "."),
  }
  if parent_id and parent_id ~= "" then
    t[#t + 1] = "Parent agent id: " .. tostring(parent_id)
  end
  if parent_workspace == nil or parent_workspace == workspace then
    t[#t + 1] = "Share the workspace with the parent agent; do not make destructive changes unless the task requires them."
  else
    t[#t + 1] = "You share the filesystem with the parent agent; do not make destructive changes unless the task requires them."
  end
  t[#t + 1] = "Finish with a concise final answer for the parent agent."
  return lines(t)
end

function M.telegram_message(msg)
  local t = {
    "[Telegram message]",
    "chat_id: " .. tostring(msg.chat_id or ""),
    "chat_type: " .. tostring(msg.chat_type or "unknown"),
  }
  if msg.username and msg.username ~= "" then
    t[#t + 1] = "username: @" .. tostring(msg.username)
  end
  if msg.first_name and msg.first_name ~= "" then
    t[#t + 1] = "from: " .. tostring(msg.first_name)
  end
  if msg.message_id then
    t[#t + 1] = "message_id: " .. tostring(msg.message_id)
  end
  t[#t + 1] = "text:"
  t[#t + 1] = tostring(msg.text or "")
  return lines(t)
end

function M.subagent_notification(n, subagent_id)
  local status = n.ok and "completed" or "failed"
  local limit = util.output_limit()
  local t = {
    string.format("[Subagent %s notification: %s]", subagent_id, status),
  }
  if n.ok then
    t[#t + 1] = "response:"
    t[#t + 1] = util.truncate_tail(tostring(n.content or ""), limit)
  else
    t[#t + 1] = "error:"
    t[#t + 1] = util.truncate_tail(tostring(n.error or "unknown error"), limit)
  end
  return lines(t)
end

function M.subagent_message_notification(n)
  local limit = util.output_limit()
  return lines({
    string.format("[Message from subagent %s]", tostring(n.from or n.subagent_id or "unknown")),
    "text:",
    util.truncate_tail(tostring(n.text or ""), limit),
  })
end

function M.job_notification(job_id, result)
  local t = {
    string.format("[Background job %s finished]", job_id),
  }
  if result.exit_code ~= nil then
    t[#t + 1] = "exit_code: " .. tostring(result.exit_code)
  elseif result.signal ~= nil then
    t[#t + 1] = "signal: " .. tostring(result.signal)
  end
  local limit = util.output_limit()
  local output = result.stdout or ""
  if result.stderr and result.stderr ~= "" then
    if output ~= "" and output:sub(-1) ~= "\n" then output = output .. "\n" end
    output = output .. result.stderr
  end
  local out_info = result.stdout_info or {}
  local err_info = result.stderr_info or {}
  local out_size = tonumber(out_info.size) or #(result.stdout or "")
  local err_size = tonumber(err_info.size) or #(result.stderr or "")
  local out_offset = tonumber(out_info.offset) or 0
  local err_offset = tonumber(err_info.offset) or 0
  local truncated = out_info.truncated == true or err_info.truncated == true or #output > limit
  if output ~= "" then
    t[#t + 1] = "output:"
    t[#t + 1] = util.truncate_tail(output, limit)
  else
    t[#t + 1] = "output: (empty)"
  end
  if result.previous_stdout_offset ~= nil then
    t[#t + 1] = string.format("stdout_new_data_offset: %d", tonumber(result.previous_stdout_offset) or 0)
  end
  if result.previous_stderr_offset ~= nil then
    t[#t + 1] = string.format("stderr_new_data_offset: %d", tonumber(result.previous_stderr_offset) or 0)
  end
  if truncated then
    t[#t + 1] = "output_truncated: true"
    if result.stdout_path and (out_size > 0 or out_info.truncated == true) then
      t[#t + 1] = "stdout_path: " .. tostring(result.stdout_path)
      t[#t + 1] = string.format("stdout_offset: %d", out_size)
      t[#t + 1] = string.format("stdout_returned_start: %d", out_offset)
    end
    if result.stderr_path and result.stderr_path ~= result.stdout_path
      and (err_size > 0 or err_info.truncated == true) then
      t[#t + 1] = "stderr_path: " .. tostring(result.stderr_path)
      t[#t + 1] = string.format("stderr_offset: %d", err_size)
      t[#t + 1] = string.format("stderr_returned_start: %d", err_offset)
    end
  end
  return lines(t)
end

return M
