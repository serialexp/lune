-- Wide entry contracts (doc 89 §6.15, the link contract's budget row).
--
-- M distinct nests, each its own `load`ed proto: an inner loop root that
-- reads W typed locals, and a pass-through continuation (the outer loop's
-- step) that links back to it without touching any of them. The link's
-- close makes the continuation carry the root's whole contract, so every
-- one of the W slots becomes an entry guard on a trace that never reads
-- it. The cost per close must stay linear in W and small beside the
-- recording itself; with many nests the row also shows what each further
-- trace costs to record, compile and place in the region topology.
--
-- arg[1] = W (typed locals), arg[2] = M (nests), arg[3] = outer trips.
-- Integer checksum, byte-identical to LuaJIT.
--
--   mahina              bench/wide_contract.lua 32 60 1000   # tier-0
--   mahina --jit-native bench/wide_contract.lua 32 60 1000   # tier-1b
--   luajit              bench/wide_contract.lua 32 60 1000   # reference
--
-- @bench args="32 60 1000" luajit=compatible

local W = tonumber(arg and arg[1]) or 32
local M = tonumber(arg and arg[2]) or 60
local N = tonumber(arg and arg[3]) or 1000

local names, inits = {}, {}
for k = 1, W do
    names[k] = "a" .. k
    inits[k] = tostring(k)
end

-- One nest, `c` baked in so every copy is its own proto.
local function nest_src(c)
    return "local c = "
        .. c
        .. "\nreturn function(n)\n    local "
        .. table.concat(names, ", ")
        .. " = "
        .. table.concat(inits, ", ")
        .. "\n    local s = 0\n    for o = 1, n do\n        for i = 1, 8 do\n            s = s + c + "
        .. table.concat(names, " + ")
        .. "\n        end\n    end\n    return s\nend\n"
end

local total = 0
for m = 1, M do
    local f = load(nest_src(m))()
    total = (total + f(N)) % 1000000007
end

print(total)
