-- Constrained JSON codec for the RPC layer (JSON-RPC 2.0 payloads).
--
-- Supported: null (a unique sentinel, see M.null), true/false, numbers
-- (exact integers below 2^53 and finite doubles), strings (UTF-8 passthrough
-- with the standard escapes, \uXXXX including surrogate pairs), arrays
-- (sequence tables) and objects (string-keyed tables). Rejected with nil +
-- reason instead of raising: NaN/Inf, non-string object keys, mixed or
-- sparse tables, and nesting beyond 64 - so a bad value becomes a JSON-RPC
-- error response, never a dead server.
local M = {}

local MAX_DEPTH = 64
local POW2_53 = 2 ^ 53

-- The JSON null value. A Lua table key set to nil disappears, so decoded
-- nulls become this sentinel and encoders must map it back to null.
M.null = {}

local ESCAPES = {['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b',
                 ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r',
                 ['\t'] = '\\t'}

---@param s string
---@return string json quoted, with the JSON escapes applied
local function encode_string(s)
    local parts = {'"'}
    for i = 1, #s do
        local c = s:sub(i, i)
        local e = ESCAPES[c]
        if e then
            parts[#parts + 1] = e
        elseif c < ' ' then
            parts[#parts + 1] = ('\\u%04x'):format(c:byte())
        else
            parts[#parts + 1] = c
        end
    end
    parts[#parts + 1] = '"'
    return table.concat(parts)
end

---@param cp integer code point
---@return string bytes UTF-8 encoding of `cp`
local function utf8(cp)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
    end
    if cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 4096),
                           0x80 + math.floor(cp / 64) % 64,
                           0x80 + cp % 64)
    end
    return string.char(0xF0 + math.floor(cp / 262144),
                       0x80 + math.floor(cp / 4096) % 64,
                       0x80 + math.floor(cp / 64) % 64,
                       0x80 + cp % 64)
end

---@param value any any encodable Lua value, M.null for null
---@param depth integer nesting depth of this value, 0 at the top
---@return string? json nil when the value cannot be encoded
---@return string? reason set only when `json` is nil
local function encode(value, depth)
    if depth > MAX_DEPTH then
        return nil, "nesting deeper than " .. MAX_DEPTH
    end
    local t = type(value)
    if t == "nil" then return "null" end
    if value == M.null then return "null" end
    if t == "boolean" then return value and "true" or "false" end
    if t == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            return nil, "NaN/Infinity cannot be encoded"
        end
        if value % 1 == 0 and math.abs(value) < POW2_53 then
            return ("%d"):format(value)
        end
        return ("%.17g"):format(value)
    end
    if t == "string" then return encode_string(value) end
    if t ~= "table" then return nil, "cannot encode a " .. t end
    local n = #value
    local count, has_other = 0, false
    for k in pairs(value) do
        count = count + 1
        if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then
            has_other = true
        end
    end
    if n == 0 and count == 0 then return "[]" end
    if not has_other and count == n then
        local parts = {}
        for i = 1, n do
            local e, err = encode(value[i], depth + 1)
            if not e then return nil, err end
            parts[i] = e
        end
        return "[" .. table.concat(parts, ",") .. "]"
    end
    local parts = {}
    for k, v in pairs(value) do
        if type(k) ~= "string" then
            return nil, "object keys must be strings"
        end
        local e, err = encode(v, depth + 1)
        if not e then return nil, err end
        parts[#parts + 1] = encode_string(k) .. ":" .. e
    end
    table.sort(parts)
    return "{" .. table.concat(parts, ",") .. "}"
end

---@param value any any encodable Lua value, M.null for null
---@return string? json nil when the value cannot be encoded
---@return string? reason set only when `json` is nil
function M.encode(value)
    return encode(value, 0)
end

-- ------------------------------------------------------------------ decode
local NUMBER_CHARS = {}
for _, c in ipairs({"-", "+", ".", "e", "E",
                    "0", "1", "2", "3", "4", "5", "6", "7", "8", "9"}) do
    NUMBER_CHARS[c] = true
end

-- `s` is typed `any` because a non-string input is a reported error here,
-- not a caller precondition: decode is fed whatever arrived off the wire.
---@param s any JSON text
---@return any value decoded value, M.null for null; nil on error
---@return string? reason set only when the input could not be decoded
function M.decode(s)
    if type(s) ~= "string" then return nil, "json input must be a string" end
    local pos = 1
    local depth = 0

    ---@return nil
    local function skip_ws()
        while pos <= #s do
            local c = s:sub(pos, pos)
            if c == " " or c == "\t" or c == "\n" or c == "\r" then
                pos = pos + 1
            else
                return
            end
        end
    end

    local parse_value

    ---@return string? text nil when the string is malformed
    ---@return string? reason set only when `text` is nil
    local function parse_string()
        pos = pos + 1
        local parts = {}
        while true do
            local c = s:sub(pos, pos)
            if c == "" then return nil, "unterminated string" end
            if c == '"' then pos = pos + 1; return table.concat(parts) end
            if c == "\\" then
                local e = s:sub(pos + 1, pos + 1)
                if e == "" then return nil, "truncated escape" end
                if e == '"' or e == "\\" or e == "/" then
                    parts[#parts + 1] = e
                elseif e == "b" then parts[#parts + 1] = "\b"
                elseif e == "f" then parts[#parts + 1] = "\f"
                elseif e == "n" then parts[#parts + 1] = "\n"
                elseif e == "r" then parts[#parts + 1] = "\r"
                elseif e == "t" then parts[#parts + 1] = "\t"
                elseif e == "u" then
                    local cp
                    local hex = s:sub(pos + 2, pos + 5)
                    if #hex ~= 4 then return nil, "truncated \\u escape" end
                    cp = tonumber(hex, 16)
                    if not cp then return nil, "bad \\u escape" end
                    pos = pos + 6
                    if cp >= 0xD800 and cp <= 0xDBFF then
                        if s:sub(pos, pos + 1) ~= "\\u" then
                            return nil, "unpaired surrogate"
                        end
                        local hex2 = s:sub(pos + 2, pos + 5)
                        local lo = tonumber(hex2, 16)
                        if not lo or lo < 0xDC00 or lo > 0xDFFF then
                            return nil, "bad low surrogate"
                        end
                        cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                        pos = pos + 6
                    elseif cp >= 0xDC00 and cp <= 0xDFFF then
                        return nil, "unpaired low surrogate"
                    end
                    parts[#parts + 1] = utf8(cp)
                else
                    return nil, "invalid escape '\\" .. e .. "'"
                end
                if e ~= "u" then pos = pos + 2 end
            else
                parts[#parts + 1] = c
                pos = pos + 1
            end
        end
    end

    ---@return number? value nil when the number is malformed
    ---@return string? reason set only when `value` is nil
    local function parse_number()
        local start = pos
        while pos <= #s and NUMBER_CHARS[s:sub(pos, pos)] do
            pos = pos + 1
        end
        local text = s:sub(start, pos - 1)
        if text == "" then return nil, "missing number" end
        local v = tonumber(text)
        if not v then return nil, "malformed number '" .. text .. "'" end
        if v ~= v or v == math.huge or v == -math.huge then
            return nil, "number out of range '" .. text .. "'"
        end
        return v
    end

    ---@return any value decoded value, M.null for null; nil on error
    ---@return string? reason set only when `value` is nil
    parse_value = function()
        if depth >= MAX_DEPTH then return nil, "nesting deeper than " .. MAX_DEPTH end
        skip_ws()
        local c = s:sub(pos, pos)
        if c == "" then return nil, "unexpected end of input" end
        if c == "{" then
            depth = depth + 1
            pos = pos + 1
            local obj = {}
            skip_ws()
            if s:sub(pos, pos) == "}" then
                pos = pos + 1; depth = depth - 1; return obj
            end
            while true do
                skip_ws()
                if s:sub(pos, pos) ~= '"' then
                    return nil, "object keys must be strings"
                end
                local key, kerr = parse_string()
                if not key then return nil, kerr end
                skip_ws()
                if s:sub(pos, pos) ~= ":" then return nil, "expected ':'" end
                pos = pos + 1
                local value, verr = parse_value()
                if value == nil and verr then return nil, verr end
                obj[key] = value
                skip_ws()
                local d = s:sub(pos, pos)
                if d == "," then pos = pos + 1
                elseif d == "}" then pos = pos + 1; depth = depth - 1; return obj
                else return nil, "expected ',' or '}'" end
            end
        elseif c == "[" then
            depth = depth + 1
            pos = pos + 1
            local arr = {}
            skip_ws()
            if s:sub(pos, pos) == "]" then
                pos = pos + 1; depth = depth - 1; return arr
            end
            local i = 1
            while true do
                local value, verr = parse_value()
                if value == nil and verr then return nil, verr end
                arr[i] = value
                i = i + 1
                skip_ws()
                local d = s:sub(pos, pos)
                if d == "," then pos = pos + 1
                elseif d == "]" then pos = pos + 1; depth = depth - 1; return arr
                else return nil, "expected ',' or ']'" end
            end
        elseif c == '"' then
            return parse_string()
        elseif s:sub(pos, pos + 3) == "true" then
            pos = pos + 4; return true
        elseif s:sub(pos, pos + 4) == "false" then
            pos = pos + 5; return false
        elseif s:sub(pos, pos + 3) == "null" then
            pos = pos + 4; return M.null
        else
            return parse_number()
        end
    end

    local value, err = parse_value()
    if value == nil and err then return nil, err end
    if value == M.null and err == nil then
        -- a bare null document is legal and useless; treat as value
    end
    skip_ws()
    if pos <= #s then return nil, "garbage after value" end
    return value
end

return M
