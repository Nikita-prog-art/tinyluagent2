-- Human-readable Markdown transcript for an agent's current messages.

local util = require("lib.util")

local M = {}

local function add_content(lines, title, content)
  lines[#lines + 1] = ""
  lines[#lines + 1] = title
  lines[#lines + 1] = tostring(content)
end

function M.render(messages, meta)
  meta = meta or {}
  local lines = { "# Agent transcript" }
  if meta.kind then
    local agent = tostring(meta.kind)
    if meta.id and meta.id ~= "" then agent = agent .. " " .. tostring(meta.id) end
    lines[#lines + 1] = "agent: " .. agent
  end
  if meta.session_id then lines[#lines + 1] = "session_id: " .. tostring(meta.session_id) end
  if meta.parent_id then lines[#lines + 1] = "parent_id: " .. tostring(meta.parent_id) end
  if meta.workspace then lines[#lines + 1] = "workspace: " .. tostring(meta.workspace) end

  for index, message in ipairs(messages or {}) do
    if type(message) == "table" then
      local role = tostring(message.role or "unknown")
      lines[#lines + 1] = ""
      if role == "tool" then
        local suffix = message.tool_call_id and (" (" .. tostring(message.tool_call_id) .. ")") or ""
        lines[#lines + 1] = string.format("## message %d: tool%s", index, suffix)
      else
        lines[#lines + 1] = string.format("## message %d: %s", index, role)
      end

      if type(message.reasoning_content) == "string" and message.reasoning_content ~= "" then
        add_content(lines, "### reasoning", message.reasoning_content)
      end

      if type(message.content) == "string" and message.content ~= "" then
        if role == "assistant" or role == "tool" then
          add_content(lines, "### content", message.content)
        else
          lines[#lines + 1] = ""
          lines[#lines + 1] = message.content
        end
      elseif role == "tool" then
        add_content(lines, "### content", "(empty)")
      end

      if type(message.tool_calls) == "table" and #message.tool_calls > 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "### tool_calls"
        for _, call in ipairs(message.tool_calls) do
          local fn = type(call["function"]) == "table" and call["function"] or {}
          lines[#lines + 1] = "- id: " .. tostring(call.id or "")
          lines[#lines + 1] = "  name: " .. tostring(fn.name or "")
          lines[#lines + 1] = "  arguments: " .. tostring(fn.arguments or "")
        end
      end
    end
  end
  lines[#lines + 1] = ""
  return table.concat(lines, "\n")
end

function M.write(path, messages, meta)
  return util.write_atomic(path, M.render(messages, meta))
end

return M
