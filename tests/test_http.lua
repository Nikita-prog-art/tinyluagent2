return function(T)
  local http = require("lib.http")
  local json = T.json
  local util = T.util

  T.section("http")
  T.test("GET, POST, chunked responses and HTTP errors", function()
    T.with_server("tests/fixtures/http_mock.lua", {}, function(server)
      local r, err = http.request({ url = server.url .. "/hello?x=1", timeout_ms = 1000 })
      T.assert_true(r ~= nil, err)
      T.assert_eq(r.status, 200)
      T.assert_eq(json.decode(r.body).path, "/hello?x=1")

      local post_body = json.encode({ a = 1, b = "two" })
      local r2, err2 = http.request({
        method = "POST",
        url = server.url .. "/echo",
        headers = { ["Content-Type"] = "application/json", Authorization = "Bearer token" },
        body = post_body,
        timeout_ms = 1000,
      })
      T.assert_true(r2 ~= nil, err2)
      T.assert_eq(r2.status, 201)
      local decoded = json.decode(r2.body)
      T.assert_eq(decoded.method, "POST")
      T.assert_eq(decoded.body, post_body)
      T.assert_eq(decoded.json.a, 1)
      T.assert_eq(decoded.auth, "Bearer token")

      local r3, err3 = http.request({ url = server.url .. "/chunked", timeout_ms = 1000 })
      T.assert_true(r3 ~= nil, err3)
      T.assert_eq(r3.status, 200)
      T.assert_eq(r3.body, "hello chunked")
      T.assert_eq(r3.headers["transfer-encoding"], "chunked")

      local r4, err4 = http.request({ url = server.url .. "/status", timeout_ms = 1000 })
      T.assert_true(r4 ~= nil, err4)
      T.assert_eq(r4.status, 503)
      T.assert_eq(r4.body, "upstream down")

      local r5, err5 = http.request({ url = server.url .. "/missing", timeout_ms = 1000 })
      T.assert_true(r5 ~= nil, err5)
      T.assert_eq(r5.status, 200)
      T.assert_eq(json.decode(r5.body).path, "/missing")
    end)
  end)

  T.test("streams response body chunks through the on_body_chunk callback", function()
    T.with_server("tests/fixtures/http_mock.lua", {}, function(server)
      local chunks = {}
      local r, err = http.request({
        url = server.url .. "/chunked",
        timeout_ms = 1000,
        on_body_chunk = function(chunk) chunks[#chunks + 1] = chunk end,
      })
      T.assert_true(r ~= nil, err)
      T.assert_eq(table.concat(chunks), "hello chunked")
      T.assert_true(#chunks >= 3, "expected per-chunk callbacks, got " .. tostring(#chunks))
      T.assert_eq(r.body, "hello chunked")
    end)
  end)

  T.test("streams a large chunked response without quadratic buffering", function()
    T.with_server("tests/fixtures/http_mock.lua", {}, function(server)
      local count = 0
      local r, err = http.request({
        url = server.url .. "/large",
        timeout_ms = 3000,
        on_body_chunk = function(chunk) count = count + 1 end,
      })
      T.assert_true(r ~= nil, err)
      T.assert_eq(#r.body, 500 * 1024)
      T.assert_eq(count, 500)
    end)
  end)

  T.test("sends Host and User-Agent headers", function()
    T.with_server("tests/fixtures/http_mock.lua", {}, function(server)
      local r, err = http.request({ url = server.url .. "/headers", timeout_ms = 1000 })
      T.assert_true(r ~= nil, err)
      local decoded = json.decode(r.body)
      T.assert_contains(decoded.host, "127.0.0.1")
      T.assert_contains(decoded.ua, "tinyluagent2")
    end)
  end)

  T.test("fcntl prototype sets O_NONBLOCK correctly", function()
    local bit = require("bit")
    local fd = T.C.socket(2, 1, 0)
    T.assert_true(fd >= 0)
    local flags = T.C.fcntl(fd, 3, 0)
    T.assert_true(flags >= 0)
    T.assert_eq(T.C.fcntl(fd, 4, bit.bor(flags, 2048)), 0)
    local newflags = T.C.fcntl(fd, 3, 0)
    T.assert_true(bit.band(newflags, 2048) ~= 0)
    T.C.close(fd)
  end)

  T.test("connect_timeout_ms bounds unreachable TCP connects", function()
    local started = util.now_ms()
    local r, err = http.request({
      url = "http://10.255.255.1:81/",
      timeout_ms = 5000,
      connect_timeout_ms = 200,
    })
    local elapsed = util.now_ms() - started
    T.assert_true(r == nil)
    T.assert_true(err ~= nil)
    T.assert_true(elapsed < 1500, "connect took too long: " .. tostring(elapsed) .. "ms")
  end)

  T.test("times out a slow response quickly", function()
    T.with_server("tests/fixtures/http_mock.lua", {}, function(server)
      local started = util.now_ms()
      local r, err = http.request({ url = server.url .. "/slow", timeout_ms = 100, connect_timeout_ms = 100 })
      local elapsed = util.now_ms() - started
      T.assert_true(r == nil)
      T.assert_contains(err, "timeout")
      T.assert_true(elapsed < 1500, "timeout took too long: " .. tostring(elapsed))
    end)
  end)

  T.test("timeout_ms bounds the whole request, not each read", function()
    T.with_server("tests/fixtures/http_mock.lua", {}, function(server)
      local started = util.now_ms()
      local r, err = http.request({
        url = server.url .. "/drip",
        timeout_ms = 250,
        connect_timeout_ms = 250,
      })
      local elapsed = util.now_ms() - started
      T.assert_true(r == nil, "drip response should time out")
      T.assert_contains(err, "timeout")
      T.assert_true(elapsed < 1200, "total request timeout took too long: " .. tostring(elapsed))
    end)
  end)

  T.test("rejects non-string HTTP methods without throwing", function()
    T.with_server("tests/fixtures/http_mock.lua", {}, function(server)
      local ok, r, err = pcall(http.request, { method = 123, url = server.url .. "/hello" })
      T.assert_true(ok, tostring(r))
      T.assert_true(r == nil)
      T.assert_contains(err, "method")
    end)
  end)

  T.test("connects over HTTPS with OpenSSL FFI and verifies the hostname", function()
    local cert = T.util.join(T.root, "tests/fixtures/tls/localhost.crt")
    local key = T.util.join(T.root, "tests/fixtures/tls/localhost.key")
    local old_cert = os.getenv("SSL_CERT_FILE")
    util.setenv("SSL_CERT_FILE", cert)
    http.reset_tls()
    T.with_server("tests/fixtures/https_mock.lua", {
      tls = { cert = "tests/fixtures/tls/localhost.crt", key = "tests/fixtures/tls/localhost.key" },
    }, function(server)
      local r, err = http.request({ url = "https://localhost:" .. server.port .. "/secure", timeout_ms = 1500 })
      T.assert_true(r ~= nil, err)
      T.assert_eq(r.status, 200)
      T.assert_eq(json.decode(r.body).tls, true)
      local ip_r, ip_err = http.request({
        url = "https://127.0.0.1:" .. server.port .. "/secure",
        timeout_ms = 1500,
      })
      T.assert_true(ip_r ~= nil, ip_err)
      T.assert_eq(ip_r.status, 200)
      T.assert_eq(json.decode(ip_r.body).tls, true)
    end)

    util.setenv("SSL_CERT_FILE", T.util.join(T.root, "tests/fixtures/tls/does-not-exist.crt"))
    http.reset_tls()
    local server = T.start_server("tests/fixtures/https_mock.lua", {
      tls = { cert = "tests/fixtures/tls/localhost.crt", key = "tests/fixtures/tls/localhost.key" },
    })
    local r, err = http.request({ url = "https://localhost:" .. server.port .. "/secure", timeout_ms = 1000 })
    server.stop()
    http.reset_tls()
    util.setenv("SSL_CERT_FILE", old_cert)
    T.assert_true(r == nil, "self-signed cert should not verify without CA")
    T.assert_true(err ~= nil)
  end)

  T.test("parses URLs", function()
    local u = http.parse_url("https://example.com:8443/a/b?x=1#frag")
    T.assert_eq(u.scheme, "https")
    T.assert_eq(u.host, "example.com")
    T.assert_eq(u.port, 8443)
    T.assert_eq(u.path, "/a/b?x=1")
    local v = http.parse_url("http://[::1]:8080/x")
    T.assert_eq(v.host, "::1")
    T.assert_eq(v.port, 8080)
    local q = http.parse_url("http://example.com?x=1")
    T.assert_true(q ~= nil)
    T.assert_eq(q.host, "example.com")
    T.assert_eq(q.path, "/?x=1")
    local frag = http.parse_url("http://example.com#frag")
    T.assert_true(frag ~= nil)
    T.assert_eq(frag.host, "example.com")
    T.assert_eq(frag.path, "/")
    local qf = http.parse_url("http://example.com?x=1#frag")
    T.assert_true(qf ~= nil)
    T.assert_eq(qf.host, "example.com")
    T.assert_eq(qf.path, "/?x=1")
    local bad = http.parse_url("ftp://example.com")
    T.assert_true(bad == nil)
  end)
end
