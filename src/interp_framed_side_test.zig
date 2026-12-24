//! Doc 89 §6.19 (F4): side traces that start inside inlined frames.
//!
//! Every program here runs on the full harness matrix against tier 0's
//! output (`expectProgramTuned`), so what is asserted on top is the shape:
//! which framed anchors exist, that a child bound there, and that the exits
//! stopped going through a frame restore once it did.

const std = @import("std");
const interp = @import("interp.zig");
const testing = std.testing;

const Vm = interp.Vm;
const trace_mod = @import("trace.zig");
const nativegen = @import("nativegen.zig");
const util = @import("interp_testutil.zig");
const expectProgramTuned = util.expectProgramTuned;
const TraceMode = util.TraceMode;

fn executes(mode: TraceMode) bool {
    return mode == .record_execute_noopt or mode == .record_execute or mode == .record_execute_native;
}

/// What a run is expected to leave at its framed anchors.
const Want = struct {
    /// Framed anchors interned; null where the tiers' orders differ.
    anchors: ?usize = 1,
    /// Framed traces in the cache, at least.
    children: usize = 1,
    /// The most frames any of them starts in.
    depth: usize = 1,
    /// Exits that went through a frame restore, at most: the heating of each
    /// exit, and nothing after its child took over. Tier 1a adds one per
    /// burst that ends on its hop bound (`max_hops`), which `checkFramed`
    /// allows for.
    restores: u64 = 60,
    /// The most framed traces that share one anchor, at least.
    siblings: usize = 1,
};

/// The attached framed exits of every cached trace, each checked: a cached
/// framed child sits at the anchor the exit is served at, and that anchor's
/// frames are the exit's own.
fn attachedFramedExits(vm: *Vm) !usize {
    const ts = &vm.trace;
    var attached: usize = 0;
    for (ts.registry.cache.items) |t| {
        for (0..t.code.instrs.len) |i| {
            const e: u32 = @intCast(i);
            if (!t.code.exitIsFramed(e) or t.exitSideAt(e) != .attached) continue;
            const pc = t.code.exitServePc(e) orelse return error.TestAttachedWithoutAnchor;
            try testing.expect(trace_mod.isFramedAnchor(pc));
            const frames = ts.frame_anchors.framesOf(pc);
            try testing.expectEqual(t.code.exitResumePc(e).?, frames.leaf_pc);
            try testing.expect(ts.countTracesAt(.{ .proto = t.code.anchor.proto, .pc = pc, .proto_id = t.code.anchor.proto.id }) != 0);
            attached += 1;
        }
    }
    return attached;
}

/// Bursts that stopped on their hop bound in the middle of a lap, leaving the
/// rest of it to tier 0. Native code hops exit to child without one.
fn cappedBursts(vm: *Vm, mode: TraceMode) u64 {
    const max_hops = 8; // the burst cores' bound in `trace_chain.zig`
    return if (mode == .record_execute_native) 0 else vm.trace.exit_side_chains / max_hops;
}

fn checkFramed(vm: *Vm, mode: TraceMode, want: Want) !void {
    if (!executes(mode)) return;
    const ts = &vm.trace;
    var children: usize = 0;
    var depth: usize = 0;
    var siblings: usize = 0;
    for (ts.registry.cache.items) |t| {
        const framed = trace_mod.isFramedAnchor(t.code.anchor.pc);
        try testing.expectEqual(framed, !t.code.entry_frames.isEmpty());
        if (!framed) continue;
        children += 1;
        depth = @max(depth, t.code.entry_frames.len);
        siblings = @max(siblings, ts.countTracesAt(t.code.anchor));
        // It ends back in the root's frame, at a loop of the root proto.
        try testing.expectEqual(trace_mod.trace_ir.IrOp.link, t.code.instrs[t.code.instrs.len - 1].op);
    }
    const attached = try attachedFramedExits(vm);
    errdefer std.debug.print("framed ({s}): anchors={d} children={d} depth={d} siblings={d} attached={d} restores={d} refusals={d} giveups={d}\n", .{
        @tagName(mode), ts.frame_anchors.map.count(), children, depth, siblings, attached, ts.frame_restore_exits, ts.framed_refusals, ts.exit_side_giveups,
    });
    if (want.anchors) |n| try testing.expectEqual(n, ts.frame_anchors.map.count());
    try testing.expect(children >= want.children);
    try testing.expectEqual(want.depth, depth);
    try testing.expect(siblings >= want.siblings);
    try testing.expect(attached >= 1);
    try testing.expect(ts.frame_restore_exits <= want.restores + cappedBursts(vm, mode));
    if (mode == .record_execute_native and nativegen.is_x64_linux) {
        var armed: usize = 0;
        for (ts.registry.native_physical.armedLinks()) |l| {
            if (l.kind == .exit_side and trace_mod.isFramedAnchor(l.child.code.anchor.pc)) armed += 1;
        }
        try testing.expect(armed >= 1);
    }
}

fn expectFramed(comptime want: Want) fn (*Vm, TraceMode) anyerror!void {
    return struct {
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            try checkFramed(vm, mode, want);
        }
    }.inspect;
}

/// A callee whose branch goes the other way on half the laps.
const branchy =
    \\local t = { 1, 2, 3, 4 }
    \\local function f(i) if t[i % 4 + 1] > 2 then return i + 1 end return i - 1 end
    \\
;

test "doc 89 F4a: an exit in a callee at depths 1, 2 and 3 binds a child there" {
    try expectProgramTuned(branchy ++
        \\local s = 0
        \\for i = 1, 3000 do s = s + f(i) end
        \\print(s)
    , "4501500\n", .{ .inspect = expectFramed(.{ .depth = 1 }) });
    try expectProgramTuned(branchy ++
        \\local function g(i) return f(i) * 2 end
        \\local s = 0
        \\for i = 1, 3000 do s = s + g(i) end
        \\print(s)
    , "9003000\n", .{ .inspect = expectFramed(.{ .depth = 2 }) });
    try expectProgramTuned(branchy ++
        \\local function g(i) return f(i) * 2 end
        \\local function h(i) return g(i) + 3 end
        \\local s = 0
        \\for i = 1, 3000 do s = s + h(i) end
        \\print(s)
    , "9012000\n", .{ .inspect = expectFramed(.{ .depth = 3 }) });
}

test "doc 89 F4a: a method's store whose lane widens in the middle of a run binds a sibling inside the method" {
    // The array3d shape: the grid's lane changes when `v` outgrows it.
    try expectProgramTuned(
        \\local Grid = {}
        \\Grid.__index = Grid
        \\function Grid:set(x, y, v) self[1][x * 16 + y + 1] = v end
        \\local g = setmetatable({ {} }, Grid)
        \\for i = 1, 512 do g[1][i] = 0 end
        \\for r = 1, 40 do
        \\  for x = 0, 31 do
        \\    for y = 0, 15 do g:set(x, y, r * x * 60) end
        \\  end
        \\end
        \\local s = 0
        \\for i = 1, 512 do s = s + g[1][i] end
        \\print(s)
    , "19046400\n", .{ .inspect = expectFramed(.{}) });
}

test "doc 89 F4a: an exit merged into its bytecode's boundary attaches inside the callee" {
    // `b[i]` turns float on every other lap; the type guard restores the
    // boundary record at the load, in the callee's frame.
    try expectProgramTuned(
        \\local src, t = {}, {}
        \\for i = 1, 64 do src[i] = i; t[i] = 0 end
        \\src[65] = true
        \\local function put(a, b, i) a[i] = b[i] + 1; return i end
        \\local s = 0
        \\for r = 1, 200 do
        \\  if r == 60 then for i = 1, 64, 2 do src[i] = i + 0.5 end end
        \\  for i = 1, 64 do s = s + put(t, src, i) end
        \\end
        \\print(s, t[1], t[64])
    , "416000\t2.5\t65\n", .{ .inspect = expectFramed(.{}) });
}

test "doc 89 F4a: a child reads the captured variable of whichever closure it was entered for" {
    // Two closures of one proto alternate per lap, and a child compiled for
    // one runs for the other: `k` must come from the entry closure.
    try expectProgramTuned(
        \\local function mk(k) return function(i) if i % 3 == 0 then return k end return -k end end
        \\local fs = { mk(1), mk(100) }
        \\local s = 0
        \\for i = 1, 6000 do s = s + fs[i % 2 + 1](i) end
        \\print(s)
    , "-101000\n", .{ .inspect = expectFramed(.{}) });
}

test "doc 89 F4a: one leaf pc reached through two call sites has two anchors" {
    try expectProgramTuned(branchy ++
        \\local s = 0
        \\for i = 1, 3000 do
        \\  s = s + f(i)
        \\  s = s - f(i + 1) * 2
        \\end
        \\print(s)
    , "-4507500\n", .{ .inspect = expectFramed(.{ .anchors = 2, .children = 2 }) });
}

test "doc 89 F4a: one child serves the exits of two parents with the same frames" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            try checkFramed(vm, mode, .{});
            // The loop's root and the continuation of `i % 5 == 0` each
            // inline `f` at the same call.
            try testing.expect(try attachedFramedExits(vm) >= 2);
        }
    };
    // `f`'s branch goes one way on six laps of seven, so both parents record
    // the same side of it and leave for the same pc.
    try expectProgramTuned(
        \\local function f(i) if i % 7 == 3 then return i + 1 end return i - 1 end
        \\local s = 0
        \\for i = 1, 6000 do
        \\  local k = 1
        \\  if i % 5 == 0 then k = 2 end
        \\  s = s + f(i) * k
        \\end
        \\print(s)
    , "21600858\n", .{ .inspect = Inspect.run });
}

test "doc 89 F4a: a refused framed anchor resumes in the callee and records the sibling that fits" {
    // `y` is loaded before the branch and used only past it, so its type is
    // the child's entry guard; it alternates int and float per lap.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            try checkFramed(vm, mode, .{ .anchors = 2, .children = 2 });
            try testing.expectEqual(@as(u64, 0), vm.trace.exit_side_giveups);
        }
    };
    try expectProgramTuned(
        \\local t = { 1, 2.5 }
        \\local function f(i)
        \\  local y = t[i % 2 + 1]
        \\  if i % 3 ~= 0 then return 0 end
        \\  return y * 2
        \\end
        \\local s = 0
        \\for i = 1, 6000 do s = s + f(i) end
        \\print(s)
    , "7000\n", .{ .inspect = Inspect.run });
}

test "doc 89 F4a: a nest whose first inner loop has a framed child still elects an owner" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            try checkFramed(vm, mode, .{});
            // The region that holds the framed child's edge back to its root.
            var with_child: usize = 0;
            var it = vm.trace.region_policy.region_defs.iterator();
            while (it.next()) |e| {
                const d = e.value_ptr;
                if (d.tombstoned) continue;
                try testing.expect(!trace_mod.isFramedAnchor(d.owner.pc));
                for (d.members) |m| {
                    if (!trace_mod.isFramedAnchor(m.anchor_pc)) continue;
                    try testing.expect(d.armable);
                    with_child += 1;
                }
            }
            try testing.expect(with_child >= 1);
        }
    };
    try expectProgramTuned(branchy ++
        \\local s = 0
        \\for r = 1, 300 do
        \\  for i = 1, 20 do s = s + f(i) end
        \\  for i = 1, 20 do s = s - i end
        \\end
        \\print(s)
    , "0\n", .{ .inspect = Inspect.run });
}

test "doc 89 F4a: a framed child's own exits attach: inside the callee, and after it returned" {
    // `f`'s four ways out hang off one another inside the callee.
    try expectProgramTuned(
        \\local t = { 1, 2, 3, 4, 5 }
        \\local function f(i)
        \\  local x = t[i % 5 + 1]
        \\  if x == 1 then return 1 end
        \\  if x == 2 then return 20 end
        \\  if x == 3 then return 300 end
        \\  return x
        \\end
        \\local s = 0
        \\for i = 1, 6000 do s = s + f(i) end
        \\print(s)
    , "396000\n", .{ .inspect = expectFramed(.{ .anchors = 3, .children = 3 }) });

    // The `r > 5` test runs in the root's frame.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            try checkFramed(vm, mode, .{});
            var after: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.entry_frames.isEmpty()) continue;
                for (0..t.code.instrs.len) |i| {
                    const e: u32 = @intCast(i);
                    if (t.exitSideAt(e) == .attached and !t.code.exitIsFramed(e)) after += 1;
                }
            }
            try testing.expect(after >= 1);
        }
    };
    try expectProgramTuned(
        \\local t = { 1, 2, 3, 4, 5 }
        \\local function f(i) if t[i % 5 + 1] > 2 then return i % 7 end return i % 3 + 4 end
        \\local s = 0
        \\for i = 1, 6000 do
        \\  local r = f(i)
        \\  if r > 5 then s = s + 1 else s = s + r end
        \\end
        \\print(s)
    , "16226\n", .{ .inspect = Inspect.run });
}

test "doc 89 F4a: a framed child inlines further calls" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            try checkFramed(vm, mode, .{});
            // `h` and `k` inside the frame of `f`: `k`'s test is a guard
            // three frames deep.
            var deepest: u8 = 0;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.entry_frames.isEmpty()) continue;
                for (t.code.exit_prov) |p| switch (p.prov) {
                    .guard => |g| deepest = @max(deepest, g.inline_depth),
                    .link_terminal => {},
                };
            }
            try testing.expectEqual(@as(u8, 3), deepest);
        }
    };
    try expectProgramTuned(
        \\local t = { 1, 2, 3, 4 }
        \\local function k(x) if x < 0 then return 0 end return x * 3 end
        \\local function h(x) return k(x) + 1 end
        \\local function f(i) if t[i % 4 + 1] > 1 then return h(i) end return h(i + 1) end
        \\local s = 0
        \\for i = 1, 6000 do s = s + f(i) end
        \\print(s)
    , "54019500\n", .{ .inspect = Inspect.run });
}

test "doc 89 F4a: a framed child returns several values, and runs in a coroutine" {
    try expectProgramTuned(
        \\local t = { 1, 2, 3, 4 }
        \\local function f(i) if t[i % 4 + 1] > 2 then return i, 1 end return 2, i end
        \\local s = 0
        \\for i = 1, 3000 do local a, b = f(i); s = s + a * 2 + b end
        \\print(s)
    , "6759750\n", .{ .inspect = expectFramed(.{}) });
    try expectProgramTuned(
        \\local co = coroutine.wrap(function()
        \\  local t = { 1, 2, 3, 4 }
        \\  local function f(i) if t[i % 4 + 1] > 2 then return i + 1 end return i - 1 end
        \\  local s = 0
        \\  for i = 1, 3000 do
        \\    s = s + f(i)
        \\    if i % 1000 == 0 then coroutine.yield(s) end
        \\  end
        \\  return -s
        \\end)
        \\print(co(), co(), co(), co())
    , "500500\t2001000\t4501500\t-4501500\n", .{ .inspect = expectFramed(.{}) });
}

test "doc 89 F4a: a framed exit far from its loop's back-edge attaches" {
    // Past the exit the callee runs more than 128 bytecodes. The reach is
    // counted from the outermost call, so they do not matter.
    comptime var body: []const u8 = "";
    inline for (1..61) |i| body = body ++ std.fmt.comptimePrint("  x = x + {d}; y = y - x\n", .{i});
    try expectProgramTuned("local t = { 1, 2, 3, 4 }\n" ++
        "local function f(i)\n  local x, y = i, 0\n  if t[i % 4 + 1] > 1 then return x end\n" ++ body ++
        "  return y\nend\n" ++
        "local s = 0\nfor i = 1, 3000 do s = s + f(i) end\nprint(s)\n", "-92580000\n", .{ .inspect = expectFramed(.{}) });
}

test "doc 89 F4a: laps that end through a framed child are counted once each" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            try checkFramed(vm, mode, .{});
            var loops: usize = 0;
            var it = vm.trace.coverage.iterator();
            while (it.next()) |e| {
                if (trace_mod.anchorKind(e.key_ptr.pc) != .loop) continue;
                const cov = e.value_ptr.*;
                if (cov.traced + cov.interp < 1000) continue;
                loops += 1;
                errdefer std.debug.print("laps ({s}): traced={d} interp={d}\n", .{ @tagName(mode), cov.traced, cov.interp });
                // A lap that a trace started and tier 0 finished after a
                // frame restore is counted by both, as it is for an exit in
                // the root's own frame.
                try testing.expect(cov.traced + cov.interp <= 3000 + vm.trace.frame_restore_exits);
                try testing.expect(cov.traced >= 2900);
            }
            try testing.expectEqual(@as(usize, 1), loops);
        }
    };
    try expectProgramTuned(branchy ++
        \\local s = 0
        \\for i = 1, 3000 do s = s + f(i) end
        \\print(s)
    , "4501500\n", .{ .coverage = true, .inspect = Inspect.run });
}

test "doc 89 F4a: a framed exit whose recording cannot finish gives up" {
    // The other way through `f` runs a generic `for`, which no trace that
    // starts outside it records.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            // `i < 200` turning false binds a child; its own exit, into the
            // `for`, is the one that gives up.
            var given_up: usize = 0;
            var children: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                if (!t.code.entry_frames.isEmpty()) children += 1;
                for (0..t.code.instrs.len) |i| {
                    const e: u32 = @intCast(i);
                    if (t.code.exitIsFramed(e) and t.exitSideAt(e) == .gave_up) given_up += 1;
                }
            }
            try testing.expectEqual(@as(usize, 2), vm.trace.frame_anchors.map.count());
            try testing.expectEqual(@as(usize, 1), children);
            try testing.expectEqual(@as(usize, 1), given_up);
        }
    };
    try expectProgramTuned(
        \\local q = { a = 1, b = 2, c = 3 }
        \\local function f(i)
        \\  if i < 200 or i % 4 < 2 then return 1 end
        \\  local n = 0
        \\  for _, v in pairs(q) do n = n + v end
        \\  return n
        \\end
        \\local s = 0
        \\for i = 1, 2000 do s = s + f(i) end
        \\print(s)
    , "6500\n", .{ .inspect = Inspect.run });
}

test "doc 89 F4a: a callee that writes its captured variable keeps its count" {
    // No trace writes an inlined callee's upvalue yet, so nothing framed
    // comes of it; the count per closure shows a lap run twice or lost.
    try expectProgramTuned(
        \\local function mk()
        \\  local n = 0
        \\  return function(i) if i % 3 == 0 then n = n + 5 else n = n + 1 end return n end
        \\end
        \\local fs = { mk(), mk() }
        \\local s = 0
        \\for i = 1, 6000 do s = s + fs[i % 2 + 1](i) end
        \\print(s, fs[1](1), fs[2](1))
    , "21003000\t7001\t7001\n", .{});
}

test "doc 89 F4a: a child enters with the closures the exit ran under, whose slots the exit overwrites" {
    // `h` runs the closure `g` held when the lap began; by the exit in a
    // callee, `g`'s slot holds `o`. Natively some hop meets the ledger's
    // cap, and its yield resumes in the callee.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            try checkFramed(vm, mode, .{});
            if (mode == .record_execute_native and nativegen.is_x64_linux)
                try testing.expect(vm.trace.exit_side_yields >= 1);
        }
    };
    try expectProgramTuned(
        \\local t = { 1, 2, 3, 4, 5, 6, 7 }
        \\local function mk(k)
        \\  return function(i) if t[i % 7 + 1] > 3 then return k + i end return k - i end
        \\end
        \\local g, o = mk(1000), mk(1)
        \\local s = 0
        \\for i = 1, 6000 do
        \\  if i % 5 == 0 then
        \\    s = s + o(i)
        \\    local h = g
        \\    g = o
        \\    s = s + h(i)
        \\    o = h
        \\  else
        \\    s = s + 1
        \\  end
        \\end
        \\print(s, g(1), o(1))
    , "2228580\t999\t0\n", .{ .inspect = Inspect.run });
}

test "doc 89 F4a: a framed child links back to a generic for" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            try checkFramed(vm, mode, .{});
            // The header the child links to closes with the iterator call.
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.entry_frames.isEmpty()) continue;
                const header = t.code.instrs[t.code.instrs.len - 1].aux;
                const ext = @import("bytecode.zig").loopExtentFor(t.code.anchor.proto, @intCast(header)).?;
                try testing.expectEqual(.tfor_loop, ext.back_edge_op);
            }
        }
    };
    try expectProgramTuned(branchy ++
        \\local list = {}
        \\for i = 1, 100 do list[i] = i end
        \\local s = 0
        \\for r = 1, 40 do
        \\  for _, v in ipairs(list) do s = s + f(v) end
        \\end
        \\print(s)
    , "202000\n", .{ .inspect = Inspect.run });
}

test "doc 89 F4a: a run the ledger cap stops at a loop header goes straight back into the loop" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
            // A collection that is due goes to tier 0's dispatch instead, and
            // under GC stress one always is.
            if (vm.heap.gc_stress) return testing.expectEqual(@as(u64, 0), vm.trace.ledger_cap_reentries);
            try testing.expect(vm.trace.ledger_cap_reentries >= 1);
        }
    };
    try expectProgramTuned(branchy ++
        \\local s = 0
        \\for i = 1, 3000 do s = s + f(i) end
        \\print(s)
    , "4501500\n", .{ .inspect = Inspect.run });
}

test "doc 89 F4a: listings name a framed anchor by its place in the callee" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            const gpa = testing.allocator;
            const buf = try gpa.alloc(u8, 256 * 1024);
            defer gpa.free(buf);
            const name = blk: for (vm.trace.registry.cache.items) |t| {
                if (t.code.entry_frames.isEmpty()) continue;
                var w = @import("io.zig").Writer.fixed(buf);
                try trace_mod.writeTraceName(&w, t);
                break :blk try std.fmt.allocPrint(gpa, "main:framed#0 at f:{d}", .{t.code.entry_frames.leaf_pc});
            } else return error.TestNoFramedTrace;
            defer gpa.free(name);
            try testing.expect(std.mem.find(u8, buf[0.."trace ".len + name.len], name) != null);
            var w = @import("io.zig").Writer.fixed(buf);
            try trace_mod.writeJitStats(&w, &vm.trace, true);
            errdefer std.debug.print("{s}\n", .{w.buffered()});
            try testing.expect(std.mem.find(u8, w.buffered(), name) != null);
        }
    };
    try expectProgramTuned(branchy ++
        \\local s = 0
        \\for i = 1, 3000 do s = s + f(i) end
        \\print(s)
    , "4501500\n", .{ .coverage = true, .inspect = Inspect.run });
}

test "doc 89 F4a: a callee's closure is read from its slot before the exit writes that slot" {
    // The `i % 5` side is a continuation, whose entry values stay in the
    // slab: the exit inside `h` finds the closure in `g`'s slot, where its
    // own record puts `o`. Read after the slot writes, it would be `o`. The
    // program above cannot show it: there `o(i)` has made `h(i)`'s test.
    // The closures swap every time, so `k * i`, not a sum in which two wrong
    // ones cancel.
    try expectProgramTuned(
        \\local t = { 1, 2, 3, 4, 5, 6, 7 }
        \\local function mk(k)
        \\  return function(i) if t[i % 7 + 1] > 3 then return k * i end return k - i end
        \\end
        \\local g, o = mk(1000), mk(1)
        \\local s = 0
        \\for i = 1, 6000 do
        \\  if i % 5 == 0 then
        \\    local h = g
        \\    g = o
        \\    s = s + h(i)
        \\    o = h
        \\  else
        \\    s = s + 1
        \\  end
        \\end
        \\print(s, g(1), o(1))
    , "1028319772\t999\t0\n", .{ .inspect = expectFramed(.{}) });
}

test "doc 89 F4a: laps the ledger cap hands back to the loop are not counted twice" {
    // The re-entry at the header presents the loop's back-edge without a lap
    // behind it, so `--jit-stats` has nothing to charge tier 0 for.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            // Only native code has a ledger, and a run under GC stress never
            // re-enters (the test above).
            if (mode != .record_execute_native or !nativegen.is_x64_linux or vm.heap.gc_stress) return;
            const ts = &vm.trace;
            try testing.expect(ts.ledger_cap_reentries >= 1);
            const laps = ts.iters_traced + ts.iters_tier0_covered + ts.iters_tier0_uncovered;
            errdefer std.debug.print("{s}: {d} laps, {d} re-entries\n", .{ @tagName(mode), laps, ts.ledger_cap_reentries });
            try testing.expectEqual(@as(u64, 3000), laps);
        }
    };
    try expectProgramTuned(branchy ++
        \\local s = 0
        \\for i = 1, 3000 do s = s + f(i) end
        \\print(s)
    , "4501500\n", .{ .coverage = true, .inspect = Inspect.run });
}

/// The CLI's loop threshold: the programs below need its tiering order.
const cli_hotloop = (trace_mod.TraceConfig{}).hotloop;

test "doc 89 F4a: a frame pushed after a new fetch image runs its own code" {
    // A run ends in a framed exit's frame push while the entry has just
    // installed a patch, so the fetch images are new: the pushed frame must
    // not be given its caller's.
    try expectProgramTuned(
        \\local t = {1,2,3,4,5,6,7}
        \\local g1 = {} for i=1,64 do g1[i]=i end
        \\local rec = {x=1,y=2.5,n=0}
        \\local function mk0(k) local n = 0 return function(i, a)
        \\  local v3_412 = k - a
        \\  if t[i % 4 ] == 2 then
        \\    for j = 1, 4 do
        \\    end
        \\    do return 0.5 end
        \\  end
        \\  return rec.y
        \\end end
        \\local f0 = { mk0(1), mk0(100.5) }
        \\local function f1(i, a)
        \\    do return g1[i % 64 + 1] end
        \\end
        \\local s, w = 0, 1.5
        \\local i = 0 while i < 4000 do i = i + 1
        \\  if i % 5 == 3 then
        \\    g1[i % 64 + 1] = s
        \\  end
        \\  s = (s + f0[i % 2 + 1](i, w)) % 100003
        \\  w = f1(i, i)
        \\end
        \\print(s, w)
    , "8000\t7613.5\n", .{ .hotloop = cli_hotloop });
}

test "doc 89 F4a: a loop-carried register that holds nothing yet is not read" {
    // A phi for a register of an inlined window: on the first lap no code
    // has written the slot, and tier 1a read it anyway.
    try expectProgramTuned(
        \\local t = {1,2,3,4,5,6,7}
        \\local u = {1,2.5,3,4.25,5}
        \\local g1 = {} for i=1,64 do g1[i]=i end
        \\local rec = {x=1,y=2.5,n=0}
        \\local function f0(i, a)
        \\  if t[i % 3 + 1] == 1 then
        \\    for j = 1, 4 do
        \\      rec.y = a - a
        \\    end
        \\  end
        \\end
        \\local f1 = setmetatable({w=3}, {__index = {go = function(self, i, a)
        \\  if t[i % 7 + 1] > 5 then
        \\    for j = 1, 4 do
        \\      local v5_697 = f0(i, j)
        \\    end
        \\  end
        \\  local v3_79 = f0(i, i)
        \\  return i
        \\end}})
        \\local function f2(i, a)
        \\  if u[i % 5 + 1] > 2.7 then
        \\    local v2_187 = f1:go(i, i)
        \\    do return u[i % 5 ] end
        \\  end
        \\  if i % 11 == 3 and a ~= a + 1 and i > 4 then return f2(i // 2, 1) end
        \\end
        \\local s, w = 0, 1.5
        \\for r = 1, 22 do for i, vv in ipairs(g1) do
        \\  w = f2(i, s)
        \\      local v3_97 = f1:go(i, w)
        \\  s = (s + f1:go(i, s)) % 100003
        \\  s = (s  * f1:go(i, w)) % 100003
        \\end end
        \\print(s, w)
    , "61675\t4.25\n", .{ .hotloop = cli_hotloop });
}

test "doc 89 F4a: a framed child whose seeds no longer fit the stack is not a refusal" {
    // `leaf` heats at the bottom of the stack, then runs with its frame moved
    // up by `k` varargs until the stack is full: there the loop's trace and
    // `f`'s window still fit, and the child's entry seeds do not.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
            const ts = &vm.trace;
            errdefer std.debug.print("{s}: capacity={d} refusals={d} anchors={d} giveups={d}\n", .{ @tagName(mode), ts.seed_capacity_declines, ts.framed_refusals, ts.frame_anchors.map.count(), ts.exit_side_giveups });
            try testing.expect(ts.frame_anchors.map.count() != 0);
            try testing.expect(ts.seed_capacity_declines != 0);
            try testing.expectEqual(@as(u64, 0), ts.framed_refusals);
        }
    };
    // No GC-stress legs: each collection would walk the whole full stack.
    inline for (.{ TraceMode.record_execute_noopt, .record_execute, .record_execute_native }) |mode| {
        var buf: [64]u8 = undefined;
        var sink = @import("io.zig").Writer.fixed(&buf);
        try util.runCapturedTuned(testing.allocator,
            \\local u, v = 1, 1
            \\local function f(i) if i % 4 > 1 then return i + u end return i - v end
            \\local function leaf(...)
            \\  local f = f
            \\  local s = 0
            \\  for i = 1, 100 do s = s + f(i) end
            \\  return s
            \\end
            \\local function up(...) return (leaf(...)) end
            \\local pad = {}
            \\local function try(g, k) return g(table.unpack(pad, 1, k)) end
            \\for i = 1, 30 do leaf() end
            \\for _, g in ipairs({ leaf, up }) do
            \\  local lo, hi = 0, 65536
            \\  while hi - lo > 1 do
            \\    local k = (lo + hi) // 2
            \\    if pcall(try, g, k) then lo = k else hi = k end
            \\  end
            \\  for k = math.max(0, lo - 4), lo do assert(try(g, k) == 5050) end
            \\end
            \\print(leaf())
        , &sink, false, mode, .{ .inspect = Inspect.run });
        try testing.expectEqualStrings("5050\n", sink.buffered());
    }
}

// ---------------------------------------------------------------------------
// F4b: the same exits, inside protected calls and metamethod handlers.
// ---------------------------------------------------------------------------

const bytecode = @import("bytecode.zig");
const FrameRecord = @import("trace_snapshot.zig").FrameRecord;
const OpCode = bytecode.OpCode;

/// An inlined frame a child is expected to start in.
const EntryFrame = union(enum) {
    pcall,
    xpcall,
    /// A metamethod's frame, called for this instruction.
    meta: OpCode,
    /// The second handler of a fused `t[i][j]` (tier 0's phase 1).
    second: OpCode,
};

fn entryFrameIs(want: EntryFrame, caller: *const bytecode.Proto, f: FrameRecord) bool {
    return switch (want) {
        .pcall => f.protect == .pcall and f.cont == .none,
        .xpcall => f.protect == .xpcall and f.cont == .none,
        .meta => |op| f.cont == .finish_op and f.phase == 0 and caller.code[f.caller_pc].op == op,
        .second => |op| f.cont == .finish_op and f.phase == 1 and caller.code[f.caller_pc].op == op,
    };
}

/// Some framed trace starts in a frame `want` describes and, with `at_ret`,
/// at the `ret` of its innermost one.
fn expectEntryFrame(vm: *Vm, want: EntryFrame, at_ret: bool) !void {
    for (vm.trace.registry.cache.items) |t| {
        const entry = &t.code.entry_frames;
        if (entry.isEmpty()) continue;
        if (at_ret) switch (entry.leaf().proto.?.code[entry.leaf_pc].op) {
            .ret, .ret_close => {},
            else => continue,
        };
        var caller = t.code.anchor.proto;
        for (entry.items()) |f| {
            if (entryFrameIs(want, caller, f)) return;
            caller = f.proto.?;
        }
    }
    std.debug.print("no child starts in {any} (at its ret: {})\n", .{ want, at_ret });
    return error.TestNoSuchEntryFrame;
}

/// A program whose exits leave inside protected or metamethod frames.
const Handler = struct {
    name: []const u8,
    /// The frames its children start in, each in at least one of them.
    entry: []const EntryFrame,
    /// Whether those children start at the innermost frame's `ret`.
    at_ret: bool = false,
    want: Want = .{},
    /// The children allocate before they change anything. Under GC stress a
    /// collection is always due there, so they refuse every entry, and only
    /// the output is checked.
    allocates: bool = false,
    source: [:0]const u8,
    expected: []const u8,
};

fn expectHandlers(comptime cases: []const Handler) !void {
    // Every program runs, so one failure does not hide the next one's.
    var failed: ?anyerror = null;
    inline for (cases) |c| {
        const Inspect = struct {
            fn run(vm: *Vm, mode: TraceMode) !void {
                if (!executes(mode) or (c.allocates and vm.heap.gc_stress)) return;
                try checkFramed(vm, mode, c.want);
                for (c.entry) |e| try expectEntryFrame(vm, e, c.at_ret);
            }
        };
        expectProgramTuned(c.source, c.expected, .{ .inspect = Inspect.run }) catch |e| {
            std.debug.print("program {s}: {s}\n", .{ c.name, @errorName(e) });
            failed = failed orelse e;
        };
    }
    if (failed) |e| return e;
}

test "doc 89 F4b: an exit in a protected callee binds a child there, whatever the caller keeps" {
    try expectHandlers(&.{
        .{
            .name = "pcall0",
            .entry = &.{ .pcall },
            .source =
            \\local t, o = { 1, 2, 3, 4 }, { n = 0 }
            \\local function f(i) if t[i % 4 + 1] > 2 then o.n = o.n + 1 else o.n = o.n + i end end
            \\for i = 1, 3000 do pcall(f, i) end
            \\print(o.n)
            ,
            .expected = "2252250\n",
        },
        .{
            .name = "pcall1",
            .entry = &.{ .pcall },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then return i + 1 end return i - 1 end
            \\local s = 0
            \\for i = 1, 3000 do local ok = pcall(f, i); if ok then s = s + 1 end end
            \\print(s)
            ,
            .expected = "3000\n",
        },
        .{
            .name = "pcall2",
            .entry = &.{ .pcall },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then return i + 1 end return i - 1 end
            \\local s = 0
            \\for i = 1, 3000 do local ok, v = pcall(f, i); s = s + v end
            \\print(s)
            ,
            .expected = "4501500\n",
        },
        .{
            .name = "pcallall",
            .entry = &.{ .pcall },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then return i + 1 end return i - 1 end
            \\local function g(ok, v, w) if ok ~= true or w then return 0 end return v end
            \\local s = 0
            \\for i = 1, 3000 do s = s + g(pcall(f, i)) end
            \\print(s)
            ,
            .expected = "4501500\n",
        },
        .{
            .name = "xpcall0",
            .entry = &.{ .xpcall },
            .source =
            \\local t, o = { 1, 2, 3, 4 }, { n = 0 }
            \\local function f(i) if t[i % 4 + 1] > 2 then o.n = o.n + 1 else o.n = o.n + i end end
            \\local function h(e) return e end
            \\for i = 1, 3000 do xpcall(f, h, i) end
            \\print(o.n)
            ,
            .expected = "2252250\n",
        },
        .{
            .name = "xpcall1",
            .entry = &.{ .xpcall },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then return i + 1 end return i - 1 end
            \\local function h(e) return e end
            \\local s = 0
            \\for i = 1, 3000 do local ok = xpcall(f, h, i); if ok then s = s + 1 end end
            \\print(s)
            ,
            .expected = "3000\n",
        },
        .{
            .name = "xpcall2",
            .entry = &.{ .xpcall },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then return i + 1 end return i - 1 end
            \\local function h(e) return e end
            \\local s = 0
            \\for i = 1, 3000 do local ok, v = xpcall(f, h, i); s = s + v end
            \\print(s)
            ,
            .expected = "4501500\n",
        },
        .{
            .name = "xpcallall",
            .entry = &.{ .xpcall },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then return i, 1, 2 end return 5, i end
            \\local function h(e) return e end
            \\local function g(ok, a, b, c) if ok ~= true then return 0 end return a + b * 2 + (c or 7) end
            \\local s = 0
            \\for i = 1, 3000 do s = s + g(xpcall(f, h, i)) end
            \\print(s)
            ,
            .expected = "6776250\n",
        },
    });
}

test "doc 89 F4b: a protected callee's return writes the call's true where its entry did not" {
    // With `committed_exits` off the recorder leaves the call's own slot
    // alone until the return, so the `true` is `returnWiring`'s
    // `.protect_ok` alone; on, the call's entry has stored it already. The
    // loops only move it: a test of it would guard its type, and leave the
    // trace rather than show a wrong value. `prev` is the lap before's,
    // since such a trace runs its last lap again in tier 0.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            // Each of the three loops runs a trace with its call inlined.
            var ran: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                if (t.hit_count == 0) continue;
                for (t.code.instrs) |ins| {
                    if (ins.op == .guard_func) break;
                } else continue;
                ran += 1;
            }
            try testing.expect(ran >= 3);
        }
    };
    inline for (.{ false, true }) |committed| {
        try expectProgramTuned(
            \\local function f(i) return i + 1, i end
            \\local function h(e) return e end
            \\local prev, last, s
            \\for i = 1, 3000 do prev = last; last = pcall(f, i) end
            \\print(prev, last)
            \\prev, last, s = nil, nil, 0
            \\for i = 1, 3000 do local ok, v = pcall(f, i); prev = last; last = ok; s = s + v end
            \\print(prev, last, s)
            \\prev, last, s = nil, nil, 0
            \\for i = 1, 3000 do local ok, v, w = xpcall(f, h, i); prev = last; last = ok; s = s + v + w end
            \\print(prev, last, s)
        , "true\ttrue\ntrue\ttrue\t4504500\ntrue\ttrue\t9006000\n", .{ .committed_exits = committed, .inspect = Inspect.run });
    }
}

test "doc 89 F4b: an error raised past a framed exit reaches the protected call's caller" {
    try expectHandlers(&.{
        .{
            .name = "pcallerr",
            .entry = &.{ .pcall },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then if i % 500 == 3 then error('e' .. i, 0) end return i + 1 end return i - 1 end
            \\local s, m = 0, ''
            \\for i = 1, 3000 do local ok, v = pcall(f, i); if ok then s = s + v else m = m .. v end end
            \\print(s, m)
            ,
            .expected = "4493976\te3e503e1003e1503e2003e2503\n",
        },
        .{
            .name = "xpcallerr",
            .entry = &.{ .xpcall },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then if i % 500 == 3 then error('e' .. i, 0) end return i + 1 end return i - 1 end
            \\local function h(e) return e .. '!' end
            \\local s, m = 0, ''
            \\for i = 1, 3000 do local ok, v = xpcall(f, h, i); if ok then s = s + v else m = m .. v end end
            \\print(s, m)
            ,
            .expected = "4493976\te3!e503!e1003!e1503!e2003!e2503!\n",
        },
    });
}

test "doc 89 F4b: an exit in an index handler binds a child there" {
    try expectHandlers(&.{
        .{
            .name = "index",
            .entry = &.{ .{ .meta = .get_index } },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local o = setmetatable({}, { __index = function(_, k) if t[k % 4 + 1] > 2 then return k + 1 end return k - 1 end })
            \\local s = 0
            \\for i = 1, 3000 do s = s + o[i] end
            \\print(s)
            ,
            .expected = "4501500\n",
        },
        .{
            .name = "field",
            .entry = &.{ .{ .meta = .get_field } },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local n = { i = 0 }
            \\local o = setmetatable({}, { __index = function(_, k) if t[n.i % 4 + 1] > 2 then return 3 end return 5 end })
            \\local s = 0
            \\for i = 1, 3000 do n.i = i; s = s * 2 % 1009 + o.x end
            \\print(s)
            ,
            .expected = "261\n",
        },
        .{
            .name = "newindex",
            .entry = &.{ .{ .meta = .set_index } },
            .source =
            \\local t, d = { 1, 2, 3, 4 }, { n = 0 }
            \\local o = setmetatable({}, { __newindex = function(_, k, v) if t[v % 4 + 1] > 2 then d.n = d.n + v else d.n = d.n - k end end })
            \\for i = 1, 3000 do o[i] = i + 1 end
            \\print(d.n)
            ,
            .expected = "-1500\n",
        },
        .{
            .name = "newfield",
            .entry = &.{ .{ .meta = .set_field } },
            .source =
            \\local t, d = { 1, 2, 3, 4 }, { n = 0 }
            \\local o = setmetatable({}, { __newindex = function(_, k, v) if t[v % 4 + 1] > 2 then d.n = d.n + v else d.n = d.n - 1 end end })
            \\for i = 1, 3000 do o.x = i end
            \\print(d.n)
            ,
            .expected = "2249250\n",
        },
    });
}

test "doc 89 F4b: an exit in either handler of a fused double index binds a child there" {
    try expectHandlers(&.{
        .{
            .name = "get2a",
            .entry = &.{ .{ .meta = .get_index2 } },
            .source =
            \\local r = { { 1, 2, 3 }, { 40, 50, 60 } }
            \\local o = setmetatable({}, { __index = function(_, k) if k % 2 == 0 then return r[1] end return r[2] end })
            \\local s = 0
            \\for i = 1, 3000 do s = s + o[i][1 + i % 3] end
            \\print(s)
            ,
            .expected = "78000\n",
        },
        .{
            .name = "get2b",
            .entry = &.{ .{ .second = .get_index2 } },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local o = { setmetatable({}, { __index = function(_, k) if t[k % 4 + 1] > 2 then return k + 1 end return k - 1 end }) }
            \\local s = 0
            \\for i = 1, 3000 do s = s + o[1][i] end
            \\print(s)
            ,
            .expected = "4501500\n",
        },
        .{
            .name = "get2ab",
            .entry = &.{ .{ .meta = .get_index2 }, .{ .second = .get_index2 } },
            .want = .{ .anchors = 2, .children = 2 },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local row = setmetatable({}, { __index = function(_, k) if t[k % 4 + 1] > 2 then return k + 1 end return k - 1 end })
            \\local o = setmetatable({}, { __index = function(_, k) if k % 3 == 0 then return row end return row end })
            \\local s = 0
            \\for i = 1, 6000 do s = s + o[i][i] end
            \\print(s)
            ,
            .expected = "18003000\n",
        },
        .{
            .name = "set2a",
            .entry = &.{ .{ .meta = .set_index2 } },
            .want = .{ .anchors = null, .children = 2 },
            .source =
            \\local r = { { 0, 0, 0 }, { 0, 0, 0 } }
            \\local o = setmetatable({}, { __index = function(_, k) if k % 2 == 0 then return r[1] end return r[2] end })
            \\for i = 1, 3000 do o[i][1 + i % 3] = i end
            \\print(r[1][1], r[1][2], r[1][3], r[2][1], r[2][2], r[2][3])
            ,
            .expected = "3000\t2998\t2996\t2997\t2995\t2999\n",
        },
        .{
            .name = "set2b",
            .entry = &.{ .{ .second = .set_index2 } },
            .source =
            \\local t, d = { 1, 2, 3, 4 }, { n = 0 }
            \\local o = { setmetatable({}, { __newindex = function(_, k, v) if t[v % 4 + 1] > 2 then d.n = d.n + v else d.n = d.n - k end end }) }
            \\for i = 1, 3000 do o[1][i] = i + 1 end
            \\print(d.n)
            ,
            .expected = "-1500\n",
        },
    });
}

test "doc 89 F4b: an exit in a comparison's handler stores its answer" {
    try expectHandlers(&.{
        .{
            .name = "ltval",
            .entry = &.{ .{ .meta = .lt } },
            .source =
            \\local mt = {}
            \\mt.__lt = function(a, b) if a.v % 2 == 0 then return a.v < b.v end return b.v > a.v + 1 end
            \\mt.__le = function(a, b) if a.v % 2 == 0 then return a.v <= b.v end return b.v >= a.v + 1 end
            \\mt.__eq = function(a, b) if a.v % 2 == 0 then return a.v == b.v end return a.v == b.v + 1 end
            \\local a, b = setmetatable({ v = 1 }, mt), setmetatable({ v = 4 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do a.v = i % 9; local x = a < b; if x then s = s + 1 end end
            \\print(s)
            ,
            .expected = "1001\n",
        },
        .{
            .name = "eqval",
            .entry = &.{ .{ .meta = .eq } },
            .source =
            \\local mt = {}
            \\mt.__lt = function(a, b) if a.v % 2 == 0 then return a.v < b.v end return b.v > a.v + 1 end
            \\mt.__le = function(a, b) if a.v % 2 == 0 then return a.v <= b.v end return b.v >= a.v + 1 end
            \\mt.__eq = function(a, b) if a.v % 2 == 0 then return a.v == b.v end return a.v == b.v + 1 end
            \\local a, b = setmetatable({ v = 1 }, mt), setmetatable({ v = 4 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do a.v = i % 9; local x = a == b; local y = x; if y then s = s + 1 end end
            \\print(s)
            ,
            .expected = "666\n",
        },
        .{
            .name = "neval",
            .entry = &.{ .{ .meta = .ne } },
            .source =
            \\local mt = {}
            \\mt.__lt = function(a, b) if a.v % 2 == 0 then return a.v < b.v end return b.v > a.v + 1 end
            \\mt.__le = function(a, b) if a.v % 2 == 0 then return a.v <= b.v end return b.v >= a.v + 1 end
            \\mt.__eq = function(a, b) if a.v % 2 == 0 then return a.v == b.v end return a.v == b.v + 1 end
            \\local a, b = setmetatable({ v = 1 }, mt), setmetatable({ v = 4 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do a.v = i % 9; local x = a ~= b; local y = x; if y then s = s + 1 end end
            \\print(s)
            ,
            .expected = "2334\n",
        },
    });
}

test "doc 89 F4b: an exit in a comparison's handler takes the caller's branch" {
    try expectHandlers(&.{
        .{
            .name = "ltbr",
            .entry = &.{ .{ .meta = .jlt } },
            .source =
            \\local mt = {}
            \\mt.__lt = function(a, b) if a.v % 2 == 0 then return a.v < b.v end return b.v > a.v + 1 end
            \\mt.__le = function(a, b) if a.v % 2 == 0 then return a.v <= b.v end return b.v >= a.v + 1 end
            \\mt.__eq = function(a, b) if a.v % 2 == 0 then return a.v == b.v end return a.v == b.v + 1 end
            \\local a, b = setmetatable({ v = 1 }, mt), setmetatable({ v = 4 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do a.v = i % 9; if a < b then s = s + i end end
            \\print(s)
            ,
            .expected = "1502499\n",
        },
        .{
            .name = "lebr",
            .entry = &.{ .{ .meta = .jle } },
            .source =
            \\local mt = {}
            \\mt.__lt = function(a, b) if a.v % 2 == 0 then return a.v < b.v end return b.v > a.v + 1 end
            \\mt.__le = function(a, b) if a.v % 2 == 0 then return a.v <= b.v end return b.v >= a.v + 1 end
            \\mt.__eq = function(a, b) if a.v % 2 == 0 then return a.v == b.v end return a.v == b.v + 1 end
            \\local a, b = setmetatable({ v = 1 }, mt), setmetatable({ v = 4 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do a.v = i % 9; if not (a <= b) then s = s + i end end
            \\print(s)
            ,
            .expected = "1998666\n",
        },
        .{
            .name = "gtbr",
            .entry = &.{ .{ .meta = .jgt } },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local mt = {}
            \\mt.__lt = function(a, b) if b.v % 2 == 0 then return a.v < b.v end return b.v > a.v + 1 end
            \\local a, b = setmetatable({ v = 1 }, mt), setmetatable({ v = 4 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do a.v = i % 9; if a > b then s = s + i end end
            \\print(s)
            ,
            .expected = "1499499\n",
        },
        .{
            .name = "eqbr",
            .entry = &.{ .{ .meta = .jeq } },
            .source =
            \\local mt = {}
            \\mt.__lt = function(a, b) if a.v % 2 == 0 then return a.v < b.v end return b.v > a.v + 1 end
            \\mt.__le = function(a, b) if a.v % 2 == 0 then return a.v <= b.v end return b.v >= a.v + 1 end
            \\mt.__eq = function(a, b) if a.v % 2 == 0 then return a.v == b.v end return a.v == b.v + 1 end
            \\local a, b = setmetatable({ v = 1 }, mt), setmetatable({ v = 4 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do a.v = i % 9; if a == b then s = s + i end end
            \\print(s)
            ,
            .expected = "998001\n",
        },
        .{
            .name = "nebr",
            .entry = &.{ .{ .meta = .jeq } },
            .source =
            \\local mt = {}
            \\mt.__lt = function(a, b) if a.v % 2 == 0 then return a.v < b.v end return b.v > a.v + 1 end
            \\mt.__le = function(a, b) if a.v % 2 == 0 then return a.v <= b.v end return b.v >= a.v + 1 end
            \\mt.__eq = function(a, b) if a.v % 2 == 0 then return a.v == b.v end return a.v == b.v + 1 end
            \\local a, b = setmetatable({ v = 1 }, mt), setmetatable({ v = 4 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do a.v = i % 9; if a ~= b then s = s + i end end
            \\print(s)
            ,
            .expected = "3503499\n",
        },
        .{
            .name = "backedge",
            .entry = &.{ .{ .meta = .jlt } },
            .source =
            \\local mt = {}
            \\mt.__lt = function(a, b) if a.v % 2 == 0 then return a.v < b.v end return b.v > a.v end
            \\local a, b = setmetatable({ v = 0 }, mt), setmetatable({ v = 3000 }, mt)
            \\local n = 0
            \\repeat b.v = b.v - 1; n = n + 1 until b < a
            \\print(n, a.v, b.v)
            ,
            .expected = "3001\t0\t-1\n",
        },
    });
}

test "doc 89 F4b: an exit in an operator's handler binds a child there" {
    try expectHandlers(&.{
        .{
            .name = "add",
            .entry = &.{ .{ .meta = .add } },
            .source =
            \\local mt = {}
            \\mt.__add = function(a, b) if b % 2 == 0 then return a.v + b end return a.v - b end
            \\local o = setmetatable({ v = 7 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do s = s * 3 % 1009 + (o + i) end
            \\print(s)
            ,
            .expected = "3617\n",
        },
        .{
            .name = "addk",
            .entry = &.{ .{ .meta = .mul_rk } },
            .source =
            \\local mt, n = {}, { i = 0 }
            \\mt.__mul = function(a, b) if n.i % 2 == 0 then return a.v + b end return a.v - b end
            \\local o = setmetatable({ v = 7 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do n.i = i; s = s * 3 % 1009 + (o * 5) end
            \\print(s)
            ,
            .expected = "234\n",
        },
        .{
            .name = "unm",
            .entry = &.{ .{ .meta = .neg } },
            .source =
            \\local mt = {}
            \\mt.__unm = function(a) if a.v % 2 == 0 then return a.v end return 3 end
            \\local o = setmetatable({ v = 7 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do o.v = i; s = s * 3 % 1009 + -o end
            \\print(s)
            ,
            .expected = "3555\n",
        },
        .{
            .name = "len",
            .entry = &.{ .{ .meta = .len } },
            .source =
            \\local mt = {}
            \\mt.__len = function(a) if a.v % 2 == 0 then return a.v end return 5 end
            \\local o = setmetatable({ v = 7 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do o.v = i; s = s * 3 % 1009 + #o end
            \\print(s)
            ,
            .expected = "3633\n",
        },
        .{
            .name = "bnot",
            .entry = &.{ .{ .meta = .bnot } },
            .source =
            \\local mt = {}
            \\mt.__bnot = function(a) if a.v % 2 == 0 then return a.v end return 6 end
            \\local o = setmetatable({ v = 7 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do o.v = i; s = s * 3 % 1009 + ~o end
            \\print(s)
            ,
            .expected = "3672\n",
        },
        .{
            .name = "concat",
            .entry = &.{ .{ .meta = .concat } },
            .source =
            \\local mt = {}
            \\mt.__concat = function(a, b) if a.v % 2 == 0 then return 'xy' end return 'z' end
            \\local o = setmetatable({ v = 7 }, mt)
            \\local s = 0
            \\for i = 1, 3000 do o.v = i; s = s * 3 % 1009 + #(o .. 'k') end
            \\print(s)
            ,
            .expected = "65\n",
        },
        .{
            .name = "tostr",
            .entry = &.{ .{ .meta = .tostr } },
            .allocates = true,
            .source =
            \\local o = setmetatable({ k = 0 }, { __tostring = function(o) if o.k % 2 == 0 then return 'a' end return 'bb' end })
            \\local s = 0
            \\for i = 1, 3000 do o.k = i; s = s * 3 % 1009 + #`x{o}` end
            \\print(s)
            ,
            .expected = "143\n",
        },
        .{
            .name = "tostrnum",
            .entry = &.{ .{ .meta = .tostr } },
            .allocates = true,
            .source =
            \\local o = setmetatable({ k = 0 }, { __tostring = function(o) if o.k % 2 == 0 then return 'a' end return 1234 + o.k end })
            \\local s = 0
            \\for i = 1, 3000 do o.k = i; s = s * 3 % 1009 + #`x{o}` end
            \\print(s)
            ,
            .expected = "221\n",
        },
    });
}

test "doc 89 F4b: an exit in a __close handler runs the closes below it" {
    try expectHandlers(&.{
        .{
            .name = "close",
            .entry = &.{ .{ .meta = .close } },
            .source =
            \\local t, o = { 1, 2, 3, 4 }, { n = 0 }
            \\local c = setmetatable({ k = 0 }, { __close = function(v) if t[v.k % 4 + 1] > 2 then o.n = o.n * 3 % 1009 else o.n = o.n + v.k end end })
            \\for i = 1, 3000 do c.k = i; do local x <close> = c end end
            \\print(o.n)
            ,
            .expected = "3350\n",
        },
        .{
            .name = "close2",
            .entry = &.{ .{ .meta = .close } },
            .want = .{ .anchors = 2, .children = 2 },
            .source =
            \\local t, o = { 1, 2, 3, 4 }, { n = 0 }
            \\local mt = { __close = function(v) if t[v.k % 4 + 1] > 2 then o.n = o.n * 3 % 1009 else o.n = o.n + v.k end end }
            \\local c, d = setmetatable({ k = 0 }, mt), setmetatable({ k = 0 }, mt)
            \\for i = 1, 6000 do c.k = i; d.k = i // 3; do local x <close> = c; local y <close> = d end end
            \\print(o.n)
            ,
            .expected = "8065\n",
        },
        .{
            .name = "closeret",
            .entry = &.{ .{ .meta = .ret_close } },
            .want = .{ .depth = 2 },
            .source =
            \\local t, o = { 1, 2, 3, 4 }, { n = 0 }
            \\local mt = { __close = function(v) if t[v.k % 4 + 1] > 2 then o.n = o.n * 3 % 1009 else o.n = o.n + v.k end end }
            \\local c = setmetatable({ k = 0 }, mt)
            \\local function g(i) local x <close> = c; return i * 2, 1 end
            \\local s = 0
            \\for i = 1, 3000 do c.k = i; local a, b = g(i); s = s + a + b end
            \\print(s, o.n)
            ,
            .expected = "9006000\t3350\n",
        },
        .{
            .name = "closeerr",
            .entry = &.{ .pcall, .{ .meta = .ret_close } },
            .want = .{ .anchors = null, .depth = 2 },
            .source =
            \\local t, o = { 1, 2, 3, 4 }, { n = 0 }
            \\local mt = { __close = function(v, e) if e then o.n = o.n + 1000 end if t[v.k % 4 + 1] > 2 then o.n = o.n * 3 % 1009 else o.n = o.n + v.k end end }
            \\local c = setmetatable({ k = 0 }, mt)
            \\local function g(i) local x <close> = c; if i % 700 == 5 then error('z', 0) end return i end
            \\local s = 0
            \\for i = 1, 3000 do c.k = i; local ok, a = pcall(g, i); if ok then s = s + a end end
            \\print(s, o.n)
            ,
            .expected = "4494475\t3033\n",
        },
    });
}

test "doc 89 F4b: an exit on what a handler returned resumes at its ret" {
    try expectHandlers(&.{
        // The rows' lanes alternate, which the fused read's second lookup
        // finds after the handler returned the row.
        .{
            .name = "atret",
            .entry = &.{ .{ .meta = .get_index2 } },
            .at_ret = true,
            .source =
            \\local r = { { 1, 2, 3 }, { 40.5, 50.5, 60.5 } }
            \\local o = setmetatable({}, { __index = function(_, k) return r[k % 2 + 1] end })
            \\local s = 0
            \\for i = 1, 3000 do s = s + o[i][1 + i % 3] end
            \\print(s)
            ,
            .expected = "78750\n",
        },
        // The type is already found at the handler's own load, before its
        // `ret`.
        .{
            .name = "atload",
            .entry = &.{ .{ .meta = .get_index } },
            .source =
            \\local u = { 1, 2.5 }
            \\local o = setmetatable({}, { __index = function(_, k) return u[k % 2 + 1] end })
            \\local s = 0
            \\for i = 1, 3000 do s = s + o[i] end
            \\print(s)
            ,
            .expected = "5250\n",
        },
    });
}

test "doc 89 F4b: frames of three kinds nest" {
    try expectHandlers(&.{
        .{
            .name = "mix",
            .entry = &.{ .pcall, .{ .meta = .get_index }, .{ .meta = .add } },
            .want = .{ .depth = 3 },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local add = { __add = function(a, b) if t[b.k % 4 + 1] > 2 then return a.k + b.k end return a.k - b.k end }
            \\local p, q = setmetatable({ k = 9 }, add), setmetatable({ k = 1 }, add)
            \\local o = setmetatable({}, { __index = function(_, k) q.k = k; return p + q end })
            \\local function f(i) return o[i] * 2 end
            \\local s = 0
            \\for i = 1, 3000 do local ok, v = pcall(f, i); s = s + v end
            \\print(s)
            ,
            .expected = "54000\n",
        },
        .{
            .name = "pcallget2",
            .entry = &.{ .pcall, .{ .meta = .get_index2 } },
            .want = .{ .depth = 2 },
            .source =
            \\local r = { { 1, 2, 3 }, { 40, 50, 60 } }
            \\local o = setmetatable({}, { __index = function(_, k) if k % 2 == 0 then return r[1] end return r[2] end })
            \\local function f(i) return o[i][1 + i % 3] end
            \\local s = 0
            \\for i = 1, 3000 do local ok, v = pcall(f, i); s = s + v end
            \\print(s)
            ,
            .expected = "78000\n",
        },
    });
}

test "doc 89 F4b: framed children in a coroutine" {
    try expectHandlers(&.{
        .{
            .name = "co",
            .entry = &.{ .pcall, .{ .meta = .get_index } },
            .want = .{ .anchors = 2, .children = 2 },
            .source =
            \\local co = coroutine.wrap(function()
            \\local t = { 1, 2, 3, 4 }
            \\local o = setmetatable({}, { __index = function(_, k) if t[k % 4 + 1] > 2 then return k + 1 end return k - 1 end })
            \\local function f(i) if t[i % 4 + 1] > 1 then return i end return 7 end
            \\local s = 0
            \\for i = 1, 4000 do local ok, v = pcall(f, i); s = s + o[i] + v; if i % 1000 == 0 then coroutine.yield(s) end end
            \\return -s end)
            \\print(co(), co(), co(), co(), co())
            ,
            .expected = "877250\t3504500\t7881750\t14009000\t-14009000\n",
        },
    });
}

test "doc 89 F4b: a protected callee's many results reach an outer consumer" {
    try expectHandlers(&.{
        .{
            .name = "multi_top",
            .entry = &.{ .pcall },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then return i, 1 end return 5, i end
            \\local function g(ok, a, b) if ok ~= true then return 0 end return a + b * 2 end
            \\local s = 0
            \\for i = 1, 3000 do s = s + g(pcall(f, i)) end
            \\print(s)
            ,
            .expected = "6762750\n",
        },
        .{
            .name = "multi_nested",
            .entry = &.{ .pcall },
            .want = .{ .depth = 2 },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then return i, 1 end return 5, i end
            \\local function w(i) return pcall(f, i) end
            \\local s = 0
            \\for i = 1, 3000 do local a, b, c, d = pcall(w, i); if a == true and b == true then s = s + c + d * 2 end end
            \\print(s)
            ,
            .expected = "6762750\n",
        },
        .{
            .name = "pcallret",
            .entry = &.{ .pcall },
            .want = .{ .depth = 2 },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function f(i) if t[i % 4 + 1] > 2 then return i, 1 end return 5, i end
            \\local function w(i) return pcall(f, i) end
            \\local s = 0
            \\for i = 1, 3000 do local ok, a, b = w(i); s = s + a + b * 2 end
            \\print(s)
            ,
            .expected = "6762750\n",
        },
        .{
            .name = "multi_meta",
            .entry = &.{ .{ .meta = .get_index } },
            .want = .{ .depth = 2 },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local o = setmetatable({}, { __index = function(_, k) if t[k % 4 + 1] > 2 then return k end return 3 end })
            \\local function two(i) return o[i], i end
            \\local function g(a, b) return a * 2 + b end
            \\local s = 0
            \\for i = 1, 3000 do s = s + g(two(i)) end
            \\print(s)
            ,
            .expected = "9012000\n",
        },
        .{
            .name = "multi_in_handler",
            .entry = &.{ .{ .meta = .get_index } },
            .want = .{ .depth = 2 },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function two(i) if t[i % 4 + 1] > 2 then return i, 1 end return 5, i end
            \\local function g(a, b) return a * 2 + b end
            \\local o = setmetatable({}, { __index = function(_, k) return g(two(k)) end })
            \\local s = 0
            \\for i = 1, 3000 do local ok, v = pcall(g, o[i], 1); s = s + v end
            \\print(s)
            ,
            .expected = "13540500\n",
        },
        .{
            .name = "multi_ret_pending",
            .entry = &.{ .pcall },
            .want = .{ .depth = 2 },
            .source =
            \\local t = { 1, 2, 3, 4 }
            \\local function two(i) if t[i % 4 + 1] > 2 then return i, 1 end return 5, i end
            \\local function h(k) return two(k) end
            \\local s = 0
            \\for i = 1, 6000 do local ok, v, w = pcall(h, i); s = s + v * 2 + w end
            \\print(s)
            ,
            .expected = "27037500\n",
        },
    });
}

/// F3 with F4b: an exit at a multret consumer, whose record puts the pending
/// top back, inside a frame `in` describes (null: in the root's own frame).
/// Such an exit restores the frames and the top and never binds a child.
fn expectTopRestored(comptime in: ?EntryFrame) fn (*Vm, TraceMode) anyerror!void {
    return struct {
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            try testing.expect(!vm.reg_top_pending);
            var records: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                const c = &t.code;
                for (0..c.instrs.len) |i| {
                    const e: u32 = @intCast(i);
                    const si = c.exitSnapIdx(e) orelse continue;
                    const rec = c.exit_snapshots[si - 1];
                    if (rec.top == 0) continue;
                    var caller = c.anchor.proto;
                    var found = in == null and rec.frames_len == 0;
                    for (c.exit_frames[rec.frames_begin..][0..rec.frames_len]) |f| {
                        if (in) |want| found = found or entryFrameIs(want, caller, f);
                        caller = f.proto.?;
                    }
                    if (!found) continue;
                    records += 1;
                    try testing.expect(bytecode.isMultretConsumer(caller.code[rec.resume_pc]));
                    try testing.expect(t.exitSideAt(e) != .attached);
                    if (mode == .record_execute_native and nativegen.is_x64_linux) {
                        const desc = (if (t.native == .compiled) t.native.compiled.restore else null) orelse continue;
                        for (desc.exits, desc.fired) |exit, count| {
                            if (exit.exit_instr == e and count != 0) return;
                        }
                    }
                }
            }
            errdefer std.debug.print("{s}: {d} records with a top there, none taken\n", .{ @tagName(mode), records });
            try testing.expect(records != 0);
            if (in != null) try testing.expect(vm.trace.frame_restore_exits != 0);
            if (mode == .record_execute_native and nativegen.is_x64_linux) return error.TestTopNotRestored;
        }
    }.inspect;
}

test "doc 89 F4b: an exit at a consumer inside a protected call restores the frame and its top" {
    try expectProgramTuned(
        \\local function g(i) return i, i + 1 end
        \\local n = { 0 }
        \\local function outer(fn, i, make) n[1] = n[1] + 1; local v = fn(make(i)); return v + 1 end
        \\local fs, s = {}, 0
        \\for i = 1, 99 do fs[i] = math.max end
        \\fs[100] = math.min
        \\for i = 1, 100 do local ok, v = pcall(outer, fs[i], i, g); s = s + v end
        \\print(s, n[1])
    , "5249\t100\n", .{ .inspect = expectTopRestored(.pcall) });
    // The restored frame catches what the consumer then raises.
    try expectProgramTuned(
        \\local function g(i) return i, 0 end
        \\local n = { 0 }
        \\local function outer(fn, i, make) n[1] = n[1] + 1; local v = fn(make(i)); return v + 1 end
        \\local fs, s, m = {}, 0, ''
        \\for i = 1, 99 do fs[i] = math.max end
        \\fs[100] = error
        \\for i = 1, 100 do local ok, v = pcall(outer, fs[i], i, g); if ok then s = s + v else m = m .. v end end
        \\print(s, m, n[1])
    , "5049\t100\t100\n", .{ .inspect = expectTopRestored(.pcall) });
    try expectProgramTuned(
        \\local function g(i) return i, 0 end
        \\local n = { 0 }
        \\local function outer(fn, i, make) n[1] = n[1] + 1; local v = fn(make(i)); return v + 1 end
        \\local function h(e) return -e end
        \\local fs, s, m = {}, 0, ''
        \\for i = 1, 99 do fs[i] = math.max end
        \\fs[100] = error
        \\for i = 1, 100 do local ok, v = xpcall(outer, h, fs[i], i, g); if ok then s = s + v else m = m .. v end end
        \\print(s, m, n[1])
    , "5049\t-100\t100\n", .{ .inspect = expectTopRestored(.xpcall) });
}

test "doc 89 F4b: an exit at a consumer inside a metamethod restores the frame and its top" {
    try expectProgramTuned(
        \\local function g(i) return i, i + 1 end
        \\local fs, s = {}, 0
        \\for i = 1, 99 do fs[i] = math.max end
        \\fs[100] = math.min
        \\local n = { 0 }
        \\local o = setmetatable({}, { __index = function(_, i) n[1] = n[1] + 1; local v = fs[i](g(i)); return v + 1 end })
        \\for i = 1, 100 do s = s + o[i] end
        \\print(s, n[1])
    , "5249\t100\n", .{ .inspect = expectTopRestored(.{ .meta = .get_index }) });
}

test "doc 89 F4b: a consumer of a protected call's own results restores its top" {
    // The top counts pcall's `true` and the callee's results; the outer
    // consumer is itself a `pcall` until the last lap.
    try expectProgramTuned(
        \\local function g(i) return i, i + 1 end
        \\local function h(ok, a, b) return a + b end
        \\local ps, s, n = {}, 0, { 0 }
        \\for i = 1, 2999 do ps[i] = pcall end
        \\ps[3000] = rawequal
        \\for i = 1, 3000 do
        \\  local p = ps[i]
        \\  n[1] = n[1] + 1
        \\  local ok, v = p(h, pcall(g, i))
        \\  s = s + (v or 1000)
        \\end
        \\print(s, n[1])
    , "9000999\t3000\n", .{ .inspect = expectTopRestored(null) });
}

test "doc 89 F4b: a hot exit at a consumer in protected and metamethod frames starts no child" {
    // Taken on every other lap, the exit is far past `hotexit`: nothing but
    // the rule keeps a child from starting at an instruction that reads a
    // top no side trace's entry carries.
    const Inspect = struct {
        fn run(comptime in: EntryFrame) fn (*Vm, TraceMode) anyerror!void {
            return struct {
                fn inspect(vm: *Vm, mode: TraceMode) !void {
                    if (!executes(mode)) return;
                    try expectTopRestored(in)(vm, mode);
                    try testing.expect(vm.trace.frame_restore_exits > 1000);
                    try testing.expectEqual(@as(usize, 0), vm.trace.frame_anchors.map.count());
                }
            }.inspect;
        }
    };
    const outer =
        \\local g = function(i) return i, i + 1 end
        \\local fs, n, s = { math.max, math.min }, { 0 }, 0
        \\local function outer(i) n[1] = n[1] + 1; local v = fs[i % 2 + 1](g(i)); return v + 1 end
        \\
    ;
    try expectProgramTuned(outer ++
        \\for i = 1, 3000 do local ok, v = pcall(outer, i); s = s + v end
        \\print(s, n[1])
    , "4506000\t3000\n", .{ .inspect = Inspect.run(.pcall) });
    try expectProgramTuned(outer ++
        \\local function h(e) return e end
        \\for i = 1, 3000 do local ok, v = xpcall(outer, h, i); s = s + v end
        \\print(s, n[1])
    , "4506000\t3000\n", .{ .inspect = Inspect.run(.xpcall) });
    // A plain call's frame inside the metamethod's, then the metamethod's own.
    try expectProgramTuned(outer ++
        \\local o = setmetatable({}, { __index = function(_, i) return outer(i) end })
        \\for i = 1, 3000 do s = s + o[i] end
        \\print(s, n[1])
    , "4506000\t3000\n", .{ .inspect = Inspect.run(.{ .meta = .get_index }) });
    try expectProgramTuned(
        \\local g = function(i) return i, i + 1 end
        \\local fs, n, s = { math.max, math.min }, { 0 }, 0
        \\local o = setmetatable({}, { __index = function(_, i) n[1] = n[1] + 1; local v = fs[i % 2 + 1](g(i)); return v + 1 end })
        \\for i = 1, 3000 do s = s + o[i] end
        \\print(s, n[1])
    , "4506000\t3000\n", .{ .inspect = Inspect.run(.{ .meta = .get_index }) });
}

test "doc 89 F4b: a loop back-edge whose patch goes as a recording ends on it steps its own loop" {
    // Laps that end through a child of the protected frame retire the loop's
    // root while a recording runs to the back-edge. Its commit there takes
    // the loop's entry patch off the very instruction tier 0 is about to run.
    // Tier 0 used to pick the handler before the commit, and stepped the
    // loop of patch slot 0, whose registers are tables here (fuzz seed 18445).
    try expectProgramTuned(
        \\local u = { 1, 2.5, 3, 4.25, 5 }
        \\local g1 = {}
        \\for i = 1, 64 do g1[i] = i end
        \\local function pick(ok, v, w) return v, w end
        \\local function eh(e) return e + 0.5 end
        \\local function pc(f, i, x)
        \\  local ok, v = pcall(f, i, x)
        \\  if ok then return v end
        \\  return v % 13
        \\end
        \\local function f0(i, a)
        \\  if u[i % 5 + 1] > 2.7 then
        \\    if i % 3 == 0 then g1[i % 64 + 1] = g1[i % 64 + 1] end
        \\    do return 3 end
        \\  end
        \\  return a * 0.5
        \\end
        \\local s, w = 0, 1.5
        \\for i = 1, 2500 do
        \\  if i % 2 == 1 then s = (pick(xpcall(f0, eh, i, i))) end
        \\  if i % 5 > 1 then end
        \\  s = (s + pc(f0, i, 1))
        \\  w = f0(i, w)
        \\end
        \\print(s, w)
    , "6.5\t1.5\n", .{ .hotloop = cli_hotloop });
}
