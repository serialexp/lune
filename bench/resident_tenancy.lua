-- Adversarial rows for resident promoted sets (doc 88 §5, Rule #20).
--
-- A per-call cycle is a short loop whose data-dependent three-way branch
-- hops between sibling traces on every iteration, inside a function that is
-- called again and again. Doc 88 publishes such a cycle resident once its
-- streak spans calls. These modes push on the edges of that:
--
--   many K     — K distinct per-call cycles (one `load`ed proto each) called
--                round-robin. There is no cap on resident sets (doc 88 §7.3):
--                every one goes resident, and a burst pays only for the sets
--                it fired, so the cost per call must stay flat in K. No
--                promote/demote churn.
--   phase      — eight per-call cycles go resident, then the program moves
--                on to eight different ones and never calls the first eight
--                again. The new ones go resident too, so the second phase
--                runs at the first one's speed; disuse eviction later
--                reclaims the first phase's sets.
--   alternate  — one function whose branch pattern alternates between
--                calls (residues 0 <-> 1, then 0 <-> 2). Both patterns are
--                edges of the same armed sibling cycle, so one set covers
--                them: it must publish once and never churn.
--
-- arg[1] = mode, arg[2] = rounds, arg[3] = K (many only). Integer checksum,
-- byte-identical to LuaJIT (everything stays below 2^53).
--
--   mahina              bench/resident_tenancy.lua many 4000 12   # tier-0
--   mahina --jit-native bench/resident_tenancy.lua many 4000 12   # tier-1b
--   luajit              bench/resident_tenancy.lua many 4000 12   # reference
--
-- @bench args="many 4000 12" luajit=compatible name=resident_many
-- @bench args="phase 20000" luajit=compatible name=resident_phase
-- @bench args="alternate 20000" luajit=compatible name=resident_alternate

local mode = (arg and arg[1]) or "many"
local ROUNDS = tonumber(arg and arg[2]) or 4000
local K = tonumber(arg and arg[3]) or 12

local seed = 42

local function rand(n)
    seed = (seed * 16807) % 2147483647
    return seed % n
end

local N = 48
local data = {}
for i = 1, N do
    data[i] = rand(1000)
end

-- One per-call cycle, `c` baked in so every copy is its own proto.
local function cycle_src(c)
    return "local c = " .. c .. [[

return function(a)
    local s = 0
    for i = 1, #a do
        local v = a[i]
        local r = v % 3
        if r == 0 then
            s = s + v + c
        elseif r == 1 then
            s = s + 2 * v
        else
            s = s + c
        end
    end
    return s
end
]]
end

local function make_cycle(c)
    return load(cycle_src(c))()
end

local total = 0

if mode == "many" then
    local fs = {}
    for k = 1, K do
        fs[k] = make_cycle(k)
    end
    for round = 1, ROUNDS do
        for k = 1, K do
            total = (total + fs[k](data)) % 1000000007
        end
    end
elseif mode == "phase" then
    for first = 0, 8, 8 do
        local fs = {}
        for k = 1, 8 do
            fs[k] = make_cycle(first + k)
        end
        for round = 1, ROUNDS do
            for k = 1, 8 do
                total = (total + fs[k](data)) % 1000000007
            end
        end
    end
elseif mode == "alternate" then
    -- Two inputs whose residues walk different branch pairs: `even` hops
    -- 0 <-> 1, `odd` hops 0 <-> 2.
    local even, odd = {}, {}
    for i = 1, N do
        local v = data[i] - data[i] % 3
        even[i] = v + (i % 2)
        odd[i] = v + 2 * (i % 2)
    end
    local f = make_cycle(5)
    for round = 1, ROUNDS do
        local a = (round % 2 == 0) and even or odd
        total = (total + f(a)) % 1000000007
    end
else
    error("unknown mode " .. tostring(mode))
end

print(total)
