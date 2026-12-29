const std = @import("std");
const testing = std.testing;
const Diagnostics = @import("../../src/diag.zig").Diagnostics;
const Heap = @import("../../src/gc.zig").Heap;
const parser = @import("../../src/parser.zig");
const compiler = @import("../../src/compiler.zig");
const lay = @import("record_shape_layout.zig");
const arith = @import("record_shape_arith.zig");
const record_shape = @import("record_shape.zig");
const cfg = @import("record_shape_cfg.zig");
const proof = @import("record_shape_proof.zig");
const Options = @import("passes.zig").Options;

fn compileRecordShape(source: [:0]const u8) !?[]u8 {
    var diags = Diagnostics.init(testing.allocator);
    defer diags.deinit();
    var tree = try parser.parse(testing.allocator, source, &diags);
    defer tree.deinit();
    try testing.expect(!diags.hasErrors());
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(testing.allocator, &heap, source, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    var opts = Options{};
    return try record_shape.compile(testing.allocator, chunk.proto, "test.lua", &opts);
}

fn expectAccepted(source: [:0]const u8) !void {
    const img = (try compileRecordShape(source)) orelse return error.TestExpectedAccepted;
    testing.allocator.free(img);
}

fn expectRefused(source: [:0]const u8) !void {
    if (try compileRecordShape(source)) |img| {
        testing.allocator.free(img);
        return error.TestExpectedRefused;
    }
}

test "aot.record_shape: computeMagic exact across boundaries" {
    const divisors = [_]u64{ 3, 5, 7, 17, 31, 97, 997, 0x7fffffff, (@as(u64, 1) << 62) - 1 };
    const max_i64: u64 = @intCast(std.math.maxInt(i64));
    for (divisors) |d| {
        const m = arith.computeMagic(d);
        const samples = [_]u64{ 0, 1, 2, d - 1, d, d + 1, 2 * d - 1, 2 * d, 1000003, max_i64 - 1, max_i64 };
        for (samples) |x| {
            const hi: u64 = @intCast((@as(u128, x) * @as(u128, m.mult)) >> 64);
            const q = hi >> m.shift;
            try testing.expectEqual(x / d, q);
            try testing.expectEqual(x % d, x - q * d);
        }
    }
}

test "aot.record_shape: layout planner selects contiguous AoS vs hot/cold split" {
    // 1. Uniform pure int AoS (retained_records shape: 24 B/rec, 0 ctrl bytes).
    var aos = lay.Layout{};
    aos.field_count = 3;
    aos.fields[0] = .{ .name = "sequence", .mask = lay.int_mask, .always_written = true, .post_init_access = true };
    aos.fields[1] = .{ .name = "weight", .mask = lay.int_mask, .always_written = true, .post_init_access = true };
    aos.fields[2] = .{ .name = "balance", .mask = lay.int_mask, .always_written = true, .post_init_access = true };
    aos.plan(true);
    try testing.expect(!aos.split);
    try testing.expectEqual(@as(u16, 0), aos.ctrl_stride);
    try testing.expectEqual(@as(u16, 24), aos.total_stride);

    // 2. Selective random gather + bool + optional field -> hot/cold split (33 B/rec: 1 ctrl + 8 cold + 24 hot).
    var hc = lay.Layout{};
    hc.field_count = 5;
    hc.fields[0] = .{ .name = "id", .mask = lay.int_mask, .always_written = true, .post_init_access = true };
    hc.fields[1] = .{ .name = "score", .mask = lay.float_mask, .always_written = true, .post_init_access = true, .random_access = true };
    hc.fields[2] = .{ .name = "weight", .mask = lay.int_mask, .always_written = true, .post_init_access = true, .random_access = true };
    hc.fields[3] = .{ .name = "active", .mask = lay.bool_mask, .always_written = true, .post_init_access = true, .random_access = true };
    hc.fields[4] = .{ .name = "bonus", .mask = lay.int_mask | lay.nil_mask, .always_written = false, .post_init_access = true, .random_access = true };
    hc.plan(true);
    try testing.expect(hc.split);
    try testing.expectEqual(@as(u16, 1), hc.ctrl_stride);
    try testing.expectEqual(@as(u16, 8), hc.cold_stride);
    try testing.expectEqual(@as(u16, 24), hc.hot_stride);
    try testing.expectEqual(@as(u16, 33), hc.total_stride);

    // 3. Dynamically grown shape disables split (flat AoS for mremap).
    var dyn = hc;
    dyn.plan(false);
    try testing.expect(!dyn.split);
    try testing.expectEqual(@as(u16, 40), dyn.total_stride);

    // 4. Pure boolean shape packs into 1 byte/row.
    var pb = lay.Layout{};
    pb.field_count = 2;
    pb.fields[0] = .{ .name = "a", .mask = lay.bool_mask, .always_written = true };
    pb.fields[1] = .{ .name = "b", .mask = lay.bool_mask, .always_written = true };
    pb.plan(true);
    try testing.expect(!pb.split);
    try testing.expectEqual(@as(u16, 1), pb.total_stride);

    // 5. Multi-byte ctrl packing never straddles byte boundary on 2-bit fields.
    var wide = lay.Layout{};
    wide.field_count = 9;
    for (0..7) |i| {
        wide.fields[i] = .{ .name = "b", .mask = lay.bool_mask, .always_written = true };
    }
    wide.fields[7] = .{ .name = "ob", .mask = lay.bool_mask | lay.nil_mask, .always_written = false };
    wide.fields[8] = .{ .name = "v", .mask = lay.int_mask | lay.float_mask, .always_written = true };
    wide.plan(true);
    try testing.expectEqual(@as(u16, 2), wide.ctrl_stride);
    try testing.expectEqual(@as(u16, 1), wide.fields[7].ctrl_byte);
    try testing.expectEqual(@as(u3, 0), wide.fields[7].ctrl_shift);
}

test "aot.record_shape: accepts closed-shape record, churn, nested, swap, optional, and helper programs" {
    try expectAccepted(
        \\local n = math.floor(tonumber(arg[1]) or 0)
        \\local rows = {}
        \\for i = 1, n do rows[i] = {sequence = i, weight = i % 17, balance = 2 * i + 1} end
        \\local sum = 0
        \\for i = 1, n do local row = rows[i]; sum = sum + row.sequence + row.weight * row.balance end
        \\print(sum)
    );
    try expectAccepted(
        \\local function contribution(i)
        \\  local row = {first = i, second = i % 31, third = i + 5}
        \\  return row.first + row.second * row.third
        \\end
        \\local n = math.floor(tonumber(arg[1]) or 0)
        \\local sum = 0
        \\for i = 1, n do sum = sum + contribution(i) end
        \\print(sum)
    );
    try expectAccepted(
        \\local rec = { pos = { x = 1, y = 2 }, w = 3 }
        \\local p = rec.pos
        \\p.x = p.x + 5
        \\print(rec.pos.x, rec.pos.y, rec.w)
    );
    try expectAccepted(
        \\local r = { x = 1 }
        \\local old = r.y
        \\r.y = 2
        \\print(old, r.x, r.y)
    );
    try expectAccepted(
        \\local r = { x = -4, y = 9.0 }
        \\print(math.abs(r.x), math.sqrt(r.y))
    );
}

test "aot.record_shape: cleanly refuses out-of-domain programs" {
    // Dynamic key
    try expectRefused(
        \\local k = arg[1]
        \\local r = { a = 1 }
        \\print(r[k])
    );
    // Observable object identity (table == table)
    try expectRefused(
        \\local a = { x = 1 }
        \\local b = { x = 1 }
        \\print(a == b)
    );
    // Metatable
    try expectRefused(
        \\local r = setmetatable({ x = 1 }, {})
        \\print(r.x)
    );
    // Generic iteration (pairs / next)
    try expectRefused(
        \\local r = { a = 1, b = 2 }
        \\for k, v in pairs(r) do print(k, v) end
    );
    // Observable address via print(table) / tostring(table)
    try expectRefused(
        \\local r = { a = 1 }
        \\print(r)
    );
    try expectRefused(
        \\local r = { a = 1 }
        \\print(tostring(r))
    );
    // Recursive helper
    try expectRefused(
        \\local function f(n)
        \\  local r = { v = n }
        \\  if n <= 0 then return r.v end
        \\  return r.v + f(n - 1)
        \\end
        \\print(f(5))
    );
    // Mutating captured upvalue
    try expectRefused(
        \\local x = 0
        \\local function inc(r) x = x + r.v end
        \\inc({ v = 1 })
        \\print(x)
    );
    // Sparse hole write
    try expectRefused(
        \\local rows = {}
        \\rows[5] = { x = 1 }
        \\print(rows[5].x)
    );
    // Post-store escape of stored record
    try expectRefused(
        \\local rows = {}
        \\local r = { x = 1 }
        \\rows[1] = r
        \\r.x = 2
        \\print(rows[1].x)
    );
    // Outer-scope record stored into array inside loop (shared identity!)
    try expectRefused(
        \\local rows = {}
        \\local r = { x = 1 }
        \\for i = 1, 5 do rows[i] = r end
        \\print(rows[1].x)
    );
    // In-loop array escaping into loop-carried phi
    try expectRefused(
        \\local rows = {}
        \\for i = 1, 5 do rows[i] = { v = i } end
        \\for t = 1, 3 do
        \\  local nxt = {}
        \\  for i = 1, 5 do nxt[i] = { v = rows[i].v + 1 } end
        \\  rows = nxt
        \\end
        \\print(rows[1].v)
    );
    // Cyclic nested record
    try expectRefused(
        \\local a = { x = 1 }
        \\a.self = a
        \\print(a.x)
    );
    // String field value (outside scalar domain)
    try expectRefused(
        \\local a = { tag = "ok" }
        \\print(a.tag)
    );
    // Config record with mutated start bound (cfg.lo changed from 1 to 2 -> cannot certify 1..n fill!)
    try expectRefused(
        \\local n = tonumber(arg[1]) or 5
        \\local cfg = { lo = 1, hi = n, step = 1 }
        \\if n > 0 then cfg.lo = 2 end
        \\local rows = {}
        \\for i = cfg.lo, cfg.hi, cfg.step do rows[i] = { v = i } end
        \\print(rows[2].v)
    );
}

test "aot.record_shape: accepts config record loop bounds with helpers" {
    try expectAccepted(
        \\local function make_row(i)
        \\  return { a = i, b = i % 19 }
        \\end
        \\local function bump(row, d)
        \\  row.a = row.a + d
        \\end
        \\local n = math.floor(tonumber(arg[1]) or 0)
        \\local cfg = { lo = 1, hi = n, step = 1 }
        \\local rows = {}
        \\for i = cfg.lo, cfg.hi, cfg.step do
        \\  rows[i] = make_row(i)
        \\end
        \\local s = 0
        \\for i = cfg.lo, cfg.hi, cfg.step do
        \\  bump(rows[i], 3)
        \\  s = s + rows[i].a + rows[i].b
        \\end
        \\print(s)
    );
}

test "aot.record_shape: accepts mixed init and second loop prim_array write" {
    const src: [:0]const u8 =
        \\local n = math.floor(tonumber(arg[1]) or 0)
        \\local rows, weights = {}, {}
        \\for i = 1, n do rows[i] = { val = i }; weights[i] = i end
        \\local acc = 0
        \\for i = 1, n, 1 do
        \\  local r = rows[i]
        \\  weights[i] = weights[i] + r.val
        \\  acc = acc + weights[i]
        \\end
        \\print(acc)
    ;
    var diags = Diagnostics.init(testing.allocator);
    defer diags.deinit();
    var tree = try parser.parse(testing.allocator, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(testing.allocator, &heap, src, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();
    var budget = cfg.Budget{};
    try budget.count(chunk.proto, 0);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = proof.Context{ .mem = arena.allocator(), .budget = budget };
    const plan = try proof.Plan.build(&ctx, chunk.proto, true);
    try plan.solve(&ctx, true);
    try plan.finalize(&ctx);
    try expectAccepted(src);
}

test "aot.record_shape: accepts multi-return helpers with param and intermediate records" {
    try expectAccepted(
        \\local function step(p, k)
        \\  local mid = { a = p.x + k, b = p.y * 0.5 + 1.25 }
        \\  if p.flip then
        \\    mid.b = -mid.b
        \\  end
        \\  return mid.a + p.x, mid.b
        \\end
        \\local n = math.floor(tonumber(arg[1]) or 10)
        \\local sa, sb = 0, 0.0
        \\for i = 1, n do
        \\  local a, b = step({ x = i, y = i * 1.5, flip = (i % 2 == 0) }, i % 5)
        \\  sa = sa + a
        \\  sb = sb + b
        \\end
        \\print(sa, sb)
    );
    try expectAccepted(
        \\local function calc(p, k)
        \\  local tmp = { i = p.x * 2, f = p.y - 0.5 }
        \\  if p.neg then
        \\    tmp.f = -tmp.f
        \\    tmp.opt = tmp.f * 2.0
        \\  end
        \\  if k == 0 then
        \\    return tmp.i, tmp.f, p.neg, tmp.opt
        \\  else
        \\    return tmp.i + k, -tmp.f, not p.neg
        \\  end
        \\end
        \\local a, b, c, d = calc({ x = 5, y = 2.25, neg = true }, 0)
        \\print(a, b, c, d)
    );
}

test "aot.record_shape: accepts mixed record and scalar array init with cfg helper and OOB nil checks" {
    try expectAccepted(
        \\local function step(rows, weights, lo, hi, st)
        \\  local acc = 0
        \\  for i = lo, hi, st do
        \\    local r = rows[i]
        \\    if r ~= nil then
        \\      local prev = rows[i - 1]
        \\      local next_r = rows[i + 1]
        \\      local pv = prev ~= nil and prev.val or 0
        \\      local nv = next_r ~= nil and next_r.val or 0
        \\      weights[i] = weights[i] + r.val + pv + nv + (r.bonus or 0)
        \\      acc = acc + weights[i]
        \\    end
        \\  end
        \\  return acc
        \\end
        \\local n = math.floor(tonumber(arg[1]) or 0)
        \\local st = math.floor(tonumber(arg[2]) or 1)
        \\local rows, weights = {}, {}
        \\for i = 1, n do
        \\  local r = { val = i * 3 + 1 }
        \\  if i % 4 == 0 then r.bonus = i % 7 end
        \\  rows[i] = r
        \\  weights[i] = i % 11
        \\end
        \\local cfg = { lo = 1, hi = n, st = st }
        \\if st < 0 then cfg.lo = n; cfg.hi = 1 end
        \\print(step(rows, weights, cfg.lo, cfg.hi, cfg.st))
    );
    try expectAccepted(
        \\local n = math.floor(tonumber(arg[1]) or 0)
        \\local rows, weights = {}, {}
        \\for i = 1, n do
        \\  local r
        \\  if i % 2 == 0 then r = { val = i * 2, bonus = i % 5 } else r = { val = i + 1 } end
        \\  rows[i] = r
        \\  weights[i] = i * 3
        \\end
        \\local sum = 0
        \\for i = 1, n do sum = sum + rows[i].val + (rows[i].bonus or 0) + weights[i] end
        \\print(sum)
    );
}
