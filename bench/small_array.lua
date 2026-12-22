-- BinSchema SmallArray: a big-endian U16 count and ten big-endian U32s.
-- Use arithmetic, not Lua 5.3 bit operators or LuaJIT's bit library, so all
-- engines run the same source. The three short loops reuse dense tables.
-- @bench args="50000" luajit=compatible

local rounds = tonumber(arg[1]) or 50000
local floor = math.floor

local function decode(wire, values)
    if #wire < 2 then
        return false
    end
    local n = wire[1] * 256 + wire[2]
    if #values ~= n or #wire ~= 2 + 4 * n then
        return false
    end
    local j = 3
    for i = 1, n do
        values[i] = ((wire[j] * 256 + wire[j + 1]) * 256 + wire[j + 2]) * 256 + wire[j + 3]
        j = j + 4
    end
    return true
end

local function encode(values, wire)
    local n = #values
    if n > 65535 or #wire ~= 2 + 4 * n then
        return false
    end
    wire[1] = floor(n / 256)
    wire[2] = n % 256
    local j = 3
    for i = 1, n do
        local x = values[i]
        wire[j] = floor(x / 16777216)
        wire[j + 1] = floor(x / 65536) % 256
        wire[j + 2] = floor(x / 256) % 256
        wire[j + 3] = x % 256
        j = j + 4
    end
    return true
end

local function same(a, b)
    if #a ~= #b then
        return false
    end
    for i = 1, #a do
        if a[i] ~= b[i] then
            return false
        end
    end
    return true
end

local function zeros(n)
    local t = {}
    for i = 1, n do
        t[i] = 0
    end
    return t
end

-- Independent known answers catch a symmetric endian error in a round trip.
local sample = { 0, 2, 1, 2, 3, 4, 255, 255, 255, 255 }
local pair = zeros(2)
assert(decode(sample, pair) and pair[1] == 16909060 and pair[2] == 4294967295)
local check = zeros(10)
assert(encode(pair, check) and same(sample, check))
assert(decode({ 0, 0 }, {}) and not decode({ 0 }, {}))
assert(not decode({ 0, 2, 1, 2, 3, 4 }, pair) and not encode(pair, { 0, 0 }))

local wire, values, out = zeros(42), zeros(10), zeros(42)
assert(encode({ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, wire))
local checksum = 0
for left = rounds, 1, -1 do
    wire[3] = left % 256
    if not decode(wire, values) or not encode(values, out) or not same(wire, out) then
        error("round trip mismatch at " .. left)
    end
    checksum = (checksum + values[1]) % 1000000007
end
print(checksum)
