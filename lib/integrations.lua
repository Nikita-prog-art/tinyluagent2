local http = require("lib.http")
local json = require("lib.json")
local util = require("lib.util")

local Manager = {}
Manager.__index = Manager

function Manager.new(opts)
  opts = opts or {}
  local self = setmetatable({}, Manager)
  self.workspace = opts.workspace or util.cwd()
  self.state_dir = opts.state_dir or util.state_path("integrations")
  self.on_message = opts.on_message
  self.by_name = {}
  self.by_path = {}
  self.log = opts.log or util.log
  return self
end

local function sorted_names(map)
  local names = {}
  for name in pairs(map) do names[#names + 1] = name end
  table.sort(names)
  return names
end

function Manager:_resolve_file(path)
  local abs = util.abs_path(path, self.workspace)
  if util.file_exists(abs) then return util.resolve_path(abs, self.workspace) end
  local candidates = {
    util.join(abs, "integration.lua"),
    util.join(abs, "init.lua"),
  }
  for _, cand in ipairs(candidates) do
    if util.file_exists(cand) then return util.resolve_path(cand, self.workspace) end
  end
  return nil, "integration not found: " .. tostring(path)
end

function Manager:_make_context(name)
  local state_dir = util.join(self.state_dir, util.sanitize_name(name))
  util.mkdir_p(state_dir)
  local ctx = {
    name = name,
    workspace = self.workspace,
    state_dir = state_dir,
    json = json,
    http = http,
    sleep = util.sleep,
    now_ms = util.now_ms,
    wall_time = os.time,
    random_int = util.random_int,
  }
  ctx.env = function(k, default) return util.getenv(k, default) end
  ctx.log = function(fmt, ...)
    util.info("[integration %s] " .. fmt, name, ...)
  end
  ctx.debug = function(fmt, ...)
    util.debug("[integration %s] " .. fmt, name, ...)
  end
  ctx.warn = function(fmt, ...)
    util.warn("[integration %s] " .. fmt, name, ...)
  end
  ctx.state_path = function(...)
    local parts = { ctx.state_dir }
    for i = 1, select("#", ...) do parts[#parts + 1] = select(i, ...) end
    return table.concat(parts, "/")
  end
  ctx.read_json = function(path)
    return util.read_json_file(path)
  end
  ctx.write_json = function(path, value, pretty)
    return util.write_json_file(path, value, pretty)
  end
  ctx.file_exists = util.file_exists
  ctx.read_file = util.read_file
  ctx.emit = function(msg)
    if type(msg) ~= "table" then return end
    if msg.source == nil then msg.source = name end
    if self.on_message then self.on_message(msg) end
  end
  return ctx
end

local function validate_tools(mod, name)
  if mod.tools ~= nil and type(mod.tools) ~= "table" then
    return nil, "integration '" .. name .. "' tools must be a table"
  end
  local tools = {}
  for tname, tool in pairs(mod.tools or {}) do
    if type(tname) ~= "string" or tname == "" then
      return nil, "integration '" .. name .. "' has an invalid tool name"
    end
    if type(tool) ~= "table" then
      return nil, "integration '" .. name .. "' tool '" .. tname .. "' must be a table"
    end
    if type(tool.run) ~= "function" then
      return nil, "integration '" .. name .. "' tool '" .. tname .. "' has no run function"
    end
    local params = tool.parameters
    if params == nil then
      params = { type = "object", properties = {} }
    elseif type(params) ~= "table" then
      return nil, "integration '" .. name .. "' tool '" .. tname .. "' parameters must be a table"
    end
    if params.type ~= nil and type(params.type) ~= "string" then
      return nil, "integration '" .. name .. "' tool '" .. tname .. "' parameters.type must be a string"
    end
    if params.properties ~= nil and type(params.properties) ~= "table" then
      return nil, "integration '" .. name .. "' tool '" .. tname .. "' parameters.properties must be a table"
    end
    if params.required ~= nil then
      if type(params.required) ~= "table" then
        return nil, "integration '" .. name .. "' tool '" .. tname .. "' parameters.required must be an array"
      end
      for _, req in ipairs(params.required) do
        if type(req) ~= "string" then
          return nil, "integration '" .. name .. "' tool '" .. tname .. "' parameters.required must contain strings"
        end
      end
    end
    tools[tname] = {
      name = tname,
      description = type(tool.description) == "string" and tool.description or "",
      parameters = params,
      run = tool.run,
    }
  end
  return tools
end

local function validate_commands(mod, name)
  if mod.commands ~= nil and type(mod.commands) ~= "table" then
    return nil, "integration '" .. name .. "' commands must be a table"
  end
  local commands = {}
  for cname, cmd in pairs(mod.commands or {}) do
    if type(cname) ~= "string" or cname == "" then
      return nil, "integration '" .. name .. "' has an invalid command name"
    end
    if type(cmd) ~= "table" or type(cmd.run) ~= "function" then
      return nil, "integration '" .. name .. "' command '" .. cname .. "' has no run function"
    end
    commands[cname] = {
      name = cname,
      description = type(cmd.description) == "string" and cmd.description or "",
      run = cmd.run,
    }
  end
  return commands
end

function Manager:_compile_module(path)
  local file, ferr = self:_resolve_file(path)
  if not file then return nil, ferr end
  local chunk, cerr = loadfile(file)
  if not chunk then
    return nil, "cannot load integration " .. file .. ": " .. tostring(cerr)
  end
  return { file = file, path = file, chunk = chunk }
end

function Manager:_instantiate_module(compiled)
  local ok, mod = pcall(compiled.chunk)
  if not ok then
    return nil, "integration error in " .. compiled.file .. ": " .. tostring(mod)
  end
  if type(mod) ~= "table" then
    return nil, "integration " .. compiled.file .. " must return a table"
  end
  if type(mod.name) ~= "string" or mod.name == "" then
    return nil, "integration " .. compiled.file .. " has no name"
  end
  local name = mod.name
  local tools, terr = validate_tools(mod, name)
  if not tools then return nil, terr end
  local commands, cerr2 = validate_commands(mod, name)
  if not commands then return nil, cerr2 end
  for _, hook in ipairs({ "init", "stop", "poll" }) do
    if mod[hook] ~= nil and type(mod[hook]) ~= "function" then
      return nil, "integration '" .. name .. "' " .. hook .. " must be a function"
    end
  end
  return {
    name = name,
    description = type(mod.description) == "string" and mod.description or "",
    file = compiled.file,
    path = compiled.file,
    module = mod,
    tools = tools,
    commands = commands,
  }, nil
end

function Manager:_load_module(path)
  local compiled, err = self:_compile_module(path)
  if not compiled then return nil, err end
  return self:_instantiate_module(compiled)
end

function Manager:_stop_entry(entry)
  if not entry then return end
  if entry.module.stop then
    local ok, err = pcall(entry.module.stop, entry.ctx)
    if not ok then
      util.warn("integration '%s' stop failed: %s", entry.name, tostring(err))
    end
  end
end

function Manager:load_path(path)
  -- Compile first, but stop an already-loaded module at the same path before
  -- executing the new chunk so top-level resource setup cannot collide with old state.
  local compiled, err = self:_compile_module(path)
  if not compiled then return nil, err end
  local old_at_path = self.by_path[compiled.path]
  if old_at_path then
    self:_stop_entry(old_at_path)
    self.by_name[old_at_path.name] = nil
    self.by_path[old_at_path.path] = nil
  end
  local entry, ierr = self:_instantiate_module(compiled)
  if not entry then return nil, ierr end

  -- Stop and detach the old integration before the new module's init runs,
  -- so old stop handlers cannot overwrite state written by the new init.
  local old = self.by_name[entry.name] or self.by_path[entry.path]
  if old then
    self:_stop_entry(old)
    self.by_name[old.name] = nil
    self.by_path[old.path] = nil
  end
  entry.ctx = self:_make_context(entry.name)
  if entry.module.init then
    local results = { pcall(entry.module.init, entry.ctx) }
    if not results[1] then
      return nil, "integration '" .. entry.name .. "' init failed: " .. tostring(results[2])
    end
    local r1, r2 = results[2], results[3]
    if r1 == false or (r1 == nil and r2 ~= nil) then
      local msg = r2 ~= nil and tostring(r2) or "init returned false"
      pcall(function()
        if entry.module.stop then entry.module.stop(entry.ctx) end
      end)
      return nil, "integration '" .. entry.name .. "' init failed: " .. msg
    end
  end
  self.by_name[entry.name] = entry
  self.by_path[entry.path] = entry
  util.info("loaded integration '%s' from %s", entry.name, entry.path)
  return entry
end

function Manager:reload(path)
  return self:load_path(path)
end

function Manager:stop_all()
  for _, name in ipairs(sorted_names(self.by_name)) do
    local entry = self.by_name[name]
    self:_stop_entry(entry)
  end
  self.by_name = {}
  self.by_path = {}
end

function Manager:call_tool(integration_name, tool_name, args)
  local entry = self.by_name[integration_name]
  if not entry then
    return nil, "unknown integration '" .. tostring(integration_name) .. "'"
  end
  local tool = entry.tools[tool_name]
  if not tool then
    return nil, "unknown tool '" .. tostring(tool_name) .. "' for integration '" .. tostring(integration_name) .. "'"
  end
  args = args or {}
  if type(args) ~= "table" then return nil, "tool arguments must be a table" end
  local ok, result, rerr = pcall(tool.run, args, entry.ctx)
  if not ok then
    return nil, "integration tool '" .. tostring(integration_name) .. "." .. tostring(tool_name) .. "' failed: " .. tostring(result)
  end
  if result == nil then
    return nil, rerr or ("integration tool '" .. tostring(integration_name) .. "." .. tostring(tool_name) .. "' returned nil")
  end
  if result == false and rerr ~= nil then
    return nil, "integration tool '" .. tostring(integration_name) .. "." .. tostring(tool_name) .. "' failed: " .. tostring(rerr)
  end
  return result, rerr
end

function Manager:handle_command(cmd, arg)
  for _, name in ipairs(sorted_names(self.by_name)) do
    local entry = self.by_name[name]
    local command = entry.commands[cmd]
    if command then
      local ok, result = pcall(command.run, arg or "", entry.ctx)
      if not ok then
        return true, "Error: " .. tostring(result)
      end
      return true, result
    end
  end
  return false, nil
end

function Manager:poll()
  local now = util.now_ms()
  for _, name in ipairs(sorted_names(self.by_name)) do
    local entry = self.by_name[name]
    if entry.module.poll then
      local ok, err = pcall(entry.module.poll, entry.ctx)
      if not ok then
        if not entry._last_poll_err or now - entry._last_poll_err > 5000 then
          entry._last_poll_err = now
          util.warn("integration '%s' poll failed: %s", name, tostring(err))
        end
      end
    end
  end
end

local function param_names(tool)
  local params = tool.parameters or {}
  local props = params.properties or {}
  local required = {}
  for _, r in ipairs(params.required or {}) do required[r] = true end
  local names = {}
  for pname in pairs(props) do names[#names + 1] = pname end
  table.sort(names)
  local out = {}
  for _, pname in ipairs(names) do
    out[#out + 1] = pname .. (required[pname] and "" or "?")
  end
  return table.concat(out, ", ")
end

function Manager:describe()
  local lines = {}
  local any = false
  for _, name in ipairs(sorted_names(self.by_name)) do
    local entry = self.by_name[name]
    local tool_names = sorted_names(entry.tools)
    for _, tname in ipairs(tool_names) do
      any = true
      local tool = entry.tools[tname]
      local desc = (tool.description or ""):gsub("%s+", " ")
      lines[#lines + 1] = string.format(
        "- %s: %s(%s)%s",
        name, tname, param_names(tool), desc ~= "" and (" - " .. desc) or ""
      )
    end
  end
  if not any then
    local names = sorted_names(self.by_name)
    if #names == 0 then return "No integrations are currently loaded." end
    return "Loaded integrations (no tools): " .. table.concat(names, ", ")
  end
  return "Loaded integrations and tools:\n" .. table.concat(lines, "\n")
end

function Manager:commands_help()
  local lines = {}
  for _, name in ipairs(sorted_names(self.by_name)) do
    local entry = self.by_name[name]
    for _, cname in ipairs(sorted_names(entry.commands)) do
      local cmd = entry.commands[cname]
      local desc = (cmd.description or ""):gsub("%s+", " ")
      lines[#lines + 1] = string.format("  /%s - %s", cname, desc)
    end
  end
  return table.concat(lines, "\n")
end

function Manager:get(name)
  return self.by_name[name]
end

function Manager:names()
  return sorted_names(self.by_name)
end

return Manager
