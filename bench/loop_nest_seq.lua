-- A loop followed by a two-deep nest, all inside an outer loop.
--
-- The inner root and its loop-done continuation (the middle loop's step)
-- form a cycle. Every burst through it is short, one outer trip, and ends
-- in the first loop's own exit, so the cycle goes silent only through
-- recurrence evidence (doc 52). With committed exits that last row is a
-- `.committed` one (doc 89 review round 18: the funnel did not take it as
-- a terminal, and the nest ran 29.5% more instructions than entry replay).
--
-- arg[1] = outer trips. Integer checksum, byte-identical to LuaJIT.
--
--   mahina              bench/loop_nest_seq.lua 60000   # tier-0
--   mahina --jit-native bench/loop_nest_seq.lua 60000
-- @bench args="60000" luajit=compatible

local rounds = tonumber(arg and arg[1]) or 60000

local t = {}
for i = 1, 16 do
    t[i] = i
end
local s = 0
for r = 1, rounds do
    for i = 1, 16 do
        s = s + t[i]
    end
    for a = 1, 4 do
        local x = a
        for i = 1, 16 do
            x = x + t[i] * a
        end
        s = s + x
    end
    s = s % 1000003
end
print(s)
