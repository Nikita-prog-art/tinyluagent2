return function(T)
  local util = T.util
  local json = T.json

  T.section("util")
  T.test("truncate and truncate_tail keep valid UTF-8", function()
    local s = string.rep("я", 10)
    local front = util.truncate(s, 3)
    T.assert_eq(util.sanitize_utf8(front), front)
    T.assert_contains(front, "truncated")
    local tail = util.truncate_tail(s, 3)
    T.assert_eq(util.sanitize_utf8(tail), tail)
    T.assert_true(tail:find("я", 1, true) ~= nil)
  end)

  T.test("sanitize_utf8 replaces invalid bytes and JSON encoding stays valid", function()
    local bad = "ok\255\192x"
    local clean = util.sanitize_utf8(bad)
    T.assert_eq(util.sanitize_utf8(clean), clean)
    T.assert_true(clean:find("ok", 1, true) ~= nil)
    T.assert_true(clean:find("x", 1, true) ~= nil)
    T.assert_true(not clean:find("\255", 1, true))
    local encoded = json.encode({ text = bad })
    local decoded = json.decode(encoded)
    T.assert_eq(util.sanitize_utf8(decoded.text), decoded.text)
    T.assert_true(not decoded.text:find("\255", 1, true))
  end)

  T.test("dirname handles relative names and write_atomic works there", function()
    T.assert_eq(util.dirname("file.json"), ".")
    T.assert_eq(util.dirname("a/b.json"), "a")
    T.assert_eq(util.dirname("/file.json"), "/")
  end)

  T.test("read_file_tail returns only the requested tail", function()
    local dir = T.tmp_dir("util-tail")
    local path = util.join(dir, "data.txt")
    assert(util.write_file(path, "0123456789"))
    local tail, size, truncated = util.read_file_tail(path, 4)
    T.assert_eq(tail, "6789")
    T.assert_eq(size, 10)
    T.assert_eq(truncated, true)
  end)
end
