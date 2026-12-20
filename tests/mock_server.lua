-- Programmable mock HTTP/HTTPS server for tests.
-- Usage: luajit tests/mock_server.lua --port-file P --log L --handler H [--tls CERT KEY]
local function script_dir()
  local src = debug and debug.getinfo(1, "S").source
  local p = src and src:sub(1, 1) == "@" and src:sub(2) or "tests/mock_server.lua"
  local dir = p:match("^(.*)[/\\][^/\\]+$") or "."
  return dir .. "/.."
end
local root = script_dir()
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path

local ffi = require("lib.cdefs")
local C = ffi.C
local bit = require("bit")
local json = require("lib.json")
local util = require("lib.util")

local function eprint(fmt, ...)
  io.stderr:write(string.format(fmt, ...), "\n")
  io.stderr:flush()
end

local args = { }
local i = 1
while i <= #arg do
  local a = arg[i]
  if a == "--port-file" then args.port_file = arg[i + 1]; i = i + 1
  elseif a == "--log" then args.log = arg[i + 1]; i = i + 1
  elseif a == "--handler" then args.handler = arg[i + 1]; i = i + 1
  elseif a == "--tls" then
    args.tls_cert = arg[i + 1]; args.tls_key = arg[i + 2]; i = i + 2
  else
    eprint("mock_server: unknown arg %s", tostring(a))
    os.exit(2)
  end
  i = i + 1
end
if not args.port_file or not args.handler then
  eprint("mock_server: --port-file and --handler are required")
  os.exit(2)
end

local chunk, lerr = loadfile(args.handler)
if not chunk then
  eprint("mock_server: cannot load handler: %s", tostring(lerr))
  os.exit(2)
end
local handler = chunk()
if type(handler) ~= "function" then
  eprint("mock_server: handler must return a function")
  os.exit(2)
end
local state = {}

local function load_openssl()
  local function try(names)
    for _, name in ipairs(names) do
      local ok, lib = pcall(ffi.load, name)
      if ok then return lib end
    end
  end
  local crypto = try({ "crypto", "libcrypto.so.3", "libcrypto.so", "crypto.so.3" })
  local ssl = try({ "ssl", "libssl.so.3", "libssl.so", "ssl.so.3" })
  return ssl, crypto
end

local function swap16(v)
  v = bit.band(v, 0xffff)
  return bit.bor(bit.lshift(bit.band(v, 0xff), 8), bit.rshift(v, 8))
end

local function set_timeouts(fd, ms)
  local tv = ffi.new("struct timeval")
  tv.tv_sec = math.floor(ms / 1000)
  tv.tv_usec = (ms % 1000) * 1000
  C.setsockopt(fd, 1, 20, tv, ffi.sizeof(tv))
  C.setsockopt(fd, 1, 21, tv, ffi.sizeof(tv))
end

local ssl_lib, crypto_lib, ssl_ctx

local function make_tls_context(cert, key)
  local s, c = load_openssl()
  if not s or not c then return nil, "cannot load openssl" end
  ssl_lib, crypto_lib = s, c
  local method = s.TLS_server_method()
  local ctx = s.SSL_CTX_new(method)
  if ctx == nil then return nil, "SSL_CTX_new failed" end
  if s.SSL_CTX_use_certificate_chain_file(ctx, cert) ~= 1 then
    s.SSL_CTX_free(ctx)
    return nil, "cannot load certificate " .. tostring(cert)
  end
  if s.SSL_CTX_use_PrivateKey_file(ctx, key, 1) ~= 1 then
    s.SSL_CTX_free(ctx)
    return nil, "cannot load private key " .. tostring(key)
  end
  if s.SSL_CTX_check_private_key(ctx) ~= 1 then
    s.SSL_CTX_free(ctx)
    return nil, "certificate/key mismatch"
  end
  return ctx
end

local function plain_conn(fd)
  local conn = { fd = fd, kind = "plain" }
  function conn:read(n)
    local buf = ffi.new("uint8_t[?]", n)
    while true do
      local r = C.recv(self.fd, buf, n, 0)
      if r > 0 then return ffi.string(buf, r) end
      if r == 0 then return "" end
      local e = ffi.errno()
      if e == 4 then
        -- EINTR
      else
        return nil, "recv: " .. ffi.string(C.strerror(e))
      end
    end
  end
  function conn:write(data)
    local p = ffi.cast("const uint8_t *", data)
    local off = 0
    local len = #data
    while off < len do
      local n = C.send(self.fd, p + off, len - off, 0)
      if n <= 0 then
        local e = ffi.errno()
        if n < 0 and e == 4 then
          -- retry
        else
          return nil, "send failed"
        end
      else
        off = off + n
      end
    end
    return true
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

local function tls_conn(fd)
  local ssl = ssl_lib.SSL_new(ssl_ctx)
  if ssl == nil then return nil, "SSL_new failed" end
  if ssl_lib.SSL_set_fd(ssl, fd) ~= 1 then
    ssl_lib.SSL_free(ssl)
    return nil, "SSL_set_fd failed"
  end
  if ssl_lib.SSL_accept(ssl) ~= 1 then
    ssl_lib.SSL_free(ssl)
    return nil, "SSL_accept failed"
  end
  local conn = { fd = fd, ssl = ssl, kind = "tls" }
  function conn:read(n)
    local buf = ffi.new("uint8_t[?]", n)
    while true do
      local r = ssl_lib.SSL_read(self.ssl, buf, n)
      if r > 0 then return ffi.string(buf, r) end
      if r == 0 then return "" end
      local code = ssl_lib.SSL_get_error(self.ssl, r)
      if code == 6 then return "" end
      return nil, "SSL_read error " .. tostring(code)
    end
  end
  function conn:write(data)
    local p = ffi.cast("const uint8_t *", data)
    local off = 0
    local len = #data
    while off < len do
      local n = ssl_lib.SSL_write(self.ssl, p + off, len - off)
      if n <= 0 then return nil, "SSL_write failed" end
      off = off + n
    end
    return true
  end
  function conn:close()
    if not self.closed then
      self.closed = true
      ssl_lib.SSL_shutdown(self.ssl)
      ssl_lib.SSL_free(self.ssl)
      C.close(self.fd)
    end
  end
  return conn
end

local function read_request(conn)
  local buf = ""
  local header_end
  while true do
    header_end = buf:find("\r\n\r\n", 1, true)
    if header_end then break end
    local data, err = conn:read(8192)
    if data == nil then return nil, err end
    if data == "" then return nil, "connection closed before headers" end
    if #buf + #data > 16 * 1024 * 1024 then return nil, "request too large" end
    buf = buf .. data
  end
  local head = buf:sub(1, header_end - 1)
  local body = buf:sub(header_end + 4)
  local first, rest = head:match("^([^\r\n]+)\r\n?(.*)$")
  if not first then return nil, "bad request line" end
  local method, path = first:match("^(%S+)%s+(%S+)")
  if not method then return nil, "bad request line" end
  local headers = {}
  for line in rest:gmatch("[^\r\n]+") do
    local k, v = line:match("^([^:]+):%s*(.*)$")
    if k then headers[k:lower()] = v end
  end
  local cl = tonumber(headers["content-length"] or "0") or 0
  while #body < cl do
    local data, err = conn:read(cl - #body)
    if data == nil then return nil, err end
    if data == "" then return nil, "connection closed mid-body" end
    body = body .. data
  end
  return {
    method = method,
    path = path,
    headers = headers,
    body = body:sub(1, cl),
  }
end

local function write_response(conn, resp)
  local status = tonumber(resp.status) or 200
  local headers = {}
  for k, v in pairs(resp.headers or {}) do headers[k] = tostring(v) end
  local body
  if resp.chunked then
    local chunks = resp.chunks or {}
    headers["Transfer-Encoding"] = "chunked"
    headers["Connection"] = "close"
    if not headers["Content-Type"] then headers["Content-Type"] = "application/json" end
    local out = {}
    for _, chunk in ipairs(chunks) do
      out[#out + 1] = string.format("%x\r\n%s\r\n", #chunk, chunk)
    end
    out[#out + 1] = "0\r\n\r\n"
    local head = { string.format("HTTP/1.1 %d OK", status) }
    for k, v in pairs(headers) do head[#head + 1] = k .. ": " .. v end
    if resp.chunk_delay_ms then
      local delay = tonumber(resp.chunk_delay_ms) or 0
      local hok, herr = conn:write(table.concat(head, "\r\n") .. "\r\n\r\n")
      if not hok then return nil, herr end
      for _, chunk in ipairs(chunks) do
        util.sleep(delay)
        local cok, cerr = conn:write(string.format("%x\r\n%s\r\n", #chunk, chunk))
        if not cok then return nil, cerr end
      end
      local tok, terr = conn:write("0\r\n\r\n")
      if not tok then return nil, terr end
      return table.concat(chunks)
    end
    local payload = table.concat(head, "\r\n") .. "\r\n\r\n" .. table.concat(out)
    local ok, err = conn:write(payload)
    if not ok then return nil, err end
    return table.concat(chunks)
  end
  if type(resp.body) == "table" then
    body = json.encode(resp.body)
    if not headers["Content-Type"] then headers["Content-Type"] = "application/json" end
  elseif resp.body == nil then
    body = ""
  else
    body = tostring(resp.body)
    if not headers["Content-Type"] then headers["Content-Type"] = "text/plain" end
  end
  headers["Content-Length"] = tostring(#body)
  headers["Connection"] = "close"
  local head = { string.format("HTTP/1.1 %d OK", status) }
  for k, v in pairs(headers) do head[#head + 1] = k .. ": " .. v end
  local payload = table.concat(head, "\r\n") .. "\r\n\r\n" .. body
  local ok, err = conn:write(payload)
  if not ok then return nil, err end
  return body
end

local port_file = args.port_file
if args.tls_cert then
  local ctx, cerr = make_tls_context(args.tls_cert, args.tls_key)
  if not ctx then
    eprint("mock_server: %s", tostring(cerr))
    os.exit(2)
  end
  ssl_ctx = ctx
end

local srv = C.socket(2, 1, 0)
if srv < 0 then eprint("mock_server: socket failed"); os.exit(2) end
local one = ffi.new("int[1]", 1)
C.setsockopt(srv, 1, 2, one, ffi.sizeof("int"))
local addr = ffi.new("struct sockaddr_in")
addr.sin_family = 2
addr.sin_port = 0
addr.sin_addr.s_addr = bit.bswap(0x7f000001) -- 127.0.0.1 in network order
if C.bind(srv, ffi.cast("struct sockaddr *", addr), ffi.sizeof(addr)) ~= 0 then
  eprint("mock_server: bind failed: %s", ffi.string(C.strerror(ffi.errno())))
  os.exit(2)
end
if C.listen(srv, 32) ~= 0 then
  eprint("mock_server: listen failed: %s", ffi.string(C.strerror(ffi.errno())))
  os.exit(2)
end
local bound = ffi.new("struct sockaddr_in")
local blen = ffi.new("socklen_t[1]", ffi.sizeof(bound))
if C.getsockname(srv, ffi.cast("struct sockaddr *", bound), blen) ~= 0 then
  eprint("mock_server: getsockname failed")
  os.exit(2)
end
local port = swap16(bound.sin_port)

local okw, werr = util.write_file(port_file, tostring(port))
if not okw then eprint("mock_server: cannot write port file: %s", tostring(werr)); os.exit(2) end

util.ignore_sigpipe()

while true do
  local cfd = C.accept(srv, nil, nil)
  if cfd >= 0 then
    set_timeouts(cfd, 5000)
    local conn, cerr
    if ssl_ctx then
      conn, cerr = tls_conn(cfd)
    else
      conn = plain_conn(cfd)
    end
    if conn then
      local req, rerr = read_request(conn)
      if req then
        local jok, jval = pcall(json.decode, req.body)
        if jok then req.json = jval end
        local hok, resp = pcall(handler, req, state)
        if not hok or type(resp) ~= "table" then
          resp = { status = 500, body = { error = tostring(resp) } }
        end
        if args.log then
          local entry = {
            method = req.method,
            path = req.path,
            headers = req.headers,
            body = req.body,
            json = req.json,
            status = tonumber(resp.status) or 200,
          }
          util.append_line(args.log, json.encode(entry))
        end
        local wok, body, werr2 = pcall(write_response, conn, resp)
        if not wok then
          eprint("mock_server: response error: %s", tostring(body))
        elseif not body then
          eprint("mock_server: write failed: %s", tostring(werr2))
        end
      elseif rerr then
        eprint("mock_server: request error: %s", tostring(rerr))
      end
      conn:close()
    else
      C.close(cfd)
      eprint("mock_server: TLS accept failed: %s", tostring(cerr))
    end
  end
end
