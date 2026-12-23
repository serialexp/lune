-- A store lane that widens in the middle of a run (doc 89 §6.19).
--
-- A method fills a grid from the caller's loop. The values start small and
-- outgrow the array's element lane part-way through each fill, so a guard
-- inside the inlined method fails and keeps failing from that lap on: the
-- widened store must become native code reached from inside the method, not
-- one interpreter resume per lap. The LuaJIT suite's array3d has this shape,
-- but only at sizes the board does not run.
--
-- arg[1] = cells per grid, arg[2] = grids.
-- Integer checksum, byte-identical to LuaJIT.
--
--   mahina              bench/lane_widen.lua 60000 20   # tier-0
--   mahina --jit-native bench/lane_widen.lua 60000 20   # tier-1b
--   luajit              bench/lane_widen.lua 60000 20   # reference
--
-- @bench args="60000 20" luajit=compatible

local N = tonumber(arg and arg[1]) or 60000
local M = tonumber(arg and arg[2]) or 20

local function grid_set(self, i, v)
    assert(i >= 0 and i < self.size, "i outside the grid")
    self.cells[i + 1] = v
    self.changed = true
end

local function grid_new(size)
    return {
        size = size,
        cells = {},
        changed = false,
        set = grid_set,
    }
end

local total = 0
for m = 1, M do
    local grid = grid_new(N)
    local v = m
    for i = 0, N - 1 do
        grid:set(i, v)
        v = v + 1
    end
    local cells = grid.cells
    for i = 1, N do
        total = (total + cells[i] * (i % 7)) % 1000000007
    end
end

print(total)
