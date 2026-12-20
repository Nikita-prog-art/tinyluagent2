-- HTTP/1.1 client built on libc sockets and OpenSSL via LuaJIT FFI.
-- No LuaRocks dependencies, no external curl/wget.
local ffi = require("lib.cdefs")
local C = ffi.C
local bit = require("bit")
local util = require("lib.util")

local M = {}

local MSG_NOSIGNAL = 0x4000

local AF_UNSPEC = 0
local SOCK_STREAM = 1
local SOL_SOCKET = 1
local SO_RCVTIMEO = 20
local SO_SNDTIMEO = 21
local SO_ERROR = 4
local F_GETFL = 3
local F_SETFL = 4
local O_NONBLOCK = 2048
local POLLOUT = 4
local POLLERR = 8
local POLLHUP = 16

local SSL_VERIFY_PEER = 1
local SSL_CTRL_SET_TLSEXT_HOSTNAME = 55
local TLSEXT_NAMETYPE_host_name = 0
local SSL_ERROR_WANT_READ = 2
local SSL_ERROR_WANT_WRITE = 3
local SSL_ERROR_ZERO_RETURN = 6

local ssl_lib, crypto_lib
local ssl_load_attempted = false
local tls_ctx

local function load_openssl()
  if ssl_lib and crypto_lib then return ssl_lib, crypto_lib end
  if ssl_load_attempted and not ssl_lib then
    return nil, nil, "OpenSSL libraries are unavailable"
  end
  ssl_load_attempted = true
  local function try(names)
    local last
    for _, name in ipairs(names) do
      local ok, lib = pcall(ffi.load, name)
      if ok then return lib end
      last = lib
    end
    return nil, last
  end
  local c, cerr = try({ "crypto", "libcrypto.so.3", "libcrypto.so", "crypto.so.3" })
  if not c then return nil, nil, "cannot load libcrypto: " .. tostring(cerr) end
  local s, serr = try({ "ssl", "libssl.so.3", "libssl.so", "ssl.so.3" })
  if not s then return nil, nil, "cannot load libssl: " .. tostring(serr) end
  crypto_lib, ssl_lib = c, s
  return ssl_lib, crypto_lib
end

local function openssl_error(lib, crypto, ssl, ret)
  local code = lib.SSL_get_error(ssl, ret)
  if code == SSL_ERROR_ZERO_RETURN then return "eof", code end
  local e = crypto.ERR_get_error()
  if e ~= 0 then
    local buf = ffi.new("char[256]")
    crypto.ERR_error_string_n(e, buf, 256)
    return ffi.string(buf), code
  end
  return string.format("SSL error %d", code), code
end

local function tls_context()
  local lib, crypto, err = load_openssl()
  if not lib then return nil, err end
  if tls_ctx then return tls_ctx end
  local method = lib.TLS_client_method()
  if not method then return nil, "TLS_client_method failed" end
  local ctx = lib.SSL_CTX_new(method)
  if ctx == nil then
    local e = crypto.ERR_get_error()
    local buf = ffi.new("char[256]")
    if e ~= 0 then crypto.ERR_error_string_n(e, buf, 256) end
    return nil, "SSL_CTX_new failed: " .. (e ~= 0 and ffi.string(buf) or "unknown error")
  end
  lib.SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, nil)
  if lib.SSL_CTX_set_default_verify_paths(ctx) ~= 1 then
    lib.SSL_CTX_free(ctx)
    return nil, "cannot load default CA certificates"
  end
  tls_ctx = ctx
  return tls_ctx
end

function M.reset_tls()
  if tls_ctx and ssl_lib then
    ssl_lib.SSL_CTX_free(tls_ctx)
  end
  tls_ctx = nil
end

local function opts_timeout_ms(opts)
  local t = tonumber(opts.timeout_ms) or 30000
  if t < 1 then t = 1 end
  return t
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function parse_url(url)
  if type(url) ~= "string" then return nil, "url must be a string" end
  local scheme, rest = url:match("^(%a[%w+.-]*)://(.+)$")
  if not scheme then return nil, "invalid URL: " .. tostring(url) end
  scheme = scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then
    return nil, "unsupported URL scheme: " .. scheme
  end
  local authority, pathq = rest:match("^([^/?#]*)(.*)$")
  if authority == nil or authority == "" then return nil, "missing host in URL" end
  if pathq == nil then pathq = "" end
  pathq = pathq:gsub("#.*$", "")
  if pathq == "" then
    pathq = "/"
  elseif pathq:sub(1, 1) == "?" then
    pathq = "/" .. pathq
  end
  if pathq:find("[\r\n]") then return nil, "newline in URL" end
  local host, port
  if authority:sub(1, 1) == "[" then
    host, port = authority:match("^%[([^%]]+)%]:?(%d*)$")
  else
    host, port = authority:match("^([^:]+):?(%d*)$")
  end
  if not host or host == "" then return nil, "invalid host in URL" end
  local default_port = scheme == "https" and 443 or 80
  local pn = port and port ~= "" and tonumber(port) or default_port
  if not pn or pn < 1 or pn > 65535 then return nil, "invalid port in URL" end
  return {
    scheme = scheme,
    host = host,
    port = pn,
    default_port = default_port,
    path = pathq,
    authority = authority,
  }
end

local function set_socket_timeout(fd, timeout_ms)
  local tv = ffi.new("struct timeval")
  tv.tv_sec = math.floor(timeout_ms / 1000)
  tv.tv_usec = math.floor((timeout_ms % 1000) * 1000)
  local sz = ffi.sizeof(tv)
  if C.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, tv, sz) ~= 0 then return nil, "setsockopt RCVTIMEO failed" end
  if C.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, tv, sz) ~= 0 then return nil, "setsockopt SNDTIMEO failed" end
  return true
end

local function remaining_ms(deadline)
  local rem = deadline - util.now_ms()
  if rem <= 0 then return nil, "request timeout" end
  return rem
end

local function connect_tcp(host, port, connect_timeout_ms, io_timeout_ms)
  local hints = ffi.new("struct addrinfo")
  hints.ai_family = AF_UNSPEC
  hints.ai_socktype = SOCK_STREAM
  local res = ffi.new("struct addrinfo *[1]")
  local rc = C.getaddrinfo(host, tostring(port), hints, res)
  if rc ~= 0 then
    return nil, "resolve " .. host .. ": " .. ffi.string(C.gai_strerror(rc))
  end
  local ai = res[0]
  local last_err = "connect failed"
  local deadline = util.now_ms() + connect_timeout_ms
  while ai ~= nil do
    if util.shutdown_signal() ~= 0 then
      C.freeaddrinfo(res[0])
      return nil, "shutdown requested"
    end
    local fd = C.socket(ai.ai_family, SOCK_STREAM, 0)
    if fd >= 0 then
      local oldflags = C.fcntl(fd, F_GETFL, 0)
      if oldflags < 0 then oldflags = 0 end
      C.fcntl(fd, F_SETFL, bit.bor(oldflags, O_NONBLOCK))
      local cr = C.connect(fd, ai.ai_addr, ai.ai_addrlen)
      local ok = false
      if cr == 0 then
        ok = true
      else
        local e = ffi.errno()
        if e == 115 or e == 114 then -- EINPROGRESS / EALREADY
          local remaining = deadline - util.now_ms()
          if remaining < 0 then remaining = 0 end
          local pfd = ffi.new("struct pollfd")
          pfd.fd = fd
          pfd.events = POLLOUT
          pfd.revents = 0
          local pr = C.poll(pfd, 1, remaining)
          if pr > 0 then
            local err = ffi.new("int[1]")
            local errlen = ffi.new("socklen_t[1]", 4)
            if C.getsockopt(fd, SOL_SOCKET, SO_ERROR, err, errlen) == 0 then
              if err[0] == 0 then
                ok = true
              else
                last_err = "connect " .. host .. ":" .. port .. ": " .. ffi.string(C.strerror(err[0]))
              end
            else
              last_err = "getsockopt SO_ERROR failed"
            end
          elseif pr == 0 then
            last_err = "connect timeout"
          elseif util.shutdown_signal() ~= 0 then
            C.close(fd)
            C.freeaddrinfo(res[0])
            return nil, "shutdown requested"
          else
            last_err = "poll failed"
          end
        else
          last_err = "connect " .. host .. ":" .. port .. ": " .. ffi.string(C.strerror(e))
        end
      end
      if ok then
        C.fcntl(fd, F_SETFL, oldflags)
        local tok, terr = set_socket_timeout(fd, io_timeout_ms)
        if not tok then C.close(fd); last_err = terr else
          C.freeaddrinfo(res[0])
          return fd
        end
      else
        C.close(fd)
      end
    else
      last_err = "socket failed"
    end
    ai = ai.ai_next
  end
  C.freeaddrinfo(res[0])
  return nil, last_err
end

local function plain_conn(fd, deadline)
  local conn = { fd = fd, closed = false, deadline = deadline }
  function conn:prepare_io()
    local rem, rerr = remaining_ms(self.deadline)
    if not rem then return nil, rerr end
    return set_socket_timeout(self.fd, rem)
  end
  function conn:send(data)
    local len = #data
    local p = ffi.cast("const uint8_t *", data)
    local off = 0
    while off < len do
      if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
      local tok, terr = self:prepare_io()
      if not tok then return nil, terr end
      local n = C.send(self.fd, p + off, len - off, MSG_NOSIGNAL)
      if n < 0 then
        local e = ffi.errno()
        if e == 4 then -- EINTR
          -- retry
        elseif e == 11 then
          return nil, "send timeout"
        else
          return nil, "send: " .. ffi.string(C.strerror(e))
        end
      elseif n == 0 then
        return nil, "send returned 0"
      else
        off = off + n
      end
    end
    return true
  end
  function conn:recv(n)
    local buf = ffi.new("uint8_t[?]", n)
    while true do
      if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
      local tok, terr = self:prepare_io()
      if not tok then return nil, terr end
      local r = C.recv(self.fd, buf, n, 0)
      if r > 0 then return ffi.string(buf, r) end
      if r == 0 then return "" end
      local e = ffi.errno()
      if e == 4 then
        -- EINTR
      elseif e == 11 or e == 35 then
        return nil, "recv timeout"
      else
        return nil, "recv: " .. ffi.string(C.strerror(e))
      end
    end
  end
  function conn:close()
    if not self.closed then
      self.closed = true
      C.shutdown(self.fd, 2)
      C.close(self.fd)
    end
  end
  return conn
end

local function ssl_conn_wrap(fd, ssl_conn, lib, crypto, deadline)
  local conn = { fd = fd, ssl = ssl_conn, closed = false, lib = lib, crypto = crypto, deadline = deadline }
  function conn:prepare_io()
    local rem, rerr = remaining_ms(self.deadline)
    if not rem then return nil, rerr end
    return set_socket_timeout(self.fd, rem)
  end
  function conn:send(data)
    local len = #data
    local p = ffi.cast("const uint8_t *", data)
    local off = 0
    local tries = 0
    while off < len do
      if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
      local tok, terr = self:prepare_io()
      if not tok then return nil, terr end
      local n = lib.SSL_write(self.ssl, p + off, len - off)
      if n > 0 then
        off = off + n
        tries = 0
      else
        local code = lib.SSL_get_error(self.ssl, n)
        if code == SSL_ERROR_WANT_READ or code == SSL_ERROR_WANT_WRITE then
          tries = tries + 1
          if tries > 100 then return nil, "SSL_write timeout" end
          util.sleep(1)
        else
          local msg = openssl_error(lib, crypto, self.ssl, n)
          return nil, "SSL_write: " .. tostring(msg)
        end
      end
    end
    return true
  end
  function conn:recv(n)
    local buf = ffi.new("uint8_t[?]", n)
    local tries = 0
    while true do
      if util.shutdown_signal() ~= 0 then return nil, "shutdown requested" end
      local tok, terr = self:prepare_io()
      if not tok then return nil, terr end
      local r = lib.SSL_read(self.ssl, buf, n)
      if r > 0 then return ffi.string(buf, r) end
      if r == 0 then
        local code = lib.SSL_get_error(self.ssl, r)
        if code == SSL_ERROR_ZERO_RETURN then return "" end
        -- OpenSSL can report a clean close with SYSCALL and return 0.
        if code == 5 then return "" end
        local msg = openssl_error(lib, crypto, self.ssl, r)
        return nil, "SSL_read: " .. tostring(msg)
      end
      local code = lib.SSL_get_error(self.ssl, r)
      if code == SSL_ERROR_WANT_READ or code == SSL_ERROR_WANT_WRITE then
        tries = tries + 1
        if tries > 100 then return nil, "SSL_read timeout" end
        util.sleep(1)
      elseif code == SSL_ERROR_ZERO_RETURN then
        return ""
      else
        local msg = openssl_error(lib, crypto, self.ssl, r)
        return nil, "SSL_read: " .. tostring(msg)
      end
    end
  end
  function conn:close()
    if not self.closed then
      self.closed = true
      lib.SSL_shutdown(self.ssl)
      lib.SSL_free(self.ssl)
      C.close(self.fd)
    end
  end
  return conn
end

local function is_ip_literal(host)
  if type(host) ~= "string" or host == "" then return false end
  local buf = ffi.new("uint8_t[16]")
  if C.inet_pton(2, host, buf) == 1 then return true end -- AF_INET
  if C.inet_pton(10, host, buf) == 1 then return true end -- AF_INET6
  return false
end

local function connect_tls(fd, host, deadline)
  local lib, crypto, err = load_openssl()
  if not lib then return nil, err end
  local ctx, cerr = tls_context()
  if not ctx then return nil, cerr end
  local ssl_conn = lib.SSL_new(ctx)
  if ssl_conn == nil then return nil, "SSL_new failed" end
  if lib.SSL_set_fd(ssl_conn, fd) ~= 1 then
    lib.SSL_free(ssl_conn)
    return nil, "SSL_set_fd failed"
  end
  if is_ip_literal(host) then
    -- IP literals must be verified against IP SANs; SNI is DNS-only.
    local ok_ip, param = pcall(function() return lib.SSL_get0_param(ssl_conn) end)
    local ip_res = 0
    if ok_ip and param ~= nil then
      local ok_set, res = pcall(function()
        return crypto.X509_VERIFY_PARAM_set1_ip_asc(param, host)
      end)
      if ok_set then ip_res = res end
    end
    if ip_res ~= 1 then
      lib.SSL_free(ssl_conn)
      return nil, "cannot enable TLS IP verification"
    end
  else
    lib.SSL_ctrl(ssl_conn, SSL_CTRL_SET_TLSEXT_HOSTNAME, TLSEXT_NAMETYPE_host_name, ffi.cast("void *", host))
    local ok_host, host_res = pcall(function()
      return lib.SSL_set1_host(ssl_conn, host)
    end)
    if not ok_host or host_res ~= 1 then
      lib.SSL_free(ssl_conn)
      return nil, "cannot enable TLS hostname verification"
    end
  end
  local tries = 0
  while true do
    local rem, rerr = remaining_ms(deadline)
    if not rem then
      lib.SSL_free(ssl_conn)
      return nil, rerr
    end
    local tok, terr = set_socket_timeout(fd, rem)
    if not tok then
      lib.SSL_free(ssl_conn)
      return nil, terr
    end
    local r = lib.SSL_connect(ssl_conn)
    if r == 1 then break end
    local code = lib.SSL_get_error(ssl_conn, r)
    if code == SSL_ERROR_WANT_READ or code == SSL_ERROR_WANT_WRITE then
      tries = tries + 1
      if tries > 100 then
        lib.SSL_free(ssl_conn)
        return nil, "TLS handshake timeout"
      end
      util.sleep(1)
    else
      local msg = openssl_error(lib, crypto, ssl_conn, r)
      lib.SSL_free(ssl_conn)
      return nil, "TLS handshake failed: " .. tostring(msg)
    end
  end
  local verify = lib.SSL_get_verify_result(ssl_conn)
  if verify ~= 0 then
    local msg = "certificate verification failed"
    local okv, s = pcall(function() return ffi.string(crypto.X509_verify_cert_error_string(verify)) end)
    if okv and s then msg = msg .. ": " .. s end
    lib.SSL_free(ssl_conn)
    return nil, msg
  end
  return ssl_conn_wrap(fd, ssl_conn, lib, crypto, deadline)
end

local function parse_response(conn, max_bytes, opts)
  opts = opts or {}
  local buf = ""
  local pos = 1
  local body_parts = {}
  local body_len = 0
  local function emit(data)
    if data == nil or data == "" then return end
    if body_len + #data > max_bytes then error("response too large") end
    body_parts[#body_parts + 1] = data
    body_len = body_len + #data
    if opts.on_body_chunk then opts.on_body_chunk(data) end
  end
  local function pull()
    local data, err = conn:recv(8192)
    if data == nil then return nil, err end
    if #buf + #data > max_bytes + 1024 * 1024 then
      return nil, "response too large"
    end
    buf = buf .. data
    return #data > 0
  end
  local function compact()
    if pos > 1 then
      buf = buf:sub(pos)
      pos = 1
    end
  end

  local header_end
  while true do
    header_end = buf:find("\r\n\r\n", 1, true)
    if header_end then break end
    local more, err = pull()
    if more == nil then return nil, err end
    if more == false then return nil, "connection closed before headers" end
  end

  local head = buf:sub(1, header_end - 1)
  pos = header_end + 4
  compact()
  local first_line, rest = head:match("^([^\r\n]+)\r\n?(.*)$")
  if not first_line then return nil, "malformed HTTP response" end
  local status = tonumber(first_line:match("^HTTP/%d+%.%d+%s+(%d+)"))
  if not status then return nil, "malformed HTTP status line" end
  local headers = {}
  for line in rest:gmatch("[^\r\n]+") do
    local name, value = line:match("^([^:]+):%s*(.*)$")
    if name then headers[trim(name):lower()] = trim(value) end
  end
  if opts.on_headers then opts.on_headers(headers, status) end

  local te = headers["transfer-encoding"]
  if te and te:lower():find("chunked", 1, true) then
    while true do
      local line_end
      while true do
        line_end = buf:find("\r\n", pos, true)
        if line_end then break end
        local more, err = pull()
        if more == nil then return nil, err end
        if more == false then return nil, "connection closed in chunk header" end
      end
      local line = buf:sub(pos, line_end - 1)
      local size_hex = line:match("^%s*([%x]+)")
      if not size_hex then return nil, "malformed chunk size" end
      local size = tonumber(size_hex, 16)
      if not size then return nil, "malformed chunk size" end
      pos = line_end + 2
      compact()
      if size == 0 then
        -- Consume optional trailers and the terminating blank line.
        while true do
          if pos + 1 <= #buf then
            if buf:sub(pos, pos + 1) == "\r\n" then
              pos = pos + 2
              compact()
              break
            end
            local te_end = buf:find("\r\n", pos, true)
            if te_end then
              pos = te_end + 2
              compact()
            else
              local more, err = pull()
              if more == nil then return nil, err end
              if more == false then break end
            end
          else
            local more, err = pull()
            if more == nil then return nil, err end
            if more == false then break end
          end
        end
        break
      end
      while #buf - pos + 1 < size + 2 do
        local more, err = pull()
        if more == nil then return nil, err end
        if more == false then return nil, "truncated chunk" end
      end
      emit(buf:sub(pos, pos + size - 1))
      if buf:sub(pos + size, pos + size + 1) ~= "\r\n" then
        return nil, "missing chunk CRLF"
      end
      pos = pos + size + 2
      compact()
    end
  elseif headers["content-length"] then
    local n = tonumber(headers["content-length"])
    if not n or n < 0 or n ~= math.floor(n) then return nil, "invalid Content-Length" end
    local remaining = n
    while remaining > 0 do
      if pos > #buf then
        local more, err = pull()
        if more == nil then return nil, err end
        if more == false then return nil, "connection closed mid-body" end
      end
      local avail = #buf - pos + 1
      local take = math.min(remaining, avail)
      if take > 0 then
        emit(buf:sub(pos, pos + take - 1))
        pos = pos + take
        remaining = remaining - take
        compact()
      end
    end
  else
    while true do
      if pos <= #buf then
        emit(buf:sub(pos))
        pos = #buf + 1
        compact()
      end
      local more, err = pull()
      if more == nil then return nil, err end
      if more == false then break end
    end
  end
  return {
    status = status,
    headers = headers,
    body = table.concat(body_parts),
    raw_status_line = first_line,
  }
end

local function build_request(method, host, port, default_port, path, headers, body)
  local hmap = {}
  local function put(k, v, overwrite)
    if type(k) ~= "string" or type(v) ~= "string" then
      error("http: header names and values must be strings")
    end
    if k:find("[%c]") or v:find("[\r\n]") then
      error("http: invalid character in header")
    end
    local lk = k:lower()
    if overwrite or not hmap[lk] then hmap[lk] = { k, v } end
  end
  for k, v in pairs(headers or {}) do put(k, v) end
  local host_header
  if host:find(":", 1, true) and host:sub(1, 1) ~= "[" then
    host_header = "[" .. host .. "]"
  else
    host_header = host
  end
  if port ~= default_port then host_header = host_header .. ":" .. tostring(port) end
  put("Host", host_header)
  put("Connection", "close")
  put("User-Agent", "tinyluagent2/0.1")
  put("Accept", "*/*")
  if body ~= nil or method == "POST" or method == "PUT" or method == "PATCH" then
    if body == nil then body = "" end
    put("Content-Length", tostring(#body), true)
  end
  local keys = {}
  for k in pairs(hmap) do keys[#keys + 1] = k end
  table.sort(keys)
  local lines = { method .. " " .. path .. " HTTP/1.1" }
  for _, k in ipairs(keys) do
    local kv = hmap[k]
    lines[#lines + 1] = kv[1] .. ": " .. kv[2]
  end
  return table.concat(lines, "\r\n") .. "\r\n\r\n" .. (body or "")
end

function M.request(opts)
  if type(opts) ~= "table" then return nil, "http.request: opts table required" end
  local url_info, uerr = parse_url(opts.url)
  if not url_info then return nil, uerr end
  if opts.method ~= nil and type(opts.method) ~= "string" then
    return nil, "http method must be a string"
  end
  local method = (opts.method or "GET"):upper()
  if method == "" or method:find("[^A-Z]") then return nil, "invalid HTTP method" end
  local body = opts.body
  if body ~= nil and type(body) ~= "string" then return nil, "http body must be a string" end
  local ok, request_text = pcall(build_request, method, url_info.host, url_info.port,
    url_info.default_port, url_info.path, opts.headers, body)
  if not ok then return nil, request_text end
  local timeout_ms = opts_timeout_ms(opts)
  local max_bytes = tonumber(opts.max_response_bytes) or (32 * 1024 * 1024)
  local deadline = util.now_ms() + timeout_ms

  local connect_ms = tonumber(opts.connect_timeout_ms) or math.min(timeout_ms, 10000)
  local rem = remaining_ms(deadline)
  if not rem then return nil, "request timeout" end
  if connect_ms > rem then connect_ms = rem end
  local fd, cerr = connect_tcp(url_info.host, url_info.port, connect_ms, timeout_ms)
  if not fd then return nil, cerr end
  local conn
  if url_info.scheme == "https" then
    if util.shutdown_signal() ~= 0 then
      C.close(fd)
      return nil, "shutdown requested"
    end
    conn, cerr = connect_tls(fd, url_info.host, deadline)
    if not conn then
      C.close(fd)
      return nil, cerr
    end
  else
    conn = plain_conn(fd, deadline)
  end

  local call_ok, res, err = pcall(function()
    local sok, serr = conn:send(request_text)
    if not sok then return nil, serr end
    return parse_response(conn, max_bytes, opts)
  end)
  conn:close()
  if not call_ok then return nil, tostring(res) end
  if res == nil then return nil, err end
  res.url = opts.url
  return res
end

-- Exposed for tests/debugging.
M.parse_url = parse_url

util.ignore_sigpipe()

return M
