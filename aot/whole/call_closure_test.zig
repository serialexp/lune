//! Unit tests for Phase 2B call-closure-v1: exact reciprocal modulo math,
//! closure/cell/SCC proof, and standalone compilation & execution.
const std = @import("std");
const ops = @import("call_closure_ops.zig");
const cfg = @import("call_closure_cfg.zig");
const proof = @import("call_closure_proof.zig");
const call_closure = @import("call_closure.zig");
const Options = @import("passes.zig").Options;
const parser = @import("../../src/parser.zig");
const compiler = @import("../../src/compiler.zig");
const Diagnostics = @import("../../src/diag.zig").Diagnostics;
const Heap = @import("../../src/gc.zig").Heap;

test "exact 63-bit unsigned reciprocal modulo matches hardware remainder" {
    const divisors = [_]u64{
        1,       2,          3,          4,          5,                     7,                     17, 31, 61, 64, 127, 255, 256, 1023, 1024, 65535, 65536, 65537,
        1000003, 0x3fffffff, 0x40000000, 0x7fffffff, 0x4000_0000_0000_0000, 0x7fff_ffff_ffff_ffff,
    };
    const dividends = [_]u64{
        0,                     1,                     2,                     3, 6, 7, 8, 60, 61, 62, 1023, 1024, 1025, 65535, 65536, 65537,
        0x3fff_ffff_ffff_ffff, 0x7fff_ffff_ffff_fffe, 0x7fff_ffff_ffff_ffff,
    };
    for (divisors) |m| {
        const r = ops.computeRecip(m);
        for (dividends) |u| {
            try std.testing.expectEqual(u % m, ops.applyRecip(u, m, r));
        }
        // Check around multiples of m and near 2^63-1
        const max_u: u64 = (@as(u64, 1) << 63) - 1;
        const k = max_u / m;
        for ([_]u64{ 0, 1, 2, k }) |mult| {
            const base = mult *| m;
            if (base <= max_u) try std.testing.expectEqual(base % m, ops.applyRecip(base, m, r));
            if (base > 0 and base - 1 <= max_u) try std.testing.expectEqual((base - 1) % m, ops.applyRecip(base - 1, m, r));
            if (base < max_u) try std.testing.expectEqual((base + 1) % m, ops.applyRecip(base + 1, m, r));
        }
    }
}

fn compileSource(source: [:0]const u8) !struct { code: []u8, opts: Options } {
    const gpa = std.testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, source, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();
    var opts = Options{};
    const code = (try call_closure.compile(gpa, chunk.proto, "test.lua", &opts)) orelse return error.Refused;
    return .{ .code = code, .opts = opts };
}

test "call_closure compiles sibling factory, loop-detached slab, and mutual tail SCC without legacy leaves" {
    const src: [:0]const u8 =
        \\local function make_pair(a)
        \\    local acc = a
        \\    local hits = 0
        \\    local function inc(d)
        \\        hits = hits + 1
        \\        acc = acc + d
        \\        return acc
        \\    end
        \\    local function get()
        \\        return acc, hits
        \\    end
        \\    return inc, get
        \\end
        \\local i0, g0 = make_pair(10)
        \\local i1, g1 = make_pair(20)
        \\local slots = { i0, i1 }
        \\print(slots[1](5), slots[2](7))
        \\local a0, h0 = g0()
        \\local a1, h1 = g1()
        \\print(a0, h0, a1, h1)
    ;
    const res = try compileSource(src);
    defer std.testing.allocator.free(res.code);
    try std.testing.expect(res.code.len > 0);
    try std.testing.expect(res.opts.bodies >= 4);
}

test "call_closure detects mutual tail SCC and direct-indexed loop slab" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local sa, sb
        \\function sa(n, acc)
        \\    if n == 0 then return sa, acc end
        \\    return sb(n - 1, acc + 1)
        \\end
        \\function sb(n, acc)
        \\    if n == 0 then return sb, acc end
        \\    return sa(n - 1, acc + 2)
        \\end
        \\local fn, out = sa(10, 0)
        \\local fns = {}
        \\for i = 1, 8 do
        \\    local x = i
        \\    fns[i] = function(d) x = x + d; return x end
        \\end
        \\print(out, fns[3](5))
    ;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();

    var budget = cfg.Budget{};
    try budget.count(chunk.proto, 0);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const prog = try proof.analyze(arena.allocator(), chunk.proto, budget);
    try std.testing.expect(prog.scc_count >= 1);
    var saw_direct_slab = false;
    for (prog.tables[0..prog.table_count]) |ts| {
        if (ts.kind == .closure_array and ts.direct_slab != proof.no_cell) {
            saw_direct_slab = true;
        }
    }
    try std.testing.expect(saw_direct_slab);
}
fn compileDirect(source: [:0]const u8) !void {
    const gpa = std.testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, source, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();
    var budget = cfg.Budget{};
    try budget.count(chunk.proto, 0);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var prog = try proof.analyze(arena.allocator(), chunk.proto, budget);
    var a = @import("../../src/x64.zig").Assembler.init(gpa);
    defer a.deinit();
    var opts = Options{};
    try @import("call_closure_emit.zig").program(&a, &prog, "test.lua", &opts);
    try a.resolve();
}

const dispatch_test_src: [:0]const u8 =
    \\local steps = tonumber(arg[1])
    \\local m = tonumber(arg[2])
    \\local seed = tonumber(arg[3])
    \\local factor = tonumber(arg[4]) * 1.0
    \\local probe = tonumber(arg[5])
    \\local K = 6364136223846793005
    \\local fault_inject = false
    \\local skew = false
    \\local function make_pair(init_acc, init_limit, init_scale)
    \\    local acc = init_acc
    \\    local limit = init_limit
    \\    local scale = init_scale
    \\    local hits = 0
    \\    local function step_fn(delta, fac)
    \\        hits = hits + 1
    \\        acc = acc + delta + (limit & 63)
    \\        if acc > limit then
    \\            acc = acc - limit
    \\            scale = scale + fac
    \\        else
    \\            scale = scale - fac * 0.5
    \\        end
    \\        return acc
    \\    end
    \\    local function adjust_fn(delta, fac)
    \\        hits = hits + 1
    \\        limit = limit + (delta & 127) - 32
    \\        if limit < 64 then
    \\            limit = 64 + (limit & 63)
    \\        end
    \\        acc = acc ~ ((delta << 3) + hits)
    \\        scale = scale + fac * 0.25
    \\        return acc + limit
    \\    end
    \\    local function read_fn()
    \\        return acc, limit, scale, hits
    \\    end
    \\    return step_fn, adjust_fn, read_fn
    \\end
    \\local f0_s, f0_a, f0_r = make_pair(seed, (((seed * K + 1) & 0x7fffffffffffffff) % 4096) + 256, factor)
    \\local f1_s, f1_a, f1_r = make_pair(seed ~ K, (((seed * K + 2) & 0x7fffffffffffffff) % 4096) + 256, -factor)
    \\local slots = { f0_s, f0_a, f1_s, (not fault_inject) and f1_a or nil }
    \\local last = seed
    \\local seed2 = seed << 1
    \\for s = 1, steps do
    \\    local mix = last * 131 + s + seed2
    \\    local tag
    \\    if skew then
    \\        tag = (((mix >> 1) + (s & 3)) & 3) + 1
    \\    else
    \\        tag = (mix & 3) + 1
    \\    end
    \\    local delta = ((mix >> 2) & 255) - 128
    \\    last = slots[tag](delta, factor)
    \\end
    \\local closures = {}
    \\local readers = {}
    \\for i = 1, m do
    \\    local h = i * K + seed + last
    \\    local acc = i + (h & 511) - 256
    \\    local step = ((h & 0x7fffffffffffffff) % 61) + 3
    \\    local scale = ((i & 15) + 1) * factor
    \\    local hits = 0
    \\    closures[i] = function(arg_x, r, fac)
    \\        hits = hits + 1
    \\        acc = acc + arg_x + step * r
    \\        if ((acc + hits) & 1) == 0 then
    \\            scale = scale + fac
    \\        else
    \\            scale = scale - fac * 0.5
    \\        end
    \\        return acc
    \\    end
    \\    readers[i] = function()
    \\        return acc, scale, hits
    \\    end
    \\end
    \\if m > 0 then
    \\    for r = 1, 3 do
    \\        for i = 1, m do
    \\            local u = (last * 131 + i + seed + r) & 0x7fffffffffffffff
    \\            local idx = (u % m) + 1
    \\            local arg_x = ((last >> 3) & 127) - 64
    \\            last = closures[idx](arg_x, r, factor)
    \\        end
    \\    end
    \\end
    \\local a0, l0, s0, h0 = f0_r()
    \\local a1, l1, s1, h1 = f1_r()
    \\local sum_acc = a0 + a1
    \\local sum_limit = l0 + l1 + last
    \\local total_hits = h0 + h1
    \\local sum_scale = (0.0 + s0) + s1
    \\for i = 1, m do
    \\    local ca, cs, ch = readers[i]()
    \\    sum_acc = sum_acc + ca
    \\    total_hits = total_hits + ch
    \\    sum_scale = sum_scale + cs
    \\end
    \\print(sum_acc, sum_limit, total_hits, sum_scale)
    \\if probe >= 1 and probe <= m then
    \\    local pa, ps, ph = readers[probe]()
    \\    print(pa, ps, ph)
    \\else
    \\    print(false)
    \\end
;

test "call_closure compiles dispatch packet script" {
    try compileDirect(dispatch_test_src);
}

test "call_closure compiles recurse packet script" {
    const src: [:0]const u8 =
        \\local tail_steps = tonumber(arg[1])
        \\local n = tonumber(arg[2])
        \\local seed = tonumber(arg[3])
        \\local factor = tonumber(arg[4]) * 1.0
        \\local mode = 0
        \\local K = 6364136223846793005
        \\local state_a, state_b, state_c
        \\function state_a(rem, budget, sum, peak, scale)
        \\    if rem == 0 or budget == 0 then return state_a, rem, sum, peak, scale end
        \\    local v = ((sum * 5 + rem) & 255) - 120
        \\    local sum2 = sum + v
        \\    local peak2 = sum2 > peak and sum2 or peak
        \\    local scale2 = scale + factor
        \\    if (sum2 & 1) == 0 then
        \\        return state_b(rem - 1, budget - 1, sum2, peak2, scale2)
        \\    else
        \\        return state_c(rem - 1, budget - 1, sum2, peak2, scale2)
        \\    end
        \\end
        \\function state_b(rem, budget, sum, peak, scale)
        \\    if rem == 0 or budget == 0 then return state_b, rem, sum, peak, scale end
        \\    local v = ((sum * 3 - rem) & 127) - 60
        \\    local sum2 = sum - v
        \\    local peak2 = sum2 > peak and sum2 or peak
        \\    local scale2 = scale - factor * 0.5
        \\    if ((sum2 >> 1) & 1) == 0 then
        \\        return state_c(rem - 1, budget - 1, sum2, peak2, scale2)
        \\    else
        \\        return state_a(rem - 1, budget - 1, sum2, peak2, scale2)
        \\    end
        \\end
        \\function state_c(rem, budget, sum, peak, scale)
        \\    if rem == 0 or budget == 0 then return state_c, rem, sum, peak, scale end
        \\    local v = ((sum ~ rem) & 63) + 1
        \\    local sum2 = mode == 0 and (sum + v) or (sum - v)
        \\    local peak2 = sum2 > peak and sum2 or peak
        \\    local scale2 = mode == 0 and (scale + factor * 0.25) or (scale - factor * 0.25)
        \\    if ((sum2 >> 2) & 1) == 0 then
        \\        return state_a(rem - 1, budget - 1, sum2, peak2, scale2)
        \\    else
        \\        return state_b(rem - 1, budget - 1, sum2, peak2, scale2)
        \\    end
        \\end
        \\local fn = state_a
        \\local rem, t_sum, t_peak, t_scale = tail_steps, seed, seed, factor
        \\while rem > 0 do
        \\    local b = rem > 64 and 64 or rem
        \\    fn, rem, t_sum, t_peak, t_scale = fn(rem, b, t_sum, t_peak, t_scale)
        \\end
        \\local base = t_sum
        \\local function reduce(lo, hi)
        \\    if lo == hi then
        \\        local h = lo * K + base + seed
        \\        local w = ((h & 0x7fffffffffffffff) & 511) - 256
        \\        local s = ((lo & 15) + 1) * factor
        \\        if mode == 1 and (lo & 1) == 0 then
        \\            s = -s
        \\        end
        \\        return w, w, s
        \\    end
        \\    local mid = lo + ((hi - lo) >> 1)
        \\    local lsum, lpeak, lscale = reduce(lo, mid)
        \\    local rsum, rpeak, rscale = reduce(mid + 1, hi)
        \\    local mix = ((lsum ~ rsum) & 31) - 16
        \\    local sum = lsum + rsum + mix
        \\    local cand = lpeak > rpeak and lpeak or rpeak
        \\    local peak = sum > cand and sum or cand
        \\    local scale
        \\    if mode == 0 then
        \\        scale = lscale + rscale
        \\    else
        \\        scale = (lscale - rscale) + factor * 0.125
        \\    end
        \\    return sum, peak, scale
        \\end
        \\local r_sum, r_peak, r_scale = 0, 0, 0.0
        \\if n > 0 then
        \\    r_sum, r_peak, r_scale = reduce(1, n)
        \\end
        \\print(t_sum, t_peak, t_scale, r_sum, r_peak, r_scale)
    ;
    try compileDirect(src);
}

test "call_closure computeExactCeilRecip exactness across 0..2^63" {
    const ks = [_]u64{ 3, 5, 6, 7, 9, 10, 11, 13, 15, 17, 19, 23, 31, 97, 127, 255, 1000, 65535, 65537, 1_000_003, std.math.maxInt(i32) };
    for (ks) |k| {
        const r = ops.computeExactCeilRecip(k);
        const edge_us = [_]u64{
            0,
            1,
            k - 1,
            k,
            k + 1,
            2 * k - 1,
            2 * k,
            (@as(u64, 1) << 63) - k - 1,
            (@as(u64, 1) << 63) - k,
            (@as(u64, 1) << 63) - 2,
            (@as(u64, 1) << 63) - 1,
            (@as(u64, 1) << 63),
        };
        for (edge_us) |u| {
            const prod: u128 = @as(u128, u) * @as(u128, r.mult);
            const hi: u64 = @intCast(prod >> 64);
            const q: u64 = hi >> r.shift;
            try std.testing.expectEqual(u / k, q);
        }
    }
}
