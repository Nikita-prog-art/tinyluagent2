return function(T)
  local json = T.json

  T.section("json")
  T.test("round-trip primitives, strings and unicode", function()
    local value = {
      a = 1,
      b = -2.5,
      c = true,
      d = false,
      e = json.null,
      s = "line\nquote\"slash\\tab\t",
      u = "привет 😀",
    }
    local encoded = json.encode(value)
    local decoded = json.decode(encoded)
    T.assert_eq(decoded.a, 1)
    T.assert_eq(decoded.b, -2.5)
    T.assert_eq(decoded.c, true)
    T.assert_eq(decoded.d, false)
    T.assert_eq(decoded.e, json.null)
    T.assert_eq(decoded.s, value.s)
    T.assert_eq(decoded.u, value.u)
  end)

  T.test("decodes escapes and surrogate pairs", function()
    local v = json.decode('{"x":"a\\\\b\\f\\n\\r\\t\\/\\u00e9\\ud83d\\ude00"}')
    T.assert_eq(v.x, "a\\b\f\n\r\t/\195\169\240\159\152\128")
  end)

  T.test("preserves empty arrays and objects", function()
    local v = json.decode('{"arr":[],"obj":{},"items":[1,2,3]}')
    T.assert_eq(#v.arr, 0)
    T.assert_eq(json.encode(v.arr), "[]")
    T.assert_eq(json.encode(v.obj), "{}")
    T.assert_eq(json.encode(v.items), "[1,2,3]")
    local enc = json.encode({ a = json.array({}), b = json.object({}), c = { 1, 2 } })
    T.assert_eq(enc, '{"a":[],"b":{},"c":[1,2]}')
  end)

  T.test("rejects malformed json", function()
    for _, bad in ipairs({ "", "{", '{"a":1,}', "[1,]", '"\\u12"', "tru", "01", '{"a" 1}', "[] x" }) do
      local ok = pcall(json.decode, bad)
      T.assert_true(not ok, "should reject: " .. bad)
    end
  end)

  T.test("rejects cyclic tables and non-finite numbers", function()
    local t = {}
    t.self = t
    local ok1 = pcall(json.encode, t)
    T.assert_true(not ok1)
    local ok2 = pcall(json.encode, { x = 0 / 0 })
    T.assert_true(not ok2)
    local ok3 = pcall(json.encode, { x = math.huge })
    T.assert_true(not ok3)
  end)

  T.test("rejects overflow numbers while decoding", function()
    for _, bad in ipairs({ "1e999", "-1e999", "1e309" }) do
      local ok = pcall(json.decode, bad)
      T.assert_true(not ok, "should reject non-finite JSON number: " .. bad)
    end
  end)

  T.test("is_array distinguishes arrays", function()
    T.assert_true(json.is_array({ 1, 2 }))
    T.assert_true(json.is_array(json.array({})))
    T.assert_true(not json.is_array({ a = 1 }))
    T.assert_true(not json.is_array(json.object({})))
  end)
end
