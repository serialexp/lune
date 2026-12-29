//! Doc 87 (joining loops across calls — Shape A glue traces): Phase 1 unit tests.
//!
//! Pins recording, finalization, tier-1a execution, walls, coarse deopt, and
//! `--jit-stats` reporting across all Phase 1 shapes (`1R1C`, `RBBC`, `1R0C`,
//! fixed-callee dynamic `return f(...)`, continuation loop-done seeds, caller
//! upvalues, and wider-target synthetic seed slot shifting).

const std = @import("std");
const testing = std.testing;
const bytecode = @import("bytecode.zig");
const interp = @import("interp.zig");
const io = @import("io.zig");
const nativegen = @import("nativegen.zig");
const trace = @import("trace.zig");
const util = @import("interp_testutil.zig");

const Vm = interp.Vm;
const TraceMode = util.TraceMode;

/// Run `source` across tier-0, tier-1a (`record_execute`), and tier-1b
/// (`record_execute_native`), asserting identical stdout on every leg and
/// invoking `inspect` on the tier-1a leg (and optionally native leg).
fn expectParity(
    source: [:0]const u8,
    inspect: ?*const fn (*Vm, TraceMode) anyerror!void,
) !void {
    return expectParityCommitted(source, inspect, (trace.TraceConfig{}).committed_exits);
}

/// `expectParity` with doc 89's committed exits set: off, a numeric `for`
/// loop-done exit stays an entry-replay one and reaches the post-loop glue
/// through `tryRunGlueTier1a` / `tryRunGlueNative` rather than the
/// exit-side glue seed.
fn expectParityCommitted(
    source: [:0]const u8,
    inspect: ?*const fn (*Vm, TraceMode) anyerror!void,
    committed_exits: bool,
) !void {
    const gpa = testing.allocator;
    var buf0: [4096]u8 = undefined;
    var w0 = io.Writer.fixed(&buf0);
    try util.runCapturedTuned(gpa, source, &w0, false, .off, .{});

    for ([_]TraceMode{ .record_execute, .record_execute_native }) |mode| {
        var buf_m: [4096]u8 = undefined;
        var wm = io.Writer.fixed(&buf_m);
        try util.runCapturedTuned(gpa, source, &wm, false, mode, .{
            .hotloop = 4,
            .committed_exits = committed_exits,
            .record_aborts = true,
            .inspect = inspect,
        });
        try testing.expectEqualStrings(w0.buffered(), wm.buffered());
    }
}

test "doc 87 phase 1: 1R1C loop ring (RC + RBC) records and hits glue traces" {
    const src =
        \\local function f(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\local function g(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] * 2 end
        \\  return s
        \\end
        \\local a = {}
        \\for i = 1, 20 do a[i] = i end
        \\local total = 0
        \\for r = 1, 60 do
        \\  total = total + f(a)
        \\  total = total + g(a)
        \\end
        \\print(total)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            try testing.expect(vm.trace.glue_stats.recordings >= 2);
            try testing.expect(vm.trace.glue_stats.hits >= 50);
            try testing.expect(vm.trace.glue_stats.declines.guard_exit >= 1);
            try expectUniqueEntryGuards(vm);
            if (mode == .record_execute_native) {
                try testing.expect(vm.trace.glue_stats.arms >= 4);
                // Native ring executes up to 16 loops per entry (32-row ledger cap),
                // far fewer than the 120 loop visits in 60 rounds.
                try testing.expect(vm.trace.entries < 60);
            }
            // Verify `--jit-stats` prints the `glue (doc 87):` line with `arms=`.
            var buf: [8192]u8 = undefined;
            var w = io.Writer.fixed(&buf);
            try trace.writeJitStats(&w, &vm.trace, true);
            try testing.expect(std.mem.indexOf(u8, w.buffered(), "glue (doc 87):") != null);
            try testing.expect(std.mem.indexOf(u8, w.buffered(), "arms=") != null);
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 1: 1R1C nested caller loops (RBBC) records and hits ring closer" {
    const src =
        \\local function h1(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\local function h2(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] + 1 end
        \\  return s
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i end
        \\local fs = { h1, h2 }
        \\local total = 0
        \\for round = 1, 30 do
        \\  for k = 1, 2 do
        \\    total = total + fs[k](a)
        \\  end
        \\end
        \\print(total)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            try testing.expect(vm.trace.glue_stats.recordings >= 2);
            try testing.expect(vm.trace.glue_stats.hits >= 30);
            if (mode == .record_execute_native) {
                try testing.expect(vm.trace.glue_stats.arms >= 4);
            }
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 1: 1R0C return straight into caller numeric for (for_prep and back-edge)" {
    const src =
        \\local function prep_helper(a, n)
        \\  local s = 0
        \\  for i = 1, n do
        \\    a[i] = (a[i] or 0) + i
        \\    s = s + a[i]
        \\  end
        \\  return s
        \\end
        \\local function driver_prep(a, n)
        \\  local base = prep_helper(a, n)
        \\  local sum = base
        \\  for i = 1, n do
        \\    sum = sum + a[i] * 2
        \\  end
        \\  return sum
        \\end
        \\local function driver_backedge(a, n)
        \\  local total = 0
        \\  for r = 1, 30 do
        \\    total = total + prep_helper(a, n)
        \\  end
        \\  return total
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i end
        \\local acc = 0
        \\for k = 1, 25 do
        \\  acc = acc + driver_prep(a, 16)
        \\end
        \\acc = acc + driver_backedge(a, 16)
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            var saw_1r0c = false;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.glue) |gm| {
                    if (gm.push_count != 0) continue;
                    try testing.expect(gm.target_proto == gm.ancestorProto());
                    if (gm.target_proto != t.code.anchor.proto) saw_1r0c = true;
                }
            }
            try testing.expect(saw_1r0c);
            try testing.expect(vm.trace.glue_stats.hits >= 15);
            if (mode == .record_execute_native) {
                try testing.expect(vm.trace.glue_stats.arms >= 2);
            }
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 1: fixed-callee dynamic return (return math.floor(...)) crosses glue" {
    const src =
        \\local function f(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  return math.floor(s * 0.5)
        \\end
        \\local function g(a, x)
        \\  local s = x
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i * 3 end
        \\local total = 0
        \\for r = 1, 40 do
        \\  local v = f(a)
        \\  total = total + g(a, v)
        \\end
        \\print(total)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            try testing.expect(vm.trace.glue_stats.recordings >= 2);
            try testing.expect(vm.trace.glue_stats.hits >= 40);
            if (mode == .record_execute_native) {
                try testing.expect(vm.trace.glue_stats.arms >= 4);
            }
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 1: second caller of same helper mismatches pin and records sibling glue" {
    const src =
        \\local function helper(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\local function caller_a(a)
        \\  local s = 0
        \\  for r = 1, 30 do s = s + helper(a) end
        \\  return s
        \\end
        \\local function caller_b(a)
        \\  local s = 0
        \\  for r = 1, 30 do s = s + helper(a) * 3 end
        \\  return s
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i end
        \\print(caller_a(a) + caller_b(a))
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            // Both callers record their own caller-pinned glue at helper's post-loop PC.
            var glue_count: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.isGlue()) glue_count += 1;
            }
            try testing.expect(glue_count >= 2);
            try testing.expect(vm.trace.glue_stats.hits >= 20);
            if (mode == .record_execute_native) {
                try testing.expect(vm.trace.glue_stats.arms >= 2);
                try testing.expect(vm.trace.glue_stats.declines.caller_mismatch >= 1);
            }
        }
    };
    try expectParity(src, S.check);
}

test "doc 89 §6.15 link contract part 3: a float state at a call site whose only glue is int-typed records a float sibling" {
    // The helper's post-loop glue reads `s`, int while the caller passes
    // 0 and float while it passes 0.5. The typed lookup records a float
    // sibling at the same call site and serves each state with its own;
    // the untyped one recorded only the int glue, and every float call
    // declined at its contract (991 declines on tier 1a, 1,021 native
    // entries in `codex_glue.lua`).
    const src =
        \\local function f(x)
        \\  local s = x
        \\  for i = 1, 64 do
        \\    s = s + i
        \\  end
        \\  return 1
        \\end
        \\local total = 0
        \\for j = 1, 3 do
        \\  local seed = 0
        \\  if j == 2 then
        \\    seed = 0.5
        \\  end
        \\  for r = 1, 300 do
        \\    total = total + f(seed)
        \\  end
        \\end
        \\print(total)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            _ = mode;
            var int_glues: usize = 0;
            var float_glues: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                if (!t.code.isGlue()) continue;
                for (t.code.entry_guards) |g| {
                    if (g.ty == .int) int_glues += 1;
                    if (g.ty == .float) float_glues += 1;
                }
            }
            try testing.expect(int_glues >= 1);
            try testing.expect(float_glues >= 1);
            try testing.expect(vm.trace.glue_stats.declines.fingerprint <= 2);
            // All but the warm-up calls of each state cross a glue.
            try testing.expect(vm.trace.glue_stats.hits >= 800);
        }
    };
    // Committed, the loop-done exit reaches the glue through the
    // exit-side glue seed; entry-replay, through the loop-done paths.
    try expectParity(src, S.check);
    try expectParityCommitted(src, S.check, false);
}

/// Doc 89 §6.15 link contract part 4: no trace lists one `(slot, type)`
/// entry fact twice; a glue's wall would check it twice on every entry.
fn expectUniqueEntryGuards(vm: *Vm) !void {
    for (vm.trace.registry.cache.items) |t| {
        const gs = t.code.entry_guards;
        for (gs, 0..) |g, i| {
            for (gs[i + 1 ..]) |h| {
                try testing.expect(!(g.slot == h.slot and g.ty == h.ty));
            }
        }
    }
}

test "doc 89 §6.15 link contract part 4: a slot guarded twice is one entry fact" {
    // The caller's store into `data` guards the table a second time
    // (`bench/loop_ring.lua`'s shape); the glue lists it once.
    const src =
        \\local data = {}
        \\for i = 1, 16 do
        \\  data[i] = i % 13
        \\end
        \\local function sum(t)
        \\  local s = 0
        \\  for i = 1, #t do
        \\    s = s + t[i]
        \\  end
        \\  return s
        \\end
        \\local function weigh(t)
        \\  local s = 0
        \\  for i = 1, #t do
        \\    s = s + t[i] * i
        \\  end
        \\  return s
        \\end
        \\local check = 0
        \\for round = 1, 200 do
        \\  check = (check * 31 + sum(data) + weigh(data)) % 1000000007
        \\  data[round % 16 + 1] = round % 13
        \\end
        \\print(check)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            _ = mode;
            try testing.expect(vm.trace.glue_stats.recordings >= 2);
            try expectUniqueEntryGuards(vm);
        }
    };
    try expectParity(src, S.check);
}

/// Doc 89 §6.15 link contract part 4: a caller whose state alternates by
/// phase between two types at one call site. The helper's loop trace is
/// the same in every phase; the post-loop glue reads the caller's slot, so
/// each phase needs its own typed glue behind the same caller pin.
const PartFour = struct {
    fn check(vm: *Vm, mode: TraceMode) !void {
        var glues: usize = 0;
        for (vm.trace.registry.cache.items) |t| {
            if (t.code.isGlue()) glues += 1;
        }
        try testing.expect(glues >= 2);
        try expectUniqueEntryGuards(vm);
        // The wall routes a type miss to the sibling behind the same
        // pin; without it, every call of one type's phases leaves the
        // native glue at the shared entry checks and declines.
        try testing.expectEqual(@as(u64, 0), vm.trace.glue_stats.declines.blackout);
        try testing.expect(vm.trace.glue_stats.declines.fingerprint <= 2);
        try testing.expect(vm.trace.glue_stats.hits >= 1900);
        if (mode == .record_execute_native) try testing.expect(vm.trace.entries < 100);
    }

    fn run(comptime caller: []const u8) !void {
        const src =
            \\local function f(x)
            \\  local s = x
            \\  for i = 1, 64 do
            \\    s = s + i
            \\  end
            \\  return 1
            \\end
            \\local total = 0
            \\
        ++ caller ++
            \\print(total)
        ;
        try expectParity(src, check);
    }
};

test "doc 89 §6.15 link contract part 4: an int/float caller slot chains to its typed glue natively" {
    try PartFour.run(
        \\for j = 1, 20 do
        \\  local acc = 0
        \\  if j % 2 == 0 then
        \\    acc = 0.5
        \\  end
        \\  for r = 1, 100 do
        \\    acc = acc + f(1)
        \\  end
        \\  total = total + acc
        \\end
        \\
    );
}

test "doc 89 §6.15 link contract part 4: a table/string caller slot chains to its typed glue natively" {
    try PartFour.run(
        \\for j = 1, 20 do
        \\  local acc = 0
        \\  local o = {1, 2, 3}
        \\  if j % 2 == 0 then
        \\    o = "ab"
        \\  end
        \\  for r = 1, 100 do
        \\    acc = acc + f(1) + #o
        \\  end
        \\  total = total + acc
        \\end
        \\
    );
}

test "doc 89 §6.15 link contract part 4: a true/false caller pin chains to its pinned glue natively" {
    try PartFour.run(
        \\for j = 1, 20 do
        \\  local acc = 0
        \\  local flag = j % 2 == 0
        \\  for r = 1, 100 do
        \\    acc = acc + f(1)
        \\    if flag then
        \\      acc = acc + 2
        \\    end
        \\  end
        \\  total = total + acc
        \\end
        \\
    );
}

test "doc 87 phase 1: mid-glue guard failure coarse-deopts cleanly to post_pc" {
    const src =
        \\local function f(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\local function g(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] * 2 end
        \\  return s
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i end
        \\local total = 0
        \\for r = 1, 60 do
        \\  local v = f(a)
        \\  if r == 45 then
        \\    -- Guard fails mid-glue between f() and g() on round 45.
        \\    total = total + v * 10
        \\  else
        \\    total = total + v
        \\  end
        \\  total = total + g(a)
        \\end
        \\print(total)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            try testing.expect(vm.trace.glue_stats.hits >= 40);
            try testing.expect(vm.trace.glue_stats.declines.guard_exit >= 2);
            if (mode == .record_execute_native) {
                try testing.expect(vm.trace.glue_stats.arms >= 4);
            }
        }
    };
    try expectParityCommitted(src, S.check, false);
    try expectParityCommitted(src, S.check, true);
}

test "doc 87 phase 1: dynamic all_results call arg breaks adjacency wall safely" {
    const src =
        \\local function args2(a)
        \\  return a, 1
        \\end
        \\local function f(a, k)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] + k end
        \\  return s
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i end
        \\local total = 0
        \\for r = 1, 30 do
        \\  -- Direct call establishes glue with normal adjacency.
        \\  total = total + f(a, 1)
        \\  -- Dynamic multret argument call may shift callee_base; wall must keep parity.
        \\  total = total + f(args2(a))
        \\end
        \\print(total)
    ;
    try expectParity(src, null);
}

test "doc 87 phase 1: open upvalue in callee declines glue cleanly" {
    const src =
        \\local function f(a, capture)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  if capture then
        \\    local fn = function() return s end
        \\    return fn()
        \\  end
        \\  return s
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i end
        \\local total = 0
        \\for r = 1, 40 do
        \\  total = total + f(a, r == 25)
        \\end
        \\print(total)
    ;
    try expectParity(src, null);
}

test "doc 87 phase 1: caller upvalue read and wider target callee synthetic seed shift" {
    const src =
        \\local scale = 7
        \\local function small(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\-- Many locals so new_callee_nreg > old_callee_nreg (triggers synthetic seed shift).
        \\local function wide(a)
        \\  local l1, l2, l3, l4, l5, l6, l7, l8 = 1, 2, 3, 4, 5, 6, 7, 8
        \\  local l9, l10, l11, l12, l13, l14, l15, l16 = 9, 10, 11, 12, 13, 14, 15, 16
        \\  local s = l1 + l2 + l3 + l4 + l5 + l6 + l7 + l8 + l9 + l10 + l11 + l12 + l13 + l14 + l15 + l16
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\local function driver(a)
        \\  local total = 0
        \\  for r = 1, 40 do
        \\    -- Read caller upvalue `scale` between `small` and `wide`.
        \\    total = total + small(a) * scale
        \\    total = total + wide(a)
        \\  end
        \\  return total
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i end
        \\print(driver(a))
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            try testing.expect(vm.trace.glue_stats.recordings >= 2);
            try testing.expect(vm.trace.glue_stats.hits >= 40);
            var saw_caller_upval = false;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.isGlue()) {
                    for (t.code.inputs) |inp| {
                        if (inp.kind == .caller_upvalue) saw_caller_upval = true;
                    }
                }
            }
            try testing.expect(saw_caller_upval);
            if (mode == .record_execute_native) {
                try testing.expect(vm.trace.glue_stats.arms >= 4);
            }
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 1: exit-side continuation loop-done feeds glue" {
    const src =
        \\local function branchy(a)
        \\  local s = 0
        \\  for i = 1, #a do
        \\    local v = a[i]
        \\    if v % 2 == 0 then
        \\      s = s + v
        \\    else
        \\      s = s + v * 3
        \\    end
        \\  end
        \\  return s
        \\end
        \\local function consumer(a, x)
        \\  local s = x
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\-- Odd length so the last iteration finishes on the exit-side branch.
        \\local a = {}
        \\for i = 1, 17 do a[i] = i end
        \\local total = 0
        \\for r = 1, 40 do
        \\  local v = branchy(a)
        \\  total = total + consumer(a, v)
        \\end
        \\print(total)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute) return;
            try testing.expect(vm.trace.glue_stats.recordings >= 1);
            try testing.expect(vm.trace.glue_stats.hits >= 20);
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 4: caller-keyed cross-proto ring promotes to silent and collapses entries" {
    const src =
        \\local function sum(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local function weigh(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] * i end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i % 7 end
        \\local acc = 0
        \\for r = 1, 400 do
        \\  acc = (acc * 31 + sum(data) + weigh(data)) % 1000000007
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            var saw_caller_keyed = false;
            var it = vm.trace.region_policy.region_defs.valueIterator();
            while (it.next()) |def| {
                if (def.caller_keyed and def.armable) saw_caller_keyed = true;
            }
            try testing.expect(saw_caller_keyed);
            try testing.expect(vm.trace.silent_bursts_drained >= 1);
            try testing.expect(vm.trace.silent_transitions_total >= 1000);
            try testing.expect(vm.trace.native_entries < 40);
            try testing.expect(vm.trace.glue_stats.hits >= 700);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 89 §6.15 link contract part 4: a resident ring's rowless type miss records its sibling instead of blacking out" {
    // The ring publishes a resident silent set on int state, then a later
    // activation starts the caller's accumulator as a float: the burst is
    // silent from its first hop, so the glue's contract miss is rowless.
    // The decline's own ledger row must not read as the motion
    // permission's pending-row hold (doc 89 §6.15 round 16), or the float
    // sibling is never searched for or recorded.
    const src =
        \\local function sum(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local function weigh(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] * i end
        \\  return s
        \\end
        \\local function run_ring(t, rounds, start)
        \\  local acc = start
        \\  for r = 1, rounds do
        \\    acc = (acc + sum(t) + weigh(t)) % 1000000007
        \\  end
        \\  return acc
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local total = 0
        \\for outer = 1, 16 do
        \\  local start = 0
        \\  if outer > 10 then start = 0.5 end
        \\  total = (total + run_ring(data, 120, start)) % 1000000007
        \\end
        \\print(total)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            try testing.expect(vm.trace.silent_parked_residents >= 1);
            try testing.expectEqual(@as(u64, 0), vm.trace.glue_stats.declines.blackout);
            var float_glue = false;
            for (vm.trace.registry.cache.items) |t| {
                if (!t.code.isGlue()) continue;
                for (t.code.entry_guards) |g| {
                    if (g.ty == .float) float_glue = true;
                }
            }
            try testing.expect(float_glue);
            try testing.expect(vm.trace.glue_stats.hits >= 3500);
        }
    };
    try expectParity(src, S.check);
}

test "doc 89 §6.15 link contract part 4: a decline at the motion permission runs no sibling search" {
    // Each helper's loop and its exit-side continuations form a cycle
    // whose region activation is open in the callee frame when the
    // loop-done glue is reached, so the region policy holds glue frame
    // motion for the episode. The activation is open only while an exit
    // of the loop is unserved and each trip returns to the dispatcher, so
    // every exit gets one recording attempt (`tryside = 1`) and the one
    // whose attempt aborts gives up. The wall reports the hold itself
    // (`glue_motion_held`): the decline read no state, so no typed
    // sibling can do better and none is looked for.
    const body =
        \\(a)
        \\  local s = 0
        \\  for i = 1, #a do
        \\    local v = a[i]
        \\    local r = v % 3
        \\    if r == 0 then
        \\      s = s + v + 1
        \\    elseif r == 1 then
        \\      s = s + 2 * v
        \\    else
        \\      s = s + 1
        \\    end
        \\  end
        \\  return s
        \\end
        \\
    ;
    const src = "local function c1" ++ body ++ "local function c2" ++ body ++
        \\local data = {}
        \\for i = 1, 48 do data[i] = (i * 7919) % 1000 end
        \\local total = 0
        \\for round = 1, 600 do
        \\  total = (total + c1(data)) % 1000000007
        \\  total = (total + c2(data)) % 1000000007
        \\end
        \\print(total)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const gs = &vm.trace.glue_stats;
            testing.expect(gs.declines.blackout >= 400 and gs.sibling_searches == 0) catch |e| {
                std.debug.print("blackout declines={d} sibling searches={d} hits={d} arms={d}\n", .{ gs.declines.blackout, gs.sibling_searches, gs.hits, gs.arms });
                return e;
            };
        }
        fn oneAttempt(vm: *Vm) !void {
            vm.trace.config.tryside = 1;
        }
    };
    const gpa = testing.allocator;
    var buf0: [4096]u8 = undefined;
    var w0 = io.Writer.fixed(&buf0);
    try util.runCapturedTuned(gpa, src, &w0, false, .off, .{});
    var buf1: [4096]u8 = undefined;
    var w1 = io.Writer.fixed(&buf1);
    try util.runCapturedTuned(gpa, src, &w1, false, .record_execute_native, .{ .hotloop = 4, .setup = S.oneAttempt, .inspect = S.check });
    try testing.expectEqualStrings(w0.buffered(), w1.buffered());
}

test "doc 87 phase 4: multi-call cross-proto ring publishes resident across caller activations" {
    const src =
        \\local function sum(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local function weigh(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] * i end
        \\  return s
        \\end
        \\local function run_ring(t, rounds)
        \\  local acc = 0
        \\  for r = 1, rounds do
        \\    acc = (acc + sum(t) + weigh(t)) % 1000000007
        \\  end
        \\  return acc
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local total = 0
        \\for outer = 1, 8 do
        \\  total = (total + run_ring(data, 120)) % 1000000007
        \\end
        \\print(total)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            var saw_resident_caller_keyed = false;
            var it = vm.trace.region_policy.region_defs.valueIterator();
            while (it.next()) |def| {
                if (def.caller_keyed and def.resident) saw_resident_caller_keyed = true;
            }
            try testing.expect(saw_resident_caller_keyed);
            try testing.expect(vm.trace.silent_transitions_total >= 2500);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 4: same-proto glue self-ring is caller-keyed and promotes to silent" {
    const src =
        \\local function work(t, off)
        \\  local s = off
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local acc = 0
        \\for r = 1, 400 do
        \\  acc = acc + work(data, r % 5)
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            var saw_caller_keyed = false;
            var it = vm.trace.region_policy.region_defs.valueIterator();
            while (it.next()) |def| {
                if (def.caller_keyed and def.armable) saw_caller_keyed = true;
            }
            try testing.expect(saw_caller_keyed);
            try testing.expect(vm.trace.silent_bursts_drained >= 1);
            try testing.expect(vm.trace.silent_transitions_total >= 500);
            try testing.expect(vm.trace.native_entries < 40);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 4: helper with internal exit-side branch glues natively and promotes to silent" {
    const src =
        \\local function branchy(a)
        \\  local s = 0
        \\  for i = 1, #a do
        \\    local v = a[i]
        \\    if v % 2 == 0 then
        \\      s = s + v
        \\    else
        \\      s = s + v * 3
        \\    end
        \\  end
        \\  return s
        \\end
        \\local function plain(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i end
        \\local total = 0
        \\for r = 1, 400 do
        \\  total = total + branchy(a) + plain(a)
        \\end
        \\print(total)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            try testing.expect(vm.trace.glue_stats.arms >= 4);
            try testing.expect(vm.trace.glue_stats.hits >= 600);
            try testing.expect(vm.trace.silent_bursts_drained >= 1);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5a: while-to-while 1R1C ring glues natively and promotes to silent" {
    const src =
        \\local function sum_w(t)
        \\  local s = 0
        \\  local i = 1
        \\  local n = #t
        \\  while i <= n do
        \\    s = s + t[i]
        \\    i = i + 1
        \\  end
        \\  return s
        \\end
        \\local function weigh_w(t)
        \\  local s = 0
        \\  local i = 1
        \\  local n = #t
        \\  while i <= n do
        \\    s = s + t[i] * i
        \\    i = i + 1
        \\  end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local acc = 0
        \\for r = 1, 400 do
        \\  acc = (acc * 31 + sum_w(data) + weigh_w(data)) % 1000000007
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            try testing.expect(vm.trace.glue_stats.recordings >= 2);
            try testing.expect(vm.trace.glue_stats.arms >= 4);
            try testing.expect(vm.trace.glue_stats.hits >= 600);
            try testing.expect(vm.trace.silent_bursts_drained >= 1);
            try testing.expect(vm.trace.native_entries < 80);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5a: repeat-to-for and for-to-repeat 1R1C ring glues natively" {
    const src =
        \\local function sum_rep(t)
        \\  local s = 0
        \\  local i = 1
        \\  local n = #t
        \\  repeat
        \\    s = s + t[i]
        \\    i = i + 1
        \\  until i > n
        \\  return s
        \\end
        \\local function weigh_for(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] * i end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local acc = 0
        \\for r = 1, 400 do
        \\  acc = (acc + sum_rep(data) + weigh_for(data)) % 1000000007
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            try testing.expect(vm.trace.glue_stats.recordings >= 2);
            try testing.expect(vm.trace.glue_stats.arms >= 4);
            try testing.expect(vm.trace.glue_stats.hits >= 600);
            try testing.expect(vm.trace.silent_bursts_drained >= 1);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5a: generic-for (tfor_loop) target glues natively from numeric-for caller ring" {
    const src =
        \\local function next_elem(t, k)
        \\  return t[k]
        \\end
        \\local function sum_tfor(t)
        \\  local s = 0
        \\  for k in next_elem, t, 1 do
        \\    s = s + k
        \\  end
        \\  return s
        \\end
        \\local function weigh_for(t)
        \\  local s = 0
        \\  for i = 1, 15 do s = s + t[i] * i end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 15 do data[i] = i + 1 end
        \\data[16] = "x"
        \\data[17] = 1
        \\data[16] = nil
        \\local acc = 0
        \\for r = 1, 400 do
        \\  acc = (acc + sum_tfor(data) + weigh_for(data)) % 1000000007
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            try testing.expect(vm.trace.glue_stats.recordings >= 1);
            try testing.expect(vm.trace.glue_stats.arms >= 2);
            try testing.expect(vm.trace.glue_stats.hits >= 300);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5a: while helper 1R0C returns into caller numeric for" {
    const src =
        \\local function count_down(n)
        \\  local s = 0
        \\  local i = n
        \\  while i > 0 do
        \\    s = s + i
        \\    i = i - 1
        \\  end
        \\  return s
        \\end
        \\local acc = 0
        \\for r = 1, 400 do
        \\  acc = acc + count_down(16)
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            try testing.expect(vm.trace.glue_stats.recordings >= 1);
            try testing.expect(vm.trace.glue_stats.arms >= 1);
            try testing.expect(vm.trace.glue_stats.hits >= 200);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5b: 2R1C multi-frame glue (while -> wrapper -> main -> wrapper -> for)" {
    const src =
        \\local function leaf_while(t)
        \\  local s = 0
        \\  local i = 1
        \\  local n = #t
        \\  while i <= n do
        \\    s = s + t[i]
        \\    i = i + 1
        \\  end
        \\  return s
        \\end
        \\local function wrap(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] * 2 end
        \\  return s + leaf_while(t)
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local acc = 0
        \\for r = 1, 300 do
        \\  acc = (acc + wrap(data)) % 1000000007
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            var saw_2r1c = false;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.glue) |gm| {
                    if (gm.pop_count == 2 and gm.push_count == 1) saw_2r1c = true;
                }
            }
            try testing.expect(saw_2r1c);
            try testing.expect(vm.trace.glue_stats.arms >= 2);
            try testing.expect(vm.trace.glue_stats.hits >= 200);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5b: 1R2C multi-frame glue (repeat -> main -> wrapper -> inner for)" {
    const src =
        \\local function inner_for(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local function outer_wrap(t)
        \\  local a = inner_for(t)
        \\  local i = 1
        \\  local n = #t
        \\  repeat
        \\    a = a + t[i] * 3
        \\    i = i + 1
        \\  until i > n
        \\  return a
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local acc = 0
        \\for r = 1, 300 do
        \\  acc = (acc + outer_wrap(data)) % 1000000007
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            var saw_1r2c = false;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.glue) |gm| {
                    if (gm.pop_count == 1 and gm.push_count == 2) saw_1r2c = true;
                }
            }
            try testing.expect(saw_1r2c);
            try testing.expect(vm.trace.glue_stats.arms >= 2);
            try testing.expect(vm.trace.glue_stats.hits >= 200);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5b: 2R2C spectral-norm-shaped ring with ancestor upvalues" {
    const src =
        \\local function make_ring()
        \\  local mul_a = 3
        \\  local mul_b = 5
        \\  local function leaf_a(t)
        \\    local s = 0
        \\    for i = 1, #t do s = s + t[i] end
        \\    return s
        \\  end
        \\  local function leaf_b(t)
        \\    local s = 0
        \\    for i = 1, #t do s = s + t[i] * i end
        \\    return s
        \\  end
        \\  local function wrap_pair(t)
        \\    local a = leaf_a(t) * mul_a
        \\    local b = leaf_b(t) * mul_b
        \\    return a + b
        \\  end
        \\  return function(t)
        \\    local acc = 0
        \\    for r = 1, 300 do
        \\      acc = (acc + wrap_pair(t) + mul_a) % 1000000007
        \\    end
        \\    return acc
        \\  end
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local run = make_ring()
        \\print(run(data))
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            var saw_2r2c = false;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.glue) |gm| {
                    if (gm.pop_count == 2 and gm.push_count == 2) saw_2r2c = true;
                }
            }
            try testing.expect(saw_2r2c);
            try testing.expect(vm.trace.glue_stats.arms >= 4);
            try testing.expect(vm.trace.glue_stats.hits >= 500);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5b: open-upvalue modified in popped ancestor aborts safely and preserves parity" {
    // `leaf` reads `scale` (an open upvalue living in `main`'s frame) after its loop,
    // then `wrap` returns to `main` which mutates `scale` before the next `wrap` call.
    // A `2R1C` glue popping into `main` must detect `scale >= writableAbsBase()`
    // on the second pop and refuse to snapshot `scale` stale across iterations.
    const src =
        \\local scale = 1
        \\local function leaf(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s + scale
        \\end
        \\local function wrap(t)
        \\  return leaf(t)
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local acc = 0
        \\for r = 1, 300 do
        \\  acc = (acc + wrap(data)) % 1000000007
        \\  scale = (scale + 7) % 97
        \\end
        \\print(acc, scale)
    ;
    try expectParity(src, null);
}

test "doc 87 phase 5c: two return sites to same helper loop chain via glue_caller_next and promote silent" {
    const src =
        \\local function work(t, bias)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] + bias end
        \\  return s
        \\end
        \\local a, b = {}, {}
        \\for i = 1, 16 do a[i] = i; b[i] = i * 2 end
        \\local acc = 0
        \\for r = 1, 400 do
        \\  local x = work(a, 1)
        \\  local y = work(b, 3)
        \\  acc = (acc + x + y) % 1000000007
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            var glue_count: usize = 0;
            var min_glue_hits: u64 = std.math.maxInt(u64);
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.isGlue()) {
                    glue_count += 1;
                    min_glue_hits = @min(min_glue_hits, t.hit_count);
                }
            }
            try testing.expect(glue_count >= 2);
            try testing.expect(min_glue_hits >= 200);
            var has_caller_next = false;
            for (vm.trace.registry.native_physical.armedLinks()) |l| {
                if (l.kind == .glue_caller_next) has_caller_next = true;
            }
            try testing.expect(has_caller_next);
            // Zero ping-pong: caller mismatch only fires during initial warmup
            // while discovering and chaining the second return site.
            try testing.expect(vm.trace.glue_stats.declines.caller_mismatch <= 16);
            try testing.expect(vm.trace.glue_stats.hits >= 700);
            try testing.expect(vm.trace.registry.native_physical.silent_promotions >= 1);
            try testing.expect(vm.trace.silent_transitions_total >= 1000);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5c: three return sites to same while helper chain via exit_side + glue_caller_next" {
    const src =
        \\local function work_w(t, scale)
        \\  local s = 0
        \\  local i = 1
        \\  local n = #t
        \\  while i <= n do
        \\    s = s + t[i] * scale
        \\    i = i + 1
        \\  end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local acc = 0
        \\for r = 1, 350 do
        \\  local x = work_w(data, 1)
        \\  local y = work_w(data, 2)
        \\  local z = work_w(data, 3)
        \\  acc = (acc + x + y + z) % 1000000007
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            var glue_count: usize = 0;
            var min_glue_hits: u64 = std.math.maxInt(u64);
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.isGlue()) {
                    glue_count += 1;
                    min_glue_hits = @min(min_glue_hits, t.hit_count);
                }
            }
            try testing.expect(glue_count >= 3);
            try testing.expect(min_glue_hits >= 150);
            var chain_links: usize = 0;
            for (vm.trace.registry.native_physical.armedLinks()) |l| {
                if (l.kind == .glue_caller_next) chain_links += 1;
            }
            try testing.expect(chain_links >= 2);
            try testing.expect(vm.trace.glue_stats.declines.caller_mismatch <= 24);
            try testing.expect(vm.trace.glue_stats.hits >= 900);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5c: mixed-shape two return sites (1R2C + 1R0C) on one helper" {
    // Models scimark-fft's fft_transform called from two sites: site 1 is inside
    // a wrapper (`1R2C` or `1R1C`), site 2 returns directly to a loop in `main`
    // (`1R0C`). Both glues coexist in `glue_caller_next` with zero ping-pong.
    const src =
        \\local function leaf(t, bias)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] + bias end
        \\  return s
        \\end
        \\local function wrap(t)
        \\  return leaf(t, 2) + 1
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local acc = 0
        \\for r = 1, 350 do
        \\  local a = leaf(data, 1)
        \\  local b = wrap(data)
        \\  local c = 0
        \\  for i = 1, #data do c = c + data[i] end
        \\  acc = (acc + a + b + c) % 1000000007
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            var has_caller_next = false;
            for (vm.trace.registry.native_physical.armedLinks()) |l| {
                if (l.kind == .glue_caller_next) has_caller_next = true;
            }
            try testing.expect(has_caller_next);
            try testing.expect(vm.trace.glue_stats.declines.caller_mismatch <= 24);
            try testing.expect(vm.trace.glue_stats.hits >= 500);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5c: retiring a middle chained glue resets glue_caller_next to glue_prologue_fail" {
    const src =
        \\local function work(t, k)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] + k end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local acc = 0
        \\for r = 1, 300 do
        \\  local a = work(data, 1)
        \\  local b = work(data, 2)
        \\  local c = work(data, 3)
        \\  acc = (acc + a + b + c) % 1000000007
        \\end
        \\print(acc)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            // Locate a glue_caller_next link G1 -> G2, verify G1's cell holds
            // G2's ordinary_entry, then simulate retiring G2 and confirm G1's
            // cell resets cleanly to G1.glue_prologue_fail (never shared_exit).
            var found_parent: ?*trace.Trace = null;
            var found_child: ?*trace.Trace = null;
            for (vm.trace.registry.native_physical.armedLinks()) |l| {
                if (l.kind == .glue_caller_next) {
                    found_parent = l.parent;
                    found_child = l.child;
                    break;
                }
            }
            const g1 = found_parent orelse return error.TestUnexpectedResult;
            const g2 = found_child orelse return error.TestUnexpectedResult;
            const c1 = switch (g1.native) {
                .compiled => |*c| c,
                else => return error.TestUnexpectedResult,
            };
            const c2 = switch (g2.native) {
                .compiled => |*c| c,
                else => return error.TestUnexpectedResult,
            };
            const slot = c1.glue_caller_next_slot orelse return error.TestUnexpectedResult;
            try testing.expectEqual(c2.ordinary_entry.?, c1.slots[slot]);
            try testing.expect(c1.glue_prologue_fail != 0);
            // Attempt the reverse edge after the guest has stopped. A
            // broken cycle wall must fail a bounded walk, not hang a VM.
            const reversed = try vm.trace.armNativeLink(g2, 0, g1, .glue_caller_next);
            try expectGlueChainEnds(vm, g1);
            try testing.expect(!reversed);
            vm.trace.resetLinksTouching(g2);
            try testing.expectEqual(c1.glue_prologue_fail, c1.slots[slot]);
        }
    };
    try expectParity(src, S.check);
}

test "doc 87 phase 5: glue reading and mutating a scalar global retries via global_mutable_memo" {
    const src =
        \\G_ACC = 0
        \\local function leaf(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\for r = 1, 300 do
        \\  local v = leaf(data)
        \\  G_ACC = (G_ACC + v) % 1000000007
        \\end
        \\print(G_ACC)
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            try testing.expect(vm.trace.glue_stats.arms >= 2);
            try testing.expect(vm.trace.glue_stats.hits >= 200);
            try testing.expect(vm.trace.region_policy.noOpenActivation());
        }
    };
    try expectParity(src, S.check);
}

test "doc 87: loop with both exit-side continuation and armed loop-done glue stays safe inside driveBurstCore" {
    const src =
        \\local function step_a(t, k)
        \\  local s = 0
        \\  for i = 1, #t do
        \\    if (i + k) % 7 == 0 then
        \\      s = s + t[i] * 3
        \\    else
        \\      s = s + t[i]
        \\    end
        \\  end
        \\  return s
        \\end
        \\local function step_b(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local acc = 0
        \\for r = 1, 300 do
        \\  acc = (acc + step_a(data, r) + step_b(data)) % 1000000007
        \\end
        \\print(acc)
    ;
    try expectParity(src, null);
}

test "doc 87: a glue trace seeds inline, and a drifted table falls back to the callout" {
    // Each lap returns from `leaf` through a glue that reads the caller's
    // `cfg.step` and a global, both seeds. Adding a key to `cfg` drifts its
    // count, so later entries go through the callout and decline.
    const src =
        \\G_MUL = 3
        \\local function leaf(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local function drive(cfg, n)
        \\  local total = 0
        \\  for r = 1, n do total = total + leaf(data) * G_MUL + cfg.step end
        \\  return total
        \\end
        \\local cfg = { step = 2 }
        \\local a = drive(cfg, 300)
        \\cfg.extra = 1
        \\print(a, drive(cfg, 5))
    ;
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
            var seeds: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                if (!t.code.isGlue() or t.native != .compiled) continue;
                for (t.code.inputs) |inp| {
                    if (inp.kind == .hash_cell or inp.kind == .global) seeds += 1;
                }
            }
            try testing.expect(seeds >= 1);
            try testing.expect(vm.trace.glue_stats.hits >= 200);
            try testing.expect(vm.trace.seed_callouts < 40);
        }
    };
    try expectParity(src, S.check);
}

/// The glues `glue_caller_next` links lead through from `head`, which must
/// come to an end: native code walks the links without a bound.
fn expectGlueChainEnds(vm: *Vm, head: *const trace.Trace) !void {
    const links = vm.trace.registry.native_physical.armedLinks();
    var cur = head;
    for (0..links.len + 1) |_| {
        cur = for (links) |l| {
            if (l.parent == cur and l.kind == .glue_caller_next) break l.child;
        } else return;
    }
    return error.TestGlueChainCycle;
}

fn expectGlueChainsEnd(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native) return;
    for (vm.trace.registry.native_physical.armedLinks()) |l| {
        if (l.child.code.isGlue()) try expectGlueChainEnds(vm, l.child);
    }
}

test "doc 87 phase 5c: two exits that found the same glues in opposite orders do not link them in a circle" {
    // Both programs leave one loop through several exits, each with its own
    // first glue; the CLI's loop threshold gives the order that closes the
    // circle, and a caller none of its glues fits then never left native code.
    const hotloop = (trace.TraceConfig{}).hotloop;
    try util.expectProgramTuned(
        \\local t = {1,2,3,4,5,6,7}
        \\local u = {1,2.5,3,4.25,5}
        \\local function mk0(k) local n = 0 return function(i, a)
        \\  return u[i % 5 + 1]
        \\end end
        \\local f0 = { mk0(1), mk0(100.5) }
        \\local function f1(i, a)
        \\  a = f0[i % 2 + 1](i, a)
        \\end
        \\local function f2(i, a)
        \\  if t[i % 3 ] == 1 then
        \\  else
        \\    local v2_194 = a - i
        \\    for j = 1, 3 do
        \\      local v4_577 = f1(i, v2_194)
        \\      v2_194 = f0[i % 2 + 1](i, v2_194)
        \\    end
        \\  end
        \\  return a
        \\end
        \\local s, w = 0, 1.5
        \\for r = 1, 62 do for i = 1, 40 do
        \\      local v4_24 = f2(i, w)
        \\    if u[i % 5 + 1] > 2.7 then
        \\      w = f2(i, s)
        \\  end
        \\  s = (s + f2(i, w)) % 100003
        \\  w = i
        \\end end
        \\print(s, w)
    , "51674\t40\n", .{ .hotloop = hotloop, .inspect = expectGlueChainsEnd });
    try util.expectProgramTuned(
        \\local rec = {x=1,y=2.5,n=0}
        \\local function mk0(k) local n = 0 return function(i, a)
        \\  for j = 1, 3 do
        \\    local v4_722 = k
        \\    local v5_544 = a + j
        \\    a = v4_722
        \\  end
        \\  return k
        \\end end
        \\local f0 = { mk0(1), mk0(100.5) }
        \\local f1 = setmetatable({w=3}, {__index = {go = function(self, i, a)
        \\  if 2.5 > 2.7 then
        \\  else
        \\    local v3_390 = f0[i % 2 + 1](i, self.w)
        \\  end
        \\  local v3_993 = f0[i % 2 + 1](i, i)
        \\  local v4_235 = f0[i % 2 + 1](i, i)
        \\  return rec.x
        \\end}})
        \\local co = coroutine.wrap(function()
        \\  local s, w = 0, 1.5
        \\  local i = 0 while i < 4000 do i = i + 1
        \\    s = (s + f0[i % 2 + 1](i, w) * f1:go(i, w)) % 100003
        \\  end
        \\end)
        \\for _ = 1, 3 do local ok, a, b = pcall(co) print(ok, a, b) end
    , "true\tnil\tnil\nfalse\tcannot resume dead coroutine\tnil\nfalse\tcannot resume dead coroutine\tnil\n", .{ .hotloop = hotloop, .inspect = expectGlueChainsEnd });
}

test "doc 87: a comparison branch after a glue pop belongs to the caller" {
    // The caller's comparison pc is outside sum's code. After the glue
    // return and the __lt return there is no inline frame left, but the
    // branch still belongs to outer, not to the recording's anchor sum.
    try expectParity(
        \\local mt = {}
        \\mt.__lt = function(a, b) return a.v < b.v end
        \\local a, b = setmetatable({ v = 1 }, mt), setmetatable({ v = 4 }, mt)
        \\local function sum(n)
        \\  local s = 0
        \\  for i = 1, n do s = s + i end
        \\  return s
        \\end
        \\local function outer(m)
        \\  local t = 0
        \\  for j = 1, m do
        \\    t = t + sum(20)
        \\    a.v = 1
        \\    if a < b then t = t + 1 end
        \\    if b < a then t = t + 100 end
        \\  end
        \\  return t
        \\end
        \\local r = 0
        \\for k = 1, 3 do r = r + outer(40) end
        \\print(r)
    , null);
}

/// One way to enter `h`, which loops, from `frame` right after a loop of
/// `inner` is left and `h` was called plainly at the same inline depth. No call
/// passes an argument `h` leaves unread: a glue is not optimized, and one that
/// keeps a dead load does not compile.
const Entered = struct {
    /// Statements that enter `h` for `obj` and may set `w`.
    how: []const u8,
    /// The metamethod `h` is, when `obj` needs one.
    event: []const u8 = "__index",
    into: enum {
        /// The recording goes into `h` and finds at its loop that a glue
        /// cannot push the frame (`buildGlueMeta`).
        refused_frame,
        /// The recording ends at the call, before there is a frame to push.
        refused_call,
        /// A glue pushes the frame: only a plain call's can be.
        adjacent,
        above_span,
    } = .refused_frame,
};

fn expectEntered(comptime e: Entered) !void {
    const src = "local t = {} for i = 1, 40 do t[i] = i end\n" ++
        "local q = { n = 0 }\n" ++
        "local function inner(n) local s = 0 for i = 1, n do s = s + t[i] end return s end\n" ++
        "local function h()\n" ++
        "  if q.n < 0 then return 1 end\n" ++
        "  local s = 0\n" ++
        "  for i = 1, 18 do s = s + t[i] end\n" ++
        "  return s + q.n\n" ++
        "end\n" ++
        "local mt = { " ++ e.event ++ " = h }\n" ++
        "local obj, other = setmetatable({}, mt), setmetatable({}, mt)\n" ++
        "local box = { obj }\n" ++
        "local function frame(k)\n" ++
        "  local s = inner(20)\n" ++
        "  q.n = -1\n" ++
        "  local v = h()\n" ++
        "  q.n = k\n" ++
        "  local w = 0\n" ++
        "  " ++ e.how ++ "\n" ++
        "  return s + v + w\n" ++
        "end\n" ++
        "local a = 0\n" ++
        "for r = 1, 10 do for k = 1, 40 do a = a + frame(k) end end\n" ++
        "print(a)\n";
    const S = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            var into_h: usize = 0;
            var hits: u64 = 0;
            var armed: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                const gm = if (t.code.glue) |*g| g else continue;
                for (gm.pushes[0..gm.push_count], 0..) |p, j| {
                    if (!std.mem.eql(u8, p.callee_proto.name, "h")) continue;
                    into_h += 1;
                    hits += t.hit_count;
                    for (vm.trace.registry.native_physical.armedLinks()) |l| {
                        if (l.child == t) armed += 1;
                    }
                    const caller_base = if (j == 0) 0 else gm.pushes[j - 1].base_off;
                    const caller = if (j == 0) gm.ancestorProto() else gm.pushes[j - 1].callee_proto;
                    const gap = p.base_off - caller_base - caller.num_registers;
                    try testing.expectEqual(@as(u16, if (e.into == .above_span) 1 else 0), gap);
                }
            }
            switch (e.into) {
                .adjacent, .above_span => {
                    // 400 calls of `frame`. A native page that declined would
                    // leave the push to tier 1a or tier 0.
                    try testing.expect(into_h != 0);
                    try testing.expect(hits >= 300);
                    if (mode == .record_execute_native and nativegen.is_x64_linux)
                        try testing.expect(armed != 0);
                },
                // Where the recordings that leave `inner`'s loop end.
                .refused_frame, .refused_call => {
                    try testing.expectEqual(@as(usize, 0), into_h);
                    const at: bytecode.OpCode = if (e.into == .refused_call) .call else .for_loop;
                    var ended: usize = 0;
                    for (vm.trace.abort_log.items) |r| {
                        if (!std.mem.eql(u8, r.proto.name, "inner") or trace.anchorKind(r.anchor_pc) != .loop) continue;
                        try testing.expectEqual(at, r.op);
                        ended += 1;
                    }
                    try testing.expect(ended != 0);
                },
            }
        }
    };
    errdefer std.debug.print("entered by: {s}\n", .{e.how});
    try expectParity(src, S.check);
    try expectParityCommitted(src, S.check, false);
}

test "doc 87: a glue pushes no frame of a metamethod" {
    // Each of these returns a value as a call does, or none, but its closure
    // is not where a pushed call's is. The plain `h()` before it, at the
    // same depth, must not make it pass for a call.
    try expectEntered(.{ .how = "w = obj[k]" });
    try expectEntered(.{ .how = "w = box[1][k]" });
    try expectEntered(.{ .how = "obj[k] = 1", .event = "__newindex" });
    try expectEntered(.{ .how = "box[1][k] = 1", .event = "__newindex" });
    try expectEntered(.{ .how = "w = obj + k", .event = "__add" });
    try expectEntered(.{ .how = "w = -obj", .event = "__unm" });
    try expectEntered(.{ .how = "w = #obj", .event = "__len" });
    try expectEntered(.{ .how = "w = obj .. 'x'", .event = "__concat" });
    try expectEntered(.{ .how = "if obj < other then w = 1 end", .event = "__lt" });
    try expectEntered(.{ .how = "local b = obj == other; if b then w = 1 end", .event = "__eq" });
    try expectEntered(.{ .how = "w = #`{obj}`", .event = "__tostring" });
    try expectEntered(.{ .how = "do local c <close> = obj end", .event = "__close" });
}

test "doc 87: a glue recording ends at a protected call" {
    // So no protected frame reaches `buildGlueMeta` here; that it refuses one
    // is pinned by its unit test in `trace_recorder.zig`.
    try expectEntered(.{ .how = "local ok, x = pcall(h); w = x", .into = .refused_call });
    try expectEntered(.{ .how = "pcall(h)", .into = .refused_call });
    try expectEntered(.{ .how = "local ok, x = xpcall(h, print); w = x", .into = .refused_call });
}

test "doc 87: a glue pushes a __call handler's frame where tier 0 lays it" {
    try expectEntered(.{ .how = "w = h()", .into = .adjacent });
    try expectEntered(.{ .how = "w = obj(k); local x, y, z, u = 1, 2, 3, 4", .event = "__call", .into = .adjacent });
    // The span `[obj, args...]`, moved up one, ends past the caller's window.
    try expectEntered(.{ .how = "w = obj(k, 7, 8, 9)", .event = "__call", .into = .above_span });
}

test "doc 87: glue .upvalue and .caller_upvalue snapshot seeds decline when cell is open at or above ancestor base" {
    // 1. Glue `.upvalue` seed: `1R1C` glue popping callee -> `driver` -> pushing `sum`.
    // Phase 1 calls `mk_closed()` (closed upvalue `y`), so the glue records a
    // snapshot `.upvalue` seed. Phase 2 passes a local open-on-driver closure
    // (`x` lives in `driver`'s frame >= `ancestor.base`) mutated between the
    // callee and the loop exit: glue entry must decline rather than reading a
    // stale snapshot.
    const src_upval =
        \\local function sum(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\local function driver(a, ext, n)
        \\  local x = 100
        \\  local function open_callee(arr)
        \\    local s = 0
        \\    for i = 1, #arr do s = s + arr[i] end
        \\    return s + x
        \\  end
        \\  local fn = ext or open_callee
        \\  local total = 0
        \\  for r = 1, n do
        \\    x = x + 1
        \\    total = total + fn(a) + sum(a)
        \\  end
        \\  return total, open_callee
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i end
        \\local _, closed = driver(a, nil, 1)
        \\print((driver(a, closed, 80)))
        \\print((driver(a, nil, 80)))
    ;
    const CheckUpval = struct {
        fn check(vm: *Vm, _: TraceMode) !void {
            var saw_glue_upval = false;
            for (vm.trace.registry.cache.items) |t| {
                if (!t.code.isGlue()) continue;
                for (t.code.inputs) |inp| {
                    if (inp.kind == .upvalue) saw_glue_upval = true;
                }
            }
            try testing.expect(saw_glue_upval);
            try testing.expect(vm.trace.glue_stats.declines.seed > 0);
        }
    };
    try expectParity(src_upval, CheckUpval.check);
    try expectParityCommitted(src_upval, CheckUpval.check, false);

    // 2. Glue `.caller_upvalue` seed (`2R1C` glue): pops `leaf` -> `inter` -> `driver` -> `sum`.
    // `inter` reads its own upvalue `caller_depth = 1`. First phase uses closed
    // `mk_inter(9)` (records `.caller_upvalue` seed), second uses `open_inter`
    // capturing `driver`'s local `x` (`>= ancestor.base`).
    const src_caller =
        \\local function sum(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\local function leaf(a)
        \\  local s = 0
        \\  for i = 1, #a do s = s + a[i] end
        \\  return s
        \\end
        \\local function driver(a, ext, n)
        \\  local x = 100
        \\  local function open_inter(arr)
        \\    return leaf(arr) + x
        \\  end
        \\  local fn = ext or open_inter
        \\  local total = 0
        \\  for r = 1, n do
        \\    x = x + 1
        \\    total = total + fn(a) + sum(a)
        \\  end
        \\  return total, open_inter
        \\end
        \\local a = {}
        \\for i = 1, 16 do a[i] = i end
        \\local _, closed = driver(a, nil, 1)
        \\print((driver(a, closed, 80)))
        \\print((driver(a, nil, 80)))
    ;
    const CheckCaller = struct {
        fn check(vm: *Vm, _: TraceMode) !void {
            var saw_caller_upval = false;
            for (vm.trace.registry.cache.items) |t| {
                if (!t.code.isGlue()) continue;
                for (t.code.inputs) |inp| {
                    if (inp.kind == .caller_upvalue) saw_caller_upval = true;
                }
            }
            try testing.expect(saw_caller_upval);
            try testing.expect(vm.trace.glue_stats.declines.seed > 0);
        }
    };
    try expectParity(src_caller, CheckCaller.check);
    try expectParityCommitted(src_caller, CheckCaller.check, false);

    // 3. Control: an open cell strictly below `ancestor.base` stays admissible on glue.
    const src_below =
        \\local function run_outer()
        \\  local below_val = 42
        \\  local function mk_callee()
        \\    return function(a)
        \\      local s = 0
        \\      for i = 1, #a do s = s + a[i] end
        \\      return s + below_val
        \\    end
        \\  end
        \\  local function sum(a)
        \\    local s = 0
        \\    for i = 1, #a do s = s + a[i] end
        \\    return s
        \\  end
        \\  local function driver(a, fn)
        \\    local total = 0
        \\    for r = 1, 80 do total = total + fn(a) + sum(a) end
        \\    return total
        \\  end
        \\  local a = {}
        \\  for i = 1, 16 do a[i] = i end
        \\  return driver(a, mk_callee())
        \\end
        \\print(run_outer())
    ;
    try expectParity(src_below, null);
}

test "doc 87: glue silent prefix barren exhaustion settles cleanly without UAF" {
    const src =
        \\local t={3,1,4,1,5,9,2,6}
        \\local p={} for i=1,30 do p[i]=i%3==0 end
        \\local x,c,f=0,0,0.0
        \\local function g(r,x0)
        \\  local x=x0
        \\  for i=1,3 do
        \\    do local w=0 repeat w=w+1 if (i*r)%3==1 then break end x=(x*3+i)%1009 until w>=3 end
        \\    do local w=0 repeat w=w+1 if r%7<3 then break end x=x+t[i%8+1] until w>=3 end
        \\    p[i]=not p[i]
        \\  end
        \\  return x
        \\end
        \\for r=1,900 do local v=g(r, r%1==0 and x or 1) if r%3==0 then x=(x+v)%2003 end end
        \\print(x,c,f)
        \\for i=1,30 do io.write(tostring(p[i]),' ') end
    ;
    const gpa = testing.allocator;
    var buf0: [4096]u8 = undefined;
    var w0 = io.Writer.fixed(&buf0);
    try util.runCapturedTuned(gpa, src, &w0, false, .off, .{});

    const S = struct {
        fn setup(vm: *Vm) !void {
            // Keep the caller-keyed glue region activation-scoped rather than
            // resident so barren exhaustion runs through `drainGlueSilentPrefix`.
            vm.trace.config.recurrence_probe_cap = 0;
        }
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            if (nativegen.is_x64_linux and mode == .record_execute_native) {
                try testing.expect(vm.trace.silent_barren_exhaustions > 0);
            }
        }
    };
    var buf_n: [4096]u8 = undefined;
    var wn = io.Writer.fixed(&buf_n);
    try util.runCapturedTuned(gpa, src, &wn, false, .record_execute_native, .{
        .hotloop = (trace.TraceConfig{}).hotloop,
        .hotguard = 2,
        .committed_exits = false,
        .exit_side_native = false,
        .setup = &S.setup,
        .inspect = &S.inspect,
    });
    try testing.expectEqualStrings(w0.buffered(), wn.buffered());
}

test "doc 87: caller loop sibling handoff does not fire callee caller_keyed silent set" {
    const src =
        \\local t = { 3, 1, 4, 1, 5, 9, 2, 6, 5, 3, 5, 8 }
        \\local p = {} for i = 1, 32 do p[i] = (i % 3 == 0) end
        \\local h = { a = 1, b = 2, c = 3, m = 0 }
        \\local x, c, f = 0, 0, 0.0
        \\local function g(r, x0)
        \\  local lx = x0
        \\  for i = 1, 5 do
        \\    if (i + r) % 4 == 0 then lx = lx + t[(i % 12) + 1] else lx = lx + 1 end
        \\    if i % 2 == 0 then lx = lx + t[(i % 12) + 1] else lx = lx + 2 end
        \\    p[i] = not p[i]
        \\  end
        \\  return lx
        \\end
        \\for r = 1, 1800 do
        \\  local v = g(r, (r % 1 == 0 and x or 1))
        \\  if r > 350 and r <= 900 then
        \\    if r % 4 == 0 then x = (x + v) % 2003 else c = (c + v) % 2003 end
        \\  elseif r > 900 then
        \\    x = (x + v) % 2003
        \\  else
        \\    if r % 3 == 0 then x = (x + v) % 2003 end
        \\  end
        \\end
        \\local ps = 0 for i = 1, 32 do if p[i] then ps = ps + i end end
        \\local _ = tostring({})
        \\print(x, c, f, h.a, h.m, ps)
    ;
    const gpa = testing.allocator;
    var buf0: [4096]u8 = undefined;
    var w0 = io.Writer.fixed(&buf0);
    try util.runCapturedTuned(gpa, src, &w0, false, .off, .{});

    const SetupNoLane = struct {
        fn run(vm: *Vm) !void {
            vm.trace.config.silent_budget = 4096;
            vm.trace.config.snapshot_budget.max_slots = 64;
            vm.trace.config.loop_lane = false;
        }
    };
    const SetupLane = struct {
        fn run(vm: *Vm) !void {
            vm.trace.config.silent_budget = 4096;
            vm.trace.config.snapshot_budget.max_slots = 64;
            vm.trace.config.loop_lane = true;
        }
    };

    inline for (.{ SetupNoLane.run, SetupLane.run }) |setup_fn| {
        var buf_n: [4096]u8 = undefined;
        var wn = io.Writer.fixed(&buf_n);
        try util.runCapturedTuned(gpa, src, &wn, false, .record_execute_native, .{
            .hotloop = (trace.TraceConfig{}).hotloop,
            .hotguard = 3,
            .setup = setup_fn,
        });
        try testing.expectEqualStrings(w0.buffered(), wn.buffered());
    }

    // Also exercise depth >= 2 (`outer` has a non-null `callerContext()` = main)
    // so `caller_keyed` resolution cannot open/alias on the grandcaller.
    const wrapped = "local function outer()\n" ++ src ++ "\nend\nouter()\n";
    var buf_w: [4096]u8 = undefined;
    var ww = io.Writer.fixed(&buf_w);
    try util.runCapturedTuned(gpa, wrapped, &ww, false, .record_execute_native, .{
        .hotloop = (trace.TraceConfig{}).hotloop,
        .hotguard = 3,
        .setup = SetupNoLane.run,
    });
    try testing.expectEqualStrings(w0.buffered(), ww.buffered());
}
