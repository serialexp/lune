-- A branch inside a protected call or a metamethod handler that goes the
-- other way on every second lap (doc 89 §6.19 F4b).
--
-- One loop per way an instruction can call a Lua function without being a
-- plain call: `pcall`, `xpcall`, `__index`, `__newindex`, both halves of
-- `t[i][j]`, `__add`, `__lt` in a branch, `__eq` as a value, `__close`, and
-- `__tostring` in an interpolation. In each, one of the two paths leaves the
-- loop's trace from inside the handler: that path must become native code
-- which starts there, not one interpreter resume per lap.
--
-- arg[1] = laps of each loop. LuaJIT has neither `<close>` nor interpolation.
-- Integer checksums, one line per loop.
--
--   mahina              bench/handler_branches.lua 100000   # tier-0
--   mahina --jit-native bench/handler_branches.lua 100000   # tier-1b
--
-- @bench args="100000" luajit=skip

local N = tonumber(arg and arg[1]) or 100000

local function step(i)
    if i % 2 == 0 then
        return i + 1
    else
        return i * 3
    end
end

local function handler(e)
    return e
end

do
    local s = 0
    for i = 1, N do
        local _, v = pcall(step, i)
        s = (s + v) % 1000003
    end
    print("pcall", s)
end

do
    local s = 0
    for i = 1, N do
        local _, v = xpcall(step, handler, i)
        s = (s + v) % 1000003
    end
    print("xpcall", s)
end

do
    local t = setmetatable({}, {
        __index = function(_, k)
            return step(k)
        end,
    })
    local s = 0
    for i = 1, N do
        s = (s + t[i]) % 1000003
    end
    print("__index", s)
end

do
    local sink = { n = 0 }
    local o = setmetatable(
        { sink = sink },
        {
            __newindex = function(t, _, v)
                if v % 2 == 0 then
                    t.sink.n = v
                else
                    t.sink.n = v + 1
                end
            end,
        }
    )
    for i = 1, N do
        o.x = i
    end
    print("__newindex", sink.n)
end

do
    local rows = {
        { 1, 2, 3 },
        { 4, 5, 6 },
    }
    local t = setmetatable({}, {
        __index = function(_, k)
            if k % 2 == 0 then
                return rows[1]
            else
                return rows[2]
            end
        end,
    })
    local s = 0
    for i = 1, N do
        s = (s + t[i][1 + i % 3]) % 1000003
    end
    print("t[i][j]", s)
    for i = 1, N do
        t[i][1 + i % 3] = i
    end
    print("t[i][j] = v", rows[1][1] + rows[2][2])
end

do
    local o = setmetatable(
        { v = 7 },
        {
            __add = function(a, b)
                if b % 2 == 0 then
                    return a.v + b
                else
                    return a.v - b
                end
            end,
        }
    )
    local s = 0
    for i = 1, N do
        s = (s + (o + i)) % 1000003
    end
    print("__add", s)
end

do
    local mt = {
        __lt = function(a, b)
            if a.v % 2 == 0 then
                return a.v < b.v
            else
                return b.v > a.v + 1
            end
        end,
        __eq = function(a, b)
            if a.v % 2 == 0 then
                return a.v == b.v
            else
                return a.v == b.v + 2
            end
        end,
    }
    local a, b = setmetatable({ v = 1 }, mt), setmetatable({ v = 5 }, mt)
    local s = 0
    for i = 1, N do
        a.v = i % 9
        if a < b then
            s = s + 1
        end
    end
    print("__lt", s)
    s = 0
    for i = 1, N do
        a.v = i % 9
        local same = a == b
        if same then
            s = s + 1
        end
    end
    print("__eq", s)
end

do
    local o = setmetatable(
        { k = 0, n = 0 },
        {
            __close = function(v)
                if v.k % 2 == 0 then
                    v.n = v.n + 1
                else
                    v.n = v.n + 2
                end
            end,
        }
    )
    for i = 1, N do
        o.k = i
        do
            local _ <close> = o
        end
    end
    print("__close", o.n)
end

do
    local o = setmetatable(
        { k = 0 },
        {
            __tostring = function(v)
                if v.k % 2 == 0 then
                    return "a"
                else
                    return "bb"
                end
            end,
        }
    )
    local s = 0
    for i = 1, N do
        o.k = i
        s = s + #`x{o}`
    end
    print("__tostring", s)
end
