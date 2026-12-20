local ffi = require("lib.cdefs")
local C = ffi.C
local bit = require("bit")

local M = {}

local LOG_LEVELS = { debug = 10, info = 20, warn = 30, error = 40 }
local log_level = LOG_LEVELS[(os.getenv("AGENT_LOG_LEVEL") or "info"):lower()] or 20
local log_fd = io.stderr
local start_wall = os.time()
local state_root = nil

function M.set_state_dir(path)
  state_root = path
end

function M.state_dir()
  if state_root then return state_root end
  local env_dir = os.getenv("AGENT_STATE_DIR")
  if env_dir and env_dir ~= "" then
    state_root = env_dir
  else
    state_root = M.abs_path(".agent")
  end
  return state_root
end

function M.tmp_dir()
  local d = M.join(M.state_dir(), "tmp")
  M.mkdir_p(d)
  return d
end

function M.state_path(...)
  local parts = { M.state_dir() }
  for i = 1, select("#", ...) do parts[#parts + 1] = select(i, ...) end
  return table.concat(parts, "/")
end

function M.set_log_level(level)
  log_level = LOG_LEVELS[(level or "info"):lower()] or 20
end

function M.set_log_file(path)
  if path then
    local f, err = io.open(path, "ab")
    if not f then error(err) end
    log_fd = f
  else
    log_fd = io.stderr
  end
end

function M.log(level, fmt, ...)
  local n = LOG_LEVELS[level] or 20
  if n < log_level then return end
  local msg = select("#", ...) > 0 and string.format(fmt, ...) or fmt
  log_fd:write(string.format("[%s] %s\n", level:upper(), msg))
  log_fd:flush()
end

function M.debug(fmt, ...) M.log("debug", fmt, ...) end
function M.info(fmt, ...) M.log("info", fmt, ...) end
function M.warn(fmt, ...) M.log("warn", fmt, ...) end
function M.error(fmt, ...) M.log("error", fmt, ...) end

function M.is_tty(fd)
  return C.isatty(fd or 0) == 1
end

function M.getpid()
  return tonumber(C.getpid())
end

function M.getppid()
  return tonumber(C.getppid())
end

function M.now_ms()
  local ts = ffi.new("struct timespec")
  if C.clock_gettime(1, ts) == 0 then
    return tonumber(ts.tv_sec) * 1000 + math.floor(tonumber(ts.tv_nsec) / 1000000)
  end
  return tonumber(os.clock()) * 1000
end

local shutdown_signal_value = ffi.new("int[1]")
local shutdown_signal_handler = nil

function M.install_shutdown_signals()
  if shutdown_signal_handler then return end
  shutdown_signal_handler = ffi.cast("sighandler_t", function(sig)
    shutdown_signal_value[0] = sig
  end)
  C.signal(2, shutdown_signal_handler)
  C.signal(15, shutdown_signal_handler)
  C.siginterrupt(2, 1)
  C.siginterrupt(15, 1)
end

function M.shutdown_signal()
  return tonumber(shutdown_signal_value[0]) or 0
end

function M.clear_shutdown_signal()
  shutdown_signal_value[0] = 0
end

function M.sleep(ms)
  if not ms or ms <= 0 then return end
  local req = ffi.new("struct timespec")
  local rem = ffi.new("struct timespec")
  req.tv_sec = math.floor(ms / 1000)
  req.tv_nsec = math.floor((ms % 1000) * 1000000)
  while C.nanosleep(req, rem) ~= 0 do
    local e = ffi.errno()
    if e ~= 4 then break end -- EINTR
    if M.shutdown_signal() ~= 0 then break end
    req = rem
  end
end

function M.ignore_sigpipe()
  -- SIG_IGN is (void (*)(int))1 on Linux/glibc/musl.
  C.signal(13, ffi.cast("sighandler_t", 1))
end

function M.setenv(name, value)
  if value == nil then
    return C.unsetenv(name) == 0
  end
  return C.setenv(name, tostring(value), 1) == 0
end

function M.getenv(name, default)
  local v = os.getenv(name)
  if v == nil or v == "" then return default end
  return v
end

function M.write_file(path, data)
  local f, err = io.open(path, "wb")
  if not f then return nil, err end
  local ok, werr = f:write(data)
  if not ok then
    f:close()
    return nil, werr
  end
  local cok, cerr = f:close()
  if not cok then return nil, cerr end
  return true
end

function M.read_file(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local data = f:read("*a")
  f:close()
  return data
end

function M.file_exists(path)
  local f = io.open(path, "rb")
  if f then f:close(); return true end
  return false
end

function M.path_exists(path)
  if not path or path == "" then return false end
  local st = ffi.new("struct stat")
  return C.stat(path, st) == 0
end

function M.is_dir(path)
  if not path or path == "" then return false end
  local d = C.opendir(path)
  if d == nil then return false end
  C.closedir(d)
  return true
end

function M.is_file(path)
  if not path or path == "" then return false end
  local d = C.opendir(path)
  if d ~= nil then
    C.closedir(d)
    return false
  end
  local f = io.open(path, "rb")
  if f then
    f:close()
    return true
  end
  return false
end

function M.list_dir(path)
  local d = C.opendir(path)
  if d == nil then return nil, ffi.string(C.strerror(ffi.errno())) end
  local names = {}
  while true do
    local ent = C.readdir(d)
    if ent == nil then break end
    local name = ffi.string(ent.d_name)
    if name ~= "." and name ~= ".." then names[#names + 1] = name end
  end
  C.closedir(d)
  table.sort(names)
  return names
end

function M.mkdir_p(path)
  if not path or path == "" or path == "." then return true end
  path = M.strip_trailing_slash(path)
  local built = ""
  if path:sub(1, 1) == "/" then built = "/" end
  for part in path:gmatch("[^/]+") do
    if built == "" or built == "/" then
      built = built .. part
    else
      built = built .. "/" .. part
    end
    local r = C.mkdir(built, 493) -- 0755
    if r ~= 0 then
      local e = ffi.errno()
      if e ~= 17 then -- EEXIST
        return nil, string.format("mkdir %s: %s", built, ffi.string(C.strerror(e)))
      end
      if not M.is_dir(built) then
        return nil, string.format("mkdir %s: path exists and is not a directory", built)
      end
    end
  end
  return true
end

function M.cwd()
  local buf = ffi.new("char[4096]")
  local p = C.getcwd(buf, 4096)
  if not p then return nil, "getcwd failed" end
  return ffi.string(p)
end

function M.strip_trailing_slash(path)
  if #path > 1 then
    path = path:gsub("/+$", "")
    if path == "" then path = "/" end
  end
  return path
end

function M.abs_path(path, base)
  if not path or path == "" then return path end
  if path:sub(1, 1) ~= "/" then
    path = (base or M.cwd()) .. "/" .. path
  end
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part == "." then
      -- skip
    elseif part == ".." then
      if #parts > 0 then table.remove(parts) end
    else
      parts[#parts + 1] = part
    end
  end
  return "/" .. table.concat(parts, "/")
end

function M.realpath(path)
  if not path then return nil end
  local buf = ffi.new("char[4096]")
  local p = C.realpath(path, buf)
  if p ~= nil then return ffi.string(p) end
  return nil
end

function M.resolve_path(path, base)
  local abs = M.abs_path(path, base)
  return M.realpath(abs) or abs
end

function M.basename(path)
  return (path:gsub("/+$", ""):match("([^/]+)$")) or path
end

function M.dirname(path)
  path = M.strip_trailing_slash(path)
  local dir = path:match("^(.*)/[^/]*$")
  if not dir then return "." end
  if dir == "" then return "/" end
  return dir
end

function M.join(a, b)
  if not a or a == "" then return b end
  if not b or b == "" then return a end
  if a:sub(-1) == "/" then return a .. b end
  return a .. "/" .. b
end

function M.output_limit()
  local n = tonumber(M.getenv("AGENT_OUTPUT_LIMIT_BYTES", "200000"))
  if not n or n < 1 then return 200000 end
  return math.floor(n)
end

local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function b64char(n)
  if n == 64 then return "=" end
  return B64_CHARS:sub(n + 1, n + 1)
end

function M.base64_encode(data)
  if type(data) ~= "string" then return nil end
  if data == "" then return "" end
  local out = {}
  local n = #data
  for start = 1, n, 57 do
    local stop = math.min(start + 56, n)
    local block = {}
    for i = start, stop, 3 do
      local b1 = data:byte(i)
      local b2 = data:byte(i + 1)
      local b3 = data:byte(i + 2)
      local c1 = math.floor(b1 / 4)
      local c2 = (b1 % 4) * 16 + (b2 and math.floor(b2 / 16) or 0)
      local c3 = b2 and ((b2 % 16) * 4 + (b3 and math.floor(b3 / 64) or 0)) or 64
      local c4 = b3 and (b3 % 64) or 64
      block[#block + 1] = b64char(c1) .. b64char(c2) .. b64char(c3) .. b64char(c4)
    end
    out[#out + 1] = table.concat(block)
  end
  return table.concat(out)
end

function M.image_mime(data)
  if type(data) ~= "string" then return nil end
  if #data >= 8 and data:sub(1, 8) == "\137PNG\r\n\26\n" then return "image/png" end
  local b1, b2, b3 = data:byte(1), data:byte(2), data:byte(3)
  if b1 == 0xFF and b2 == 0xD8 and b3 == 0xFF then return "image/jpeg" end
  if #data >= 6 and (data:sub(1, 6) == "GIF87a" or data:sub(1, 6) == "GIF89a") then return "image/gif" end
  if #data >= 12 and data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then return "image/webp" end
  return nil
end

function M.sanitize_name(name)
  return (tostring(name):gsub("[^%w_%-]", "_"))
end

function M.sanitize_utf8(s)
  if type(s) ~= "string" then s = tostring(s or "") end
  local n = #s
  local i = 1
  local changed = false
  local out = {}
  while i <= n do
    local b1 = s:byte(i)
    if b1 < 0x80 then
      out[#out + 1] = string.char(b1)
      i = i + 1
    elseif b1 >= 0xC2 and b1 <= 0xDF then
      local b2 = s:byte(i + 1)
      if b2 and b2 >= 0x80 and b2 <= 0xBF then
        out[#out + 1] = s:sub(i, i + 1)
        i = i + 2
      else
        out[#out + 1] = "\239\191\189"
        changed = true
        i = i + 1
      end
    elseif b1 >= 0xE0 and b1 <= 0xEF then
      local b2, b3 = s:byte(i + 1), s:byte(i + 2)
      local ok2 = b2 and b3 and b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF
      if b1 == 0xE0 then ok2 = ok2 and b2 >= 0xA0
      elseif b1 == 0xED then ok2 = ok2 and b2 <= 0x9F end
      if ok2 then
        out[#out + 1] = s:sub(i, i + 2)
        i = i + 3
      else
        out[#out + 1] = "\239\191\189"
        changed = true
        i = i + 1
      end
    elseif b1 >= 0xF0 and b1 <= 0xF4 then
      local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
      local ok2 = b2 and b3 and b4 and b2 >= 0x80 and b2 <= 0xBF
        and b3 >= 0x80 and b3 <= 0xBF and b4 >= 0x80 and b4 <= 0xBF
      if b1 == 0xF0 then ok2 = ok2 and b2 >= 0x90
      elseif b1 == 0xF4 then ok2 = ok2 and b2 <= 0x8F end
      if ok2 then
        out[#out + 1] = s:sub(i, i + 3)
        i = i + 4
      else
        out[#out + 1] = "\239\191\189"
        changed = true
        i = i + 1
      end
    else
      out[#out + 1] = "\239\191\189"
      changed = true
      i = i + 1
    end
  end
  if not changed then return s end
  return table.concat(out)
end

local function utf8_prefix_end(s, max)
  if #s <= max then return #s end
  local cut = max
  while cut > 0 do
    local nextb = s:byte(cut + 1)
    if not nextb or nextb < 0x80 or nextb >= 0xC0 then break end
    cut = cut - 1
  end
  return cut
end

function M.truncate(s, max)
  if s == nil then return "" end
  s = M.sanitize_utf8(tostring(s))
  if #s <= max then return s end
  local cut = utf8_prefix_end(s, max)
  return s:sub(1, cut) .. string.format("\n... [truncated %d bytes]", #s - cut)
end

function M.truncate_tail(s, max)
  if s == nil then return "" end
  s = M.sanitize_utf8(tostring(s))
  if #s <= max then return s end
  local skip = #s - max
  -- Move forward past UTF-8 continuation bytes so the tail begins at a codepoint.
  while skip < #s do
    local b = s:byte(skip + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end
    skip = skip + 1
  end
  return string.format("... [truncated %d bytes]\n", skip) .. s:sub(skip + 1)
end

function M.read_file_tail(path, max_bytes)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local size = f:seek("end")
  if not size then
    f:close()
    return nil, "cannot seek " .. tostring(path)
  end
  local start = 0
  if size > max_bytes then start = size - max_bytes end
  local want = size - start
  f:seek("set", start)
  local data = ""
  if want > 0 then
    data = f:read(want) or ""
  end
  f:close()
  return data, size, start > 0
end

local LOCK_EX, LOCK_NB, LOCK_UN = 2, 4, 8
local O_RDWR, O_CREAT, O_CLOEXEC, LOCK_MODE = 2, 64, 524288, 384 -- 0600
function M.lock_file(path, timeout_ms)
  local fd = C.open(path, bit.bor(O_RDWR, O_CREAT, O_CLOEXEC), LOCK_MODE)
  if fd < 0 then return nil, ffi.string(C.strerror(ffi.errno())) end
  local deadline = timeout_ms and (M.now_ms() + timeout_ms) or nil
  while true do
    if C.flock(fd, bit.bor(LOCK_EX, LOCK_NB)) == 0 then return fd end
    local e = ffi.errno()
    if e ~= 4 and e ~= 11 then
      C.close(fd)
      return nil, ffi.string(C.strerror(e))
    end
    if deadline and M.now_ms() >= deadline then
      C.close(fd)
      return nil, "timeout waiting for lock " .. tostring(path)
    end
    M.sleep(5)
  end
end

function M.unlock_file(fd)
  if fd then
    C.flock(fd, LOCK_UN)
    C.close(fd)
  end
end

function M.random_bytes(n)
  local f = io.open("/dev/urandom", "rb")
  if f then
    local b = f:read(n)
    f:close()
    if b and #b == n then return b end
  end
  local t = {}
  for i = 1, n do
    t[i] = string.char(math.random(0, 255))
  end
  return table.concat(t)
end

function M.random_int(lo, hi)
  local span = hi - lo
  if span <= 0 then return lo end
  local n = 0
  local bytes = M.random_bytes(6)
  for i = 1, #bytes do
    n = n * 256 + bytes:byte(i)
  end
  return lo + (n % (span + 1))
end

function M.unique_id(prefix)
  local bytes = M.random_bytes(4)
  local hex = bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end)
  return string.format("%s%s%04d", prefix or "", hex, M.now_ms() % 10000)
end

function M.write_atomic(path, data)
  local dir = M.dirname(path)
  local ok, err = M.mkdir_p(dir)
  if not ok then return nil, err end
  local tmp = path .. ".tmp." .. M.unique_id("")
  local ok2, err2 = M.write_file(tmp, data)
  if not ok2 then return nil, err2 end
  if C.rename(tmp, path) ~= 0 then
    local e = ffi.string(C.strerror(ffi.errno()))
    os.remove(tmp)
    return nil, e
  end
  return true
end

function M.read_json_file(path)
  local data, err = M.read_file(path)
  if not data then return nil, err end
  local json = require("lib.json")
  local ok, value = pcall(json.decode, data)
  if not ok then return nil, "invalid json in " .. path .. ": " .. tostring(value) end
  return value
end

function M.write_json_file(path, value, pretty)
  local json = require("lib.json")
  return M.write_atomic(path, json.encode(value, pretty))
end

function M.append_line(path, line)
  local dir = M.dirname(path)
  local ok, err = M.mkdir_p(dir)
  if not ok then return nil, err end
  local f, ferr = io.open(path, "ab")
  if not f then return nil, ferr end
  f:write(line, "\n")
  f:close()
  return true
end

function M.shell_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

function M.format_duration(ms)
  if ms < 1000 then return string.format("%dms", ms) end
  return string.format("%.1fs", ms / 1000)
end

function M.elapsed_seconds()
  return os.time() - start_wall
end

return M
