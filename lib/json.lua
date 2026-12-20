-- Minimal but strict JSON encoder/decoder for LuaJIT (Lua 5.1).
local util = require("lib.util")

local M = {}

local null = setmetatable({}, { __tostring = function() return "null" end })
M.null = null

local object_mt = { __jsontype = "object" }
local array_mt = { __jsontype = "array" }

function M.object(t)
  return setmetatable(t or {}, object_mt)
end

function M.array(t)
  return setmetatable(t or {}, array_mt)
end

function M.is_array(t)
  if type(t) ~= "table" then return false end
  if getmetatable(t) == array_mt then return true end
  if getmetatable(t) == object_mt then return false end
  local n = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then return false end
    if k > n then n = k end
  end
  return n > 0 and n == (function()
    local c = 0
    for _ in pairs(t) do c = c + 1 end
    return c
  end)()
end

local function encode_string(s)
  s = util.sanitize_utf8(s)
  local out = { '"' }
  for i = 1, #s do
    local b = s:byte(i)
    local c = string.char(b)
    if c == '"' then out[#out + 1] = '\\"'
    elseif c == "\\" then out[#out + 1] = "\\\\"
    elseif b == 8 then out[#out + 1] = "\\b"
    elseif b == 12 then out[#out + 1] = "\\f"
    elseif b == 10 then out[#out + 1] = "\\n"
    elseif b == 13 then out[#out + 1] = "\\r"
    elseif b == 9 then out[#out + 1] = "\\t"
    elseif b < 32 then out[#out + 1] = string.format("\\u%04x", b)
    else out[#out + 1] = c end
  end
  out[#out + 1] = '"'
  return table.concat(out)
end

local function encode_number(v)
  if v ~= v or v == math.huge or v == -math.huge then
    error("json: cannot encode non-finite number", 0)
  end
  if v == math.floor(v) and math.abs(v) < 1e15 then
    if v == 0 then return "0" end
    return string.format("%.0f", v)
  end
  return tostring(v)
end

local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do
    local kt = type(k)
    if kt == "string" or kt == "number" then
      keys[#keys + 1] = k
    else
      error("json: object keys must be strings or numbers", 0)
    end
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  return keys
end

local encode_value

local function encode_table(t, pretty, depth, active)
  if active[t] then error("json: cannot encode cyclic table", 0) end
  active[t] = true
  local mt = getmetatable(t)
  local is_arr
  if mt == array_mt then
    is_arr = true
  elseif mt == object_mt then
    is_arr = false
  else
    local count, max, bad = 0, 0, false
    for k in pairs(t) do
      count = count + 1
      if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
        bad = true
      elseif k > max then
        max = k
      end
    end
    is_arr = (not bad) and count > 0 and max == count
  end

  local out = {}
  local indent = pretty and ("\n" .. string.rep("  ", depth + 1)) or ""
  local close_indent = pretty and ("\n" .. string.rep("  ", depth)) or ""
  local sep = pretty and ", " or ","

  if is_arr then
    out[#out + 1] = "["
    local first = true
    for i = 1, #t do
      if not first then out[#out + 1] = sep end
      first = false
      out[#out + 1] = indent
      out[#out + 1] = encode_value(t[i], pretty, depth + 1, active)
    end
    out[#out + 1] = close_indent .. "]"
  else
    out[#out + 1] = "{"
    local first = true
    for _, k in ipairs(sorted_keys(t)) do
      local v = t[k]
      if v ~= nil then
        if not first then out[#out + 1] = sep end
        first = false
        out[#out + 1] = indent
        out[#out + 1] = encode_string(tostring(k))
        out[#out + 1] = pretty and ": " or ":"
        out[#out + 1] = encode_value(v, pretty, depth + 1, active)
      end
    end
    out[#out + 1] = close_indent .. "}"
  end
  active[t] = nil
  return table.concat(out)
end

encode_value = function(v, pretty, depth, active)
  if depth > 200 then error("json: nesting too deep", 0) end
  local tv = type(v)
  if v == nil or v == null then return "null" end
  if tv == "boolean" then return v and "true" or "false" end
  if tv == "number" then return encode_number(v) end
  if tv == "string" then return encode_string(v) end
  if tv == "table" then return encode_table(v, pretty, depth, active) end
  error("json: cannot encode value of type " .. tv, 0)
end

function M.encode(value, pretty)
  return encode_value(value, pretty and true or false, 0, {})
end

function M.loads(str)
  local pos = 1
  local len = #str

  local function fail(msg)
    error(string.format("json: %s at byte %d", msg, pos), 0)
  end

  local function skip_ws()
    pos = str:find("[^ \t\r\n]", pos) or (len + 1)
  end

  local parse_value

  local function parse_string()
    if str:sub(pos, pos) ~= '"' then fail("expected string") end
    pos = pos + 1
    local out = {}
    while true do
      if pos > len then fail("unterminated string") end
      local b = str:byte(pos)
      if b == 34 then
        pos = pos + 1
        return table.concat(out)
      elseif b == 92 then
        pos = pos + 1
        if pos > len then fail("unterminated escape") end
        local e = str:sub(pos, pos)
        pos = pos + 1
        if e == '"' or e == "\\" or e == "/" then out[#out + 1] = e
        elseif e == "b" then out[#out + 1] = "\b"
        elseif e == "f" then out[#out + 1] = "\f"
        elseif e == "n" then out[#out + 1] = "\n"
        elseif e == "r" then out[#out + 1] = "\r"
        elseif e == "t" then out[#out + 1] = "\t"
        elseif e == "u" then
          local hex = str:sub(pos, pos + 3)
          if #hex ~= 4 or not hex:match("^%x%x%x%x$") then fail("bad unicode escape") end
          local cp = tonumber(hex, 16)
          pos = pos + 4
          if cp >= 0xD800 and cp <= 0xDBFF then
            if str:sub(pos, pos + 1) ~= "\\u" then fail("unpaired high surrogate") end
            local hex2 = str:sub(pos + 2, pos + 5)
            if #hex2 ~= 4 or not hex2:match("^%x%x%x%x$") then fail("bad unicode escape") end
            local cp2 = tonumber(hex2, 16)
            if cp2 < 0xDC00 or cp2 > 0xDFFF then fail("bad low surrogate") end
            pos = pos + 6
            cp = 0x10000 + (cp - 0xD800) * 0x400 + (cp2 - 0xDC00)
          elseif cp >= 0xDC00 and cp <= 0xDFFF then
            fail("unpaired low surrogate")
          end
          if cp < 0x80 then
            out[#out + 1] = string.char(cp)
          elseif cp < 0x800 then
            out[#out + 1] = string.char(0xC0 + math.floor(cp / 0x40), 0x80 + (cp % 0x40))
          elseif cp < 0x10000 then
            out[#out + 1] = string.char(
              0xE0 + math.floor(cp / 0x1000),
              0x80 + (math.floor(cp / 0x40) % 0x40),
              0x80 + (cp % 0x40)
            )
          else
            out[#out + 1] = string.char(
              0xF0 + math.floor(cp / 0x40000),
              0x80 + (math.floor(cp / 0x1000) % 0x40),
              0x80 + (math.floor(cp / 0x40) % 0x40),
              0x80 + (cp % 0x40)
            )
          end
        else
          fail("unknown escape")
        end
      elseif b < 32 then
        fail("control character in string")
      else
        out[#out + 1] = string.char(b)
        pos = pos + 1
      end
    end
  end

  local function parse_number()
    local start = pos
    if str:sub(pos, pos) == "-" then pos = pos + 1 end
    if pos > len then fail("bad number") end
    if str:sub(pos, pos) == "0" then
      pos = pos + 1
    elseif str:sub(pos, pos):match("[1-9]") then
      pos = pos + 1
      while pos <= len and str:sub(pos, pos):match("%d") do pos = pos + 1 end
    else
      fail("bad number")
    end
    if str:sub(pos, pos) == "." then
      pos = pos + 1
      if not str:sub(pos, pos):match("%d") then fail("bad fraction") end
      while pos <= len and str:sub(pos, pos):match("%d") do pos = pos + 1 end
    end
    local e = str:sub(pos, pos)
    if e == "e" or e == "E" then
      pos = pos + 1
      local sign = str:sub(pos, pos)
      if sign == "+" or sign == "-" then pos = pos + 1 end
      if not str:sub(pos, pos):match("%d") then fail("bad exponent") end
      while pos <= len and str:sub(pos, pos):match("%d") do pos = pos + 1 end
    end
    local n = tonumber(str:sub(start, pos - 1))
    if not n then fail("bad number") end
    if n ~= n or n == math.huge or n == -math.huge then fail("non-finite number") end
    return n
  end

  parse_value = function(depth)
    if depth > 200 then fail("nesting too deep") end
    skip_ws()
    if pos > len then fail("unexpected end of input") end
    local c = str:sub(pos, pos)
    if c == "{" then
      pos = pos + 1
      local obj = setmetatable({}, object_mt)
      skip_ws()
      if str:sub(pos, pos) == "}" then
        pos = pos + 1
        return obj
      end
      while true do
        skip_ws()
        if str:sub(pos, pos) ~= '"' then fail("expected object key") end
        local k = parse_string()
        skip_ws()
        if str:sub(pos, pos) ~= ":" then fail("expected ':'") end
        pos = pos + 1
        obj[k] = parse_value(depth + 1)
        skip_ws()
        local ch = str:sub(pos, pos)
        if ch == "}" then
          pos = pos + 1
          return obj
        elseif ch == "," then
          pos = pos + 1
        else
          fail("expected ',' or '}'")
        end
      end
    elseif c == "[" then
      pos = pos + 1
      local arr = setmetatable({}, array_mt)
      skip_ws()
      if str:sub(pos, pos) == "]" then
        pos = pos + 1
        return arr
      end
      while true do
        arr[#arr + 1] = parse_value(depth + 1)
        skip_ws()
        local ch = str:sub(pos, pos)
        if ch == "]" then
          pos = pos + 1
          return arr
        elseif ch == "," then
          pos = pos + 1
        else
          fail("expected ',' or ']'")
        end
      end
    elseif c == '"' then
      return parse_string()
    elseif c == "t" then
      if str:sub(pos, pos + 3) ~= "true" then fail("bad literal") end
      pos = pos + 4
      return true
    elseif c == "f" then
      if str:sub(pos, pos + 4) ~= "false" then fail("bad literal") end
      pos = pos + 5
      return false
    elseif c == "n" then
      if str:sub(pos, pos + 3) ~= "null" then fail("bad literal") end
      pos = pos + 4
      return null
    else
      return parse_number()
    end
  end

  local result = parse_value(0)
  skip_ws()
  if pos <= len then fail("trailing characters") end
  return result
end

function M.decode(str)
  if type(str) ~= "string" then error("json: expected string", 2) end
  return M.loads(str)
end

return M
