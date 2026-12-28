-- @bench luajit=compatible
-- Doc 89 F2: Pure prefix before the alternate arm, with 30 straight-line steps.

local function inner(t, n)
    local s = 0
    for i = 1, n do
        s = s + t[i]
    end
    return s
end

local t = {}
for i = 1, 200 do
    t[i] = i
end
local G = { c = 0 }

local function frame(k)
    local s = inner(t, 100)
    local x = s + k
    local q = x * 3
    if k % 2 == 0 then
        x = x + inner(t, 99)
    else
        x = (x * 31 + 1) % 65521
        x = (x * 31 + 2) % 65521
        x = (x * 31 + 3) % 65521
        x = (x * 31 + 4) % 65521
        x = (x * 31 + 5) % 65521
        x = (x * 31 + 6) % 65521
        x = (x * 31 + 7) % 65521
        x = (x * 31 + 8) % 65521
        x = (x * 31 + 9) % 65521
        x = (x * 31 + 10) % 65521
        x = (x * 31 + 11) % 65521
        x = (x * 31 + 12) % 65521
        x = (x * 31 + 13) % 65521
        x = (x * 31 + 14) % 65521
        x = (x * 31 + 15) % 65521
        x = (x * 31 + 16) % 65521
        x = (x * 31 + 17) % 65521
        x = (x * 31 + 18) % 65521
        x = (x * 31 + 19) % 65521
        x = (x * 31 + 20) % 65521
        x = (x * 31 + 21) % 65521
        x = (x * 31 + 22) % 65521
        x = (x * 31 + 23) % 65521
        x = (x * 31 + 24) % 65521
        x = (x * 31 + 25) % 65521
        x = (x * 31 + 26) % 65521
        x = (x * 31 + 27) % 65521
        x = (x * 31 + 28) % 65521
        x = (x * 31 + 29) % 65521
        x = (x * 31 + 30) % 65521
        G.c = G.c + q
    end
    return x
end

local a = 0
for r = 1, 200 do
    for k = 1, 1000 do
        a = a + frame(k)
    end
end
print(a, G.c)
