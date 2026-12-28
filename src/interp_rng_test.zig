//! Tests for `math.rng` (doc 93 Phase 1): seeded PRNG userdata, collection
//! helpers, frozen/holey table semantics, `.random_seed` record/replay, and
//! keyframe v33 capture/restore.

const std = @import("std");
const interp = @import("interp.zig");
const value = @import("value.zig");
const rng_mod = @import("rng.zig");
const keyframeser = @import("keyframeser.zig");
const util = @import("interp_testutil.zig");

const testing = std.testing;
const Vm = interp.Vm;
const Value = value.Value;
const Effect = interp.Effect;
const EffectMode = interp.EffectMode;
const RandomSeedSource = interp.RandomSeedSource;
const expectProgram = util.expectProgram;

const FixedSeed = struct {
    value: u64,
    fn seed(ctx: *anyopaque) u64 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.value;
    }
    fn source(self: *@This()) RandomSeedSource {
        return .{ .ctx = self, .seed = &@This().seed };
    }
};

fn runWithEffects(
    gpa: std.mem.Allocator,
    source: [:0]const u8,
    mode: EffectMode,
    seed_log: []const Effect,
    seed_src: ?RandomSeedSource,
) !struct { out: []u8, log: []Effect } {
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    vm.out = &sink.writer;
    vm.effect_mode = mode;
    vm.random_seed_source = seed_src;
    if (mode == .replay) {
        for (seed_log) |e| try vm.effect_log.append(gpa, e);
    }
    _ = try util.compileRun(gpa, &vm, source);
    const out = try gpa.dupe(u8, sink.writer.buffered());
    errdefer gpa.free(out);
    const log = try gpa.dupe(Effect, vm.effect_log.entries.items);
    return .{ .out = out, .log = log };
}

test "math.rng: type, tostring, determinism, and independence from math.random" {
    try expectProgram(
        \\local r1 = math.rng(42)
        \\local r2 = math.rng(42)
        \\local r3 = math.rng("general:42")
        \\local r4 = math.rng("general:42")
        \\assert(type(r1) == "userdata")
        \\local s = tostring(r1)
        \\assert(string.match(s, "^rng %(0x%x+%)$") ~= nil, "bad tostring: " .. s)
        \\assert(getmetatable(r1).__name == "rng")
        \\-- Same int seed produces identical streams; math.random does not disturb r1/r2.
        \\math.randomseed(999)
        \\local _ = math.random()
        \\for i = 1, 10 do
        \\    assert(r1:next_u64() == r2:next_u64())
        \\    assert(r1:float() == r2:float())
        \\    assert(r1:int(1, 1000) == r2:int(1, 1000))
        \\    assert(r3:next_u64() == r4:next_u64())
        \\end
        \\-- Distinct seeds diverge.
        \\assert(math.rng(1):next_u64() ~= math.rng(2):next_u64())
        \\assert(math.rng("a"):next_u64() ~= math.rng("b"):next_u64())
        \\assert(math.rng(""):next_u64() ~= math.rng("a"):next_u64())
        \\print("ok")
    , "ok\n");
}

test "math.rng: int, float, bool bounds and error paths" {
    try expectProgram(
        \\local r = math.rng(12345)
        \\for i = 1, 200 do
        \\    local f = r:float()
        \\    assert(f >= 0.0 and f < 1.0)
        \\    local a = r:int(6)
        \\    assert(a >= 1 and a <= 6)
        \\    local b = r:int(-5, 5)
        \\    assert(b >= -5 and b <= 5)
        \\end
        \\assert(r:int(7, 7) == 7)
        \\assert(r:bool(0) == false)
        \\assert(r:bool(-1) == false)
        \\assert(r:bool(1) == true)
        \\assert(r:bool(2) == true)
        \\local saw_t, saw_f = false, false
        \\for i = 1, 200 do
        \\    if r:bool() then saw_t = true else saw_f = true end
        \\end
        \\assert(saw_t and saw_f)
        \\-- Unlike math.random(0), r:int(0) raises "interval is empty".
        \\local ok0, err0 = pcall(function() return r:int(0) end)
        \\assert(not ok0 and string.find(err0, "interval is empty", 1, true))
        \\local ok1, err1 = pcall(function() return r:int(5, 2) end)
        \\assert(not ok1 and string.find(err1, "interval is empty", 1, true))
        \\local ok2, err2 = pcall(function() return r:bool(0 / 0) end)
        \\assert(not ok2 and string.find(err2, "NaN", 1, true))
        \\local ok3 = pcall(function() return math.rng(1.5) end)
        \\assert(not ok3)
        \\local ok4 = pcall(function() return math.rng(true) end)
        \\assert(not ok4)
        \\-- Full i64 range does not overflow.
        \\local x = r:int(math.mininteger, math.maxinteger)
        \\assert(math.type(x) == "integer")
        \\print("ok")
    , "ok\n");
}

test "math.rng: choice, shuffle, sample handle frozen tables, raw length, holes, and sparse/dense equivalence" {
    try expectProgram(
        \\-- Frozen table rejected by shuffle BEFORE drawing from RNG, even for #seq <= 1.
        \\for _, init in ipairs({ {}, { 1 }, { 1, 2, 3 } }) do
        \\    local frozen = table.freeze(init)
        \\    local r_tested = math.rng("freeze-check")
        \\    local r_ref = math.rng("freeze-check")
        \\    local ok, err = pcall(function() return r_tested:shuffle(frozen) end)
        \\    assert(not ok and string.find(err, "readonly", 1, true), tostring(err))
        \\    assert(r_tested:next_u64() == r_ref:next_u64(), "RNG advanced despite readonly error")
        \\end
        \\
        \\-- Raw # ignores __len metamethod on choice, shuffle, sample.
        \\local t = setmetatable({ 10, 20, 30 }, { __len = function() return 999 end })
        \\local r = math.rng(7)
        \\for i = 1, 30 do
        \\    local v = r:choice(t)
        \\    assert(v == 10 or v == 20 or v == 30)
        \\end
        \\local s = r:sample(t, 2)
        \\assert(#s == 2)
        \\local sh = r:shuffle(t)
        \\assert(sh == t and rawlen(t) == 3)
        \\
        \\-- Empty choice and out-of-range sample error.
        \\assert(not pcall(function() return r:choice({}) end))
        \\assert(not pcall(function() return r:sample({ 1, 2 }, -1) end))
        \\assert(not pcall(function() return r:sample({ 1, 2 }, 3) end))
        \\assert(#r:sample({ 1, 2 }, 0) == 0)
        \\
        \\-- Holey table: holes below border read/move as nil without crashing.
        \\local holey = { 10, 20, 30, 40 }
        \\holey[1] = nil
        \\assert(#holey == 4)
        \\local r_h = math.rng("holes")
        \\local saw_nil = false
        \\for i = 1, 100 do
        \\    if r_h:choice(holey) == nil then saw_nil = true end
        \\end
        \\assert(saw_nil)
        \\local s_h = r_h:sample(holey, 4)
        \\assert(type(s_h) == "table")
        \\r_h:shuffle(holey)
        \\
        \\-- Verify sparse (k * 4 < n) and dense (k * 4 >= n) both match exact partial Fisher-Yates
        \\-- and never mutate the input sequence.
        \\local function ref_sample(rng, seq, k)
        \\    local copy = {}
        \\    for i = 1, #seq do copy[i] = seq[i] end
        \\    local out = {}
        \\    for i = 1, k do
        \\        local j = rng:int(i, #seq)
        \\        copy[i], copy[j] = copy[j], copy[i]
        \\        out[i] = copy[i]
        \\    end
        \\    return out
        \\end
        \\for _, case in ipairs({ { 10, 5 }, { 10, 10 }, { 100, 5 }, { 1000, 7 }, { 50, 12 }, { 50, 13 } }) do
        \\    local n, k = case[1], case[2]
        \\    local seq = {}
        \\    for i = 1, n do seq[i] = i * 10 end
        \\    local ra = math.rng("sample-" .. n .. "-" .. k)
        \\    local rb = math.rng("sample-" .. n .. "-" .. k)
        \\    local got = ra:sample(seq, k)
        \\    local want = ref_sample(rb, seq, k)
        \\    assert(#got == k)
        \\    for i = 1, k do assert(got[i] == want[i]) end
        \\    assert(ra:next_u64() == rb:next_u64())
        \\    for i = 1, n do assert(seq[i] == i * 10) end
        \\end
        \\print("ok")
    , "ok\n");
}

test "math.rng(): omitted seed uses .random_seed record/replay and invalid arg logs nothing" {
    const gpa = testing.allocator;
    const src =
        \\local r = math.rng()
        \\print(r:next_u64(), r:int(1, 1000))
    ;
    var s1: FixedSeed = .{ .value = 0x1122334455667788 };
    var s2: FixedSeed = .{ .value = 0x8877665544332211 };
    const rec1 = try runWithEffects(gpa, src, .record, &.{}, s1.source());
    defer gpa.free(rec1.out);
    defer gpa.free(rec1.log);
    const rec2 = try runWithEffects(gpa, src, .record, &.{}, s2.source());
    defer gpa.free(rec2.out);
    defer gpa.free(rec2.log);

    try testing.expectEqual(@as(usize, 1), rec1.log.len);
    try testing.expectEqual(interp.EffectKind.random_seed, rec1.log[0].kind);
    try testing.expect(!std.mem.eql(u8, rec1.out, rec2.out));

    // Replay reproduces rec1 identically without a seed source.
    const rep = try runWithEffects(gpa, src, .replay, rec1.log, null);
    defer gpa.free(rep.out);
    defer gpa.free(rep.log);
    try testing.expectEqualStrings(rec1.out, rep.out);

    // Invalid arg raises BEFORE touching `.random_seed` (replay with empty log raises LuaError, not EffectLogExhausted).
    try testing.expectError(error.LuaError, runWithEffects(gpa, "local _ = math.rng(true)", .replay, &.{}, null));

    // Deterministic int/string seeds log zero effects.
    const pure = try runWithEffects(gpa, "local r = math.rng('abc'); print(r:next_u64())", .record, &.{}, s1.source());
    defer gpa.free(pure.out);
    defer gpa.free(pure.log);
    try testing.expectEqual(@as(usize, 0), pure.log.len);
}

test "math.rng: keyframe v33 capture/restore preserves state and metatable, rejects all-zero state" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const compiler = @import("compiler.zig");
    const diag = @import("diag.zig");
    const src: [:0]const u8 =
        \\r = math.rng("keyframe-test")
        \\a = r:next_u64()
        \\b = r:int(1, 1000)
        \\return a, b
    ;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    try testing.expect(!diags.hasErrors());
    var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    const snap = try keyframeser.encodeSnapshot(gpa, &vm);
    defer gpa.free(snap);

    // Restore into a fresh VM and verify re-encoding is byte-identical.
    const restored = try keyframeser.restore(gpa, snap, .{ .source = .{ .text = src } }, keyframeser.NativeRegistry.base());
    defer {
        restored.deinit();
        gpa.destroy(restored);
    }
    const snap2 = try keyframeser.encodeSnapshot(gpa, restored);
    defer gpa.free(snap2);
    try testing.expectEqualSlices(u8, snap, snap2);

    // Both VMs advance `r` identically after restore.
    var w1: std.Io.Writer.Allocating = .init(gpa);
    defer w1.deinit();
    var w2: std.Io.Writer.Allocating = .init(gpa);
    defer w2.deinit();
    vm.out = &w1.writer;
    restored.out = &w2.writer;
    const cont = "print(type(r), tostring(r), r:next_u64(), r:float(), r:int(1, 1000000))";
    try util.compileRun(gpa, &vm, cont);
    try util.compileRun(gpa, restored, cont);
    try testing.expectEqualStrings(w1.writer.buffered(), w2.writer.buffered());

    // Corrupt HeapRng with all-zero state must fail restore with error.InvalidRngState.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var decoded = try keyframeser.schema.SnapshotFile.decode(arena.allocator(), snap);
    const objs = try arena.allocator().dupe(keyframeser.schema.HeapObject, decoded.keyframe.objects);
    var mutated = false;
    for (objs) |*o| {
        switch (o.body) {
            .HeapRng => |*hr| {
                hr.s0 = 0;
                hr.s1 = 0;
                hr.s2 = 0;
                hr.s3 = 0;
                mutated = true;
            },
            else => {},
        }
    }
    decoded.keyframe.objects = objs;
    try testing.expect(mutated);
    const corrupt = try decoded.encode(gpa);
    defer gpa.free(corrupt);
    try testing.expectError(
        error.InvalidRngState,
        keyframeser.restore(gpa, corrupt, .{ .source = .{ .text = src } }, keyframeser.NativeRegistry.base()),
    );
}

test "math.rng: shared @rng and @file metatables and method tables are frozen and survive snapshot restore" {
    const gpa = testing.allocator;
    const src: [:0]const u8 =
        \\local r = math.rng(7)
        \\local rmt = getmetatable(r)
        \\assert(rmt.__name == "rng")
        \\assert(table.isfrozen(rmt) == true)
        \\assert(table.isfrozen(rmt.__index) == true)
        \\
        \\local ok1, e1 = pcall(function() rmt.__index = nil end)
        \\assert(not ok1 and e1:find("readonly", 1, true) ~= nil, tostring(e1))
        \\local ok2, e2 = pcall(rawset, rmt, "__index", nil)
        \\assert(not ok2 and e2:find("readonly", 1, true) ~= nil, tostring(e2))
        \\local ok3, e3 = pcall(function() rmt.__index.float = nil end)
        \\assert(not ok3 and e3:find("readonly", 1, true) ~= nil, tostring(e3))
        \\
        \\local fmt = getmetatable(io.stdout)
        \\assert(fmt.__name == "FILE*")
        \\assert(table.isfrozen(fmt) == true)
        \\assert(table.isfrozen(fmt.__index) == true)
        \\local ok4, e4 = pcall(function() fmt.__index = nil end)
        \\assert(not ok4 and e4:find("readonly", 1, true) ~= nil, tostring(e4))
        \\
        \\-- Subsequent RNG instances and methods keep working.
        \\r_live = math.rng(99)
        \\v1 = r_live:next_u64()
        \\return v1
    ;
    const parser = @import("parser.zig");
    const compiler = @import("compiler.zig");
    const diag = @import("diag.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    try testing.expect(!diags.hasErrors());
    var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    const snap = try keyframeser.encodeSnapshot(gpa, &vm);
    defer gpa.free(snap);
    const restored = try keyframeser.restore(gpa, snap, .{ .source = .{ .text = src } }, keyframeser.NativeRegistry.base());
    defer {
        restored.deinit();
        gpa.destroy(restored);
    }
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    restored.out = &w.writer;
    try util.compileRun(gpa, restored,
        \\assert(table.isfrozen(getmetatable(r_live)) == true)
        \\assert(type(r_live:float()) == "number")
        \\print("FROZEN_RESTORE_OK")
    );
    try testing.expectEqualStrings("FROZEN_RESTORE_OK\n", w.writer.buffered());
}
