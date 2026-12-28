//! Doc 89 (committed exits): a trace whose every exit commits restores each
//! exit's state at the exit's own resume pc instead of replaying the
//! iteration from the anchor. Phase 1 restores on tier-1a; Phase 2 adds the
//! native restore (`nativegen_restore.restoreExit`).
//! Every program here runs on the full ten-leg matrix with the switch on and
//! must print exactly what tier 0 prints; the inspection proves the committed
//! path actually fired (outputs alone cannot tell it from entry replay).

const std = @import("std");
const testing = std.testing;
const interp = @import("interp.zig");
const Vm = interp.Vm;
const trace_ir = @import("trace_ir.zig");
const ngalloc = @import("nativegen_alloc.zig");
const exit_attach = @import("trace_exit_attach.zig");
const traceser = @import("traceser.zig");
const util = @import("interp_testutil.zig");
const nativegen = @import("nativegen.zig");
const trace_link = @import("trace_link.zig");
const ArmKind = @import("trace.zig").ArmKind;
const TraceCode = @import("trace_code.zig").TraceCode;
const DeoptMode = @import("trace_snapshot.zig").DeoptMode;
const trace_mod = @import("trace.zig");
const trace_exec = @import("trace_exec.zig");
const bytecode = @import("bytecode.zig");
const expectProgramTuned = util.expectProgramTuned;
const TraceMode = util.TraceMode;

/// Doc 89 §6.15 item 8: the live `.exit_side` arms out of a committed
/// numeric-for loop-done (the exit that took a `.loop_done_linked` slot
/// before item 8).
fn committedLoopDoneExitSideArms(vm: *Vm) !usize {
    return committedLoopDoneExitSideArmsInto(vm, .any);
}

/// What a loop-done exit-side arm's child is: a `.link` continuation
/// (not glue), or a glue trace.
const ArmChild = enum { any, link_continuation, glue };

/// `committedLoopDoneExitSideArms`, counting only arms into `child`.
fn committedLoopDoneExitSideArmsInto(vm: *Vm, child: ArmChild) !usize {
    var n: usize = 0;
    for (vm.trace.registry.native_physical.armedLinks()) |l| {
        if (l.kind == .loop_done_linked and l.parent.code.deopt_mode == .committed) return error.TestUnexpectedResult;
        if (l.kind != .exit_side or l.parent.code.deopt_mode != .committed or !l.parent.code.isNumericForLoopDoneGuard(l.slot_index)) continue;
        const c = &l.child.code;
        const fits = switch (child) {
            .any => true,
            .link_continuation => !c.isGlue() and c.instrs[c.instrs.len - 1].op == .link,
            .glue => c.isGlue(),
        };
        n += @intFromBool(fits);
    }
    return n;
}

test "doc 89: every op native lowering can exit at is an IR exit site" {
    // A committed trace gives every `isExitSiteOp` exit a record; an op that
    // could exit natively without being one would have no restore.
    for (std.enums.values(trace_ir.IrOp)) |op| {
        if (ngalloc.bodyExitShape(op) == .never) continue;
        testing.expect(trace_ir.isExitSiteOp(op)) catch |e| {
            std.debug.print("native body exit op not an exit site: {s}\n", .{@tagName(op)});
            return e;
        };
    }
}

/// On every executing leg: some trace is committed and a committed exit
/// restored mid-iteration state at least once.
fn expectCommittedFired(vm: *Vm, mode: TraceMode) !void {
    if (mode == .off or mode == .record_only) return;
    var committed: usize = 0;
    for (vm.trace.registry.cache.items) |t| committed += @intFromBool(t.code.deopt_mode == .committed);
    try testing.expect(committed > 0);
    try testing.expect(vm.trace.committed_exits > 0);
}

/// `expectCommittedFired`, and on the native leg some committed page
/// restored an exit natively (`restoreExit`'s own counters): the leg's
/// output then proves native restore parity with tier 0 and tier-1a.
fn expectNativeRestored(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    var restores: u64 = 0;
    for (vm.trace.registry.cache.items) |t| switch (t.native) {
        .compiled => |*cc| if (cc.restore) |d| {
            restores += d.firedTotal();
        },
        else => {},
    };
    try testing.expect(restores > 0);
}

/// `expectNativeRestored`, and every own-record exit of a committed page
/// that went hot wrote its record both ways: its first `hotexit` firings
/// restored generically (the exit's own `restoreExit` count), then its
/// exit-side child bound, its doc 56 adapter was built, and later firings
/// took it into that child (the edge's own fusion count, Safe-build
/// witness). At least one exit did. Both write the state at `P` by the
/// same rule (§6.2), and the output pins both. Some of these programs
/// have two or three hot exits, and the one whose record carries the
/// state the test names is among them: an exit whose adapter build was
/// refused, or that never bound, fails here whatever the others did.
fn expectRestoredAndAdapted(vm: *Vm, mode: TraceMode) !void {
    try expectNativeRestored(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    var both: usize = 0;
    var restored_only: usize = 0;
    for (vm.trace.registry.cache.items) |t| switch (t.native) {
        .compiled => |*cc| {
            if (t.code.deopt_mode != .committed) continue;
            const d = cc.restore orelse continue;
            for (d.exits, d.fired) |x, fired| {
                if (!trace_link.ownRecordExit(t, x.exit_instr)) continue;
                if (fired < vm.trace.config.hotexit) continue;
                var adapted = false;
                for (cc.exit_adapters.items) |ad| adapted = adapted or ad.exit == x.exit_instr;
                const fused = !std.debug.runtime_safety or vm.trace.witness.fusions.count(t.id, x.exit_instr) != 0;
                if (adapted and fused) both += 1 else restored_only += 1;
            }
        },
        else => {},
    };
    testing.expect(both > 0 and restored_only == 0) catch |err| {
        for (vm.trace.registry.cache.items) |t| switch (t.native) {
            .compiled => |*cc| if (cc.restore) |d| for (d.exits, d.fired) |x, fired| {
                if (fired == 0) continue;
                const fused: u64 = if (std.debug.runtime_safety) vm.trace.witness.fusions.count(t.id, x.exit_instr) else 0;
                std.debug.print("trace {d} exit {d}: generic restores {d}, fusions {d}, {s}\n", .{ t.id, x.exit_instr, fired, fused, @tagName(t.exitSideAt(x.exit_instr)) });
            },
            else => {},
        };
        return err;
    };
}

/// Whether the allocator updates carried slot `slot`'s home in place on
/// `t` (win 2, `SlotInfo.coalesced`); null when `slot` is not carried.
fn inPlace(t: *const TraceCode, slot: u16) !?bool {
    const gpa = testing.allocator;
    const kinds = try gpa.alloc(nativegen.Kind, t.instrs.len);
    defer gpa.free(kinds);
    const slot_of = try gpa.alloc(i32, t.instrs.len);
    defer gpa.free(slot_of);
    if (!nativegen.proveKinds(gpa, t, kinds, slot_of)) return error.ProveFailed;
    var al = nativegen.analyze(gpa, t, kinds, slot_of) orelse return error.AnalyzeBailed;
    defer al.deinit(gpa);
    for (al.slots) |s| {
        if (s.slot == slot and s.class == .carried) return s.coalesced;
    }
    return null;
}

/// The legs that record and run traces.
fn executes(mode: TraceMode) bool {
    return mode != .off and mode != .record_only;
}

/// The first trace of a one-loop program.
fn loopTrace(vm: *Vm) !*const TraceCode {
    if (vm.trace.registry.cache.items.len == 0) return error.NoTrace;
    return &vm.trace.registry.cache.items[0].code;
}

test "doc 89: a branch exit after carried work resumes at the branch target" {
    // The recorded shape takes the else branch; every fifth iteration exits
    // at the branch guard with `c = c + 1` already done. A committed exit
    // resumes at the then branch with that update in place; replaying it
    // would add it twice.
    try expectProgramTuned(
        \\local s, c = 0, 0
        \\for i = 1, 300 do
        \\  c = c + 1
        \\  if i % 5 == 0 then s = s + c else s = s - 1 end
        \\  c = c + 2
        \\end
        \\print(s, c)
    , "27090\t900\n", .{ .committed_exits = true, .inspect = expectNativeRestored });
}

test "doc 89: a committed exit past a sunk store applies that store first" {
    // `t[1] = t[1] + i` is sunk below every guard. The branch exit sits after
    // its bytecode, so the restore applies the store before resuming at the
    // then branch, which reads `t[1]`.
    try expectProgramTuned(
        \\local t = {0.5}
        \\local s = 0
        \\for i = 1, 300 do
        \\  t[1] = t[1] + i
        \\  if i % 3 == 0 then s = s + t[1] else s = s - 1 end
        \\end
        \\print(s, t[1])
    , "1530000\t45150.5\n", .{ .committed_exits = true, .inspect = expectNativeRestored });
}

test "doc 89: a type guard failing mid-iteration resumes at its own bytecode" {
    // `x` turns from integer to float once it passes 1000; the int guard on
    // it fails after `s = s + 1` committed.
    try expectProgramTuned(
        \\local s, x = 0, 1
        \\for i = 1, 200 do
        \\  s = s + 1
        \\  x = x * 2
        \\  if x > 1000 then x = 1.5 end
        \\  s = s + x
        \\end
        \\print(s, x)
    , "30379\t1.5\n", .{ .committed_exits = true, .inspect = expectNativeRestored });
}

test "doc 89: a numeric for's loop exit resumes past the loop with the final control value" {
    // The inner loop ends every outer iteration: its loop-done guard's
    // committed exit resumes after the `for_loop` (the post record), with
    // the iteration's whole body committed.
    try expectProgramTuned(
        \\local s = 0
        \\for j = 1, 30 do
        \\  for i = 1, j do s = s + i * j end
        \\end
        \\print(s)
    , "112840\n", .{ .committed_exits = true, .inspect = expectNativeRestored });
}

test "doc 89: a linked burst ends before a committed inner root" {
    // The post-while continuation links back into the while's root, which is
    // committed. The burst consumes its inner's exits with entry-replay
    // grammar, so it must end at the inner's anchor and let the dispatcher
    // enter the committed root (it once ran it in the burst and replayed a
    // committed exit's iteration: 21 instead of 16). Since §6.15 item 8 the
    // continuation, a `.link`-tailed loop recording, commits too; only a
    // one-shot shape stays entry-replay.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            try expectCommittedFired(vm, mode);
            if (mode == .off or mode == .record_only) return;
            var links: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                const n = t.code.instrs.len;
                if (n != 0 and t.code.instrs[n - 1].op == .link and !t.code.isGlue()) {
                    try testing.expectEqual(DeoptMode.committed, t.code.deopt_mode);
                    links += 1;
                }
                if (t.code.deopt_mode != .entry_replay) continue;
                const why = t.code.commit_refusal orelse return error.TestExpectedRefusal;
                try testing.expect(why == .cont or why == .not_loop_closed);
            }
            if (mode == .record_execute or mode == .record_execute_native) try testing.expect(links > 0);
        }
    };
    try expectProgramTuned(
        \\local s = 0
        \\for r = 1, 28 do
        \\  local b = false
        \\  local i = 0
        \\  while i < (r % 9 + 3) and true do
        \\    b = not b
        \\    i = i + 1
        \\    if b then s = s + i else s = s - i end
        \\  end
        \\end
        \\print(s)
    , "16\n", .{ .committed_exits = true, .hotloop = 56, .inspect = Inspect.run });
}

// --- Phase 2: native generic restore (§6.2, §6.11) -------------------------
// Each program prints every value a restore writes, so a wrong slot on any
// leg changes the output. The native leg must have restored generically and
// through a doc 56 adapter on the committed page (`expectRestoredAndAdapted`).

test "doc 89 §6.2: native restore writes float, bool and int values from registers" {
    // `f` is a carried float (an XMM home), `b` a carried bool, `c` an int;
    // the branch exit after their updates restores all three mid-iteration.
    try expectProgramTuned(
        \\local f, b, c, s = 0.25, false, 0, 0
        \\for i = 1, 300 do
        \\  f = f * 1.5 - c
        \\  b = not b
        \\  c = c + 3
        \\  if i % 7 == 0 then s = s + (b and 1 or 2) + f else s = s - 1 end
        \\end
        \\print(s, f, b, c)
    , "-7.363096043322426e+52\t-7.896153517292121e+53\tfalse\t900\n", .{ .committed_exits = true, .inspect = expectRestoredAndAdapted });
}

test "doc 89 §6.2: native restore names a constant and copies an untyped pass-through" {
    // `k = name` moves a string the trace never types (an invariant slot);
    // the record restores `k` by copying `name`'s slab tag and payload, and
    // `z` from the constant pool.
    try expectProgramTuned(
        \\local name = "abc"
        \\local s, z, k = 0, 0, nil
        \\for i = 1, 300 do
        \\  k = name
        \\  z = 7
        \\  s = s + i
        \\  if i % 4 == 0 then s = s + #k + z else s = s - 1 end
        \\end
        \\print(s, z, k)
    , "45675\t7\tabc\n", .{ .committed_exits = true, .inspect = expectRestoredAndAdapted });
}

test "doc 89 §6.2: native restore runs a swap of two slab-resident slots as one parallel move" {
    // On the one-pass continuation behind `i > lim`, `t` and `u` are entry
    // values no register holds for the exit: the record after the swap
    // restores each from the other's slab cell, so both are read before
    // either is written (`RestoreStoreOp.slab_moves`). `b.X` turning float
    // fails the guard behind the swap.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
            var fired: u64 = 0;
            for (vm.trace.registry.cache.items) |t| switch (t.native) {
                .compiled => |*cc| if (cc.restore) |d| for (d.exits, d.fired) |x, n| {
                    for (d.store_refs[x.stores_begin..][0..x.stores_len]) |si| {
                        if (d.stores[si].op == .slab_moves) fired += n;
                    }
                },
                else => {},
            };
            try testing.expect(fired != 0);
        }
    };
    try expectProgramTuned(
        \\local a = { X = 1, Y = 0 }
        \\local b = { X = 2, Y = 0 }
        \\local function run(t, u, k, lim)
        \\  local acc = 0
        \\  for i = 1, k do
        \\    if i > lim then acc = acc + 1 end
        \\    t, u = u, t
        \\    acc = acc + u.X
        \\    u.Y = i
        \\  end
        \\  return acc
        \\end
        \\print(run(a, b, 400, 150), a.Y, b.Y)
        \\b.X = 2.5
        \\print(run(a, b, 37, 10), a.Y, b.Y)
        \\print(run(a, b, 401, 150), a.Y, b.Y)
        \\print(run(b, a, 37, 10), a.Y, b.Y)
    , "850\t399\t400\n91\t37\t36\n952\t401\t400\n92.5\t36\t37\n", .{ .committed_exits = true, .inspect = Inspect.run });
}

test "doc 89 §6.2: native restore applies a pending hash-field store" {
    try expectProgramTuned(
        \\local t = {x = 0}
        \\local s = 0
        \\for i = 1, 300 do
        \\  t.x = t.x + i
        \\  if i % 5 == 0 then s = s + t.x else s = s - 1 end
        \\end
        \\print(s, t.x)
    , "926960\t45150\n", .{ .committed_exits = true, .inspect = expectRestoredAndAdapted });
}

test "doc 89 §6.2: native restore applies a pending integer array store" {
    try expectProgramTuned(
        \\local t = {1, 2, 3, 4}
        \\local s = 0
        \\for i = 1, 300 do
        \\  t[2] = t[2] + i
        \\  t[(i % 4) + 1] = i
        \\  if i % 3 == 0 then s = s + t[2] else s = s - t[1] end
        \\end
        \\print(s, t[1], t[2], t[3], t[4])
    , "7998\t300\t1194\t298\t299\n", .{ .committed_exits = true, .inspect = expectRestoredAndAdapted });
}

test "doc 89 §6.2: native restore applies a pending closed-upvalue store" {
    try expectProgramTuned(
        \\local function make()
        \\  local total = 0
        \\  return function(n)
        \\    local s = 0
        \\    for i = 1, n do
        \\      total = total + i
        \\      if i % 6 == 0 then s = s + total else s = s - 1 end
        \\    end
        \\    return s, total
        \\  end
        \\end
        \\local f = make()
        \\print(f(300))
    , "776225\t45150\n", .{ .committed_exits = true, .inspect = expectRestoredAndAdapted });
}

test "doc 89 §6.2: native restore applies a pending grid store" {
    // The store writes the cell from a carried value only (a load-then-store
    // of the same cell aborts recording with `store_after_load`).
    try expectProgramTuned(
        \\local m = {}
        \\for i = 1, 8 do m[i] = {1, 2, 3, 4, 5, 6, 7, 8} end
        \\local s = 0
        \\for r = 1, 400 do
        \\  local i = r % 8 + 1
        \\  for j = 1, 8 do
        \\    m[i][j] = s % 97 + j
        \\    if j % 3 == 0 then s = s + m[i][j] else s = s - 1 end
        \\  end
        \\end
        \\print(s, m[1][1], m[8][8])
    , "43692\t12\t20\n", .{ .committed_exits = true, .inspect = expectRestoredAndAdapted });
}

test "doc 89 §6.2: native restore reads spilled values under register pressure" {
    // Twenty carried locals outnumber the allocatable registers, so some
    // homes and transients live in spill cells at the exit.
    try expectProgramTuned(
        \\local a, b, c, d, e, f, g, h, p, q = 0, 1, 2, 3, 4, 5, 6, 7, 8, 9
        \\local k, l, m, n, o, u, v, w, x, y = 10, 11, 12, 13, 14, 15, 16, 17, 18, 19
        \\local s = 0
        \\for i = 1, 300 do
        \\  a = a + 1; b = b + 2; c = c + 3; d = d + 4; e = e + 5
        \\  f = f + 6; g = g + 7; h = h + 8; p = p + 9; q = q + 10
        \\  k = k + a; l = l + b; m = m + c; n = n + d; o = o + e
        \\  u = u + f; v = v + g; w = w + h; x = x + p; y = y + q
        \\  if i % 9 == 0 then s = s + a + k + y else s = s - 1 end
        \\end
        \\print(s, a, b, c, d, e, f, g, h, p, q)
        \\print(k, l, m, n, o, u, v, w, x, y)
    , "5660619\t300\t601\t902\t1203\t1504\t1805\t2106\t2407\t2708\t3009\n" ++
        "45160\t90611\t136062\t181513\t226964\t272415\t317866\t363317\t408768\t454219\n", .{ .committed_exits = true, .inspect = expectRestoredAndAdapted });
}

test "doc 89 §6.5: a committed loop updates its carried slots in place across the bottom loop test" {
    // `s` and `i` are updated before the loop test, whose exit restores both
    // from its record. Entry replay must keep each old value up to that
    // test (win 2's condition 1), so the same trace off the switch copies
    // both at the back edge.
    const src =
        \\local i, s = 0, 0
        \\while i < 3000 do
        \\  s = s + i
        \\  i = i + 1
        \\end
        \\print(i, s)
    ;
    const out = "3000\t4498500\n";
    const Inspect = struct {
        fn on(vm: *Vm, mode: TraceMode) !void {
            try expectNativeRestored(vm, mode);
            if (!executes(mode)) return;
            const t = try loopTrace(vm);
            try testing.expectEqual(DeoptMode.committed, t.deopt_mode);
            try testing.expectEqual(@as(?bool, true), try inPlace(t, 0));
            try testing.expectEqual(@as(?bool, true), try inPlace(t, 1));
        }
        fn off(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            const t = try loopTrace(vm);
            try testing.expectEqual(DeoptMode.entry_replay, t.deopt_mode);
            try testing.expectEqual(@as(?bool, false), try inPlace(t, 0));
            try testing.expectEqual(@as(?bool, false), try inPlace(t, 1));
        }
    };
    try expectProgramTuned(src, out, .{ .committed_exits = true, .inspect = Inspect.on });
    try expectProgramTuned(src, out, .{ .committed_exits = false, .inspect = Inspect.off });
}

test "doc 89 §6.5: a slot whose new value is computed before an exit that still needs the old one stays in its home" {
    // `i = t` is computed by `i + 1` before the break guard, but the break
    // exit resumes with `i` unassigned and live (`print(i)`): its restore
    // writes `i` from the home, so the add must not land there (§6.4 step 2).
    try expectProgramTuned(
        \\local i, s = 0, 0
        \\while true do
        \\  local t = i + 1
        \\  if t > 2500 then break end
        \\  s = s + t
        \\  i = t
        \\end
        \\print(i, s)
    , "2500\t3126250\n", .{ .committed_exits = true, .inspect = struct {
        fn f(vm: *Vm, mode: TraceMode) !void {
            try expectNativeRestored(vm, mode);
            if (!executes(mode)) return;
            const t = try loopTrace(vm);
            try testing.expectEqual(DeoptMode.committed, t.deopt_mode);
            try testing.expectEqual(@as(?bool, false), try inPlace(t, 0));
        }
    }.f });
}

test "doc 89 §6.4 step 3: a carried slot dead at the exit is not restored, so it updates in place" {
    // `x` and the `for` index are dead after the loop: the loop exit's
    // record leaves them out and the restore does not write them (doc 61's
    // contract), so nothing keeps their old values to the loop test.
    try expectProgramTuned(
        \\local s, x = 0, 0
        \\for i = 1, 3000 do
        \\  x = x + i
        \\  s = s + x % 7
        \\end
        \\print(s)
    , "6005\n", .{
        .committed_exits = true,
        .inspect = struct {
            fn f(vm: *Vm, mode: TraceMode) !void {
                try expectNativeRestored(vm, mode);
                if (!executes(mode)) return;
                const t = try loopTrace(vm);
                try testing.expectEqual(DeoptMode.committed, t.deopt_mode);
                try testing.expectEqual(@as(?bool, true), try inPlace(t, 0)); // s
                try testing.expectEqual(@as(?bool, true), try inPlace(t, 1)); // x
                try testing.expectEqual(@as(?bool, true), try inPlace(t, 2)); // the index
            }
        }.f,
    });
}

test "doc 89 §6.13: a committed page's exit adapter is armed and fuses into its child" {
    // An adapter leaves the slab coherent at `P` and enters its child there:
    // a P-entry arm, so a committed parent arms it and its hops skip the
    // dispatcher. The child is `entry_replay`, so the fused ledger is the
    // adapter's row and then the child's own rows.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            try expectRestoredAndAdapted(vm, mode);
            if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
            // Cumulative: a link can be gone from the live set by the time
            // the run ends. The program has one loop, so these are the
            // committed page's.
            const ts = &vm.trace;
            testing.expect(ts.exit_side_arms > 0 and ts.exit_side_fused > 0) catch |e| {
                std.debug.print("exit side: binds={d} hops={d} arms={d} fused={d} disarms={d}\n", .{ ts.exit_side_binds, ts.exit_side_hops, ts.exit_side_arms, ts.exit_side_fused, ts.exit_side_disarms });
                return e;
            };
        }
    };
    try expectProgramTuned(
        \\local t = {0.5}
        \\local s = 0
        \\for i = 1, 3000 do
        \\  t[1] = t[1] + i
        \\  if i % 3 == 0 then s = s + t[1] else s = s - 1 end
        \\end
        \\print(s, t[1])
    , "1503000000\t4501500.5\n", .{ .committed_exits = true, .inspect = Inspect.run });
}

test "doc 89 §6.13: a committed parent takes no arm that enters at the anchor" {
    // The arm funnel refuses every anchor-entry kind out of a committed
    // page; frame transitions (`ret_cont`, `call_head`) and a committed
    // page's exit adapter (`expectRestoredAndAdapted`) are P-entry arms.
    // Arms INTO a committed page are Phase 4b's (the next test). A
    // committed `.link` continuation's terminal `.link` is not an exit
    // (§6.13, Phase 8): its `link_terminal` arm enters the inner root with
    // that root's entry state, so it is not probed (a successful probe
    // would write the slot).
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            try expectNativeRestored(vm, mode);
            if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
            const cache = vm.trace.registry.cache.items;
            var checked: usize = 0;
            for (cache) |p| {
                if (p.code.deopt_mode != .committed or p.native != .compiled) continue;
                for (cache) |c| {
                    if (c.native != .compiled) continue;
                    const kinds = [_]ArmKind{ .ordinary_guard, .sibling_handoff, .region_bridge, .link_terminal };
                    // `arm` refuses before writing anything, so probing it
                    // leaves every slot as the run left it.
                    for (0..p.code.instrs.len) |ei| for (kinds) |kind| {
                        if (kind == .link_terminal and ei + 1 == p.code.instrs.len and p.code.instrs[ei].op == .link) continue;
                        try testing.expect(!try trace_link.armNativeLink(&vm.trace, p, @intCast(ei), c, kind));
                        checked += 1;
                    };
                }
            }
            try testing.expect(checked > 0);
        }
    };
    try expectProgramTuned(
        \\local s, c = 0, 0
        \\for i = 1, 300 do
        \\  c = c + 1
        \\  if i % 5 == 0 then s = s + c else s = s - 1 end
        \\  c = c + 2
        \\end
        \\print(s, c)
    , "27090\t900\n", .{ .committed_exits = true, .inspect = Inspect.run });
}

test "doc 89 §6.13 (Phase 4b): a continuation links into a committed root" {
    // The loop root commits; its branch exit grows an exit-side
    // continuation that ends in a `.link` back to the root. Phase 4b arms
    // that `.link` into the committed root, so a span fuses through it.
    // Before 4b every iteration after the branch paid a ledger walk and a
    // tier-0 lap. The span used to end in the root's committed loop-done
    // row; since the committed loop-done links (doc 89 §6.13, Phase 4) the
    // root's loop-done exit arms into the glue that returns to the caller,
    // and the spans run on through it. Since §6.15 item 8 that arm is the
    // loop-done's exit side, not a `.loop_done_linked` slot.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
            const ts = &vm.trace;
            const ld = try committedLoopDoneExitSideArms(vm);
            testing.expect(ts.native_link_arms > 0 and ld > 0 and ts.exit_side_fused > 0 and ts.native_loopdone_link_fused == 0) catch |e| {
                std.debug.print("committed exits={d} fused={d} link arms={d} loop-done exit-side arms={d} exit-side fused={d} loop-done fused={d}\n", .{ ts.committed_exits, ts.committed_exits_fused, ts.native_link_arms, ld, ts.exit_side_fused, ts.native_loopdone_link_fused });
                return e;
            };
        }
    };
    try expectProgramTuned(
        \\local function f(a)
        \\  local s = 0
        \\  for i = 1, #a do
        \\    local v = a[i]
        \\    if v % 2 == 0 then s = s + v else s = s + 1 end
        \\  end
        \\  return s
        \\end
        \\local a = {}
        \\for i = 1, 40 do a[i] = i end
        \\local total = 0
        \\for r = 1, 300 do total = total + f(a) end
        \\print(total)
    , "132000\n", .{ .committed_exits = true, .inspect = Inspect.run });
}

test "doc 89 §6.13 (Phase 4): a committed inner loop's loop-done links to its continuation" {
    // The inner `for` commits; its loop-done exit restores the post-loop
    // record. Phase 4 let that exit arm a continuation at the post-loop
    // pc through a `.loop_done_linked` slot and a compiled restore. Since
    // §6.15 item 8 the exit attaches on its exit side instead: its adapter
    // writes the record and jumps into the continuation. Before Phase 4,
    // every outer iteration left the page through the restore trampoline
    // and tier 0 ran the outer body. The second program carries a float
    // across the loop-done exit, so a row restores from an XMM home.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
            const linked = try committedLoopDoneExitSideArmsInto(vm, .link_continuation);
            const ts = &vm.trace;
            testing.expect(linked > 0 and ts.exit_side_fused > 0 and ts.native_loopdone_link_fused == 0) catch |e| {
                std.debug.print("committed loop-done exit-side arms={d} exit-side fused={d} loop-done fused={d}\n", .{ linked, ts.exit_side_fused, ts.native_loopdone_link_fused });
                return e;
            };
        }
    };
    try expectProgramTuned(
        \\local t = {}
        \\for i = 1, 64 do t[i] = i * 100000 end
        \\local s = 0
        \\for j = 1, 300 do
        \\  for i = 1, 64 do
        \\    t[i] = t[i] + j
        \\  end
        \\  s = s + t[j % 64 + 1]
        \\end
        \\print(s)
    , "939945100\n", .{ .committed_exits = true, .inspect = Inspect.run });
    try expectProgramTuned(
        \\local t = {}
        \\for i = 1, 64 do t[i] = i end
        \\local s = 0.5
        \\for j = 1, 300 do
        \\  local x = 0.5
        \\  for i = 1, 64 do
        \\    x = x * 0.75 + t[i]
        \\  end
        \\  s = s + x + j
        \\end
        \\print(s)
    , "118350.50003784048\n", .{ .committed_exits = true, .inspect = Inspect.run });
}

test "doc 89 §6.13 (Phase 4): glue returning into a caller links into the next helper's committed root" {
    // Two helpers with a loop each, called in turn (doc 87's loop ring).
    // Both loops commit. The glue that runs from one helper's return to
    // the next helper's loop must arm its `.link` terminal into that
    // committed root; before, `armGlueTerminalLink` only took entry-replay
    // roots, so every round ran a tier-0 lap per helper.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
            var linked: usize = 0;
            for (vm.trace.registry.native_physical.armedLinks()) |l| {
                if (l.kind == .link_terminal and l.parent.code.isGlue() and l.child.code.deopt_mode == .committed) linked += 1;
            }
            const ts = &vm.trace;
            // Each helper's committed loop-done carries on into the glue
            // through its exit side (§6.15 item 8).
            const ld = try committedLoopDoneExitSideArmsInto(vm, .glue);
            testing.expect(linked > 0 and ld > 0 and ts.exit_side_fused > 0) catch |e| {
                std.debug.print("glue->committed arms={d} link arms={d} loop-done exit-side arms={d} exit-side fused={d}\n", .{ linked, ts.native_link_arms, ld, ts.exit_side_fused });
                return e;
            };
        }
    };
    try expectProgramTuned(
        \\local data = {}
        \\for i = 1, 16 do data[i] = i % 13 end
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
        \\local check = 0
        \\for round = 1, 400 do
        \\  check = (check * 31 + sum(data) + weigh(data)) % 1000000007
        \\  data[round % 16 + 1] = round % 13
        \\end
        \\print(check)
    , "583374319\n", .{ .committed_exits = true, .inspect = Inspect.run });
}

test "doc 89 §6.13 (Phase 4): a glue burst that ends in a committed root's exit resumes at its record" {
    // Glue returns from `sum` and links into `scan`'s committed while
    // root, which then exits through a committed guard: the burst's last
    // row is `.committed`, its record already restored mid-iteration. The
    // glue burst's own ledger walk used to fall through to "resume at the
    // last owner's anchor", re-running `scan`'s body from the restored
    // state (bench/globals_script read `t[#t + 1]` and raised).
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
            const ts = &vm.trace;
            testing.expect(ts.committed_exits_fused > 0 and ts.glue_stats.arms > 0) catch |e| {
                std.debug.print("committed fused={d} glue arms={d}\n", .{ ts.committed_exits_fused, ts.glue_stats.arms });
                return e;
            };
        }
    };
    try expectProgramTuned(
        \\local data = {}
        \\for i = 1, 16 do data[i] = i % 13 end
        \\local function sum(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local function scan(t)
        \\  local i = 1
        \\  local c = 0
        \\  while i <= #t do
        \\    if t[i] > 6 then c = c + t[i] end
        \\    i = i + 1
        \\  end
        \\  return c
        \\end
        \\local check = 0
        \\for round = 1, 400 do
        \\  check = (check * 31 + sum(data) + scan(data)) % 1000000007
        \\  data[round % 16 + 1] = round % 13
        \\end
        \\print(check)
    , "179993479\n", .{ .committed_exits = true, .inspect = Inspect.run });
}

test "doc 89 §6.13 (Phase 4): a committed while loop's exit arms glue at its record's pc" {
    // bench/globals_script's `reap`: its `while` test exit is a glue seed
    // (the continuation returns to `tick`). The first glue recordings at
    // the exit abort and its exit-side route gives up; with entry replay
    // every later firing re-armed the glue as tier 0 replayed to the
    // post-loop pc, until one committed and revived the route. A
    // committed exit lands at that pc itself, and none of its consumers
    // armed glue there, so `reap`'s exit never linked again (+13% on the
    // row against switch off).
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
            var reap_glue = false;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.isGlue() and std.mem.eql(u8, t.code.anchor.proto.name, "reap")) reap_glue = true;
            }
            testing.expect(reap_glue and vm.trace.committed_exits > 0) catch |e| {
                std.debug.print("glue recordings={d} committed exits={d}\n", .{ vm.trace.glue_stats.recordings, vm.trace.committed_exits });
                return e;
            };
        }
    };
    try expectProgramTuned(
        \\TICKS = 1000
        \\WIDTH = 640
        \\HEIGHT = 480
        \\MAX_ENTITIES = 48
        \\PROBES = 6
        \\REACH = 24
        \\
        \\seed = 42
        \\frame = 0
        \\spawned = 0
        \\removed = 0
        \\bounces = 0
        \\hits = 0
        \\score = 0
        \\entities = {}
        \\
        \\function rand(n)
        \\    seed = (seed * 16807) % 2147483647
        \\    return seed % n
        \\end
        \\
        \\function spawn()
        \\    entities[#entities + 1] = {
        \\        x = rand(WIDTH),
        \\        y = rand(HEIGHT),
        \\        dx = rand(9) - 4,
        \\        dy = rand(9) - 4,
        \\        hp = 2 + rand(4),
        \\    }
        \\    spawned = spawned + 1
        \\end
        \\
        \\function clamp(v, lo, hi)
        \\    return math.max(lo, math.min(hi, v))
        \\end
        \\
        \\function bounce(e)
        \\    bounces = bounces + 1
        \\    e.hp = e.hp - 1
        \\end
        \\
        \\function move(e)
        \\    e.x = e.x + e.dx
        \\    e.y = e.y + e.dy
        \\    if e.x < 0 or e.x >= WIDTH then
        \\        e.dx = -e.dx
        \\        e.x = clamp(e.x, 0, WIDTH - 1)
        \\        bounce(e)
        \\    end
        \\    if e.y < 0 or e.y >= HEIGHT then
        \\        e.dy = -e.dy
        \\        e.y = clamp(e.y, 0, HEIGHT - 1)
        \\        bounce(e)
        \\    end
        \\end
        \\
        \\function near(a, b)
        \\    return math.abs(a.x - b.x) + math.abs(a.y - b.y) < REACH
        \\end
        \\
        \\function collide()
        \\    local n = #entities
        \\    if n < 2 then
        \\        return
        \\    end
        \\    for _ = 1, PROBES do
        \\        local a = entities[rand(n) + 1]
        \\        local b = entities[rand(n) + 1]
        \\        if a ~= b and near(a, b) then
        \\            hits = hits + 1
        \\            a.hp = a.hp - 1
        \\            score = (score + frame * 7 + math.floor(a.x / 3)) % 1000000007
        \\        end
        \\    end
        \\end
        \\
        \\function reap()
        \\    local i = 1
        \\    while i <= #entities do
        \\        if entities[i].hp <= 0 then
        \\            entities[i] = entities[#entities]
        \\            entities[#entities] = nil
        \\            removed = removed + 1
        \\        else
        \\            i = i + 1
        \\        end
        \\    end
        \\end
        \\
        \\function tick()
        \\    frame = frame + 1
        \\    if #entities < MAX_ENTITIES and rand(3) == 0 then
        \\        spawn()
        \\    end
        \\    for i = 1, #entities do
        \\        move(entities[i])
        \\    end
        \\    collide()
        \\    reap()
        \\end
        \\
        \\for _ = 1, TICKS do
        \\    tick()
        \\end
        \\
        \\local pos = 0
        \\for i = 1, #entities do
        \\    pos = (pos + entities[i].x * 31 + entities[i].y) % 1000000007
        \\end
        \\print(frame, spawned, removed, bounces, hits, score, pos)
    , "1000\t157\t110\t387\t25\t81070\t496628\n", .{ .committed_exits = true, .inspect = Inspect.run });
}

test "doc 89: with the switch off no trace is committed and no exit names a record" {
    const Inspect = struct {
        fn run(vm: *Vm, _: TraceMode) !void {
            try testing.expectEqual(@as(u64, 0), vm.trace.committed_exits);
            for (vm.trace.registry.cache.items) |t| {
                try testing.expect(t.code.deopt_mode != .committed);
                try testing.expectEqual(@as(?exit_attach.CommitRefusal, null), t.code.commit_refusal);
                if (t.code.deopt_mode == .entry_replay) for (t.code.instrs) |ins| try testing.expectEqual(@as(trace_ir.SnapIdx, 0), ins.snap);
            }
        }
    };
    try expectProgramTuned(
        \\local s, c = 0, 0
        \\for i = 1, 300 do
        \\  c = c + 1
        \\  if i % 5 == 0 then s = s + c else s = s - 1 end
        \\  c = c + 2
        \\end
        \\print(s, c)
    , "27090\t900\n", .{ .committed_exits = false, .inspect = Inspect.run });
}

test "doc 89 §6.10: a committed trace round-trips its mode, every resume pc and every snapshot ref" {
    // Wire v7: everything the restore reads rides the trace file, field for
    // field, so the visualiser sees the same exit contract the VM ran.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            try expectCommittedFired(vm, mode);
            if (mode == .off or mode == .record_only) return;
            const gpa = testing.allocator;
            const bytes = try vm.trace.encodeTraceFile(gpa);
            defer gpa.free(bytes);
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const file = try traceser.schema.TraceFile.decode(arena.allocator(), bytes);
            const cache = vm.trace.registry.cache.items;
            try testing.expectEqual(cache.len, file.traces.len);
            var saw_post = false;
            for (cache, file.traces) |t, d| {
                const c = &t.code;
                try testing.expectEqual(t.id, d.id);
                try testing.expectEqual(@backingInt(c.deopt_mode), d.deopt_mode);
                for (c.instrs, d.instrs) |o, w| try testing.expectEqual(o.snap, w.snap);
                try testing.expectEqualSlices(trace_ir.SnapIdx, c.exit_snap_by_ord, d.exit_snap_by_ord);
                try testing.expectEqual(c.exit_snapshots.len, d.exit_snapshots.len);
                for (c.exit_snapshots, d.exit_snapshots) |o, w| {
                    try testing.expectEqual(o.resume_pc, w.resume_pc);
                    try testing.expectEqual(o.slots_begin, w.slots_begin);
                    try testing.expectEqual(o.slots_len, w.slots_len);
                    try testing.expectEqual(o.register_count, w.register_count);
                    try testing.expectEqual(o.coherent, w.flags & traceser.snap_flag_coherent != 0);
                    try testing.expectEqual(o.post, w.flags & traceser.snap_flag_post != 0);
                    saw_post = saw_post or o.post;
                }
                try testing.expectEqual(c.exit_snapshot_slots.len, d.exit_snapshot_slots.len);
                for (c.exit_snapshot_slots, d.exit_snapshot_slots) |o, w| {
                    try testing.expectEqual(o.slot, w.slot);
                    try testing.expectEqual(o.ref, w.ref);
                }
            }
            // The loop-done guard's record resumes past the `for_loop`.
            try testing.expect(saw_post);
        }
    };
    try expectProgramTuned(
        \\local s = 0
        \\for j = 1, 30 do
        \\  for i = 1, j do s = s + i * j end
        \\end
        \\print(s)
    , "112840\n", .{ .committed_exits = true, .inspect = Inspect.run });
}

test "doc 89 Phase 1: the compile counter counts each native verdict once" {
    // `nativeFor` compiles a trace at most once and memoizes the verdict, so
    // every compile attempt left a trace with one, and every bail an
    // `.unsupported` verdict. (Retired traces would break the equality;
    // this program retires none.)
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            var verdicts: u64 = 0;
            var bails: u64 = 0;
            for (vm.trace.registry.cache.items) |t| switch (t.native) {
                .unattempted => {},
                .compiled => verdicts += 1,
                .unsupported => {
                    verdicts += 1;
                    bails += 1;
                },
            };
            try testing.expectEqual(verdicts, vm.trace.native_compiles);
            try testing.expectEqual(bails, vm.trace.native_compile_bails);
            if (mode == .record_execute_native and @import("nativegen.zig").is_x64_linux)
                try testing.expect(vm.trace.native_compiles - vm.trace.native_compile_bails > 0);
        }
    };
    try expectProgramTuned(
        \\local s = 0
        \\for j = 1, 30 do
        \\  for i = 1, j do s = s + i * j end
        \\end
        \\print(s)
    , "112840\n", .{ .inspect = Inspect.run });
}

test "doc 89 §6.6: a guard before the iteration's first effect resumes at the iteration start" {
    // LuaJIT's loop snapshot: the append guard of `p[i] = true` precedes the
    // iteration's first effect (its own store), so it exits to the
    // iteration start, not to its bytecode with `true` loaded. The second
    // and third calls reuse the array the first one grew, so the append
    // trace fails that guard on every entry: anchor-coherent, it hands off to
    // the in-bounds sibling as an entry-replay trace does (doc 47), instead
    // of resuming mid-iteration on every entry.
    try expectProgramTuned(
        \\local function fill(p, m)
        \\  for i = 1, m do p[i] = true end
        \\end
        \\local p = {}
        \\fill(p, 3000)
        \\fill(p, 2000)
        \\fill(p, 2000)
        \\local n = 0
        \\for i = 1, #p do if p[i] then n = n + 1 end end
        \\print(n)
    , "3000\n", .{ .committed_exits = true, .inspect = struct {
        fn f(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            var seen: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.deopt_mode != .committed) continue;
                for (t.code.instrs, 0..) |ins, i| {
                    if (ins.op != .guard_append) continue;
                    seen += 1;
                    try testing.expect(ins.ord != 0);
                    try testing.expectEqual(@as(trace_ir.SnapIdx, 0), ins.snap);
                    try testing.expectEqual(@as(u32, 0), exit_attach.exitWork(&t.code, i));
                }
            }
            try testing.expect(seen > 0);
        }
    }.f });
}

/// A wanted own-record exit whose continuation never binds (`#{c, c}`
/// aborts its recording) gives up after `tryside` attempts on every
/// executing leg, so the resume action runs a bounded number of times.
fn expectUnboundExitGivesUp(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    try expectCommittedFired(vm, mode);
    const ts = &vm.trace;
    try testing.expectEqual(@as(u64, 0), ts.exit_side_binds);
    try testing.expect(ts.exit_side_giveups >= 1);
    try testing.expect(ts.exit_side_committed_routes <= ts.config.tryside);
}

const unbound_exit_src =
    \\local s, c = 0, 0
    \\for i = 1, 300 do
    \\  c = c + 1
    \\  if i % 3 == 0 then s = s + #{c, c} else s = s - 1 end
    \\  c = c + 2
    \\end
    \\print(s, c)
;

test "doc 89 §6.15 round 11: a wanted exit whose child never binds gives up when its page has adapters" {
    // The adapter is published, so each firing that could take it is an
    // attempt; the `tryside`-th gives the exit up.
    try expectProgramTuned(unbound_exit_src, "0\t900\n", .{ .committed_exits = true, .inspect = expectUnboundExitGivesUp });
}

test "doc 89 §6.15 round 11: a wanted exit whose page has no adapters gives up on resume-action runs" {
    // With no adapter published (tier 1a, or a native page built without
    // exit adapters), the resume action is the exit's only service, so each
    // run of it is the attempt (`chargeResumeAttempt`). Before round 11 such
    // an exit stayed wanted for good and every firing ran the action.
    try expectProgramTuned(unbound_exit_src, "0\t900\n", .{ .committed_exits = true, .exit_side_native = false, .inspect = expectUnboundExitGivesUp });
}

/// Doc 89 §6.15 (state equivalence): on the native leg some committed page
/// has an exit that restores its own record (`usesOwnRecord`), carries a
/// built adapter, and restored generically before the adapter took over,
/// so the output pins both paths' state at `P` for that one exit. Both
/// read the same record: the adapter's (`exitSideSnapIdx`) is the one
/// `restoreExit` names.
fn expectOwnRecordBothPaths(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    try testing.expect(vm.trace.exit_side_native_hops > 0);
    var both: usize = 0;
    for (vm.trace.registry.cache.items) |t| switch (t.native) {
        .compiled => |*cc| if (t.code.deopt_mode == .committed) {
            const d = cc.restore orelse continue;
            for (cc.exit_adapters.items) |ad| {
                if (!exit_attach.usesOwnRecord(&t.code, ad.exit)) continue;
                const ri = d.indexOf(ad.exit) orelse continue;
                try testing.expectEqual(@as(u32, t.code.exitSideSnapIdx(ad.exit).?), d.exits[ri].snap);
                both += @intFromBool(d.fired[ri] > 0);
            }
        },
        else => {},
    };
    try testing.expect(both > 0);
}

test "doc 89 §6.15: an own-record exit with a carried slot live at the branch and dead at P restores and adapts alike" {
    // `c` is updated before the branch and overwritten in the taken arm:
    // the exit's record need not restore it, both paths must agree on `s`.
    try expectProgramTuned(
        \\local s, c = 0, 0
        \\for i = 1, 300 do
        \\  c = c + i
        \\  if i % 4 == 0 then
        \\    c = 0
        \\    s = s + 1
        \\  else
        \\    s = s + c
        \\  end
        \\end
        \\print(s, c)
    , "67425\t0\n", .{ .committed_exits = true, .inspect = expectOwnRecordBothPaths });
}

test "doc 89 §6.15: an own-record exit restores carried aliases alike on both paths" {
    // `b = a` makes two carried slots hold one value at the exit.
    try expectProgramTuned(
        \\local a, b, s = 0, 0, 0
        \\for i = 1, 300 do
        \\  a = a + i
        \\  b = a
        \\  if i % 5 == 0 then s = s + b else s = s - a + b - 1 end
        \\end
        \\print(s, a, b)
    , "926960\t45150\t45150\n", .{ .committed_exits = true, .inspect = expectOwnRecordBothPaths });
}

/// Doc 89 §6.15 item 5 (review round 10): the consumers of a `.committed`
/// firing. Each classifies the firing once (`committedRoutes`), before its
/// own `noteTakenExit` can move the exit side, and charges that one answer.
const CommittedConsumer = enum { direct, ledger, glue };

/// A cold own-record exit of a committed trace: attachable, not a budget
/// exit, still `.none`.
fn coldOwnRecordExit(vm: *Vm) ?struct { t: *trace_mod.Trace, e: u32 } {
    for (vm.trace.registry.cache.items) |t| {
        if (t.code.deopt_mode != .committed) continue;
        for (t.code.instrs, 0..) |ins, i| {
            const e: u32 = @intCast(i);
            if (!trace_ir.isSideExitGuardOp(ins.op) or t.code.isBudgetExit(e)) continue;
            if (!trace_link.ownRecordExit(t, e) or t.exitSideAt(e) != .none) continue;
            if (t.exit_counts[e] == trace_mod.Trace.EXIT_COUNT_DONE) continue;
            return .{ .t = t, .e = e };
        }
    }
    return null;
}

/// One `.committed` firing of exit `e` of `t` after `local` laps, through
/// consumer `c`. True when it was charged doc 56's way (`local + 1`): with
/// `min_useful` at `local + 1`, only that charge counts a hit. The firing
/// must resume at the exit's own record.
fn firedForward(vm: *Vm, c: CommittedConsumer, t: *trace_mod.Trace, e: u32, local: usize) !bool {
    return firedAtThreshold(vm, c, t, e, local, local + 1);
}

/// The same firing with `min_useful` one higher: true only for a charge
/// above `local + 1`, which no rule makes.
fn firedOvercharged(vm: *Vm, c: CommittedConsumer, t: *trace_mod.Trace, e: u32, local: usize) !bool {
    return firedAtThreshold(vm, c, t, e, local, local + 2);
}

fn firedAtThreshold(vm: *Vm, c: CommittedConsumer, t: *trace_mod.Trace, e: u32, local: usize, min_useful: usize) !bool {
    const ts = &vm.trace;
    const snap = t.code.instrs[e].snap;
    const p: u32 = @intCast(t.code.exit_snapshots[snap - 1].resume_pc);
    const row: trace_exec.LedgerEntry = .{ .cum = local, .id = t.id, .exit = e, .reason = .committed, .kind = .committed, .outcome = .normal };
    const min0 = ts.config.min_useful;
    defer ts.config.min_useful = min0;
    ts.config.min_useful = @intCast(min_useful);
    const hits0 = t.hit_count;
    const resumed: u32 = switch (c) {
        .direct => ts.consumeCommittedExit(t, e, snap, local),
        .glue => ts.consumeGlueCommittedRow(t, row, true, local, true, .deferred),
        .ledger => blk: {
            const rows = [_]trace_exec.LedgerEntry{row};
            var lc: usize = 0;
            var rpc: u32 = 999;
            var hops: usize = 0;
            switch (ts.replayLedger(&rows, t, t.code.anchor.pc, t.code.anchor.proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
                .return_result => |r| {
                    try testing.expectEqual(local, r.completed);
                    break :blk r.resume_pc.?;
                },
                else => return error.TestUnexpectedResult,
            }
        },
    };
    try testing.expectEqual(p, resumed);
    return t.hit_count != hits0;
}

/// Drives one cold own-record exit through `c` across both boundaries:
/// a cold firing and the `hotexit`-th (which wants the exit) charge
/// §6.7's way, the next ones doc 56's, and a given-up exit's §6.7's again.
fn expectConsumerClassifies(comptime c: CommittedConsumer) fn (*Vm, TraceMode) anyerror!void {
    return struct {
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            const found = coldOwnRecordExit(vm) orelse return error.TestNoColdOwnRecordExit;
            const t = found.t;
            const e = found.e;
            const hot = vm.trace.config.hotexit;

            t.exit_counts[e] = 0;
            try testing.expect(!try firedForward(vm, c, t, e, 0));
            try testing.expect(!try firedForward(vm, c, t, e, 2));
            // §6.7's charge is the whole laps, not less: two laps count
            // at threshold 2.
            try testing.expect(try firedAtThreshold(vm, c, t, e, 2, 2));
            try testing.expectEqual(exit_attach.ExitSide.none, t.exitSideAt(e));

            // The `hotexit`-th firing wants the exit while it is consumed;
            // it was classified before, so it keeps §6.7's charge.
            t.exit_counts[e] = hot - 1;
            try testing.expect(!try firedForward(vm, c, t, e, 0));
            try testing.expect(t.exitSideAt(e).materializes());
            try testing.expect(try firedForward(vm, c, t, e, 0));
            try testing.expect(try firedForward(vm, c, t, e, 2));
            // Exactly `local + 1`: nothing counts one threshold up.
            try testing.expect(!try firedOvercharged(vm, c, t, e, 0));
            try testing.expect(!try firedOvercharged(vm, c, t, e, 2));
            try testing.expect(t.exitSideAt(e).materializes());

            // Given up (the give-up itself is pinned by the round-11
            // tests): §6.7's charge again.
            t.exit_side[e] = .gave_up;
            try testing.expect(!try firedForward(vm, c, t, e, 0));
            try testing.expect(!try firedForward(vm, c, t, e, 2));
            try testing.expect(try firedAtThreshold(vm, c, t, e, 2, 2));
        }
    }.inspect;
}

/// The carried-slot program above with exits kept cold (`hotexit` past
/// the loop's firings), so the probe owns every transition.
const cold_exit_src =
    \\local s, c = 0, 0
    \\for i = 1, 300 do
    \\  c = c + i
    \\  if i % 4 == 0 then
    \\    c = 0
    \\    s = s + 1
    \\  else
    \\    s = s + c
    \\  end
    \\end
    \\print(s, c)
;

test "doc 89 §6.15 item 5: the direct consumer classifies a committed firing before it moves the exit side" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectConsumerClassifies(.direct) });
}

test "doc 89 §6.15 item 5: replayLedger classifies a committed row before it moves the exit side" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectConsumerClassifies(.ledger) });
}

test "doc 89 §6.15 item 5: the glue burst classifies a committed row before it moves the exit side" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectConsumerClassifies(.glue) });
}

/// Doc 89 Phase 7 / §6.15 item 5: a budget exit is latched served at
/// commit, so no firing on any consumer moves it off `.none`, and every one
/// keeps §6.7's charge (never progress: `committedExitWorked`).
fn expectBudgetKeepsCommittedCharge(comptime c: CommittedConsumer) fn (*Vm, TraceMode) anyerror!void {
    return struct {
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            const found: struct { t: *trace_mod.Trace, e: u32 } = blk: for (vm.trace.registry.cache.items) |t| {
                if (t.code.deopt_mode != .committed or t.code.alloc_bound == 0) continue;
                for (t.code.instrs, 0..) |_, i| {
                    if (t.code.isBudgetExit(i)) break :blk .{ .t = t, .e = @intCast(i) };
                }
            } else return error.TestNoBudgetExit;
            const t = found.t;
            const e = found.e;
            try testing.expect(exit_attach.exitRestoresRecord(&t.code, e));
            const n = @as(usize, vm.trace.config.hotexit) + vm.trace.config.tryside + 2;
            for (0..n) |k| {
                try testing.expect(!try firedForward(vm, c, t, e, k % 3));
                // Whole laps, not less.
                if (k % 3 != 0) try testing.expect(try firedAtThreshold(vm, c, t, e, k % 3, k % 3));
                try testing.expectEqual(exit_attach.ExitSide.none, t.exitSideAt(e));
            }
            try testing.expectEqual(trace_mod.Trace.EXIT_COUNT_DONE, t.exit_counts[e]);
        }
    }.inspect;
}

/// Phase 7's shape: the store and carried update precede the first
/// allocation, so the lazily placed `guard_gc` keeps its own record.
const budget_exit_src =
    \\local t = {0, 0, 0, 0, 0, 0, 0, 0}
    \\local rev = string.reverse
    \\local u = 0
    \\for i = 1, 4000 do
    \\  t[i % 8 + 1] = i
    \\  u = u + 1
    \\  local s = tostring(i)
    \\  u = u + #rev(s)
    \\end
    \\print(u, t[1], t[8])
;

test "doc 89 §6.15 item 5: a budget exit keeps §6.7's charge on every committed consumer" {
    inline for (.{ CommittedConsumer.direct, .ledger, .glue }) |c|
        try expectProgramTuned(budget_exit_src, "18893\t4000\t3999\n", .{ .committed_exits = true, .inspect = expectBudgetKeepsCommittedCharge(c) });
}

/// Doc 89 §6.15 item 4 (review round 11): with the exit's adapter
/// published, only a firing that could take it is an attempt. Committed
/// firings on every consumer and runs of the resume action never strike,
/// however many, and one direct firing after them spends one attempt
/// without giving the exit up. Without an adapter (tier 1a) the consumers
/// still never strike; the resume action's runs do (the round-11 tests).
fn expectIndirectNeverStrikes(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    const ts = &vm.trace;
    const found = coldOwnRecordExit(vm) orelse return error.TestNoColdOwnRecordExit;
    const t = found.t;
    const e = found.e;
    t.exit_counts[e] = ts.config.hotexit - 1;
    _ = try firedForward(vm, .direct, t, e, 0);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    const published = switch (t.native) {
        .compiled => |*cc| cc.exitSidePublished(e),
        else => false,
    };
    if (mode == .record_execute_native and nativegen.is_x64_linux) try testing.expect(published);

    const consumers = [_]CommittedConsumer{ .direct, .ledger, .glue };
    for (0..@as(usize, ts.config.tryside) * 4) |k| {
        _ = try firedForward(vm, consumers[k % 3], t, e, k % 3);
        if (published) try testing.expect(ts.chargeResumeAttempt(t, e));
        try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
        try testing.expectEqual(@as(u8, 0), t.exit_side_budget[e].attempts);
    }
    if (!published) return;
    ts.noteTakenExit(t, e, 1, .native_direct);
    try testing.expectEqual(@as(u8, 1), t.exit_side_budget[e].attempts);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
}

test "doc 89 §6.15 item 4: indirect firings never give a wanted own-record exit up" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectIndirectNeverStrikes });
}

/// Doc 89 §6.15 item 5 (round 13 test list): the `tryside`-th attempt on a
/// wanted own-record exit is an `.exit_side` firing, so it charges doc 56's
/// way (`local + 1`) although it also gives the exit up, and every
/// `.committed` firing after it charges §6.7's way. `c` is the consumer of
/// that last attempt, driven through the receipt code its `Vm` caller
/// runs: `exitSideDirectReceipt` with the run's whole laps
/// (`Vm.consumeExitSide`), or `replayLedger`'s `.exit_side` row and then
/// `exitSideTerminalReceipt` for its terminal
/// (`Vm.consumeExitSideTerminal`). The charge is exactly `local + 1`: it
/// counts a hit at that threshold and none one above.
fn expectLastAttemptChargesForward(comptime c: CommittedConsumer) fn (*Vm, TraceMode) anyerror!void {
    return struct {
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            if (!executes(mode)) return;
            const ts = &vm.trace;
            const found = coldOwnRecordExit(vm) orelse return error.TestNoColdOwnRecordExit;
            const t = found.t;
            const e = found.e;
            const p = t.code.exitResumePc(e).?;
            const tryside = ts.config.tryside;
            t.exit_counts[e] = ts.config.hotexit - 1;
            _ = try firedForward(vm, .direct, t, e, 0);
            try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));

            for ([_]usize{ 0, 0, 2, 2 }, [_]bool{ true, false, true, false }) |local, counts| {
                // Back to wanted with `tryside - 1` attempts spent. A
                // given-up exit's count is latched, so it restarts too.
                t.exit_side[e] = .wanted;
                t.exit_counts[e] = ts.config.hotexit;
                t.exit_side_budget[e] = .{};
                for (1..tryside) |k| {
                    ts.noteTakenExit(t, e, 1, .native_direct);
                    try testing.expectEqual(@as(u8, @intCast(k)), t.exit_side_budget[e].attempts);
                    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
                }
                const giveups = ts.exit_side_giveups;
                const min0 = ts.config.min_useful;
                defer ts.config.min_useful = min0;

                // The last attempt: a `local + 1` charge counts a hit at
                // that threshold and none one above it.
                ts.config.min_useful = @intCast(local + 1 + @intFromBool(!counts));
                var hits = t.hit_count;
                switch (c) {
                    .direct => try testing.expectEqual(local + 1, ts.exitSideDirectReceipt(t, e, local, .native_direct)),
                    .ledger => {
                        const rows = [_]trace_exec.LedgerEntry{.{ .cum = local, .id = t.id, .exit = e, .reason = .exit_side, .kind = .exit_side, .outcome = .normal }};
                        var lc: usize = 0;
                        var rpc: u32 = 999;
                        var hops: usize = 0;
                        switch (ts.replayLedger(&rows, t, t.code.anchor.pc, t.code.anchor.proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
                            .return_result => |r| {
                                try testing.expectEqual(local, r.completed);
                                try testing.expectEqual(p, r.resume_pc.?);
                                const es = r.exitSide() orelse return error.TestNoExitSideTerminal;
                                try testing.expectEqual(local + 1, es.done);
                                try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
                                ts.exitSideTerminalReceipt(es);
                            },
                            else => return error.TestUnexpectedResult,
                        }
                    },
                    .glue => unreachable,
                }
                try testing.expectEqual(hits + @intFromBool(counts), t.hit_count);
                try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));
                try testing.expectEqual(giveups + 1, ts.exit_side_giveups);

                // Given up: the next committed firings charge whole laps.
                hits = t.hit_count;
                inline for (.{ CommittedConsumer.direct, .ledger, .glue }) |next| {
                    try testing.expect(!try firedForward(vm, next, t, e, local));
                    try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));
                }
                try testing.expectEqual(hits, t.hit_count);
            }
        }
    }.inspect;
}

test "doc 89 §6.15 item 5: the tryside-th attempt charges local + 1 on the direct consumer, and the given-up exit §6.7's way after" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectLastAttemptChargesForward(.direct) });
}

test "doc 89 §6.15 item 5: the tryside-th attempt charges local + 1 on the ledger consumer, and the given-up exit §6.7's way after" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectLastAttemptChargesForward(.ledger) });
}

/// One `.committed` firing of wanted exit `e` of `t` after `local` laps
/// through consumer `c`, or the `.exit_side` firing the same consumer sees
/// once the exit's adapter is published, each through the production
/// receipt code. The exit is put back to wanted with no attempt spent
/// first, so every committed firing is a forward one.
fn fireRowKind(vm: *Vm, c: CommittedConsumer, t: *trace_mod.Trace, e: u32, local: usize, as_exit_side: bool) !void {
    const ts = &vm.trace;
    t.exit_side[e] = .wanted;
    t.exit_side_budget[e] = .{};
    const kind: trace_exec.LedgerKind = if (as_exit_side) .exit_side else .committed;
    const reason: trace_exec.ExitReason = if (as_exit_side) .exit_side else .committed;
    const row: trace_exec.LedgerEntry = .{ .cum = local, .id = t.id, .exit = e, .reason = reason, .kind = kind, .outcome = .normal };
    switch (c) {
        .direct => if (as_exit_side) {
            _ = ts.exitSideDirectReceipt(t, e, local, .native_direct);
        } else {
            _ = ts.consumeCommittedExit(t, e, t.code.instrs[e].snap, local);
        },
        .glue => if (as_exit_side)
            ts.consumeGlueExitSideRow(t, row, local, true, .deferred)
        else {
            _ = ts.consumeGlueCommittedRow(t, row, true, local, true, .deferred);
        },
        .ledger => {
            const rows = [_]trace_exec.LedgerEntry{row};
            var lc: usize = 0;
            var rpc: u32 = 999;
            var hops: usize = 0;
            switch (ts.replayLedger(&rows, t, t.code.anchor.pc, t.code.anchor.proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
                .return_result => |r| if (r.exitSide()) |es| ts.exitSideTerminalReceipt(es),
                else => return error.TestUnexpectedResult,
            }
        },
    }
}

/// Doc 89 §6.15 item 5 (round 13 test list): with a live region that owns
/// the exit, a forward `.committed` firing and the `.exit_side` firing it
/// becomes leave the region's accumulator and its flush counts identical,
/// on each consumer, at `local` 0 and 2, before and after the activation
/// qualifies, starting from a nonzero barren run. A consumer that charged
/// the region `local` and selection `local + 1` would differ here.
fn expectRegionWorkAlikeAcrossRowKinds(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    const ts = &vm.trace;
    const gpa = testing.allocator;
    const found = coldOwnRecordExit(vm) orelse return error.TestNoColdOwnRecordExit;
    const t = found.t;
    const e = found.e;
    const exit_key: trace_mod.ExitKey = .{ .trace_id = t.id, .exit_instr = e };
    if (ts.region_policy.source_exit_regions.contains(exit_key)) return error.TestExitAlreadyClassified;
    const proto = t.code.anchor.proto;

    // A live activation of a region that owns the exit (`ForwardTwin`'s
    // setup, `trace_gate_test.zig`, on the real trace).
    const rid: trace_mod.RegionId = @fromBackingInt(@intCast(4000));
    const key: trace_mod.RegionKey = .{ .region_id = rid, .activation = 3 };
    try ts.region_policy.region_defs.put(gpa, rid, .{
        .members = try gpa.dupe(trace_mod.StructuralEdgeId, &.{}),
        .member_points = try gpa.dupe(trace_mod.ProgramPoint, &.{.{ .proto_id = proto.id, .source_pc = t.code.anchor.pc }}),
        .owner = .{ .proto = proto, .pc = t.code.anchor.pc, .proto_id = proto.id },
        .classifier = .{ .kind = .self_loop, .member_count = 1 },
        .armable = true,
    });
    try ts.region_policy.source_exit_regions.put(gpa, exit_key, try gpa.dupe(trace_mod.RegionId, &.{rid}));
    ts.setRegionContext(1, 3);
    _ = ts.accountRegionProfit(exit_key, 1, .deferred);
    if (ts.region_policy.region_profit.get(key) == null) return error.TestRegionNotOpen;

    const Seen = struct { accum: ?trace_mod.RegionAccum, flushes: u64, flushed_work: u64, hits: u64 };
    // Every case starts from its own accumulator, a barren run of 2 in
    // each: far from a window (`short`), one `local + 1` charge from
    // completing the activation's first window (`boundary`: a charge of
    // `local` would not qualify it), and already qualified.
    const Start = enum { short, boundary, qualified };
    const opened = ts.region_policy.region_profit.get(key).?;
    const min_useful: u64 = ts.config.min_useful;
    try testing.expect(min_useful > 3);
    inline for (.{ CommittedConsumer.direct, .ledger, .glue }) |c| {
        // The last `local` charges a whole window by itself, so the hit
        // both row kinds must count alike is a real one.
        for ([_]usize{ 0, 2, @intCast(min_useful - 1) }) |local| {
            for ([_]Start{ .short, .boundary, .qualified }) |from| {
                const work: u64 = local + 1;
                if (work >= min_useful and from != .qualified) continue;
                var start = opened;
                start.window_base = 0;
                start.outer_traversals = if (from == .boundary) min_useful - work else 0;
                start.useful_window_seen = from == .qualified;
                start.useful_streak = 0;
                start.frozen = false;
                start.barren_run = 2;
                var seen: [2]Seen = undefined;
                for ([_]bool{ false, true }, 0..) |as_exit_side, k| {
                    try ts.region_policy.region_profit.put(gpa, key, start);
                    const flushes = ts.region_policy.region_profit_flushes;
                    const flushed_work = ts.region_policy.region_profit_flushed_work;
                    const hits = t.hit_count;
                    try fireRowKind(vm, c, t, e, local, as_exit_side);
                    seen[k] = .{
                        .accum = ts.region_policy.region_profit.get(key),
                        .flushes = ts.region_policy.region_profit_flushes - flushes,
                        .flushed_work = ts.region_policy.region_profit_flushed_work - flushed_work,
                        .hits = t.hit_count - hits,
                    };
                }
                errdefer std.debug.print("{s} consumer, local {d}, from {s}: committed {any}, exit-side {any}\n", .{ @tagName(c), local, @tagName(from), seen[0], seen[1] });
                try testing.expect(std.meta.eql(seen[0], seen[1]));
                // The work is `local + 1`, the barren run ended, and the
                // activation qualified exactly where that charge completes
                // a window.
                const after = seen[0].accum orelse return error.TestRegionClosed;
                try testing.expectEqual(start.outer_traversals + work, after.outer_traversals);
                try testing.expectEqual(@as(u32, 0), after.barren_run);
                try testing.expectEqual(from != .short, after.useful_window_seen);
                try testing.expectEqual(@as(u64, @intFromBool(work >= min_useful)), seen[0].hits);
            }
        }
    }
}

/// `Vm.ownLaps`, the root-entry witness's input, on hand-made results for
/// a real trace: tier 1a's `completed`; a native entry's `completed` when
/// it ended in the trace itself, else its first ledger row's count (none
/// for a refused prologue or another trace's row); and nothing behind a
/// silent prefix, whose counts are the whole set's.
fn expectOwnLapsNeverOvercredits(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    const ts = &vm.trace;
    const t = for (ts.registry.cache.items) |x| {
        if (x.code.deopt_mode == .committed) break x;
    } else return error.TestNoCommittedTrace;
    const none = std.math.maxInt(u32);
    const row0 = ts.ledger_scratch[0];
    defer ts.ledger_scratch[0] = row0;

    var r: trace_exec.ExecResult = .{ .completed = 5, .exit_instr = none, .final_trace_id = t.id };
    try testing.expectEqual(@as(usize, 5), Vm.ownLaps(ts, t, r, false));
    try testing.expectEqual(@as(usize, 5), Vm.ownLaps(ts, t, r, true));
    r.final_trace_id = t.id + 1;
    try testing.expectEqual(@as(usize, 0), Vm.ownLaps(ts, t, r, true));
    r.final_trace_id = t.id;
    r.silent_active = 1;
    r.silent_cum = 4;
    try testing.expectEqual(@as(usize, 0), Vm.ownLaps(ts, t, r, true));

    // Fused onward: the first row is the entered trace's first exit.
    r = .{ .completed = 9, .exit_instr = none, .final_trace_id = t.id + 1, .ledger_len = 2 };
    ts.ledger_scratch[0] = .{ .cum = 3, .id = t.id, .exit = 0, .reason = .committed, .kind = .committed, .outcome = .normal };
    try testing.expectEqual(@as(usize, 3), Vm.ownLaps(ts, t, r, true));
    r.silent_active = 1;
    r.silent_cum = 2;
    try testing.expectEqual(@as(usize, 0), Vm.ownLaps(ts, t, r, true));
    r.silent_active = 0;
    ts.ledger_scratch[0].id = t.id + 1;
    try testing.expectEqual(@as(usize, 0), Vm.ownLaps(ts, t, r, true));
    ts.ledger_scratch[0] = .{ .cum = 3, .id = t.id, .exit = none, .reason = .prologue_fail, .kind = .prologue_fail, .outcome = .normal };
    try testing.expectEqual(@as(usize, 0), Vm.ownLaps(ts, t, r, true));
}

test "doc 89 round 13: the root-entry witness's lap count never credits another trace's laps or a silent set's" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectOwnLapsNeverOvercredits });
}

/// The glue burst's `.exit_side` row charges selection `local + 1`: a hit
/// at that threshold, none one above (`consumeGlueExitSideRow`, with no
/// region receipt so the legacy half decides).
fn expectGlueExitSideSelectionCharge(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    const ts = &vm.trace;
    const found = coldOwnRecordExit(vm) orelse return error.TestNoColdOwnRecordExit;
    const t = found.t;
    const e = found.e;
    const min0 = ts.config.min_useful;
    defer ts.config.min_useful = min0;
    for ([_]usize{ 0, 0, 2, 2 }, [_]bool{ true, false, true, false }) |local, counts| {
        const row: trace_exec.LedgerEntry = .{ .cum = local, .id = t.id, .exit = e, .reason = .exit_side, .kind = .exit_side, .outcome = .normal };
        ts.config.min_useful = @intCast(local + 1 + @intFromBool(!counts));
        const hits = t.hit_count;
        ts.consumeGlueExitSideRow(t, row, local, false, .deferred);
        try testing.expectEqual(hits + @intFromBool(counts), t.hit_count);
    }
}

test "doc 89 §6.15 item 5: the glue burst charges an exit-side row local + 1 for selection" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectGlueExitSideSelectionCharge });
}

test "doc 89 §6.15 item 5: a live region reads a forward committed firing and the exit-side firing alike on every consumer" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectRegionWorkAlikeAcrossRowKinds });
}

/// Doc 89 review round 18: with the exit's adapter published, an indirect
/// firing's resume action spends no attempt, and an exit-side recording's
/// abort strikes no gate. So each recording that action requests is the
/// attempt: `tryside` requests, each dropped here as an abort drops it,
/// and the next gives the exit up without asking.
fn expectIndirectRequestsBounded(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    const found = coldOwnRecordExit(vm) orelse return error.TestNoColdOwnRecordExit;
    const t = found.t;
    const e = found.e;
    t.exit_counts[e] = ts.config.hotexit - 1;
    _ = try firedForward(vm, .direct, t, e, 0);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    try testing.expect(t.native.compiled.exitSidePublished(e));
    const proto = t.code.anchor.proto;
    const p = t.code.exitResumePc(e).?;
    const giveups = ts.exit_side_giveups;
    var requests: usize = 0;
    for (0..@as(usize, ts.config.tryside) * 4) |_| {
        try testing.expect(ts.chargeResumeAttempt(t, e));
        if (t.exitSideAt(e) != .wanted) break;
        if (!ts.requestExitSideRecording(t, e, proto, p, 0)) continue;
        requests += 1;
        try testing.expect(!ts.isRecordGated(.{ .proto = proto, .pc = p, .proto_id = proto.id }));
        ts.clearPendingExitAnchor();
    }
    try testing.expectEqual(@as(usize, ts.config.tryside), requests);
    try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));
    try testing.expectEqual(giveups + 1, ts.exit_side_giveups);
}

test "doc 89 round 18: an indirect firing's recording requests are bounded by the exit's attempts" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectIndirectRequestsBounded });
}

/// Doc 89 review round 18: a child recorded at another pc latches a wanted
/// own-record exit's hot count done, so its direct firings' receipts return
/// before the exit side and spend no attempt. Its recording requests are
/// bounded all the same.
fn expectLatchedDirectRequestsBounded(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    const ts = &vm.trace;
    const found = coldOwnRecordExit(vm) orelse return error.TestNoColdOwnRecordExit;
    const t = found.t;
    const e = found.e;
    t.exit_counts[e] = ts.config.hotexit - 1;
    _ = try firedForward(vm, .direct, t, e, 0);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    t.exit_counts[e] = trace_mod.Trace.EXIT_COUNT_DONE;
    const proto = t.code.anchor.proto;
    const p = t.code.exitResumePc(e).?;
    var requests: usize = 0;
    for (0..@as(usize, ts.config.tryside) * 4) |_| {
        ts.noteTakenExit(t, e, 1, .native_direct);
        try testing.expectEqual(@as(u8, 0), t.exit_side_budget[e].attempts);
        if (t.exitSideAt(e) != .wanted) break;
        if (!ts.requestExitSideRecording(t, e, proto, p, 0)) continue;
        requests += 1;
        ts.clearPendingExitAnchor();
    }
    try testing.expectEqual(@as(usize, ts.config.tryside), requests);
    try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));
}

test "doc 89 round 18: a latched own-record exit's direct firings request a bounded number of recordings" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectLatchedDirectRequestsBounded });
}

/// Doc 89 review round 18: a wanted entry-replay exit gives up on its hot
/// count, which a child recorded at another pc latches done. Its recording
/// requests are bounded all the same: `tryside` of them, each dropped here
/// as an abort drops it, and the next gives the exit up.
fn expectLegacyRequestsBounded(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    const ts = &vm.trace;
    const found: struct { t: *trace_mod.Trace, e: u32, p: u32 } = blk: for (ts.registry.cache.items) |t| {
        if (t.code.deopt_mode == .committed) continue;
        for (t.code.instrs, 0..) |_, i| {
            const e: u32 = @intCast(i);
            if (e >= t.exit_side.len or t.exitSideAt(e) != .none or !t.code.exitAttachable(e)) continue;
            if (trace_link.ownRecordExit(t, e)) continue;
            const p = t.code.exitResumePc(e) orelse continue;
            const proto = t.code.anchor.proto;
            if (ts.countTracesAt(.{ .proto = proto, .pc = p, .proto_id = proto.id }) != 0) continue;
            break :blk .{ .t = t, .e = e, .p = p };
        }
    } else return error.TestNoEntryReplayExit;
    const t = found.t;
    const e = found.e;
    const proto = t.code.anchor.proto;
    t.exit_side[e] = .wanted;
    t.exit_counts[e] = trace_mod.Trace.EXIT_COUNT_DONE;
    const giveups = ts.exit_side_giveups;
    var requests: usize = 0;
    for (0..@as(usize, ts.config.tryside) * 4) |_| {
        if (t.exitSideAt(e) != .wanted) break;
        if (!ts.requestExitSideRecording(t, e, proto, found.p, 0)) continue;
        requests += 1;
        ts.clearPendingExitAnchor();
    }
    try testing.expectEqual(@as(usize, ts.config.tryside), requests);
    try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));
    try testing.expectEqual(giveups + 1, ts.exit_side_giveups);
}

/// Doc 89 review round 18 (the Claude pass), end to end, with a recording
/// that really aborts. The `i % 7` exit binds a continuation that links
/// back to the root; the `f > 0` exit fires on the trip after it and
/// resumes into `pcall`, which no recording passes (`host_barrier`), so
/// every recording it requests aborts, and no abort strikes a gate. It
/// gives up after at most `tryside` of them. Here the exit's firings are
/// charged as attempts too (they run in the dispatcher's own native call),
/// so this does not tell the request count from the attempt count; the
/// uncharged routes are pinned by the three tests above, and the request
/// path is the only one there is (`maybeArmExitSide` is private to
/// `trace_link.zig`).
fn expectAbortingRequestsBounded(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute and mode != .record_execute_native) return;
    if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    const tryside: u64 = ts.config.tryside;
    const aborted = ts.exit_side_records - ts.exit_side_binds;
    testing.expect(ts.exit_side_binds >= 1 and ts.exit_side_giveups >= 1 and aborted >= 1 and aborted <= tryside * ts.exit_side_giveups) catch |err| {
        std.debug.print("aborting requests: wants={d} records={d} binds={d} giveups={d} revivals={d}+{d}\n", .{ ts.exit_side_wants, ts.exit_side_records, ts.exit_side_binds, ts.exit_side_giveups, ts.exit_side_revivals, ts.exit_side_retire_revivals });
        return err;
    };
    // No abort struck a gate at the given-up exit's resume pc.
    var gave_up: usize = 0;
    for (ts.registry.cache.items) |t| {
        for (t.exit_side, 0..) |st, i| {
            if (st != .gave_up) continue;
            const p = t.code.exitResumePc(i) orelse continue;
            const proto = t.code.anchor.proto;
            try testing.expect(!ts.record_gate.contains(.{ .proto = proto, .pc = @intCast(p), .proto_id = proto.id }));
            gave_up += 1;
        }
    }
    try testing.expect(gave_up >= 1);
}

test "doc 89 round 18: an exit whose every recording aborts gives up within tryside of them, and no abort strikes a gate" {
    try expectProgramTuned(
        \\local s, f = 0, 0
        \\for i = 1, 3000 do
        \\  if f > 0 then
        \\    f = f - 1
        \\    local ok, v = pcall(math.floor, i + 0.5)
        \\    s = s + v
        \\  end
        \\  if i % 7 == 0 then f = 1 end
        \\  s = s + i
        \\end
        \\print(s, f)
    , "5144570\t0\n", .{ .committed_exits = true, .inspect = expectAbortingRequestsBounded });
}

/// Doc 89 review round 18 (second reviews): a refused request spends
/// nothing. However many times the exit asks while another recording is in
/// flight or its resume pc is full, it stays `.wanted` with its count
/// untouched, and the first request after the blocker clears arms. Giving
/// up on refusals would strand it: a gate expiring wakes no given-up
/// exit, and a cached child that starts to fit is never offered to one.
fn expectRefusedRequestsSpendNothing(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    const ts = &vm.trace;
    const found = coldOwnRecordExit(vm) orelse return error.TestNoColdOwnRecordExit;
    const t = found.t;
    const e = found.e;
    t.exit_counts[e] = ts.config.hotexit - 1;
    _ = try firedForward(vm, .direct, t, e, 0);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    t.exit_counts[e] = trace_mod.Trace.EXIT_COUNT_DONE;
    const proto = t.code.anchor.proto;
    const p = t.code.exitResumePc(e).?;
    const records0 = ts.exit_side_records;

    // In flight: asked any number of times, nothing counts.
    ts.setPendingReplayAnchor(.{ .proto = proto, .pc = t.code.anchor.pc, .proto_id = proto.id });
    for (0..@as(usize, ts.config.tryside) * 2) |_| try testing.expect(!ts.requestExitSideRecording(t, e, proto, p, 0));
    ts.setPendingReplayAnchor(null);
    try testing.expectEqual(@as(u8, 0), t.exit_side_budget[e].requests);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));

    // Dispatch-gated at `P`: the same, for as long as the cooldown runs.
    const key: trace_mod.AnchorKey = .{ .proto = proto, .pc = p, .proto_id = proto.id };
    ts.gateAnchor(key, .record_abort);
    try testing.expect(ts.isGated(key));
    for (0..@as(usize, ts.config.tryside) * 2) |_| try testing.expect(!ts.requestExitSideRecording(t, e, proto, p, 0));
    try testing.expectEqual(@as(u8, 0), t.exit_side_budget[e].requests);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    // The cooldown ends: the next request arms a recording at `P`.
    ts.tick = ts.gate.get(key).?.retry_at;
    try testing.expect(!ts.isGated(key));
    try testing.expect(ts.requestExitSideRecording(t, e, proto, p, 0));
    try testing.expectEqual(@as(u8, 1), t.exit_side_budget[e].requests);
    try testing.expectEqual(records0 + 1, ts.exit_side_records);
    try testing.expectEqual(@as(?u32, p), if (ts.pending_exit_anchor) |k| k.pc else null);
    ts.clearPendingExitAnchor();

    // Full: refused again, nothing more spent.
    const cap0 = ts.config.max_traces_per_anchor;
    ts.config.max_traces_per_anchor = 0;
    for (0..@as(usize, ts.config.tryside) * 2) |_| try testing.expect(!ts.requestExitSideRecording(t, e, proto, p, 0));
    try testing.expectEqual(@as(u8, 1), t.exit_side_budget[e].requests);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    try testing.expectEqual(records0 + 1, ts.exit_side_records);

    // The slot frees: the next request arms a recording at `P`.
    ts.config.max_traces_per_anchor = cap0;
    try testing.expect(ts.requestExitSideRecording(t, e, proto, p, 0));
    try testing.expectEqual(@as(u8, 2), t.exit_side_budget[e].requests);
    try testing.expectEqual(records0 + 2, ts.exit_side_records);
    try testing.expectEqual(@as(?u32, p), if (ts.pending_exit_anchor) |k| k.pc else null);
    ts.clearPendingExitAnchor();
}

/// Doc 47 increment A (doc 89 round 20, eighth pass): an exit whose
/// recording ended `.link_peel` is owed one more. With its attempts and its
/// requests both at their last, the next firing does not give it up, a
/// refused arm keeps the retry owed, the arm that lands is not counted, and
/// after it the limits apply again.
fn expectOwedRetryOutlivesTheLimits(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    const ts = &vm.trace;
    const found = coldOwnRecordExit(vm) orelse return error.TestNoColdOwnRecordExit;
    const t = found.t;
    const e = found.e;
    t.exit_counts[e] = ts.config.hotexit - 1;
    _ = try firedForward(vm, .direct, t, e, 0);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    const proto = t.code.anchor.proto;
    const p = t.code.exitResumePc(e).?;
    const src: trace_mod.ExitKey = .{ .trace_id = t.id, .exit_instr = e };
    const limit = ts.config.tryside;

    // Not wanted: nothing is owed.
    t.exit_side[e] = .gave_up;
    ts.oweExitSideRetry(src);
    try testing.expect(!t.exit_side_budget[e].retryOwed());
    t.exit_side[e] = .wanted;

    t.exit_side_budget[e] = .{ .attempts = limit - 1, .requests = limit };
    ts.oweExitSideRetry(src);
    try testing.expectEqual(limit, t.exit_side_budget[e].retry_refusals);
    try testing.expectEqual(limit, t.exit_side_budget[e].retry_firings);
    // The firing that spends the last attempt asks instead of giving up.
    ts.noteTakenExit(t, e, 1, .native_direct);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    try testing.expectEqual(limit, t.exit_side_budget[e].attempts);
    // A refused arm leaves the retry owed.
    const records0 = ts.exit_side_records;
    ts.setPendingReplayAnchor(.{ .proto = proto, .pc = t.code.anchor.pc, .proto_id = proto.id });
    try testing.expect(!ts.requestExitSideRecording(t, e, proto, p, 0));
    ts.setPendingReplayAnchor(null);
    try testing.expectEqual(limit - 1, t.exit_side_budget[e].retry_refusals);
    try testing.expectEqual(limit - 1, t.exit_side_budget[e].retry_firings);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    // The arm that lands is the retry: past the request limit, uncounted.
    try testing.expect(ts.requestExitSideRecording(t, e, proto, p, 0));
    try testing.expect(!t.exit_side_budget[e].retryOwed());
    try testing.expectEqual(limit, t.exit_side_budget[e].requests);
    try testing.expectEqual(records0 + 1, ts.exit_side_records);
    ts.clearPendingExitAnchor();
    // Nothing owed any more: the next request meets the limit.
    try testing.expect(!ts.requestExitSideRecording(t, e, proto, p, 0));
    try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));
    try testing.expectEqual(records0 + 1, ts.exit_side_records);

    // The attempt limit alone, after the retry was armed: the next firing
    // gives up.
    t.exit_side[e] = .wanted;
    t.exit_side_budget[e] = .{ .attempts = limit - 1, .requests = 0 };
    ts.noteTakenExit(t, e, 1, .native_direct);
    try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));

    // An owed retry whose every arm is refused (review of b6c060e: a
    // resume pc that stays gated or full) outlives `tryside` refusals: the
    // exit stays wanted through them, firings and all, and the request
    // after them gives it up.
    t.exit_side[e] = .wanted;
    t.exit_side_budget[e] = .{ .attempts = limit, .requests = limit };
    ts.oweExitSideRetry(src);
    const giveups0 = ts.exit_side_giveups;
    ts.setPendingReplayAnchor(.{ .proto = proto, .pc = t.code.anchor.pc, .proto_id = proto.id });
    defer ts.setPendingReplayAnchor(null);
    for (0..limit) |_| {
        try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
        ts.noteTakenExit(t, e, 1, .native_direct);
        try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
        try testing.expect(!ts.requestExitSideRecording(t, e, proto, p, 0));
    }
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    try testing.expect(!t.exit_side_budget[e].retryOwed());
    try testing.expect(!ts.requestExitSideRecording(t, e, proto, p, 0));
    try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));
    try testing.expectEqual(giveups0 + 1, ts.exit_side_giveups);
    try testing.expectEqual(records0 + 1, ts.exit_side_records);

    // Firings that never ask (a chain at the resume pc that leaves
    // elsewhere): the owed retry keeps `tryside` of them from giving the
    // exit up, and the one after them does.
    t.exit_side[e] = .wanted;
    t.exit_side_budget[e] = .{ .attempts = limit, .requests = 0 };
    ts.oweExitSideRetry(src);
    for (0..limit) |_| {
        ts.noteTakenExit(t, e, 1, .native_direct);
        try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    }
    try testing.expect(t.exit_side_budget[e].retryOwed());
    ts.noteTakenExit(t, e, 1, .native_direct);
    try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));
    try testing.expectEqual(giveups0 + 2, ts.exit_side_giveups);

    // A firing below the attempt limit spends none of the owed firings.
    t.exit_side[e] = .wanted;
    t.exit_side_budget[e] = .{};
    ts.oweExitSideRetry(src);
    ts.noteTakenExit(t, e, 1, .native_direct);
    try testing.expectEqual(@as(u4, 1), t.exit_side_budget[e].attempts);
    try testing.expectEqual(limit, t.exit_side_budget[e].retry_firings);
    t.exit_side_budget[e] = .{};

    // Given up, the exit has nothing left to route: it resumes past the
    // anchor, so it asks for no recording there, and its next firing latches
    // the count that stops every later one at the first test.
    try testing.expect(!t.code.exitReplaysEntry(e));
    t.exit_side[e] = .gave_up;
    t.exit_counts[e] = ts.config.hotexit;
    ts.noteTakenExit(t, e, 0, .native_direct);
    try testing.expectEqual(trace_mod.Trace.EXIT_COUNT_DONE, t.exit_counts[e]);
    try testing.expectEqual(@as(?trace_mod.AnchorKey, null), ts.wants_side_trace);
    try testing.expectEqual(@as(?trace_mod.AnchorKey, null), ts.wants_prime_side);
}

test "doc 47 A: an exit owed a link-peel retry asks once more at its limits, and gives up after it" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectOwedRetryOutlivesTheLimits });
}

/// The same for an entry-replay exit, which gives up on its firing count
/// (`hotexit + tryside`): owed a retry, the firing past that count leaves
/// it wanted, the retry arms, and the firing after it gives the exit up.
fn expectOwedRetryOutlivesTheFiringCount(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    const ts = &vm.trace;
    const found: struct { t: *trace_mod.Trace, e: u32, p: u32 } = blk: for (ts.registry.cache.items) |t| {
        if (t.code.deopt_mode == .committed) continue;
        for (t.code.instrs, 0..) |_, i| {
            const e: u32 = @intCast(i);
            if (e >= t.exit_side.len or t.exitSideAt(e) != .none or !t.code.exitAttachable(e)) continue;
            if (trace_link.ownRecordExit(t, e) or t.exit_counts[e] == trace_mod.Trace.EXIT_COUNT_DONE) continue;
            const p = t.code.exitResumePc(e) orelse continue;
            const proto = t.code.anchor.proto;
            if (ts.countTracesAt(.{ .proto = proto, .pc = p, .proto_id = proto.id }) != 0) continue;
            break :blk .{ .t = t, .e = e, .p = p };
        }
    } else return error.TestNoEntryReplayExit;
    const t = found.t;
    const e = found.e;
    const proto = t.code.anchor.proto;
    ts.config.hotexit = 10;
    const at_limit = ts.config.hotexit + ts.config.tryside;
    t.exit_side[e] = .wanted;
    t.exit_counts[e] = at_limit - 1;
    ts.oweExitSideRetry(.{ .trace_id = t.id, .exit_instr = e });
    ts.noteTakenExit(t, e, 1, .native_direct);
    try testing.expectEqual(at_limit, t.exit_counts[e]);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    try testing.expect(ts.requestExitSideRecording(t, e, proto, found.p, 0));
    ts.clearPendingExitAnchor();
    try testing.expect(!t.exit_side_budget[e].retryOwed());
    try testing.expectEqual(@as(u4, 0), t.exit_side_budget[e].requests);
    ts.noteTakenExit(t, e, 1, .native_direct);
    try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));

    // Owed and never asking: `tryside` firings past the count stay wanted,
    // and the one after them gives up.
    t.exit_side[e] = .wanted;
    t.exit_counts[e] = at_limit;
    ts.oweExitSideRetry(.{ .trace_id = t.id, .exit_instr = e });
    for (0..ts.config.tryside) |_| {
        ts.noteTakenExit(t, e, 1, .native_direct);
        try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    }
    ts.noteTakenExit(t, e, 1, .native_direct);
    try testing.expectEqual(exit_attach.ExitSide.gave_up, t.exitSideAt(e));

    // A firing below the count spends none of the owed firings.
    t.exit_side[e] = .wanted;
    t.exit_counts[e] = ts.config.hotexit;
    ts.oweExitSideRetry(.{ .trace_id = t.id, .exit_instr = e });
    ts.noteTakenExit(t, e, 1, .native_direct);
    try testing.expectEqual(exit_attach.ExitSide.wanted, t.exitSideAt(e));
    try testing.expectEqual(ts.config.tryside, t.exit_side_budget[e].retry_firings);
    t.exit_side_budget[e] = .{};
}

test "doc 47 A: an entry-replay exit owed a link-peel retry outlives its firing count until the retry arms" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = false, .hotexit = 250, .inspect = expectOwedRetryOutlivesTheFiringCount });
}

test "doc 89 round 18: a refused recording request spends nothing, and the exit arms a recording once the blocker clears" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = true, .hotexit = 250, .inspect = expectRefusedRequestsSpendNothing });
}

test "doc 89 round 18: an entry-replay exit's recording requests are bounded by its attempts, not its hot count" {
    try expectProgramTuned(cold_exit_src, "67425\t0\n", .{ .committed_exits = false, .hotexit = 250, .inspect = expectLegacyRequestsBounded });
}

/// On the native leg a bound continuation refused its entry after its
/// committed parent's own-record exit jumped into it, and the arm came
/// down (`drainPendingExitSideDisarm`).
fn expectOwnRecordChildRefused(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    testing.expect(vm.trace.exit_side_disarms > 0) catch |err| {
        const ts = &vm.trace;
        std.debug.print("exit side: binds={d} arms={d} fused={d} disarms={d} native hops={d} records={d} giveups={d}\n", .{ ts.exit_side_binds, ts.exit_side_arms, ts.exit_side_fused, ts.exit_side_disarms, ts.exit_side_native_hops, ts.exit_side_records, ts.exit_side_giveups });
        for (ts.registry.cache.items) |t| std.debug.print("  trace {d} at pc {d}: {s}, last op {s}, native {s}\n", .{ t.id, t.code.anchor.pc, @tagName(t.code.deopt_mode), @tagName(t.code.instrs[t.code.instrs.len - 1].op), @tagName(t.native) });
        return err;
    };
    var served: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        if (t.code.deopt_mode != .committed) continue;
        for (t.code.instrs, 0..) |_, i| {
            const e: u32 = @intCast(i);
            if (e < t.exit_side.len and t.exitSideAt(e) != .none and trace_link.ownRecordExit(t, e)) served += 1;
        }
    }
    try testing.expect(served > 0);
}

test "doc 89 §6.15 failure path: a bound child refusing its entry leaves the slab coherent at P" {
    // `x` changes type between outer passes and only the continuation at
    // `P` reads it, so the committed parent's armed own-record exit jumps
    // into a child whose entry guard fails. Its prologue failure rolls back
    // to `P` (the parent's record), and tier 0 finishes the iteration: the
    // output on every leg proves the slab's values were coherent there.
    // The state here is numeric; the test below carries heap references
    // through the same refusal and collects at `P`.
    try expectProgramTuned(
        \\local s, c, x = 0, 0, 1
        \\for j = 1, 3 do
        \\  if j == 2 then x = 0.5 end
        \\  if j == 3 then x = 2 end
        \\  for i = 1, 3000 do
        \\    c = c + i
        \\    if i % 4 == 0 then
        \\      c = 0
        \\      if x < 1 then s = s + 2 else s = s + 1 end
        \\    else
        \\      s = s + c
        \\    end
        \\  end
        \\end
        \\print(s, c)
    , "20248500\t0\n", .{ .committed_exits = true, .inspect = expectOwnRecordChildRefused });
}

/// The first collection after an exit-side child's refusal was drained:
/// `exit_side_disarms` moved since the last collection and no attached-miss
/// give-up did (that one disarms too). Under gc-stress every dispatch
/// collects, so the probe saw the arm one dispatch earlier and knows the
/// refused exit: the collection must find the top frame at that exit's `P`,
/// keep exactly the registers live into `P` (doc 61's mask, not the whole
/// window), and among them a heap value in a slot the exit's record
/// writes. Per thread; reset by `setup`.
const RefusalCollections = struct {
    /// An armed own-record exit-side link of a committed parent: its
    /// identity, its `P`, and the slots its record writes.
    const Armed = struct { parent: u32, exit: u32, proto: *const bytecode.Proto, p: u32, slots: [16]u16, n: usize };
    const ArmedSet = struct {
        items: [8]Armed = undefined,
        len: usize = 0,

        fn has(self: *const ArmedSet, a: Armed) bool {
            for (self.items[0..self.len]) |x| if (x.parent == a.parent and x.exit == a.exit) return true;
            return false;
        }
    };

    threadlocal var disarms_seen: u64 = 0;
    threadlocal var miss_giveups_seen: u64 = 0;
    threadlocal var armed: ArmedSet = .{};
    threadlocal var at_p: u64 = 0;
    threadlocal var elsewhere: u64 = 0;
    threadlocal var heap_at_p: u64 = 0;
    /// Of `at_p`, the collections whose keep-set for the frame was exactly
    /// the live-in row of `P`, with at least one register dropped.
    threadlocal var masked_at_p: u64 = 0;
    /// Diagnostics for a collection counted `elsewhere`: the `P` expected
    /// (-1: no armed exit came down) and the pc found.
    threadlocal var want_pc: i64 = -1;
    threadlocal var got_pc: usize = 0;

    fn armedNow(vm: *Vm) ArmedSet {
        var set: ArmedSet = .{};
        for (vm.trace.registry.native_physical.armedLinks()) |l| {
            if (l.kind != .exit_side or l.parent.code.deopt_mode != .committed) continue;
            if (!exit_attach.usesOwnRecord(&l.parent.code, l.slot_index)) continue;
            if (set.len == set.items.len) break;
            const code = &l.parent.code;
            const rec = code.exit_snapshots[code.exitSideSnapIdx(l.slot_index).? - 1];
            var a: Armed = .{ .parent = l.parent.id, .exit = l.slot_index, .proto = code.anchor.proto, .p = code.exitResumePc(l.slot_index).?, .slots = undefined, .n = 0 };
            for (code.exit_snapshot_slots[rec.slots_begin..][0..rec.slots_len]) |s| {
                if (a.n == a.slots.len) break;
                a.slots[a.n] = s.slot;
                a.n += 1;
            }
            set.items[set.len] = a;
            set.len += 1;
        }
        return set;
    }

    fn probe(vm: *Vm) void {
        const ts = &vm.trace;
        const d = ts.exit_side_disarms;
        const g = ts.exit_side_miss_giveups;
        const was = armed;
        const refusal = d != disarms_seen and g == miss_giveups_seen;
        disarms_seen = d;
        miss_giveups_seen = g;
        armed = armedNow(vm);
        if (!refusal) return;
        const top = vm.depth - 1;
        const shape = vm.frameShape(top);
        got_pc = shape.pc;
        // The exit that came down: armed at the last collection, not
        // now. Exactly one, or the observation names no exit.
        var down: ?Armed = null;
        var n_down: usize = 0;
        for (was.items[0..was.len]) |x| {
            if (armed.has(x)) continue;
            down = x;
            n_down += 1;
        }
        const a = down orelse {
            elsewhere += 1;
            return;
        };
        want_pc = a.p;
        const proto = vm.frames[top].closure.proto;
        if (n_down != 1 or proto != a.proto or shape.kind != .innermost or shape.pc != a.p) {
            elsewhere += 1;
            return;
        }
        at_p += 1;
        // The keep-set this collection uses (`fillKeep`; `collect` fills
        // it again): the frame's registers are kept exactly where `P`'s
        // live-in row says, so the frame is masked at `P` and not scanned
        // whole. `fillKeep` reads the same row for a masked frame, so
        // what this adds to the pc check above is that the frame is
        // masked at all (`dropped`) and nothing else widened its bits.
        vm.fillKeep(vm.gc_keep);
        const base = vm.frames[top].base;
        var exact = true;
        var dropped: usize = 0;
        for (0..proto.num_registers) |r| {
            const bit = base + r;
            const kept = (vm.gc_keep[bit / 64] >> @intCast(bit % 64)) & 1 != 0;
            if (kept != proto.reg_live.liveIn(a.p, @intCast(r))) exact = false;
            dropped += @intFromBool(!kept);
        }
        if (exact and dropped > 0) masked_at_p += 1;
        // A slot the exit's record writes holds a heap value and is kept.
        for (a.slots[0..a.n]) |s| {
            if (vm.tags[base + s] != @backingInt(@import("value.zig").Tag.heap_ref)) continue;
            const bit = base + s;
            if ((vm.gc_keep[bit / 64] >> @intCast(bit % 64)) & 1 == 0) continue;
            heap_at_p += 1;
            break;
        }
    }

    fn setup(vm: *Vm) !void {
        _ = vm;
        disarms_seen = 0;
        miss_giveups_seen = 0;
        armed = .{};
        at_p = 0;
        elsewhere = 0;
        heap_at_p = 0;
        masked_at_p = 0;
    }

    fn inspect(vm: *Vm, mode: TraceMode) !void {
        try expectOwnRecordChildRefused(vm, mode);
        if (mode != .record_execute_native or !nativegen.is_x64_linux or !vm.heap.gc_stress) return;
        testing.expect(at_p > 0 and elsewhere == 0 and heap_at_p == at_p and masked_at_p == at_p) catch |err| {
            std.debug.print("refusal collections: at P {d}, elsewhere {d} (want pc {d}, got {d}), with a kept heap slot {d}, masked exactly {d}\n", .{ at_p, elsewhere, want_pc, got_pc, heap_at_p, masked_at_p });
            return err;
        };
    }
};

test "doc 89 §6.15 failure path: a collection at P right after a bound child's refusal scans a coherent frame" {
    // The refusal program with two tables swapped on every trip, so the
    // parent's page carries heap references and its exit record writes
    // them home. On the gc-stress native leg the first dispatch after the
    // refusal collects (`RefusalCollections`), with the frame as the
    // refused entry left it: a slot left stale, untagged or unmarked there
    // is scanned or freed, and the refusal arm then reads `a[1]`.
    Vm.test_collect_probe = &RefusalCollections.probe;
    defer Vm.test_collect_probe = null;
    try expectProgramTuned(
        \\local s, c, x = 0, 0, 1
        \\local a, b = {1}, {2}
        \\for j = 1, 3 do
        \\  if j == 2 then x = 0.5 end
        \\  if j == 3 then x = 2 end
        \\  for i = 1, 3000 do
        \\    c = c + i
        \\    a, b = b, a
        \\    if i % 4 == 0 then
        \\      c = 0
        \\      if x < 1 then s = s + a[1] else s = s + 1 end
        \\    else
        \\      s = s + c
        \\    end
        \\  end
        \\end
        \\print(s, c, a[1], b[1])
    , "20247750\t0\t1\t2\n", .{ .committed_exits = true, .setup = RefusalCollections.setup, .inspect = RefusalCollections.inspect });
}

/// The armed exit-side link whose parent is a committed trace and whose
/// exit attaches from its own record, or null.
fn ownRecordExitSideArm(vm: *Vm) ?trace_mod.NativeLink {
    for (vm.trace.registry.native_physical.armedLinks()) |l| {
        if (l.kind != .exit_side or l.parent.code.deopt_mode != .committed) continue;
        if (exit_attach.usesOwnRecord(&l.parent.code, l.slot_index)) return l;
    }
    return null;
}

/// A loop whose own-record branch exit is bound to a continuation at `P`
/// that links back: the cycle parent exit → child → `.link` → parent.
const own_record_cycle_src =
    \\local s, c = 0, 0
    \\for i = 1, 3000 do
    \\  c = c + i
    \\  if i % 4 == 0 then
    \\    c = 0
    \\    s = s + 1
    \\  else
    \\    s = s + c
    \\  end
    \\end
    \\print(s, c)
;

fn expectOwnRecordCycleSilent(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const l = ownRecordExitSideArm(vm) orelse return error.TestNoOwnRecordExitSideArm;
    try testing.expect(vm.trace.registry.native_physical.silent_promotions > 0);
    try testing.expect(vm.trace.silent_hops_total > 0);
    // The promoted set holds the own-record edge itself.
    // (The set is demoted when the loop ends, so its own count of silent
    // fusions is the evidence: Safe-build witness.)
    if (std.debug.runtime_safety) {
        const w = &vm.trace.witness.silent_fusions;
        try testing.expectEqual(@as(u64, 0), w.dropped);
        try testing.expect(w.count(l.parent.id, l.slot_index) > 0);
    }
    // And that edge fused, by its own count: rowed until the set
    // promoted, then through the set's summaries.
    try expectExitFused(vm, l.parent, l.slot_index, 2000);
}

fn expectOwnRecordCycleRowed(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    _ = ownRecordExitSideArm(vm) orelse return error.TestNoOwnRecordExitSideArm;
    try testing.expectEqual(@as(u64, 0), vm.trace.silent_hops_total);
    try testing.expect(vm.trace.exit_side_fused > trace_exec.LEDGER_CAP);
    // Bursts really ended at the cap: full ledgers with a `.yielded`
    // terminal row (Safe-build witness).
    if (std.debug.runtime_safety) try testing.expect(vm.trace.witness.ledger_cap_yields > 0);
}

test "doc 89 §6.15: a productive exit-side cycle through an own-record exit promotes to silent" {
    // The cycle's region is armable and its exit-side edge is the committed
    // parent's own-record exit, not a merged one; the silent set runs it.
    try expectProgramTuned(own_record_cycle_src, "6749250\t0\n", .{ .committed_exits = true, .inspect = expectOwnRecordCycleSilent });
}

/// Native leg: own-record exit `e` of committed `parent` restored
/// generically (`restoreExit` counted it), then got an adapter that reads
/// the same record, and its own slot is armed into `child`. So both paths
/// wrote the state at `P` for this one exit, and the output pins both.
fn expectExitRestoredThenArmed(vm: *Vm, parent: *trace_mod.Trace, e: u32, child: *const trace_mod.Trace) !void {
    try testing.expect(trace_link.ownRecordExit(parent, e));
    const cc = switch (parent.native) {
        .compiled => |*c| c,
        else => return error.TestParentNotNative,
    };
    const d = cc.restore orelse return error.TestNoRestoreDesc;
    const ri = d.indexOf(e) orelse return error.TestExitNotCommitted;
    testing.expect(d.fired[ri] > 0) catch |err| {
        std.debug.print("trace {d} exit {d}: no generic restore before the adapter\n", .{ parent.id, e });
        return err;
    };
    try testing.expectEqual(@as(u32, parent.code.exitSideSnapIdx(e).?), d.exits[ri].snap);
    var adapted = false;
    for (cc.exit_adapters.items) |ad| adapted = adapted or ad.exit == e;
    try testing.expect(adapted);
    var armed = false;
    for (vm.trace.registry.native_physical.armedLinks()) |l| {
        if (l.kind != .exit_side or l.parent != parent or l.slot_index != e) continue;
        try testing.expectEqual(child, l.child);
        armed = true;
    }
    try testing.expect(armed);
}

const ServedExit = struct { parent: *trace_mod.Trace, exit: u32, child: *trace_mod.Trace };

/// How many times native exit `e` of `parent` restored generically
/// (`restoreExit`'s own count).
fn genericRestores(parent: *trace_mod.Trace, e: u32) !u64 {
    const cc = switch (parent.native) {
        .compiled => |*c| c,
        else => return error.TestParentNotNative,
    };
    const d = cc.restore orelse return error.TestNoRestoreDesc;
    return d.fired[d.indexOf(e) orelse return error.TestExitNotCommitted];
}

/// Safe builds: exit `e` of `parent` fused into its armed child at least
/// `min` times, by its own count (`EdgeFusionWitness`), not the VM's.
fn expectExitFused(vm: *Vm, parent: *trace_mod.Trace, e: u32, min: u64) !void {
    if (!std.debug.runtime_safety) return;
    const w = &vm.trace.witness.fusions;
    try testing.expectEqual(@as(u64, 0), w.dropped);
    const fused = w.count(parent.id, e);
    testing.expect(fused >= min) catch |err| {
        std.debug.print("trace={d} exit={d} fused {d} times, {d} wanted; generic restores {d}\n", .{ parent.id, e, fused, min, genericRestores(parent, e) catch 0 });
        return err;
    };
}

/// The header of the one loop of `proto` that both holds a loop and sits
/// inside one: the middle loop of a three-deep nest.
fn middleLoopHeader(proto: *const bytecode.Proto) ?bytecode.LoopExtent {
    var found: ?bytecode.LoopExtent = null;
    for (0..proto.code.len) |h| {
        const ext = bytecode.loopExtentFor(proto, @intCast(h)) orelse continue;
        var holds = false;
        var held = false;
        for (0..proto.code.len) |o| {
            if (o == h) continue;
            const other = bytecode.loopExtentFor(proto, @intCast(o)) orelse continue;
            if (other.start > ext.start and other.end < ext.end) holds = true;
            if (other.start < ext.start and other.end > ext.end) held = true;
        }
        if (!holds or !held) continue;
        if (found != null) return null;
        found = ext;
    }
    return found;
}

/// An attached own-record exit of a committed trace that resumes at a raw
/// numeric-`for` header other than its own anchor, where a `.link`
/// continuation is anchored: a continuation's "loop again" exit.
fn findLoopAgainExit(vm: *Vm) ?ServedExit {
    const ts = &vm.trace;
    var served: ?ServedExit = null;
    for (ts.registry.cache.items) |c| {
        if (c.code.instrs[c.code.instrs.len - 1].op != .link) continue;
        const p = c.code.anchor.pc;
        if (bytecode.loopExtentFor(c.code.anchor.proto, p) == null) continue;
        for (ts.registry.cache.items) |parent| {
            if (parent.code.deopt_mode != .committed or parent.code.anchor.pc == p) continue;
            if (parent.code.anchor.proto != c.code.anchor.proto) continue;
            // A continuation: the exit fires only inside bursts and chains.
            if (parent.code.instrs[parent.code.instrs.len - 1].op != .link) continue;
            for (parent.code.instrs, 0..) |_, i| {
                const e: u32 = @intCast(i);
                if (e >= parent.exit_side.len or parent.exitSideAt(e) != .attached) continue;
                if (!trace_link.ownRecordExit(parent, e)) continue;
                if (parent.code.exitResumePc(e) != p) continue;
                served = .{ .parent = parent, .exit = e, .child = c };
            }
        }
    }
    return served;
}

/// An attached numeric-`for` loop-done exit of a committed `.link`
/// continuation (no root of that loop), with a `.link` continuation at
/// its post-loop resume pc.
fn findContinuationLoopDone(vm: *Vm) ?ServedExit {
    const ts = &vm.trace;
    var served: ?ServedExit = null;
    for (ts.registry.cache.items) |parent| {
        if (parent.code.deopt_mode != .committed) continue;
        if (parent.code.instrs[parent.code.instrs.len - 1].op != .link) continue;
        for (parent.code.instrs, 0..) |_, i| {
            const e: u32 = @intCast(i);
            if (e >= parent.exit_side.len or parent.exitSideAt(e) != .attached) continue;
            if (!parent.code.isNumericForLoopDoneGuard(e)) continue;
            const p = parent.code.exitResumePc(e) orelse continue;
            for (ts.registry.cache.items) |child| {
                if (child.code.anchor.proto != parent.code.anchor.proto or child.code.anchor.pc != p) continue;
                if (child.code.instrs[child.code.instrs.len - 1].op == .link) served = .{ .parent = parent, .exit = e, .child = child };
            }
        }
    }
    return served;
}

/// Doc 89 §6.15 ("Tests, increment 1", the route): a continuation that
/// recorded a numeric `for` test with the loop ending has a "loop again"
/// exit, whose record resumes at that loop's raw header. The continuation
/// is entered only from the inner root's linked loop-done, so the exit
/// fires only inside bursts and chains; it still becomes wanted, records a
/// `.link` continuation at the header, binds it, and on the native leg
/// runs it through its exit side. The header took record-gate strikes
/// earlier, from the loop's own root recording aborting at the inner
/// `for_prep` (LINNER); review round 18: those barred the exit's recording
/// for good, and every later middle-loop trip left the page.
fn expectLoopAgainExitServed(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    try expectCommittedFired(vm, mode);
    const ts = &vm.trace;
    const s = findLoopAgainExit(vm) orelse {
        std.debug.print("no attached loop-again exit: wants={d} records={d} binds={d} giveups={d}\n", .{ ts.exit_side_wants, ts.exit_side_records, ts.exit_side_binds, ts.exit_side_giveups });
        return error.TestNoLoopAgainExit;
    };
    try testing.expect(ts.exit_side_records > 0);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    try expectExitRestoredThenArmed(vm, s.parent, s.exit, s.child);
    try testing.expect(ts.exit_side_fused > 0);
}

test "doc 89 §6.15: a continuation's loop-again exit records and binds a continuation at the raw header" {
    try expectProgramTuned(
        \\local t = {}
        \\for i = 1, 16 do t[i] = i end
        \\local s = 0
        \\for r = 1, 900 do
        \\  local n = 1
        \\  if r > 400 then n = 3 end
        \\  for i = 1, 16 do
        \\    s = s + t[i]
        \\  end
        \\  for a = 1, n do
        \\    local x = a
        \\    for i = 1, 16 do
        \\      x = x + t[i] * a
        \\    end
        \\    s = s + x
        \\  end
        \\  s = s % 1000003
        \\end
        \\print(s)
    , "588200\n", .{ .committed_exits = true, .inspect = expectLoopAgainExitServed });
}

/// Doc 89 §6.15 item 4: a committed exit whose record resumes at a raw
/// numeric-`for` header where a fitting loop root sits. The inner root's
/// loop-done continuation runs the outer back-edge and the next trip's
/// first inner iteration; when `m` changes, that iteration's branch guard
/// fails and its record resumes at the inner loop's raw header, the
/// root's own anchor. The resume action binds the exit to the root and
/// enters it at once through the dispatcher's back-edge entry
/// (`exit_side_root_entries`), on tier 1a and native. Entering a trip
/// early, late or twice would change the printed sum, which every leg
/// must agree on.
fn expectRawHeaderRootEntered(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    try expectCommittedFired(vm, mode);
    const ts = &vm.trace;
    testing.expect(ts.exit_side_root_routes >= 1 and ts.exit_side_root_entries >= 1) catch |err| {
        std.debug.print("raw-header root: routes={d} entries={d} wants={d} binds={d}\n", .{ ts.exit_side_root_routes, ts.exit_side_root_entries, ts.exit_side_wants, ts.exit_side_binds });
        return err;
    };
    // Each directive ran the root at its header, for at least one
    // iteration, before tier 0 ran any of the loop's body
    // (`RootEntryWitness`, Safe builds).    if (std.debug.runtime_safety) try testing.expectEqual(ts.exit_side_root_entries, ts.witness.root_entry.ran);
    // The bound exit's entry is its own resume pc, a raw header, where a
    // loop root is anchored; on native its slot is armed into that root.
    var bound: usize = 0;
    for (ts.registry.cache.items) |parent| {
        if (parent.code.deopt_mode != .committed) continue;
        for (parent.code.instrs, 0..) |_, i| {
            const e: u32 = @intCast(i);
            if (e >= parent.exit_side.len or parent.exitSideAt(e) != .attached) continue;
            const p = parent.code.exitResumePc(e) orelse continue;
            if (bytecode.loopExtentFor(parent.code.anchor.proto, p) == null) continue;
            try testing.expectEqual(@as(u32, @intCast(p)), parent.exit_side_entry[e]);
            if (mode == .record_execute_native and nativegen.is_x64_linux) {
                var armed = false;
                for (ts.registry.native_physical.armedLinks()) |l| {
                    if (l.kind != .exit_side or l.parent != parent or l.slot_index != e) continue;
                    try testing.expectEqual(p, l.child.code.anchor.pc);
                    try testing.expectEqual(trace_mod.trace_ir.IrOp.loop, l.child.code.instrs[l.child.code.instrs.len - 1].op);
                    armed = true;
                }
                try testing.expect(armed);
            } else {
                var root_at_p = false;
                for (ts.registry.cache.items) |root| {
                    if (root.code.anchor.proto != parent.code.anchor.proto or root.code.anchor.pc != p) continue;
                    if (root.code.instrs[root.code.instrs.len - 1].op == .loop) root_at_p = true;
                }
                try testing.expect(root_at_p);
            }
            bound += 1;
        }
    }
    try testing.expect(bound > 0);
}

test "doc 89 §6.15 item 4: an exit that resumes at a raw for header enters the loop root there, on both tiers" {
    try expectProgramTuned(
        \\local s = 0
        \\for r = 1, 900 do
        \\  local m = 8
        \\  if r > 400 then m = 4 end
        \\  for i = 1, 8 do
        \\    if i % m ~= 0 then s = s + 1 else s = s + 3 end
        \\  end
        \\end
        \\print(s)
    , "10000\n", .{ .committed_exits = true, .inspect = expectRawHeaderRootEntered });
}

/// Doc 89 §6.15 increment 2: the continuation after the innermost loop
/// records the middle loop's `for` test continuing (the polarity a loop
/// root records, in a trace that is no root of that loop), so its exit is
/// the middle loop ending, with a record at the post-loop pc. It takes
/// the route a root's committed loop-done takes: wanted, served by a
/// `.link` continuation at that pc, bound, and on the native leg armed
/// and run through its exit side.
fn expectContinuationLoopDoneServed(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    try expectCommittedFired(vm, mode);
    const ts = &vm.trace;
    const s = findContinuationLoopDone(vm) orelse {
        std.debug.print("no served continuation loop-done: wants={d} records={d} binds={d} giveups={d}\n", .{ ts.exit_side_wants, ts.exit_side_records, ts.exit_side_binds, ts.exit_side_giveups });
        return error.TestNoContinuationLoopDone;
    };
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    try expectExitRestoredThenArmed(vm, s.parent, s.exit, s.child);
    try testing.expect(ts.exit_side_fused > 0);
}

test "doc 89 §6.15 increment 2: a continuation's loop-ending for exit takes the exit side like a root's loop-done" {
    try expectProgramTuned(
        \\local t = {}
        \\for i = 1, 16 do t[i] = i end
        \\local s = 0
        \\for r = 1, 900 do
        \\  for i = 1, 16 do
        \\    s = s + t[i]
        \\  end
        \\  for a = 1, 3 do
        \\    local x = a
        \\    for i = 1, 16 do
        \\      x = x + t[i] * a
        \\    end
        \\    s = s + x
        \\  end
        \\  s = s % 1000003
        \\end
        \\print(s)
    , "862200\n", .{ .committed_exits = true, .inspect = expectContinuationLoopDoneServed });
}

test "doc 89 §6.15: numeric for exits leave the loop state every tier resumes from, for each step shape" {
    // One nest run over an ascending and a descending integer range, an
    // ascending and a descending float range and a one-trip range. The
    // branch in the body flips on a counter whose period changes halfway,
    // so branch exits of both polarities, loop-done exits and loop-again
    // exits all fire with the control slots (`R[a]`, the limit, the step
    // and the visible `R[a+3]`) mid-range, and whatever resumes there
    // (tier 0, a continuation, a sibling root) reads them. A slot restored
    // one step off shows in the sums.
    try expectProgramTuned(
        \\local function run(lo, hi, step, flip)
        \\  local s, c = 0, 0
        \\  for r = 1, 300 do
        \\    local cut = flip
        \\    if r > 150 then cut = flip + 2 end
        \\    for i = lo, hi, step do
        \\      c = c + 1
        \\      if c % cut == 0 then s = s + i * 3 else s = s + i end
        \\    end
        \\    s = s + r
        \\  end
        \\  return s, c
        \\end
        \\print(run(1, 9, 1, 5))
        \\print(run(9, 1, -1, 4))
        \\print(run(0.5, 4.75, 0.25, 7))
        \\print(run(3, -2.5, -0.5, 3))
        \\print(run(1, 1, 1, 2))
    , "63278\t2700\n63816\t2700\n63523\t5400\n45930\t3600\n45676\t300\n", .{ .committed_exits = true, .inspect = expectCommittedFired });
}

/// Doc 89 §6.15 (numeric `for` state, per step shape): the middle loop
/// `for a = lo, hi, step` runs one trip for the first 400 outer trips and
/// several after. The continuation behind the inner loop recorded it
/// ending, so its "loop again" exit starts firing at trip 401 with `a`,
/// the limit and the step mid-range. On native the exit restored
/// generically first and then through its adapter into an armed child
/// (`expectExitRestoredThenArmed`): the control slots either path wrote
/// are read by the child, and a slot one step off shows in the sum.
fn expectForShapeLoopAgain(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    try expectCommittedFired(vm, mode);
    const ts = &vm.trace;
    const s = findLoopAgainExit(vm) orelse {
        std.debug.print("no attached loop-again exit: wants={d} records={d} binds={d} giveups={d}\n", .{ ts.exit_side_wants, ts.exit_side_records, ts.exit_side_binds, ts.exit_side_giveups });
        return error.TestNoLoopAgainExit;
    };
    // The exit is the shaped loop's: it resumes at the middle loop's header.
    const mid = middleLoopHeader(s.parent.code.anchor.proto) orelse return error.TestNoMiddleLoop;
    try testing.expectEqual(@as(?u32, mid.start), s.parent.code.exitResumePc(s.exit));
    try testing.expectEqual(@as(?u32, mid.back_edge_pc), s.parent.code.anchorSourcePc(s.exit));
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    try expectExitRestoredThenArmed(vm, s.parent, s.exit, s.child);
    try testing.expect(ts.exit_side_native_hops > 0);
    // The loop goes again twice in each of the last 500 outer trips. Only
    // the first few of those firings restored generically; the rest went
    // through this exit's adapter into its armed child.
    try testing.expect(try genericRestores(s.parent, s.exit) < 100);
    try expectExitFused(vm, s.parent, s.exit, 900);
}

/// The other polarity: the middle loop runs several trips throughout, so
/// the continuation behind the inner loop recorded it continuing and its
/// exit is the loop ending, at the post-loop pc.
fn expectForShapeLoopDone(vm: *Vm, mode: TraceMode) !void {
    if (!executes(mode)) return;
    try expectCommittedFired(vm, mode);
    const ts = &vm.trace;
    const s = findContinuationLoopDone(vm) orelse {
        std.debug.print("no served continuation loop-done: wants={d} records={d} binds={d} giveups={d}\n", .{ ts.exit_side_wants, ts.exit_side_records, ts.exit_side_binds, ts.exit_side_giveups });
        return error.TestNoContinuationLoopDone;
    };
    // The exit is the shaped loop's: it resumes right after the middle
    // loop's back-edge.
    const mid = middleLoopHeader(s.parent.code.anchor.proto) orelse return error.TestNoMiddleLoop;
    try testing.expectEqual(@as(?u32, mid.back_edge_pc + 1), s.parent.code.exitResumePc(s.exit));
    try testing.expectEqual(@as(?u32, mid.back_edge_pc), s.parent.code.anchorSourcePc(s.exit));
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    try expectExitRestoredThenArmed(vm, s.parent, s.exit, s.child);
    try testing.expect(ts.exit_side_native_hops > 0);
    // The loop ends once per outer trip, 900 times; as above, all but the
    // first few went through this exit's adapter.
    try testing.expect(try genericRestores(s.parent, s.exit) < 100);
    try expectExitFused(vm, s.parent, s.exit, 800);
}

fn forShapeProgram(comptime call: []const u8) [:0]const u8 {
    return
    \\local function run(lo, hi1, hi2, step)
    \\  local t = {}
    \\  for i = 1, 16 do t[i] = i end
    \\  local s = 0
    \\  for r = 1, 900 do
    \\    local hi = hi1
    \\    if r > 400 then hi = hi2 end
    \\    for i = 1, 16 do
    \\      s = s + t[i]
    \\    end
    \\    for a = lo, hi, step do
    \\      local x = a
    \\      for i = 1, 16 do
    \\        x = x + t[i] * a
    \\      end
    \\      s = s + x
    \\    end
    \\    s = s % 1000003
    \\  end
    \\  return s
    \\end
    \\
    ++ "print(" ++ call ++ ")\n";
}

test "doc 89 §6.15: an ascending integer for's loop-again and loop-done exits restore, adapt and are served" {
    try expectProgramTuned(forShapeProgram("run(1, 1, 3, 1)"), "588200\n", .{ .committed_exits = true, .inspect = expectForShapeLoopAgain });
    try expectProgramTuned(forShapeProgram("run(1, 3, 3, 1)"), "862200\n", .{ .committed_exits = true, .inspect = expectForShapeLoopDone });
}

test "doc 89 §6.15: a descending integer for's loop-again and loop-done exits restore, adapt and are served" {
    try expectProgramTuned(forShapeProgram("run(3, 3, 1, -1)"), "697800\n", .{ .committed_exits = true, .inspect = expectForShapeLoopAgain });
    try expectProgramTuned(forShapeProgram("run(3, 1, 1, -1)"), "862200\n", .{ .committed_exits = true, .inspect = expectForShapeLoopDone });
}

test "doc 89 §6.15: an ascending float for's loop-again and loop-done exits restore, adapt and are served" {
    try expectProgramTuned(forShapeProgram("run(0.5, 0.5, 1.0, 0.25)"), "303925\n", .{ .committed_exits = true, .inspect = expectForShapeLoopAgain });
    try expectProgramTuned(forShapeProgram("run(0.5, 1.0, 1.0, 0.25)"), "399825\n", .{ .committed_exits = true, .inspect = expectForShapeLoopDone });
}

test "doc 89 §6.15: a descending float for's loop-again and loop-done exits restore, adapt and are served" {
    try expectProgramTuned(forShapeProgram("run(3.0, 3.0, 2.0, -0.5)"), "800550\n", .{ .committed_exits = true, .inspect = expectForShapeLoopAgain });
    try expectProgramTuned(forShapeProgram("run(3.0, 2.0, 2.0, -0.5)"), "47147\n", .{ .committed_exits = true, .inspect = expectForShapeLoopDone });
}

/// Doc 89 §6.15 ("Tests, increment 2", each fusion attributed to its edge):
/// in a nest whose loop traces all commit, the native fusions are the
/// exit-side arms' and the `.link` terminals'. No committed parent fuses
/// through an arm that enters at an anchor: not `.loop_done_linked` (the
/// loop-done attaches on its exit side, item 8), not a sibling handoff, an
/// ordinary guard link or a region bridge.
fn expectFusionsOnCommittedEdges(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    for (ts.registry.cache.items) |t| try testing.expectEqual(DeoptMode.committed, t.code.deopt_mode);
    var exit_side_edges: usize = 0;
    var link_edges: usize = 0;
    // Native fusions by edge (`EdgeFusionWitness`, Safe builds): a
    // dispatcher following a `.link` is not one.
    var exit_side_fusions: u64 = 0;
    var link_fusions: u64 = 0;
    for (ts.registry.native_physical.armedLinks()) |l| {
        const fused: u64 = if (std.debug.runtime_safety) ts.witness.fusions.count(l.parent.id, l.slot_index) else 1;
        switch (l.kind) {
            .exit_side => {
                exit_side_edges += 1;
                exit_side_fusions += fused;
            },
            .link_terminal => {
                link_edges += 1;
                link_fusions += fused;
            },
            else => {
                std.debug.print("unexpected arm out of a committed page: {s}\n", .{@tagName(l.kind)});
                return error.TestUnexpectedResult;
            },
        }
    }
    try testing.expect(exit_side_edges > 0 and link_edges > 0);
    try testing.expect(exit_side_fusions > 0 and link_fusions > 0);
    if (std.debug.runtime_safety) try testing.expectEqual(@as(u64, 0), ts.witness.fusions.dropped);
    try testing.expect(ts.exit_side_fused > 0);
    try testing.expect(ts.native_link_follow_count > 0);
    try testing.expectEqual(@as(u64, 0), ts.native_loopdone_link_fused);
    try testing.expectEqual(@as(u64, 0), ts.sibling_handoff_fused);
    try testing.expectEqual(@as(u64, 0), ts.sibling_handoff_arms);
    try testing.expectEqual(@as(u64, 0), ts.native_source_link_fused);
    try testing.expectEqual(@as(u64, 0), ts.native_region_bridge_fused);
}

fn expectLoopDoneServedAndAttributed(vm: *Vm, mode: TraceMode) !void {
    try expectContinuationLoopDoneServed(vm, mode);
    try expectFusionsOnCommittedEdges(vm, mode);
}

test "doc 89 §6.15 increment 2: every fusion in a committed nest is an exit-side arm's or a link's" {
    try expectProgramTuned(
        \\local t = {}
        \\for i = 1, 16 do t[i] = i end
        \\local s = 0
        \\for r = 1, 900 do
        \\  for i = 1, 16 do
        \\    s = s + t[i]
        \\  end
        \\  for a = 1, 3 do
        \\    local x = a
        \\    for i = 1, 16 do
        \\      x = x + t[i] * a
        \\    end
        \\    s = s + x
        \\  end
        \\  s = s % 1000003
        \\end
        \\print(s)
    , "862200\n", .{ .committed_exits = true, .inspect = expectLoopDoneServedAndAttributed });
    // Sibling int and float roots at one header: the float state leaves the
    // int root through its exits and their continuations, never through a
    // handoff into the sibling.
    try expectProgramTuned(sibling_twin_src, "224992500.5\n", .{ .committed_exits = true, .inspect = expectFusionsOnCommittedEdges });
}

/// Doc 89 §6.15 ("Tests, increment 1", the route): two exits of one trace
/// resume at the same `P`, the `else` arm. The first to go hot records the
/// continuation there. With one trace allowed per anchor, `P` is then full,
/// so the second exit can record nothing; it fires only on the trips after
/// the first exit's (`f ~= 0`), inside the burst its continuation's `.link`
/// carries on. Its resume action finds the cached child, which fits, and
/// binds it. Were the cached child not offered, the exit would stay wanted
/// and unbound, every request refused at the full anchor.
fn expectFullAnchorServedByCachedChild(vm: *Vm, mode: TraceMode) !void {
    return expectFullAnchorServed(vm, mode, false);
}

/// The same, with the two exits on a continuation (its last op is a
/// `.link`), which runs only inside a burst: neither exit ever fires as a
/// dispatcher entry's own terminal, so the cached bind is an indirect one.
fn expectFullAnchorServedOnContinuation(vm: *Vm, mode: TraceMode) !void {
    return expectFullAnchorServed(vm, mode, true);
}

fn expectFullAnchorServed(vm: *Vm, mode: TraceMode, on_continuation: bool) !void {
    if (mode != .record_execute and mode != .record_execute_native) return;
    if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    var shared: ?struct { parent: *trace_mod.Trace, p: usize } = null;
    for (ts.registry.cache.items) |parent| {
        if (parent.code.deopt_mode != .committed) continue;
        var first: ?usize = null;
        for (parent.code.instrs, 0..) |_, i| {
            const e: u32 = @intCast(i);
            if (e >= parent.exit_side.len or parent.exitSideAt(e) != .attached) continue;
            if (!trace_link.ownRecordExit(parent, e)) continue;
            const p = parent.code.exitResumePc(e) orelse continue;
            if (first) |fp| {
                if (fp == p) shared = .{ .parent = parent, .p = p };
            } else first = p;
        }
    }
    const s = shared orelse {
        std.debug.print("no two attached exits at one P: wants={d} records={d} binds={d} chain binds={d} giveups={d}\n", .{ ts.exit_side_wants, ts.exit_side_records, ts.exit_side_binds, ts.exit_side_chain_binds, ts.exit_side_giveups });
        return error.TestNoSharedResumePc;
    };
    var at_p: usize = 0;
    for (ts.registry.cache.items) |c| {
        if (c.code.anchor.proto == s.parent.code.anchor.proto and c.code.anchor.pc == s.p) at_p += 1;
    }
    try testing.expectEqual(@as(usize, 1), at_p);
    if (on_continuation) {
        const last = s.parent.code.instrs[s.parent.code.instrs.len - 1].op;
        testing.expect(last == .link) catch |err| {
            std.debug.print("shared-P parent trace {d} at pc {d} ends in {s}; records={d} chain binds={d}\n", .{ s.parent.id, s.parent.code.anchor.pc, @tagName(last), ts.exit_side_records, ts.exit_side_chain_binds });
            return err;
        };
    } else try testing.expectEqual(@as(u64, 1), ts.exit_side_records);
    try testing.expect(ts.exit_side_chain_binds >= 1);
    try testing.expectEqual(@as(u64, 0), ts.exit_side_giveups);
    // Both exits are bound to that one child's entry, and on native both
    // slots are armed into it.
    var bound: usize = 0;
    for (s.parent.code.instrs, 0..) |_, i| {
        const e: u32 = @intCast(i);
        if (e >= s.parent.exit_side.len or s.parent.exitSideAt(e) != .attached) continue;
        const rp = s.parent.code.exitResumePc(e) orelse continue;
        if (rp != s.p) continue;
        try testing.expectEqual(@as(u32, @intCast(s.p)), s.parent.exit_side_entry[e]);
        bound += 1;
        if (mode != .record_execute_native) continue;
        var armed = false;
        for (ts.registry.native_physical.armedLinks()) |l| {
            if (l.kind != .exit_side or l.parent != s.parent or l.slot_index != e) continue;
            try testing.expectEqual(s.p, l.child.code.anchor.pc);
            armed = true;
        }
        try testing.expect(armed);
        // Each slot then fused into the cached child by its own count,
        // the one bound without a recording included.
        try expectExitFused(vm, s.parent, e, 1);
    }
    try testing.expect(bound >= 2);
}

test "doc 89 §6.15: an exit whose resume pc is full of fitting children binds a cached one without recording" {
    const S = struct {
        fn oneTracePerAnchor(vm: *Vm) anyerror!void {
            vm.trace.config.max_traces_per_anchor = 1;
        }
    };
    try expectProgramTuned(
        \\local s, f = 0, 0
        \\for i = 1, 3000 do
        \\  if i % 7 ~= 0 and f == 0 then
        \\    s = s + i
        \\  else
        \\    s = s + 1
        \\    f = (f + 1) % 3
        \\  end
        \\end
        \\print(s, f)
    , "2573574\t0\n", .{ .committed_exits = true, .setup = S.oneTracePerAnchor, .inspect = expectFullAnchorServedByCachedChild });
    // The same two exits on a continuation: an inner loop ahead of the
    // conditional puts them on the trace that runs from the inner loop's
    // exit to the outer back-edge, which the dispatcher never enters at its
    // own anchor, so both fire only inside bursts.
    try expectProgramTuned(
        \\local s, f = 0, 0
        \\for r = 1, 3000 do
        \\  for i = 1, 16 do s = s + i end
        \\  if r % 7 ~= 0 and f == 0 then
        \\    s = s + r
        \\  else
        \\    s = s + 1
        \\    f = (f + 1) % 3
        \\  end
        \\  s = s % 1000003
        \\end
        \\print(s, f)
    , "981568\t0\n", .{ .committed_exits = true, .setup = S.oneTracePerAnchor, .inspect = expectFullAnchorServedOnContinuation });
}

/// Doc 89 §6.15 ("Tests, increment 1", the route): a root committing after
/// a continuation is bound retargets the exit, and one committing after
/// the exit gave up revives it. Doc 64 §13's program: the `while` needs no
/// trips at first, so the committed `for` root records without it and its
/// own-record `while` exit resumes at the `.loop` marker; when trips start
/// the exit binds a composite continuation there, and only later does the
/// `while` get a root. That commit releases the composite's arm and the
/// next firing binds the root. The give-up half is driven on the same
/// exit: `tryside` misfits file it as waiting, and the root's commit hook
/// returns it to `.none`.
fn expectRootCommitRetargetsAndRevives(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    testing.expect(ts.exit_side_root_retargets >= 1 and ts.exit_side_root_routes >= 1) catch |err| {
        std.debug.print("root retarget: retargets={d} root routes={d} binds={d}\n", .{ ts.exit_side_root_retargets, ts.exit_side_root_routes, ts.exit_side_binds });
        return err;
    };
    var found: ?trace_mod.NativeLink = null;
    for (ts.registry.native_physical.armedLinks()) |l| {
        if (l.kind != .exit_side or l.parent.code.deopt_mode != .committed) continue;
        if (l.child.code.instrs[l.child.code.instrs.len - 1].op != .loop) continue;
        if (!trace_link.ownRecordExit(l.parent, l.slot_index)) continue;
        found = l;
    }
    const l = found orelse return error.TestNoRootArm;
    const parent = l.parent;
    const e = l.slot_index;
    const root = l.child;
    // The root sits behind the marker the exit resumes at.
    const p = parent.code.exitResumePc(e).?;
    try testing.expectEqual(bytecode.OpCode.loop, root.code.anchor.proto.code[p].op);
    try testing.expectEqual(p + 1, root.code.anchor.pc);

    const waiting0 = ts.exit_side_waiting.items.len;
    for (0..ts.config.tryside) |_| ts.noteExitSideChain(parent, e, .misfit, true);
    try testing.expectEqual(exit_attach.ExitSide.gave_up, parent.exitSideAt(e));
    try testing.expectEqual(waiting0 + 1, ts.exit_side_waiting.items.len);
    const revivals0 = ts.exit_side_revivals;
    ts.reviveExitSideAt(root);
    try testing.expectEqual(exit_attach.ExitSide.none, parent.exitSideAt(e));
    try testing.expectEqual(revivals0 + 1, ts.exit_side_revivals);
    try testing.expectEqual(waiting0, ts.exit_side_waiting.items.len);
    try testing.expectEqual(@as(u8, 0), parent.exit_side_budget[e].requests);
}

/// What `giveup()` did (null: it found no exit to give up). Per thread:
/// the matrix legs of one test run in sequence.
const GiveUpMark = struct { parent_id: u32, exit: u32, revivals: u64, traces_at_p: usize };

fn tracesAt(ts: *trace_mod.TraceState, proto: *const bytecode.Proto, pc: usize) usize {
    var n: usize = 0;
    for (ts.registry.cache.items) |t| n += @intFromBool(t.code.anchor.proto == proto and t.code.anchor.pc == pc);
    return n;
}
threadlocal var giveup_mark: ?GiveUpMark = null;

/// `giveup()`: the first committed own-record exit that is bound and
/// resumes at a `.loop` marker gives up (`tryside` misfits) while no loop
/// root sits behind that marker yet. A no-op where no such exit is.
fn installGiveUp(vm: *Vm) !void {
    const Value = @import("value.zig").Value;
    const giveup = struct {
        fn call(ctx: *anyopaque, _: []const Value) anyerror!Value {
            const v: *Vm = @ptrCast(@alignCast(ctx));
            const ts = &v.trace;
            for (ts.registry.cache.items) |parent| {
                if (parent.code.deopt_mode != .committed) continue;
                for (parent.exit_side, 0..) |st, i| {
                    const e: u32 = @intCast(i);
                    if (st != .attached) continue;
                    if (!trace_link.ownRecordExit(parent, e)) continue;
                    const p = parent.code.exitResumePc(e) orelse continue;
                    const proto = parent.code.anchor.proto;
                    if (proto.code[p].op != .loop) continue;
                    for (ts.registry.cache.items) |t| {
                        if (t.code.anchor.proto == proto and t.code.anchor.pc == p + 1 and t.code.instrs[t.code.instrs.len - 1].op == .loop) return error.TestRootAlreadyCommitted;
                    }
                    for (0..ts.config.tryside) |_| ts.noteExitSideChain(parent, e, .misfit, true);
                    if (parent.exitSideAt(e) != .gave_up) return error.TestNotGivenUp;
                    giveup_mark = .{ .parent_id = parent.id, .exit = e, .revivals = ts.exit_side_revivals, .traces_at_p = tracesAt(ts, proto, p) };
                    return Value.nil();
                }
            }
            return Value.nil();
        }
    }.call;
    const native = try vm.heap.newNative(&giveup, "giveup");
    try vm.globals.set(vm.heap.gpa, try vm.heap.internValue("giveup"), Value.heap(&native.header));
}

/// The exit `giveup()` gave up was revived by the root's real commit
/// behind its marker (`reviveExitSideAt`), fired again and ended bound to
/// that root; on native its slot is armed into it.
fn expectRevivedByRootCommit(vm: *Vm, mode: TraceMode) !void {
    defer giveup_mark = null;
    if (mode != .record_execute and mode != .record_execute_native) return;
    if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    const m = giveup_mark orelse return error.TestNothingGaveUp;
    var parent: ?*trace_mod.Trace = null;
    for (ts.registry.cache.items) |t| {
        if (t.id == m.parent_id) parent = t;
    }
    const par = parent orelse return error.TestParentGone;
    try testing.expectEqual(exit_attach.ExitSide.attached, par.exitSideAt(m.exit));
    const p = par.code.exitResumePc(m.exit).?;
    // One revival, and no trace committed at `P` itself since the give-up:
    // the commit that revived the exit is the root's, behind the marker.
    try testing.expectEqual(m.revivals + 1, ts.exit_side_revivals);
    try testing.expectEqual(m.traces_at_p, tracesAt(ts, par.code.anchor.proto, p));
    try testing.expectEqual(@as(u32, @intCast(p + 1)), par.exit_side_entry[m.exit]);
    try testing.expect(ts.exit_side_root_routes >= 1);
    if (mode != .record_execute_native) return;
    var armed = false;
    for (ts.registry.native_physical.armedLinks()) |l| {
        if (l.kind != .exit_side or l.parent != par or l.slot_index != m.exit) continue;
        try testing.expectEqual(p + 1, l.child.code.anchor.pc);
        try testing.expectEqual(trace_mod.trace_ir.IrOp.loop, l.child.code.instrs[l.child.code.instrs.len - 1].op);
        armed = true;
    }
    try testing.expect(armed);
}

test "doc 89 §6.15: an own-record exit that gave up before the root behind its marker commits is revived by that commit and binds the root" {
    try expectProgramTuned(
        \\local s = 0
        \\for i = 1, 40000 do
        \\  local j = i
        \\  while j >= 4000 do j = j - 4000 end
        \\  s = s + j
        \\  if i == 4040 then giveup() end
        \\end
        \\print(s)
    , "79980000\n", .{ .committed_exits = true, .hotloop = 56, .setup = installGiveUp, .inspect = expectRevivedByRootCommit });
}

test "doc 89 §6.15: a root committing behind the marker retargets a bound own-record exit and revives one that gave up" {
    try expectProgramTuned(
        \\local s = 0
        \\for i = 1, 40000 do
        \\  local j = i
        \\  while j >= 4000 do j = j - 4000 end
        \\  s = s + j
        \\end
        \\print(s)
    , "79980000\n", .{ .committed_exits = true, .hotloop = 56, .inspect = expectRootCommitRetargetsAndRevives });
}

/// Doc 89 §6.15 ("Tests, increment 1" and "increment 2", mixed chains and
/// the native chain consumer): the inner root inlines `f`; with a zero frame budget its exits
/// inside the inlined frame have no record and it stays entry-replay
/// (`no_snapshot`). Its post-loop continuation is a `.link` trace and
/// commits. Its branch exit (`r % 3` the other way) is the program's only
/// exit that becomes wanted, so every committed route counted is that
/// exit's. It fires where the continuation runs: on tier 1a as the
/// candidate of the dispatcher's chain out of the root's loop-done
/// (`.chain`); natively at the end of the root's span, whose loop-done is
/// armed into the continuation (`.span`). Each resume action runs the
/// bound child and the chain it leads (child, root, continuation) until
/// the exit fires again at that chain's end, and serves it in turn
/// (`.routed`): there the continuation is a `driveChain` candidate on both
/// tiers, native code on the native leg.
///
/// `window`: the run holds an observation window open
/// (`setRecordSafepointLines`), under which nothing arms. The native
/// leg's loop-done then returns to the dispatcher, whose native
/// `driveChain` runs the continuation as its candidate, so the exit is
/// served by the native dispatcher's chain consumer (`.chain`), the one
/// route the armed run never takes.
fn expectMixedChainServed(vm: *Vm, mode: TraceMode) !void {
    return mixedChainServed(vm, mode, false);
}

fn expectMixedChainServedUnarmed(vm: *Vm, mode: TraceMode) !void {
    return mixedChainServed(vm, mode, true);
}

fn mixedChainServed(vm: *Vm, mode: TraceMode, window: bool) !void {
    if (mode != .record_execute and mode != .record_execute_native) return;
    if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    var root: ?*trace_mod.Trace = null;
    for (ts.registry.cache.items) |t| {
        if (t.code.instrs[t.code.instrs.len - 1].op != .loop) continue;
        if (t.code.deopt_mode == .entry_replay and t.code.commit_refusal == exit_attach.CommitRefusal.no_snapshot) root = t;
    }
    const r = root orelse return error.TestNoEntryReplayRoot;
    var served: usize = 0;
    for (ts.registry.cache.items) |c| {
        const term = c.code.instrs[c.code.instrs.len - 1];
        if (term.op != .link or term.aux != r.code.anchor.pc or c.code.deopt_mode != .committed) continue;
        for (c.code.instrs, 0..) |_, i| {
            const e: u32 = @intCast(i);
            if (e < c.exit_side.len and c.exitSideAt(e) == .attached and trace_link.ownRecordExit(c, e)) served += 1;
        }
    }
    const o = &ts.exit_side_committed_route_origins;
    const by_chain = mode == .record_execute or window;
    const entered = if (by_chain) o.get(.chain) > 0 and o.get(.span) == 0 else o.get(.span) > 0 and o.get(.chain) == 0;
    if (window and mode == .record_execute_native) {
        // Native code ran the traces, and nothing was armed.
        try testing.expect(ts.native_entries > 0);
        try testing.expectEqual(@as(usize, 0), ts.registry.native_physical.armedLinks().len);
    }
    testing.expect(served == 1 and entered and o.get(.routed) > 0 and o.get(.direct) == 0 and o.get(.glue) == 0) catch |e| {
        std.debug.print("{s} mixed chain: served={d} routes direct={d} span={d} chain={d} glue={d} routed={d} wants={d} binds={d} giveups={d}\n", .{ @tagName(mode), served, o.get(.direct), o.get(.span), o.get(.chain), o.get(.glue), o.get(.routed), ts.exit_side_wants, ts.exit_side_binds, ts.exit_side_giveups });
        return e;
    };
    // One wanted exit, bound once: the routes above are all its own.
    try testing.expectEqual(@as(u64, 1), ts.exit_side_wants);
    try testing.expectEqual(@as(u64, 1), ts.exit_side_binds);
    try testing.expectEqual(@as(u64, 0), ts.exit_side_giveups);
    var sum: u64 = 0;
    for (std.enums.values(trace_mod.CommittedRouteOrigin)) |k| sum += o.get(k);
    try testing.expectEqual(ts.exit_side_committed_routes, sum);
}

test "doc 89 §6.15: a committed continuation chained out of an entry-replay root has its exit served by the chain consumer" {
    const src =
        \\local function f(x) return x * 2 end
        \\local s = 0
        \\for r = 1, 900 do
        \\  for i = 1, 16 do
        \\    s = s + f(i)
        \\  end
        \\  if r % 3 == 0 then s = s + 1 else s = s + 2 end
        \\  s = s % 1000003
        \\end
        \\print(s)
    ;
    const S = struct {
        fn anchorOnly(vm: *Vm) anyerror!void {
            vm.trace.config.snapshot_budget.max_depth = 0;
        }
        fn openWindow(vm: *Vm) anyerror!void {
            try anchorOnly(vm);
            vm.setRecordSafepointLines(true);
        }
    };
    try expectProgramTuned(src, "246300\n", .{ .committed_exits = true, .setup = S.anchorOnly, .inspect = expectMixedChainServed });
    try expectProgramTuned(src, "246300\n", .{ .committed_exits = true, .setup = S.openWindow, .inspect = expectMixedChainServedUnarmed });
}

/// Doc 89 §6.15 increment 2 (and review round 18): a loop nest whose inner
/// root and loop-done continuation form a cycle that every burst leaves
/// through the enclosing loop's committed exit. The bursts are short (one
/// outer trip each), so only doc 52's recurrence evidence can promote the
/// cycle, and its terminal row is `.committed`. The promoted set holds the
/// committed loop-done's exit-side edge (item 8's edge).
fn expectCommittedNestSilent(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    var loop_done_edges: usize = 0;
    for (ts.registry.native_physical.promoted_sets.items) |set| {
        if (!set.isResident()) continue;
        for (set.edges) |edge| {
            if (edge.arm_kind == .exit_side and edge.parent.code.deopt_mode == .committed and edge.parent.code.isNumericForLoopDoneGuard(edge.exit)) loop_done_edges += 1;
        }
    }
    testing.expect(loop_done_edges > 0 and ts.silent_hops_total > 0) catch |e| {
        std.debug.print("resident loop-done exit-side edges={d} silent hops={d} promotions={d}\n", .{ loop_done_edges, ts.silent_hops_total, ts.registry.native_physical.silent_promotions });
        return e;
    };
}

test "doc 89 §6.15 increment 2: a nest's cycle through the committed loop-done's exit side promotes on recurrence" {
    try expectProgramTuned(
        \\local t = {}
        \\for i = 1, 16 do t[i] = i end
        \\local s = 0
        \\for r = 1, 400 do
        \\  for i = 1, 16 do
        \\    s = s + t[i]
        \\  end
        \\  for a = 1, 4 do
        \\    local x = a
        \\    for i = 1, 16 do
        \\      x = x + t[i] * a
        \\    end
        \\    s = s + x
        \\  end
        \\  s = s % 1000003
        \\end
        \\print(s)
    , "602400\n", .{ .committed_exits = true, .inspect = expectCommittedNestSilent });
}

test "doc 89 §6.15 failure path: rowed bursts through an own-record exit yield at the ledger cap coherently" {
    // Without silent promotion every burst of the cycle writes rows and
    // stops at `LEDGER_CAP`: row 31 is the child's `.link` right after an
    // adapter hop (a jit-debug run of this leg showed 540 such yields), and
    // each resumes tier 0 on a coherent slab.
    try expectProgramTuned(own_record_cycle_src, "6749250\t0\n", .{ .committed_exits = true, .silent_promotion = false, .inspect = expectOwnRecordCycleRowed });
}

/// After the flip the parent's own-record exit fires on every first lap
/// (`local == 0`), so only the interrupted iteration's forward credit
/// keeps the silent cycle out of a barren run.
fn expectZeroLapCycleNotBarren(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    _ = ownRecordExitSideArm(vm) orelse return error.TestNoOwnRecordExitSideArm;
    try testing.expect(vm.trace.registry.native_physical.silent_promotions > 0);
    try testing.expect(vm.trace.silent_hops_total > 1000);
    try testing.expectEqual(@as(u64, 0), vm.trace.silent_barren_exhaustions);
}

test "doc 89 §6.15 item 5: silent emission credits a zero-lap own-record exit-side hop forward" {
    // Doc 56's `.exit_side` site, byte for byte the replay row: region work
    // `local + 1`, never zero, so the cycle's barren run resets each lap.
    try expectProgramTuned(
        \\local s, c = 0, 0
        \\for i = 1, 3000 do
        \\  c = c + i
        \\  if i > 1000 then
        \\    c = 0
        \\    s = s + 1
        \\  else
        \\    s = s + c
        \\  end
        \\end
        \\print(s, c)
    , "167169000\t0\n", .{ .committed_exits = true, .inspect = expectZeroLapCycleNotBarren });
}

/// What one `tierRun` leaves: its output, its effect log, and the tiering
/// decisions an effect-log replay must reproduce.
const TierRun = struct {
    out: [128]u8 = undefined,
    out_len: usize = 0,
    log: []interp.Effect = &.{},
    traces: usize = 0,
    committed_exits: u64 = 0,
    binds: u64 = 0,
    hops: u64 = 0,
    native_hops: u64 = 0,
    silent_hops: u64 = 0,
    own_record_served: usize = 0,
    records: u64 = 0,
    retired: u64 = 0,
    retire_revivals: u64 = 0,

    fn deinit(self: *TierRun, gpa: std.mem.Allocator) void {
        gpa.free(self.log);
    }

    fn output(self: *const TierRun) []const u8 {
        return self.out[0..self.out_len];
    }
};

const FixedSeed = struct {
    value: u64,
    fn seed(ctx: *anyopaque) u64 {
        const self: *FixedSeed = @ptrCast(@alignCast(ctx));
        return self.value;
    }
};

/// The modulus comes from the seed, so the run's branch pattern, and with
/// it every tiering decision, is a function of the effect log.
const replay_src =
    \\math.randomseed()
    \\local k = math.random(3, 5)
    \\local s, c = 0, 0
    \\for i = 1, 3000 do
    \\  c = c + i
    \\  if i % k == 0 then
    \\    c = 0
    \\    s = s + 1
    \\  else
    \\    s = s + c
    \\  end
    \\end
    \\print(k, s, c)
;

fn tierRun(gpa: std.mem.Allocator, src: [:0]const u8, setup: ?*const fn (*Vm) anyerror!void, effect: interp.EffectMode, preload: []const interp.Effect, seed: ?*FixedSeed, native: bool, stress: bool) !TierRun {
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const compiler = @import("compiler.zig");
    const io = @import("io.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var run: TierRun = .{};
    var sink = io.Writer.fixed(&run.out);
    vm.out = &sink;
    vm.heap.setGcStress(stress);
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = native;
    vm.trace.config.hotloop = 4;
    vm.trace.config.committed_exits = true;
    vm.effect_mode = effect;
    if (seed) |s| vm.random_seed_source = .{ .ctx = s, .seed = &FixedSeed.seed };
    if (preload.len > 0) try vm.effect_log.entries.appendSlice(gpa, preload);
    if (setup) |s| try s(&vm);

    var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
    defer chunk.deinit();
    _ = try vm.run(chunk.proto);

    const ts = &vm.trace;
    run.out_len = sink.buffered().len;
    run.log = try gpa.dupe(interp.Effect, vm.effect_log.entries.items);
    run.traces = ts.registry.cache.items.len;
    run.committed_exits = ts.committed_exits;
    run.binds = ts.exit_side_binds;
    run.hops = ts.exit_side_hops;
    run.native_hops = ts.exit_side_native_hops;
    run.silent_hops = ts.silent_hops_total;
    run.records = ts.exit_side_records;
    run.retired = ts.retired_traces;
    run.retire_revivals = ts.exit_side_retire_revivals;
    for (ts.registry.cache.items) |t| {
        if (t.code.deopt_mode != .committed) continue;
        for (t.code.instrs, 0..) |_, i| {
            const e: u32 = @intCast(i);
            if (e < t.exit_side.len and t.exitSideAt(e) == .attached and trace_link.ownRecordExit(t, e)) run.own_record_served += 1;
        }
    }
    return run;
}

test "doc 89 §6.15 parity: an effect-log replay of a run that binds an own-record exit tiers identically" {
    // Deterministic replay (doc 02): feeding a run's effect log back must
    // reproduce its output and every tiering decision, here a committed
    // parent's own-record exit bound to a continuation and its hops.
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |native| {
        if (native and !nativegen.is_x64_linux) continue;
        for ([_]bool{ false, true }) |stress| {
            var seed: FixedSeed = .{ .value = 0x5eed_0089 };
            var rec = try tierRun(gpa, replay_src, null, .record, &.{}, &seed, native, stress);
            defer rec.deinit(gpa);
            var rep = try tierRun(gpa, replay_src, null, .replay, rec.log, null, native, stress);
            defer rep.deinit(gpa);

            try testing.expect(rec.log.len > 0);
            try testing.expect(rec.binds > 0);
            try testing.expect(rec.own_record_served > 0);
            if (native) try testing.expect(rec.native_hops > 0);
            try testing.expectEqualStrings(rec.output(), rep.output());
            try testing.expectEqual(rec.log.len, rep.log.len);
            try testing.expectEqual(rec.traces, rep.traces);
            try testing.expectEqual(rec.committed_exits, rep.committed_exits);
            try testing.expectEqual(rec.binds, rep.binds);
            try testing.expectEqual(rec.hops, rep.hops);
            try testing.expectEqual(rec.native_hops, rep.native_hops);
            try testing.expectEqual(rec.silent_hops, rep.silent_hops);
            try testing.expectEqual(rec.own_record_served, rep.own_record_served);
        }
    }
}

/// Doc 89 §6.15 item 9 (replacement at `P`): the first attached exit-side
/// exit in cache order, glue seeds aside. Found from the exit states, never
/// the armed links, so tier 1a finds it too.
const BoundExit = struct { parent: *trace_mod.Trace, exit: u32 };

fn boundExitSide(ts: *trace_mod.TraceState) ?BoundExit {
    for (ts.registry.cache.items) |t| {
        for (t.exit_side, 0..) |st, i| {
            const e: u32 = @intCast(i);
            if (st != .attached or t.code.isGlueSeed(e)) continue;
            return .{ .parent = t, .exit = e };
        }
    }
    return null;
}

/// Where a server of a bound exit sits: at its resume pc `P` (a
/// continuation, or a root anchored there) or, for an exit in inlined
/// frames, at the framed anchor that stands for `P`; at the header behind the
/// `.loop` marker at `P`, or either.
const ServerAt = enum { any, p, header };

/// The traces in the anchor index that statically serve `b`
/// (`exitSideTarget`), the ones the retirement's logical step looks for.
fn serversOf(ts: *trace_mod.TraceState, b: BoundExit, at: ServerAt, out: []*trace_mod.Trace) []*trace_mod.Trace {
    const proto = b.parent.code.anchor.proto;
    const p = b.parent.code.exitServePc(b.exit).?;
    var pcs: [2]u32 = .{ p, p };
    var npcs: usize = 1;
    if (p < proto.code.len and proto.code[p].op == .loop) {
        if (@import("bytecode.zig").loopHeaderOf(proto.code[p], p)) |h| if (h != p) {
            pcs[1] = h;
            npcs = 2;
        };
    }
    var n: usize = 0;
    for (pcs[0..npcs], 0..) |pc, k| {
        const kind: ServerAt = if (k == 0) .p else .header;
        if (at != .any and at != kind) continue;
        var it = ts.registry.tracesAt(.{ .proto = proto, .pc = pc, .proto_id = proto.id });
        while (it.next()) |t| {
            if (trace_link.exitSideTarget(b.parent, b.exit, t) == null or n == out.len) continue;
            out[n] = t;
            n += 1;
        }
    }
    return out[0..n];
}

fn armedExitSide(ts: *trace_mod.TraceState, b: BoundExit) bool {
    return armedExitSideChild(ts, b.parent.id, b.exit) != null;
}

fn armedExitSideChild(ts: *trace_mod.TraceState, parent_id: u32, exit: u32) ?*trace_mod.Trace {
    for (ts.registry.native_physical.armedLinks()) |l| {
        if (l.kind == .exit_side and l.parent.id == parent_id and l.slot_index == exit) return l.child;
    }
    return null;
}

fn exitSideEdgePromoted(ts: *trace_mod.TraceState, b: BoundExit) bool {
    for (ts.registry.native_physical.promotedSets()) |set| {
        for (set.edges) |edge| {
            if (edge.arm_kind == .exit_side and edge.parent == b.parent and edge.exit == b.exit) return true;
        }
    }
    return false;
}

fn waitingFor(ts: *trace_mod.TraceState, b: BoundExit) bool {
    for (ts.exit_side_waiting.items) |w| {
        if (w.exit.trace_id == b.parent.id and w.exit.exit_instr == b.exit) return true;
    }
    return false;
}

/// What `retire(n)` retires around the bound exit, through
/// `TraceState.removeTraces`, the runtime's own retirement.
const RetireWhat = enum(u8) {
    /// Every trace serving the exit's resume point, in one batch.
    servers = 1,
    /// The parent.
    parent = 2,
    /// The parent and its servers in one batch.
    both = 3,
    /// The servers at the header behind the marker at `P` (roots).
    header = 4,
    /// The servers at `P` itself.
    at_p = 5,
    /// The exit gives up first (`tryside` misfits), then its servers go.
    gave_up = 6,
    /// `servers` under a suspension.
    suspended = 7,
    /// `servers` under a suspension inside an entry lease.
    leased = 8,
    /// Only the oldest server (lowest id), so later twins survive.
    oldest = 9,
};

/// The counters when `retire` ran (null: it found no bound exit). Per
/// thread: the matrix legs of one test run in sequence.
const RetireMark = struct {
    parent_id: u32,
    exit: u32,
    /// The anchor pc of the child the exit was armed to, if armed.
    armed_child_pc: ?u32,
    binds: u64,
    chain_binds: u64,
    records: u64,
    native_hops: u64,
    side_children: u32,
    was_armed: bool,
    /// How many servers the bound exit had (`serversOf`, any anchor).
    servers: usize,
    /// Exits the batch revived (the bound one and any other its doomed
    /// traces served).
    revived: u64 = 0,
    /// The exit's generic restores so far, when the parent is a committed
    /// native page (`genericRestores`).
    restores: ?u64 = null,
};
threadlocal var retire_mark: ?RetireMark = null;

/// Doc 89 §6.15 item 9: `retire(n)` (`RetireWhat`) retires traces around
/// the first bound exit-side exit and checks the batch's effect on the
/// spot. Unless its parent went with the batch, the exit is revived:
/// back to `.none` with its latch, counts and bound entry
/// cleared, `side_children` kept, no exit-side arm or promoted edge left
/// once the teardown ran, and no waiting entry. A no-op where nothing is
/// bound.
fn installRetire(vm: *Vm) !void {
    const Value = @import("value.zig").Value;
    const retire = struct {
        fn call(ctx: *anyopaque, args: []const Value) anyerror!Value {
            const v: *Vm = @ptrCast(@alignCast(ctx));
            const ts = &v.trace;
            const what: RetireWhat = @fromBackingInt(@intCast(@as(u8, @intCast(args[0].asInt()))));
            const b = boundExitSide(ts) orelse return Value.nil();
            var buf: [8]*trace_mod.Trace = undefined;
            const at: ServerAt = switch (what) {
                .header => .header,
                .at_p => .p,
                else => .any,
            };
            const servers = serversOf(ts, b, at, buf[1..]);
            if (servers.len == 0) return error.TestNoServer;
            if (what == .oldest) {
                for (servers) |*s| if (s.*.id < servers[0].id) std.mem.swap(*trace_mod.Trace, s, &servers[0]);
            }
            const parent_goes = what == .parent or what == .both;
            const doomed: []*trace_mod.Trace = switch (what) {
                .parent => buf[0..1],
                .both => buf[0 .. servers.len + 1],
                .oldest => buf[1..2],
                else => buf[1 .. servers.len + 1],
            };
            buf[0] = b.parent;
            const e = b.exit;
            retire_mark = .{
                .parent_id = b.parent.id,
                .exit = e,
                .armed_child_pc = if (armedExitSideChild(ts, b.parent.id, e)) |c| c.code.anchor.pc else null,
                .binds = ts.exit_side_binds,
                .chain_binds = ts.exit_side_chain_binds,
                .records = ts.exit_side_records,
                .native_hops = ts.exit_side_native_hops,
                .side_children = b.parent.side_children,
                .was_armed = armedExitSide(ts, b),
                .servers = servers.len,
                .restores = genericRestores(b.parent, e) catch null,
            };
            if (what == .gave_up) {
                // A framed anchor that still takes traces answers a misfit
                // with a sibling (§6.19 E7), so it is full first.
                const cap = ts.config.max_traces_per_anchor;
                if (b.parent.code.exitIsFramed(e)) {
                    ts.noteExitSideChain(b.parent, e, .misfit, true);
                    if (b.parent.exit_side_misses[e] != 0) return error.TestOpenAnchorStruck;
                    ts.config.max_traces_per_anchor = 1;
                }
                defer ts.config.max_traces_per_anchor = cap;
                for (0..ts.config.tryside) |_| ts.noteExitSideChain(b.parent, e, .misfit, true);
                if (b.parent.exitSideAt(e) != .gave_up or !waitingFor(ts, b)) return error.TestNotWaiting;
            }
            const revivals0 = ts.exit_side_retire_revivals;
            const rebuilds0 = ts.region_rebuilds;
            switch (what) {
                .suspended => {
                    ts.raiseSuspend();
                    ts.removeTraces(doomed);
                    if (retire_mark.?.was_armed and !armedExitSide(ts, b)) return error.TestTeardownNotDeferred;
                    ts.lowerSuspend();
                },
                .leased => {
                    ts.raiseLease();
                    ts.raiseSuspend();
                    const requested = ts.pending_region_rebuild;
                    ts.removeTraces(doomed);
                    // A drain tail inside the lease would act on a request.
                    if (!requested and ts.pending_region_rebuild) return error.TestRebuildRequested;
                    ts.lowerSuspend();
                    if (retire_mark.?.was_armed and !armedExitSide(ts, b)) return error.TestTeardownNotDeferred;
                    if (ts.region_rebuilds != rebuilds0) return error.TestRebuildBeforeTeardown;
                    ts.lowerLease();
                    if (ts.region_rebuilds == rebuilds0) return error.TestNoRebuildAtRelease;
                },
                else => ts.removeTraces(doomed),
            }
            if (parent_goes) {
                if (ts.exit_side_retire_revivals != revivals0) return error.TestRevivedDoomedParent;
                return Value.nil();
            }
            const p = b.parent;
            if (ts.exit_side_retire_revivals == revivals0) return error.TestNotRevived;
            retire_mark.?.revived = ts.exit_side_retire_revivals - revivals0;
            if (p.exitSideAt(e) != .none) return error.TestNotNone;
            if (p.exit_counts[e] != 0 or p.exit_side_misses[e] != 0 or p.exit_side_budget[e].attempts != 0 or p.exit_side_budget[e].requests != 0) return error.TestCountsKept;
            if (p.exit_side_entry[e] != trace_mod.Trace.NO_EXIT_SIDE_ENTRY) return error.TestEntryKept;
            if (p.side_children != retire_mark.?.side_children) return error.TestChildrenChanged;
            if (armedExitSide(ts, b) or exitSideEdgePromoted(ts, b)) return error.TestOrphanedArm;
            if (waitingFor(ts, b)) return error.TestStillWaiting;
            return Value.nil();
        }
    }.call;
    const native = try vm.heap.newNative(&retire, "retire");
    try vm.globals.set(vm.heap.gpa, try vm.heap.internValue("retire"), Value.heap(&native.header));
}

/// A branch exit bound to a continuation at `P` that links back, run in
/// three passes with `retire(which)` after the first.
fn retireCycleSrc(comptime which: []const u8) [:0]const u8 {
    return
    \\local s, c = 0, 0
    \\for j = 1, 3 do
    \\  for i = 1, 1000 do
    \\    c = c + i
    \\    if i % 4 == 0 then
    \\      c = 0
    \\      s = s + 1
    \\    else
    \\      s = s + c
    \\    end
    \\  end
    \\  if j == 1 then retire(
    ++ which ++
        \\) end
        \\end
        \\print(s, c)
    ;
}

/// After the retirement the exit side served the exit again: a new bind,
/// and on the native leg, exit-side hops through it. `committed` asks the
/// committed legs' `expectCommittedFired` too.
fn expectReplaced(comptime committed: bool) fn (*Vm, TraceMode) anyerror!void {
    return struct {
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            defer retire_mark = null;
            if (committed) try expectCommittedFired(vm, mode);
            if (mode != .record_execute and mode != .record_execute_native) return;
            if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
            const m = retire_mark orelse return error.TestNothingRetired;
            try testing.expect(vm.trace.retired_traces > 0);
            try testing.expect(vm.trace.exit_side_binds > m.binds);
            if (mode == .record_execute_native) try testing.expect(vm.trace.exit_side_native_hops > m.native_hops);
        }
    }.inspect;
}

/// `retireCycleSrc` with the branch inside a callee (doc 89 §6.19): the
/// bound exit leaves two frames, and its continuation starts in the callee.
fn retireFramedSrc(comptime which: []const u8) [:0]const u8 {
    return
    \\local t = { 1, 2, 3, 4 }
    \\local function f(i) if t[i % 4 + 1] > 2 then return i + 1 end return i - 1 end
    \\local s = 0
    \\for j = 1, 3 do
    \\  for i = 1, 1000 do s = s + f(i) end
    \\  if j == 1 then retire(
    ++ which ++
        \\) end
        \\end
        \\print(s)
    ;
}

fn expectFramedReplaced(vm: *Vm, mode: TraceMode) !void {
    if (mode == .record_execute or mode == .record_execute_native) {
        var framed: usize = 0;
        for (vm.trace.registry.cache.items) |t| framed += @intFromBool(!t.code.entry_frames.isEmpty());
        if (mode != .record_execute_native or nativegen.is_x64_linux) try testing.expect(framed >= 1);
    }
    try expectReplaced(true)(vm, mode);
}

test "doc 89 §6.19: retiring a framed child, its parent or both revives or rebinds the framed exit" {
    // The servers, the parent, both, the servers of a given-up exit, and
    // the servers under a suspension.
    inline for (.{ "1", "2", "3", "6", "7" }) |which| {
        errdefer std.debug.print("retire({s})\n", .{which});
        try expectProgramTuned(retireFramedSrc(which), "1501500\n", .{ .committed_exits = true, .setup = installRetire, .inspect = expectFramedReplaced });
    }
}

/// A `while` exit of a `for` root resumes at the `.loop` marker in front of
/// the `while` (doc 64 §13): bound first to a composite continuation at the
/// marker `P`, then to the `while` root at the header `H` (and armed to it
/// natively). Two passes, `retire(which)` between them.
fn retireMarkerSrc(comptime which: []const u8) [:0]const u8 {
    return
    \\local s = 0
    \\for k = 1, 2 do
    \\  for i = 1, 20000 do
    \\    local j = i
    \\    while j >= 2000 do j = j - 2000 end
    \\    s = s + j
    \\  end
    \\  if k == 1 then retire(
    ++ which ++
        \\) end
        \\end
        \\print(s)
    ;
}

/// The retired root's exit re-binds the surviving composite at `P`
/// through a chain, with no exit-side recording.
fn expectRebindsSurvivor(vm: *Vm, mode: TraceMode) !void {
    defer retire_mark = null;
    if (mode != .record_execute and mode != .record_execute_native) return;
    if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
    const m = retire_mark orelse return error.TestNothingRetired;
    try testing.expect(vm.trace.exit_side_chain_binds > m.chain_binds);
    try testing.expectEqual(m.records, vm.trace.exit_side_records);
}

/// Natively the exit was armed to the root at `H`, a survivor, when the
/// composite at `P` retired: the arm went with the batch (checked in
/// `retire`), and the revived exit is armed to a root again.
fn expectRearmedToRoot(vm: *Vm, mode: TraceMode) !void {
    defer retire_mark = null;
    if (mode != .record_execute and mode != .record_execute_native) return;
    if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
    const m = retire_mark orelse return error.TestNothingRetired;
    try testing.expect(vm.trace.exit_side_binds > m.binds);
    if (mode != .record_execute_native) return;
    const header = m.armed_child_pc orelse return error.TestNotArmedAtRetire;
    const child = armedExitSideChild(&vm.trace, m.parent_id, m.exit) orelse return error.TestNotRearmed;
    try testing.expectEqual(header, child.code.anchor.pc);
    try testing.expect(child.code.instrs[child.code.instrs.len - 1].op == .loop);
}

/// Both servers of the bound exit (the composite at `P`, the root at `H`)
/// went in one batch, and the exit was revived once: the composite's own
/// exit, also bound at `P`, went with its trace.
fn expectRevivedOnce(vm: *Vm, mode: TraceMode) !void {
    if (mode == .record_execute or mode == .record_execute_native) {
        if (mode != .record_execute_native or nativegen.is_x64_linux) {
            const m = retire_mark orelse return error.TestNothingRetired;
            try testing.expect(m.servers >= 2);
            try testing.expectEqual(@as(u64, 1), m.revived);
        }
    }
    try expectReplaced(false)(vm, mode);
}

test "doc 89 §6.15 item 9: several doomed servers of one exit in one batch revive it once" {
    try util.expectProgramTuned(retireMarkerSrc("1"), "39980000\n", .{ .setup = installRetire, .inspect = expectRevivedOnce });
}

test "doc 89 §6.15 item 9: retiring the root behind the marker revives the exit, which re-binds the surviving continuation" {
    try util.expectProgramTuned(retireMarkerSrc("4"), "39980000\n", .{ .setup = installRetire, .inspect = expectRebindsSurvivor });
}

test "doc 89 §6.15 item 9: retiring the continuation at P tears down the exit's arm into the surviving root" {
    try util.expectProgramTuned(retireMarkerSrc("5"), "39980000\n", .{ .setup = installRetire, .inspect = expectRearmedToRoot });
}

test "doc 89 §6.15 item 9: a revived exit bound behind a marker requests no region rebuild inside a lease" {
    try util.expectProgramTuned(retireMarkerSrc("8"), "39980000\n", .{ .setup = installRetire, .inspect = expectReplaced(false) });
}

/// Doc 89 §6.15 failure path (retiring an end falls back to restore): the
/// revived exit is cold again, so until it is hot its native firings take
/// the page's generic restore, `hotexit` of them at least, and the output
/// pins the state they leave. Then it binds a new child (`expectReplaced`).
fn expectRetiredChildFallsBackToRestore(vm: *Vm, mode: TraceMode) !void {
    const mark = retire_mark;
    try expectReplaced(true)(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const m = mark orelse return error.TestNothingRetired;
    const before = m.restores orelse return error.TestParentNotCommittedNative;
    const parent = vm.trace.traceById(m.parent_id) orelse return error.TestParentGone;
    const after = try genericRestores(parent, m.exit);
    testing.expect(after >= before + vm.trace.config.hotexit) catch |err| {
        std.debug.print("generic restores of trace={d} exit={d}: {d} at the retirement, {d} at the end (hotexit {d})\n", .{ parent.id, m.exit, before, after, vm.trace.config.hotexit });
        return err;
    };
}

test "doc 89 §6.15 item 9: retiring a committed parent's bound continuation revives the exit, which restores generically until it binds a new one" {
    try expectProgramTuned(retireCycleSrc("1"), "2249250\t0\n", .{ .committed_exits = true, .setup = installRetire, .inspect = expectRetiredChildFallsBackToRestore });
}

test "doc 89 §6.15 item 9: retiring an entry-replay parent's bound continuation revives the exit, which binds a new one" {
    try expectProgramTuned(retireCycleSrc("1"), "2249250\t0\n", .{ .committed_exits = false, .setup = installRetire, .inspect = expectReplaced(false) });
}

test "doc 89 §6.15 item 9: retiring the parent revives nothing, and a new parent binds the surviving continuation" {
    try expectProgramTuned(retireCycleSrc("2"), "2249250\t0\n", .{ .committed_exits = true, .setup = installRetire, .inspect = expectReplaced(true) });
}

test "doc 89 §6.15 item 9: retiring the parent with its continuation in one batch revives nothing" {
    try expectProgramTuned(retireCycleSrc("3"), "2249250\t0\n", .{ .committed_exits = true, .setup = installRetire, .inspect = expectReplaced(true) });
}

test "doc 89 §6.15 item 9: a given-up exit waiting at P revives when its server retires" {
    try expectProgramTuned(retireCycleSrc("6"), "2249250\t0\n", .{ .committed_exits = true, .setup = installRetire, .inspect = expectReplaced(true) });
}

test "doc 89 §6.15 item 9: under a suspension the exit revives in the batch and the teardown waits for the release" {
    try expectProgramTuned(retireCycleSrc("7"), "2249250\t0\n", .{ .committed_exits = true, .setup = installRetire, .inspect = expectReplaced(true) });
}

test "doc 89 §6.15 item 9: under a suspension inside a lease no region rebuild runs before the teardown" {
    try expectProgramTuned(retireCycleSrc("8"), "2249250\t0\n", .{ .committed_exits = true, .setup = installRetire, .inspect = expectReplaced(true) });
}

/// Two passes record twins at `P`: the int continuation, then (with `s` a
/// float in pass 2) a float root whose exit misfits it and records a float
/// continuation there. `retire(9)` after pass 2 retires the oldest server,
/// the int one; pass 3 is int again. The exit stays cold for the first
/// half of each pass, so the float root has settled before its exit
/// records a continuation that links back to it. The continuation's first
/// op at `P` reads `s`, so the int twin refuses the float state before it
/// commits anything: a misfit, not a committed prefix that serves the exit
/// (§6.15 item 8, where `.link` continuations commit).
const retire_twin_src =
    \\local total = 0
    \\for j = 1, 3 do
    \\  local s, c = 0, 0
    \\  if j == 2 then s = 0.5 end
    \\  for i = 1, 10000 do
    \\    c = c + i
    \\    if i > 5000 then
    \\      s = s + 1
    \\      if i % 64 == 0 then c = 0 end
    \\    else
    \\      s = s + c
    \\    end
    \\  end
    \\  total = total + s
    \\  if j == 2 then retire(9) end
    \\end
    \\print(total)
;

/// The revived int exit's surviving float twin at `P` does not fit it, so
/// an exit-side recording at `P` replaces the retired server.
fn expectTwinReplacedByRecording(vm: *Vm, mode: TraceMode) !void {
    defer retire_mark = null;
    if (mode != .record_execute and mode != .record_execute_native) return;
    if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
    const m = retire_mark orelse return error.TestNothingRetired;
    try testing.expect(m.servers >= 2);
    try testing.expect(vm.trace.exit_side_records > m.records);
    try testing.expect(vm.trace.exit_side_binds > m.binds);
}

test "doc 89 §6.15 item 9: a surviving twin that does not fit is replaced by a recording at P" {
    try expectProgramTuned(retire_twin_src, "62537520000.5\n", .{ .committed_exits = true, .setup = installRetire, .inspect = expectTwinReplacedByRecording });
}

/// Sibling roots at one header: pass 1 records the int root and its
/// branch exit's continuation; pass 2's float `s` records a float root and
/// a float continuation that links back to the header, which only the
/// float root's contract fits (`linkableInnerRoot`). The int root guards
/// `s` only past its branch, so on tier 1a an untyped `.link` pick ran the
/// float state through its prefix and out its branch exit into the int
/// continuation: misfits until the int root's exit gave up, and pass 3 (int
/// again) lost it. The `.link` resolves to the root the state fits
/// (`findFittingLoopTrace`), so no exit gives up on either tier.
const sibling_twin_src =
    \\local total = 0
    \\for j = 1, 3 do
    \\  local s, c = 0, 0
    \\  if j == 2 then s = 0.5 end
    \\  for i = 1, 10000 do
    \\    c = c + i
    \\    if i % 4 == 0 then
    \\      c = 0
    \\      s = s + 1
    \\    else
    \\      s = s + c
    \\    end
    \\  end
    \\  total = total + s
    \\end
    \\print(total)
;

fn expectSiblingLinkFits(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute and mode != .record_execute_native) return;
    if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    try testing.expectEqual(@as(u64, 0), ts.exit_side_giveups);
    try testing.expect(ts.exit_side_binds >= 2);
    // Two roots at the header, and a continuation `.link`ed back to it.
    var roots: usize = 0;
    var links: usize = 0;
    var header: ?u32 = null;
    for (ts.registry.cache.items) |t| {
        const term = t.code.instrs[t.code.instrs.len - 1];
        if (term.op == .loop) {
            if (header) |h| try testing.expectEqual(h, t.code.anchor.pc) else header = t.code.anchor.pc;
            roots += 1;
        }
    }
    for (ts.registry.cache.items) |t| {
        const term = t.code.instrs[t.code.instrs.len - 1];
        if (term.op == .link and term.aux == header.?) links += 1;
    }
    try testing.expectEqual(@as(usize, 2), roots);
    try testing.expect(links >= 2);
    try expectLinkArmsStable(vm, mode);
}

/// Doc 89 §6.15 item 8 (round 14): every armed `.link_terminal` slot of a
/// `.link` trace names the ARM pick, `linkArmRoot` (the root its close
/// validated, while it lives), whichever funnel armed it and whatever
/// state ran last (doc 17 §B4.7 D1′).
fn expectLinkArmsStable(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    var checked: usize = 0;
    for (ts.registry.native_physical.armedLinks()) |l| {
        if (l.kind != .link_terminal) continue;
        const parent = l.parent;
        const term = parent.code.instrs[parent.code.instrs.len - 1];
        if (term.op != .link or l.slot_index != parent.code.instrs.len - 1) continue;
        const proto = if (parent.code.glue) |g| g.target_proto else parent.code.anchor.proto;
        const want = ts.linkArmRoot(parent, proto, @intCast(term.aux)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(want.id, l.child.id);
        checked += 1;
    }
    try testing.expect(checked > 0);
}

test "doc 89 §6.15 item 8: a .link at a header with sibling roots enters the root its state fits" {
    try expectProgramTuned(sibling_twin_src, "224992500.5\n", .{ .committed_exits = true, .inspect = expectSiblingLinkFits });
}

/// A continuation that never reads `s` passes it through, so the one
/// recorded in the int phase also serves the float phase, and its arm
/// stays the int root it was validated against. Every float pass then
/// enters that root's prologue and refuses (1,021 native entries): the
/// pass-through seam doc 89 §6.15's "The link carries its root's
/// contract" removes. Pinned here: the output and the stable arms. It
/// does not reach the native burst's call-A arm with RUN ≠ ARM (the
/// refusal recovers through the replay path), so it does not
/// discriminate that funnel.
const pass_through_src =
    \\local total = 0
    \\for phase = 1, 3 do
    \\  local s = 0
    \\  if phase == 2 then
    \\    s = 0.5
    \\  end
    \\  local cnt = 0
    \\  for j = 1, 1000 do
    \\    for i = 1, 50 do
    \\      s = s + i
    \\    end
    \\    cnt = cnt + 1
    \\  end
    \\  total = total + s + cnt
    \\end
    \\print(total)
;

test "doc 89 §6.15 item 8 (round 14): a pass-through .link stays armed to the int root it validated" {
    try expectProgramTuned(pass_through_src, "3828000.5\n", .{ .committed_exits = false, .inspect = expectLinkArmsStable });
    try expectProgramTuned(pass_through_src, "3828000.5\n", .{ .committed_exits = true, .inspect = expectLinkArmsStable });
}

/// Doc 89 §6.15 "The link carries its root's contract" (part 1): the
/// continuation that passes `s` through now guards it at the close, so the
/// float phase records its own continuation, linked and armed to the float
/// root. Before the transfer one int-validated continuation served both
/// phases and every float pass refused the int root's prologue (1,021
/// native entries; 36 with the transfer).
fn expectPassThroughCarriesContract(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    var int_link = false;
    var float_link = false;
    for (ts.registry.cache.items) |t| {
        const term = t.code.instrs[t.code.instrs.len - 1];
        if (term.op != .link) continue;
        const root_id = t.code.link_root orelse continue;
        var root: ?*const trace_mod.Trace = null;
        for (ts.registry.cache.items) |r| {
            if (r.id == root_id) root = r;
        }
        const r = root orelse continue;
        // Links validated against each sibling root exist.
        for (r.code.entry_guards) |rg| switch (rg.ty) {
            .int => int_link = true,
            .float => float_link = true,
            else => {},
        };
    }
    try testing.expect(int_link and float_link);
    try expectLinkArmsStable(vm, mode);
    try testing.expect(ts.native_entries < 100);
}

test "doc 89 §6.15 round 14: a pass-through .link carries its root's contract" {
    // Committed exits only: with them off the loop-done continuation is
    // armed by `maybeArmContinuation`, which records nothing at a pc that
    // already has a trace, so the float twin never records (the amendment's
    // part 6 adds that leg).
    try expectProgramTuned(pass_through_src, "3828000.5\n", .{ .committed_exits = true, .inspect = expectPassThroughCarriesContract });
}

test "doc 89 §6.15 item 8 (round 14): entry-replay sibling roots keep each .link armed to its validated root" {
    // Committed exits off: the roots are entry-replay, so the native burst
    // runs them at the hop top and its scalar call-A path arms too.
    try expectProgramTuned(sibling_twin_src, "224992500.5\n", .{ .committed_exits = false, .inspect = expectLinkArmsStable });
}

/// Doc 89 §6.15 item 8 (round 14, Codex's repro): one helper loop called
/// through `.glue` in int, float, then int phases. Each phase's glue close
/// validates the sibling root its state fits and records it
/// (`TraceCode.link_root`), and the glue's terminal arms to that root
/// (`armGlueTerminalLink`). An untyped arm (the most-hit root) sent the
/// float phase's glue into the int root, whose prologue refused every call:
/// 1,025 native entries against 40.
fn expectGlueArmsRecordedRoot(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    var glues: usize = 0;
    var int_armed = false;
    var float_armed = false;
    for (ts.registry.cache.items) |g| {
        if (!g.code.isGlue()) continue;
        glues += 1;
        const want = g.code.link_root orelse return error.TestUnexpectedResult;
        const slot: u32 = @intCast(g.code.instrs.len - 1);
        var armed: ?*const trace_mod.Trace = null;
        for (ts.registry.native_physical.armedLinks()) |l| {
            if (l.parent == g and l.slot_index == slot and l.kind == .link_terminal) armed = l.child;
        }
        const child = armed orelse return error.TestUnexpectedResult;
        try testing.expectEqual(want, child.id);
        for (child.code.entry_guards) |eg| switch (eg.ty) {
            .int => int_armed = true,
            .float => float_armed = true,
            else => {},
        };
    }
    try testing.expect(glues >= 2);
    try testing.expect(int_armed and float_armed);
    // A refusing arm costs a native entry per call (1,000 per phase); the
    // fitting arms run each phase from one entry.
    try testing.expect(ts.native_entries < 200);
}

test "doc 89 §6.15 item 8: a glue arms the sibling root its close validated" {
    try expectProgramTuned(
        \\local function f(x)
        \\  local s = x
        \\  for i = 1, 64 do
        \\    s = s + x
        \\  end
        \\  return 1
        \\end
        \\local t = 0
        \\for i = 1, 1000 do
        \\  t = t + f(i)
        \\end
        \\for i = 1, 1000 do
        \\  t = t + f(i + 0.5)
        \\end
        \\for i = 1, 1000 do
        \\  t = t + f(i)
        \\end
        \\print(t)
    , "3000\n", .{ .committed_exits = true, .inspect = expectGlueArmsRecordedRoot });
}

/// Doc 89 §6.15 item 8: a committed continuation that runs part of the
/// iteration and leaves through its own later exit served the exit it was
/// chained from (`committed_progress`). Pass 2's float root chains its
/// branch exit into the int continuation at `P`, whose entry contract
/// types `s` as an int. Both tiers check that contract before the body
/// (native in the prologue, tier 1a since §6.15 link contract part 2), so
/// the chain refuses before any progress and a float twin records at `P`
/// and binds, as LuaJIT records a side trace for a type its target does
/// not take. The twin links back into the float root (b38a933: before, it
/// saw only the most-hit int root, unrolled to `loop_unroll` and its exit
/// gave up). Before part 2, tier 1a ran the int continuation's committed
/// int prefix, left at its `s` guard, and bound the int continuation to
/// the float root's exit through that progress.
fn expectRefusalBindsTwin(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute and mode != .record_execute_native) return;
    if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
    const native = mode == .record_execute_native;
    const ts = &vm.trace;
    try testing.expectEqual(@as(u64, 0), ts.exit_side_giveups);
    // An entry refusal is no progress, so a `P` holds the int server and
    // the float twin.
    try testing.expectEqual(@as(u64, 0), ts.exit_side_chain_binds);
    var roots: usize = 0;
    var bound: usize = 0;
    var twinned: usize = 0;
    for (ts.registry.cache.items) |t| {
        if (t.code.instrs[t.code.instrs.len - 1].op != .loop) continue;
        roots += 1;
        for (t.exit_side, 0..) |st, e| {
            if (st != .attached) continue;
            const p = t.code.exitResumePc(e) orelse continue;
            var at_p: usize = 0;
            for (ts.registry.cache.items) |s| {
                if (s.code.anchor.proto == t.code.anchor.proto and s.code.anchor.pc == p) at_p += 1;
            }
            try testing.expect(at_p == 1 or at_p == 2);
            if (at_p == 2) twinned += 1;
            // A server at `P` takes the root's types: every slot both
            // contracts guard agrees.
            var fits = false;
            for (ts.registry.cache.items) |s| {
                if (s.code.anchor.proto != t.code.anchor.proto or s.code.anchor.pc != p) continue;
                var agrees = true;
                for (s.code.entry_guards) |cg| for (t.code.entry_guards) |pg| {
                    if (cg.slot == pg.slot and cg.ty != pg.ty) agrees = false;
                };
                if (agrees) fits = true;
            }
            try testing.expect(fits);
            if (native) {
                // The exit's armed server takes the root's types: every
                // slot both contracts guard agrees (`s` is the root's
                // int or float, `c` int in both), so the float root's
                // exit is served by its float twin, not the int server.
                var armed: ?*const trace_mod.Trace = null;
                for (ts.registry.native_physical.armedLinks()) |l| {
                    if (l.parent == t and l.slot_index == e) armed = l.child;
                }
                const child = armed orelse return error.TestUnexpectedResult;
                for (child.code.entry_guards) |cg| for (t.code.entry_guards) |pg| {
                    if (cg.slot == pg.slot) try testing.expectEqual(pg.ty, cg.ty);
                };
            }
            bound += 1;
        }
    }
    try testing.expect(roots >= 2); // the int root and the float root
    try testing.expect(bound >= 2); // both roots' branch exits
    try testing.expect(twinned >= 2); // the float root's exits each bound a twin
}

test "doc 89 §6.15 item 8: a continuation that refuses the exit's types before its body leaves the exit to a twin at P" {
    try expectProgramTuned(
        \\local total = 0
        \\for j = 1, 3 do
        \\  local s, c = 0, 0
        \\  if j == 2 then s = 0.5 end
        \\  for i = 1, 10000 do
        \\    c = c + i
        \\    if i > 5000 and i % 64 == 0 then
        \\      c = 0
        \\      s = s + 1
        \\    else
        \\      s = s + c
        \\    end
        \\  end
        \\  total = total + s
        \\end
        \\print(total)
    , "68124903162.5\n", .{ .committed_exits = true, .inspect = expectRefusalBindsTwin });
}

/// `replay_src`'s seed-dependent branch in `retireCycleSrc`'s three passes,
/// with every server of the bound exit retired after the first.
const retire_replay_src =
    \\math.randomseed()
    \\local k = math.random(3, 5)
    \\local s, c = 0, 0
    \\for j = 1, 3 do
    \\  for i = 1, 1000 do
    \\    c = c + i
    \\    if i % k == 0 then
    \\      c = 0
    \\      s = s + 1
    \\    else
    \\      s = s + c
    \\    end
    \\  end
    \\  if j == 1 then retire(1) end
    \\end
    \\print(k, s, c)
;

test "doc 89 §6.15 item 9 parity: an effect-log replay of a run that retires and revives tiers identically" {
    // Deterministic replay (doc 02): the retirement, the revival it causes
    // and the re-bind after it are all functions of the effect log.
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |native| {
        if (native and !nativegen.is_x64_linux) continue;
        for ([_]bool{ false, true }) |stress| {
            defer retire_mark = null;
            var seed: FixedSeed = .{ .value = 0x5eed_0089 };
            var rec = try tierRun(gpa, retire_replay_src, installRetire, .record, &.{}, &seed, native, stress);
            defer rec.deinit(gpa);
            var rep = try tierRun(gpa, retire_replay_src, installRetire, .replay, rec.log, null, native, stress);
            defer rep.deinit(gpa);

            try testing.expect(rec.log.len > 0);
            try testing.expect(rec.retire_revivals > 0);
            try testing.expect(rec.binds >= 2);
            if (native) try testing.expect(rec.native_hops > 0);
            try testing.expectEqualStrings(rec.output(), rep.output());
            try testing.expectEqual(rec.log.len, rep.log.len);
            try testing.expectEqual(rec.traces, rep.traces);
            try testing.expectEqual(rec.committed_exits, rep.committed_exits);
            try testing.expectEqual(rec.retired, rep.retired);
            try testing.expectEqual(rec.retire_revivals, rep.retire_revivals);
            try testing.expectEqual(rec.records, rep.records);
            try testing.expectEqual(rec.binds, rep.binds);
            try testing.expectEqual(rec.hops, rep.hops);
            try testing.expectEqual(rec.native_hops, rep.native_hops);
            try testing.expectEqual(rec.silent_hops, rep.silent_hops);
        }
    }
}

/// `maxside = 1`: the bound exit's parent is at the cap when its
/// continuation retires.
fn installRetireAtMaxside(vm: *Vm) anyerror!void {
    vm.trace.config.maxside = 1;
    try installRetire(vm);
}

/// The revived exit of a parent at `maxside` stays `.none`: nothing binds
/// or arms it again, and its lifetime child count is what it was.
fn expectStaysNoneAtMaxside(vm: *Vm, mode: TraceMode) !void {
    defer retire_mark = null;
    if (mode != .record_execute and mode != .record_execute_native) return;
    if (mode == .record_execute_native and !nativegen.is_x64_linux) return;
    const m = retire_mark orelse return error.TestNothingRetired;
    try testing.expectEqual(vm.trace.config.maxside, m.side_children);
    const parent = for (vm.trace.registry.cache.items) |t| {
        if (t.id == m.parent_id) break t;
    } else return error.TestParentGone;
    if (parent.exitSideAt(m.exit) != .none) return error.TestNotNone;
    try testing.expectEqual(m.side_children, parent.side_children);
    try testing.expect(armedExitSideChild(&vm.trace, m.parent_id, m.exit) == null);
}

test "doc 89 §6.15 item 9: at maxside the revived exit stays none and binds nothing" {
    try expectProgramTuned(retireCycleSrc("1"), "2249250\t0\n", .{ .committed_exits = true, .setup = installRetireAtMaxside, .inspect = expectStaysNoneAtMaxside });
}

/// Doc 89 §6.15 failure path, the seed decline: on a real armed exit-side
/// link out of a committed parent's own-record exit, a ledger whose
/// adapter row is followed by the child's seed decline (hash or capacity)
/// resumes at `P` with the parent's laps, charges nothing to the child
/// and leaves the arm in place (a decline is an entry condition, never a
/// refusal of the exit's state). The rows are hand-made, as doc 56's
/// replay grammar tests do, to pin the exact accounting of both decline
/// kinds; `expectOwnRecordSeedDeclined` runs the hash decline natively.
fn expectOwnRecordSeedDeclineReplay(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    const l = ownRecordExitSideArm(vm) orelse return error.TestNoOwnRecordExitSideArm;
    const parent = l.parent;
    const child = l.child;
    const ei = l.slot_index;
    const p = parent.code.exitResumePc(ei).?;
    try testing.expectEqual(p, child.code.anchor.pc);
    const Entry = trace_exec.LedgerEntry;
    for ([_]trace_exec.LedgerKind{ .seed_hash_decline, .seed_capacity_decline, .seed_mismatch_decline }) |kind| {
        const reason: trace_exec.ExitReason = switch (kind) {
            .seed_hash_decline => .seed_hash_decline,
            .seed_capacity_decline => .seed_capacity_decline,
            .seed_mismatch_decline => .seed_mismatch_decline,
            else => unreachable,
        };
        const rows = [_]Entry{
            .{ .cum = 3, .id = parent.id, .exit = ei, .reason = .exit_side, .kind = .exit_side, .outcome = .normal },
            .{ .cum = 3, .id = child.id, .exit = std.math.maxInt(u32), .reason = reason, .kind = kind, .outcome = .normal },
        };
        const hash0 = ts.seed_hash_declines;
        const cap0 = ts.seed_capacity_declines;
        const mis0 = ts.seed_mismatch_declines;
        const refusals0 = child.consec_refusals;
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        const r = switch (ts.replayLedger(&rows, parent, parent.code.anchor.pc, parent.code.anchor.proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
            .return_result => |x| x,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(p, r.resume_pc.?);
        try testing.expectEqual(@as(usize, 3), r.completed);
        try testing.expect(r.exitSide() == null);
        try testing.expectEqual(hash0 + @intFromBool(kind == .seed_hash_decline), ts.seed_hash_declines);
        try testing.expectEqual(cap0 + @intFromBool(kind == .seed_capacity_decline), ts.seed_capacity_declines);
        try testing.expectEqual(mis0 + @intFromBool(kind == .seed_mismatch_decline), ts.seed_mismatch_declines);
        try testing.expectEqual(refusals0, child.consec_refusals);
        try testing.expect(ts.pending_exit_side_disarm == null);
        try testing.expect(ts.hasArmedExitSide(parent, ei, child));
    }
}

test "doc 89 §6.15 failure path: a bound continuation's seed decline after the adapter resumes at P" {
    try expectProgramTuned(own_record_cycle_src, "6749250\t0\n", .{ .committed_exits = true, .inspect = expectOwnRecordSeedDeclineReplay });
}

/// Native leg of the seed decline: the committed parent's own-record exit
/// is armed into a continuation that seeds a table read, the table's shape
/// then drifts, and the next jump's entry declines. The decline came
/// behind the exit-side row (Safe-build witness), nothing was disarmed or
/// given up, and the exit is still armed into that seeded child.
fn expectOwnRecordSeedDeclined(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    errdefer {
        std.debug.print("seed decline: hash={d} capacity={d} disarms={d} giveups={d} binds={d} arms={d} fused={d}\n", .{ ts.seed_hash_declines, ts.seed_capacity_declines, ts.exit_side_disarms, ts.exit_side_giveups, ts.exit_side_binds, ts.exit_side_arms, ts.exit_side_fused });
        for (ts.registry.cache.items) |t| std.debug.print("  trace {d} at pc {d}: {s}, inputs {d}, last op {s}, native {s}\n", .{ t.id, t.code.anchor.pc, @tagName(t.code.deopt_mode), t.code.inputs.len, @tagName(t.code.instrs[t.code.instrs.len - 1].op), @tagName(t.native) });
        for (ts.registry.native_physical.armedLinks()) |l| std.debug.print("  armed {s}: trace {d} exit {d} -> trace {d}\n", .{ @tagName(l.kind), l.parent.id, l.slot_index, l.child.id });
    }
    try testing.expect(ts.seed_hash_declines > 0);
    if (std.debug.runtime_safety) try testing.expect(ts.witness.exit_side_seed_declines > 0);
    try testing.expectEqual(@as(u64, 0), ts.exit_side_disarms);
    try testing.expectEqual(@as(u64, 0), ts.exit_side_giveups);
    const l = ownRecordExitSideArm(vm) orelse return error.TestNoOwnRecordExitSideArm;
    try testing.expect(l.child.code.inputs.len != 0);
}

test "doc 89 §6.15 failure path: a bound continuation's seed declines natively after the adapter, and the exit stays armed" {
    // The continuation at `P` reads `t.v` through a seeded shape; `t.w = 5`
    // on the second outer trip changes the shape under the armed exit.
    try expectProgramTuned(
        \\local t = { v = 3 }
        \\local s, c = 0, 0
        \\for j = 1, 3 do
        \\  if j == 2 then t.w = 5 end
        \\  for i = 1, 3000 do
        \\    c = c + i
        \\    if i % 4 == 1 then
        \\      c = 0
        \\      s = s + t.v
        \\    else
        \\      s = s + c
        \\    end
        \\  end
        \\end
        \\print(s, c)
    , "20265750\t8997\n", .{ .committed_exits = true, .inspect = expectOwnRecordSeedDeclined });
}

/// Doc 89 §6.15, the promotion test's `linked_completed` clause: on a real
/// armed exit-side link out of a committed parent's own-record exit, the
/// adapter row credits `linked_completed` with the parent's laps only, and
/// the interrupted iteration's `+1` arrives once, through the child's
/// closing `.link` (`linkClosesIteration`). The `+1` of the forward charge
/// stays in selection and region work. Hand-made rows, as in the seed
/// decline test: the child's `.link` is the last row (`safe_to_arm` off,
/// so the walk arms nothing) and hands the inner loop back to the caller.
fn expectOwnRecordLinkedCompleted(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    const l = ownRecordExitSideArm(vm) orelse return error.TestNoOwnRecordExitSideArm;
    const parent = l.parent;
    const child = l.child;
    const ei = l.slot_index;
    try testing.expectEqual(parent.code.exitResumePc(ei).?, child.code.anchor.pc);
    const last: u32 = @intCast(child.code.instrs.len - 1);
    try testing.expect(child.code.instrs[last].op == .link);
    try testing.expect(child.code.linkClosesIteration());
    const Entry = trace_exec.LedgerEntry;
    for ([_]u32{ 0, 3 }) |laps| {
        const rows = [_]Entry{
            .{ .cum = laps, .id = parent.id, .exit = ei, .reason = .exit_side, .kind = .exit_side, .outcome = .normal },
            .{ .cum = laps, .id = child.id, .exit = last, .reason = .normal, .kind = .link_terminal, .outcome = .normal },
        };
        const hops0 = ts.exit_side_hops;
        const links0 = ts.native_link_exits;
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        switch (ts.replayLedger(&rows, parent, parent.code.anchor.pc, parent.code.anchor.proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
            .run_inner_from => |owner| try testing.expect(owner == child),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(usize, laps) + 1, lc);
        try testing.expectEqual(@as(u32, @intCast(child.code.instrs[last].aux)), rpc);
        try testing.expectEqual(hops0 + 1, ts.exit_side_hops);
        try testing.expectEqual(links0 + 1, ts.native_link_exits);
    }
}

test "doc 89 §6.15: an own-record exit-side hop credits linked_completed once, through the child's .link" {
    try expectProgramTuned(own_record_cycle_src, "6749250\t0\n", .{ .committed_exits = true, .inspect = expectOwnRecordLinkedCompleted });
}

/// Doc 89 §6.15 failure path, a silent prefix ending in the exit: with a
/// small odd silent budget the two-edge cycle's bursts stop right after
/// the own-record exit's adapter, with the child's jump suppressed (an
/// even budget stops them on the child's `.link` instead). Tier 0 resumes
/// at `P` from the slab the adapter left; the output on every leg,
/// gc-stress included, says it is coherent there.
fn silentBudget(comptime n: usize) fn (*Vm) anyerror!void {
    return struct {
        fn setup(vm: *Vm) anyerror!void {
            vm.trace.config.silent_budget = n;
        }
    }.setup;
}

fn expectSilentPrefixEndsInExit(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    _ = ownRecordExitSideArm(vm) orelse return error.TestNoOwnRecordExitSideArm;
    try testing.expect(vm.trace.silent_budget_exhaustions > 0);
    try testing.expect(vm.trace.silent_exit_side_ends > 0);
}

test "doc 89 §6.15 failure path: a silent prefix ending in an own-record exit resumes at P" {
    try expectProgramTuned(own_record_cycle_src, "6749250\t0\n", .{ .committed_exits = true, .setup = silentBudget(5), .inspect = expectSilentPrefixEndsInExit });
}

/// The armed exit-side link whose child starts in inlined frames, or null.
fn framedExitSideArm(vm: *Vm) ?trace_mod.NativeLink {
    for (vm.trace.registry.native_physical.armedLinks()) |l| {
        if (l.kind == .exit_side and !l.child.code.entry_frames.isEmpty()) return l;
    }
    return null;
}

const framed_cycle_src =
    \\local t = { 1, 2, 3, 4 }
    \\local function f(i) if t[i % 4 + 1] > 2 then return i + 1 end return i - 1 end
    \\local s = 0
    \\for i = 1, 3000 do s = s + f(i) end
    \\print(s)
;

fn expectSilentPrefixEndsInFramedExit(vm: *Vm, mode: TraceMode) !void {
    try expectCommittedFired(vm, mode);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    _ = framedExitSideArm(vm) orelse return error.TestNoFramedArm;
    try testing.expect(vm.trace.silent_budget_exhaustions > 0);
    try testing.expect(vm.trace.silent_exit_side_ends > 0);
}

test "doc 89 §6.19 E7: a silent prefix ending in a framed exit resumes in the callee" {
    try expectProgramTuned(framed_cycle_src, "4501500\n", .{ .committed_exits = true, .setup = silentBudget(5), .inspect = expectSilentPrefixEndsInFramedExit });
}

/// The replay's half of a framed child's entry decline: the run ends at the
/// framed anchor, for which the dispatcher pushes the frames, and the arm
/// stays. The rows are hand-made, as in `expectOwnRecordSeedDeclineReplay`.
fn expectFramedSeedDeclineReplay(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    const l = framedExitSideArm(vm) orelse return error.TestNoFramedArm;
    const p = l.parent.code.exitServePc(l.slot_index).?;
    try testing.expectEqual(p, l.child.code.anchor.pc);
    const Entry = trace_exec.LedgerEntry;
    for ([_]trace_exec.LedgerKind{ .seed_hash_decline, .seed_capacity_decline, .seed_mismatch_decline }) |kind| {
        const reason: trace_exec.ExitReason = switch (kind) {
            .seed_hash_decline => .seed_hash_decline,
            .seed_capacity_decline => .seed_capacity_decline,
            .seed_mismatch_decline => .seed_mismatch_decline,
            else => unreachable,
        };
        const rows = [_]Entry{
            .{ .cum = 3, .id = l.parent.id, .exit = l.slot_index, .reason = .exit_side, .kind = .exit_side, .outcome = .normal },
            .{ .cum = 3, .id = l.child.id, .exit = std.math.maxInt(u32), .reason = reason, .kind = kind, .outcome = .normal },
        };
        const cap0 = ts.seed_capacity_declines;
        const mis0 = ts.seed_mismatch_declines;
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        const r = switch (ts.replayLedger(&rows, l.parent, l.parent.code.anchor.pc, l.parent.code.anchor.proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
            .return_result => |x| x,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(p, r.resume_pc.?);
        try testing.expectEqual(@as(usize, 3), r.completed);
        try testing.expectEqual(cap0 + @intFromBool(kind == .seed_capacity_decline), ts.seed_capacity_declines);
        try testing.expectEqual(mis0 + @intFromBool(kind == .seed_mismatch_decline), ts.seed_mismatch_declines);
        try testing.expect(ts.pending_exit_side_disarm == null);
        try testing.expect(ts.hasArmedExitSide(l.parent, l.slot_index, l.child));
    }
}

test "doc 89 §6.19 E7: a framed child's seed decline ends the run at the framed anchor and keeps the arm" {
    try expectProgramTuned(framed_cycle_src, "4501500\n", .{ .committed_exits = true, .inspect = expectFramedSeedDeclineReplay });
}

fn expectFramedSeedDeclined(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    errdefer std.debug.print("framed seed decline: hash={d} disarms={d} giveups={d} binds={d} refusals={d}\n", .{ ts.seed_hash_declines, ts.exit_side_disarms, ts.exit_side_giveups, ts.exit_side_binds, ts.framed_refusals });
    try testing.expect(ts.seed_hash_declines > 0);
    if (std.debug.runtime_safety) try testing.expect(ts.witness.exit_side_seed_declines > 0);
    const l = framedExitSideArm(vm) orelse return error.TestNoFramedArm;
    try testing.expect(l.child.code.inputs.len != 0);
}

test "doc 89 §6.19 E7: a framed child whose seeded table changed shape declines natively, and tier 0 goes on in the callee" {
    // Only the child reads `o.v`; `o.w = 5` changes the shape under the arm.
    try expectProgramTuned(
        \\local t = { 1, 2, 3, 4 }
        \\local o = { v = 3 }
        \\local function f(i) if t[i % 4 + 1] < 4 then return i end return o.v end
        \\local s = 0
        \\for j = 1, 3 do
        \\  if j == 2 then o.w = 5 end
        \\  for i = 1, 1000 do s = s + f(i) end
        \\end
        \\print(s)
    , "1128000\n", .{ .committed_exits = true, .inspect = expectFramedSeedDeclined });
}

// ---- Doc 89 §6.16: one-shot traces commit with every exit merged ----

const trace_code_mod = @import("trace_code.zig");

/// A trace that runs once per entry and ends at a `.terminal`: a head, a
/// continuation, or (§6.16 item 5) a stitched loop root.
fn isOneShot(c: *const TraceCode) bool {
    std.debug.assert(c.endsInTerminal() or trace_code_mod.anchorKind(c.anchor.pc) == .loop);
    return c.endsInTerminal();
}

/// §6.16 R1/R2 on a finished run: with the switch on every ordinary
/// one-shot trace committed and names no record (each exit replays the
/// entry); with it off none did. Returns how many one-shot traces there are.
fn expectOneShotMerged(vm: *Vm) !usize {
    var n: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        const c = &t.code;
        if (!isOneShot(c) or c.inline_effects) continue;
        n += 1;
        const want: DeoptMode = if (vm.trace.config.committed_exits) .committed else .entry_replay;
        try testing.expectEqual(want, c.deopt_mode);
        try testing.expectEqual(@as(?exit_attach.CommitRefusal, null), c.commit_refusal);
        for (c.instrs, 0..) |ins, i| {
            try testing.expectEqual(@as(trace_ir.SnapIdx, 0), ins.snap);
            if (trace_ir.isExitSiteOp(ins.op)) try testing.expect(c.exitReplaysEntry(i));
        }
    }
    return n;
}

/// What a program's one-shot machine did (doc 44 heads and continuations
/// of a loop-free program, or stitched loop roots), for the on-against-off
/// comparison: §6.16 changes none of it.
const OneShotRun = struct {
    traces: usize = 0,
    one_shot: usize = 0,
    snapshots: usize = 0,
    snapshot_slots: usize = 0,
    entries: u64 = 0,
    native_entries: u64 = 0,
    pushes: u64 = 0,
    pops: u64 = 0,
    ret_cont_arms: u64 = 0,
    ret_cont_hits: u64 = 0,
    call_head_arms: u64 = 0,
    call_head_hits: u64 = 0,
    sibling_hits: u64 = 0,
    handoff_arms: usize = 0,
    armed: usize = 0,
    stitched_roots: usize = 0,
    exit_wants: u64 = 0,
    exit_records: u64 = 0,
    exit_binds: u64 = 0,
    exit_giveups: u64 = 0,
    exit_hops: u64 = 0,
};

var one_shot_run: OneShotRun = .{};

fn captureOneShotRun(vm: *Vm, mode: TraceMode) !void {
    _ = mode;
    const ts = &vm.trace;
    var r: OneShotRun = .{
        .traces = ts.registry.cache.items.len,
        .one_shot = try expectOneShotMerged(vm),
        .entries = ts.entries,
        .native_entries = ts.native_entries,
        .pushes = ts.self_call_pushes,
        .pops = ts.self_ret_pops,
        .ret_cont_arms = ts.ret_cont_link_arms,
        .ret_cont_hits = ts.ret_cont_link_hits,
        .call_head_arms = ts.call_head_link_arms,
        .call_head_hits = ts.call_head_link_hits,
        .sibling_hits = ts.sibling_link_hits,
        .armed = ts.registry.native_physical.armedLinks().len,
        .exit_wants = ts.exit_side_wants,
        .exit_records = ts.exit_side_records,
        .exit_binds = ts.exit_side_binds,
        .exit_giveups = ts.exit_side_giveups,
        .exit_hops = ts.exit_side_hops,
    };
    for (ts.registry.cache.items) |t| {
        r.snapshots += t.code.exit_snapshots.len;
        r.snapshot_slots += t.code.exit_snapshot_slots.len;
        // A loop-free program records nothing but one-shot traces, and
        // neither does a loop that only stitches around a host call.
        try testing.expect(isOneShot(&t.code));
        r.stitched_roots += @intFromBool(trace_code_mod.anchorKind(t.code.anchor.pc) == .loop);
    }
    for (ts.registry.native_physical.armedLinks()) |l| r.handoff_arms += @intFromBool(l.kind == .sibling_handoff);
    try testing.expectEqual(@as(u64, 0), ts.committed_exits);
    one_shot_run = r;
}

fn runOneShot(source: [:0]const u8, expected: []const u8, mode: TraceMode, on: bool) !OneShotRun {
    return runOneShotTuned(source, expected, mode, .{ .committed_exits = on, .inspect = captureOneShotRun });
}

fn runOneShotTuned(source: [:0]const u8, expected: []const u8, mode: TraceMode, opts: util.CapturedOpts) !OneShotRun {
    var buf: [256]u8 = undefined;
    var sink = @import("io.zig").Writer.fixed(&buf);
    one_shot_run = .{};
    try util.runCapturedTuned(testing.allocator, source, &sink, false, mode, opts);
    try testing.expectEqualStrings(expected, sink.buffered());
    return one_shot_run;
}

const ONE_SHOT_FIB =
    \\local function fib(n)
    \\  if n < 2 then return n end
    \\  return fib(n - 1) + fib(n - 2)
    \\end
    \\print(fib(22))
;

const ONE_SHOT_MUTUAL =
    \\local isodd
    \\local function iseven(n)
    \\  if n == 0 then return 1 end
    \\  return isodd(n - 1)
    \\end
    \\function isodd(n)
    \\  if n == 0 then return 0 end
    \\  return iseven(n - 1)
    \\end
    \\local function drive(k, acc)
    \\  if k == 0 then return acc end
    \\  return drive(k - 1, acc + iseven(k % 7) + isodd(k % 5))
    \\end
    \\print(drive(90, 0), drive(83, 0))
;

test "doc 89 §6.16: loop-free recursion runs the same one-shot machine with committed exits on and off" {
    // No behaviour changes (the revised budget): the traces, their records,
    // the dispatcher entries, the native descents and unwinds, the frame
    // links, the rowless sibling hops and the handoff arms are the same
    // numbers either way. Only the mode differs, and with it nothing an
    // exit reads.
    const programs = [_]struct { src: [:0]const u8, out: []const u8 }{
        .{ .src = ONE_SHOT_FIB, .out = "17711\n" },
        .{ .src = ONE_SHOT_MUTUAL, .out = "87\t81\n" },
    };
    for (programs) |p| {
        inline for (.{ TraceMode.record_execute, TraceMode.record_execute_native }) |mode| {
            const off = try runOneShot(p.src, p.out, mode, false);
            const on = try runOneShot(p.src, p.out, mode, true);
            try testing.expect(on.one_shot > 0);
            try testing.expectEqual(off, on);
        }
    }
    // Not vacuous: `fib` natively descends, unwinds, takes both frame links
    // and hands its base case off without a row.
    if (!nativegen.is_x64_linux) return;
    const fib = try runOneShot(ONE_SHOT_FIB, "17711\n", .record_execute_native, true);
    try testing.expect(fib.pushes > 1000 and fib.pops > 1000);
    try testing.expect(fib.ret_cont_hits > 1000 and fib.call_head_hits > 1000);
    try testing.expect(fib.sibling_hits > 1000);
    try testing.expect(fib.handoff_arms > 0);
}

// A numeric `for` around a host call the recorder cannot model: the loop
// root ends at the call (`call_interp`) and a continuation runs from after
// it to the back-edge (`backedge_interp`). The second has a branch that
// fires hot on both sides and table stores ahead of the call.
const STITCH_PLAIN =
    \\local iotype = io.type
    \\local function run(n)
    \\  local t = { 1, 2, 3, 4 }
    \\  local acc, x, y, z = 0, 0.5, 1.5, 2.5
    \\  for i = 1, n do
    \\    x = x * 0.5 + i * 0.25
    \\    y = y * 0.25 + x * 0.5 + i
    \\    z = z * 0.125 + y * 0.5 - x
    \\    x = x * 0.999 + t[1] + t[2] * 0.5
    \\    y = y * 0.998 + t[3] + t[4] * 0.25
    \\    local r = iotype(t)
    \\    acc = acc + (r == nil and #t or 0)
    \\    x = x + acc * 0.001
    \\    z = z - y * 0.0002 + x * 0.0003
    \\  end
    \\  return acc, x, y, z
    \\end
    \\print(run(600))
;

const STITCH_BRANCHY =
    \\local iotype = io.type
    \\local function run(n)
    \\  local t = { 1, 2, 3, 4 }
    \\  local acc, x, y, z, odd = 0, 0.5, 1.5, 2.5, 0
    \\  for i = 1, n do
    \\    x = x * 0.5 + i * 0.25
    \\    y = y * 0.25 + x * 0.5 + i
    \\    if i % 3 == 0 then odd = odd + 1 else z = z + 1 end
    \\    t[1] = t[1] + 1
    \\    x = x * 0.999 + t[1] + t[2] * 0.5
    \\    if i % 7 == 0 then t[2] = t[2] + 2 end
    \\    local r = iotype(t)
    \\    acc = acc + (r == nil and #t or 0)
    \\    x = x + acc * 0.001
    \\    z = z - y * 0.0002 + x * 0.0003
    \\  end
    \\  return acc, odd, t[1], t[2], x, y, z
    \\end
    \\print(run(900))
;

test "doc 89 §6.16 item 5: a stitched loop root commits with every exit merged, and runs the same machine on and off" {
    const programs = [_]struct { src: [:0]const u8, out: []const u8 }{
        .{ .src = STITCH_PLAIN, .out = "2400\t307.6858281578561\t1004.4980868110698\t225.72154772609053\n" },
        .{ .src = STITCH_BRANCHY, .out = "3600\t300\t901\t258\t2511.610425389444\t2185.5115460216207\t745.1811026967046\n" },
    };
    for (programs) |p| {
        inline for (.{ TraceMode.record_execute, TraceMode.record_execute_native }) |mode| {
            const off = try runOneShotTuned(p.src, p.out, mode, .{ .committed_exits = false, .hotloop = 4, .hotguard = 2, .minstitch = 0, .inspect = captureOneShotRun });
            const on = try runOneShotTuned(p.src, p.out, mode, .{ .committed_exits = true, .hotloop = 4, .hotguard = 2, .minstitch = 0, .inspect = captureOneShotRun });
            // `captureOneShotRun` checked each one committed (on) or not
            // (off) with no exit naming a record.
            try testing.expect(on.stitched_roots > 0);
            // Without a native backend no trace has a page, and under
            // native a root without one is not entered.
            if (mode != .record_execute_native or nativegen.is_x64_linux) {
                try testing.expect(on.entries > 100);
                if (p.src.ptr == STITCH_BRANCHY.ptr) try testing.expect(on.exit_wants > 0);
            }
            try testing.expectEqual(off, on);
        }
    }
}

test "doc 44: tier 1a does not chain into a stitched sibling root, which would run its iteration twice" {
    // `s` turns float at i = 450, so the first root's entry guard fails
    // from there on and a second root is recorded at the same anchor. The
    // tier 1a sibling walk used to run that second root from the first
    // one's exit: it ran the iteration's stores and stopped at its
    // terminal with no iteration completed, the walk took that for
    // "nothing ran", and tier 0 ran the iteration again (`t.n` 8717 for
    // 7500, with committed exits on or off).
    for ([_]bool{ true, false }) |committed| {
        try expectProgramTuned(
            \\local iotype = io.type
            \\local t = { n = 0 }
            \\local a = { 1, 2, 3, 4 }
            \\local function run(n)
            \\  local k, x, y, s = 0, 0.5, 1.5, 0
            \\  for i = 1, n do
            \\    x = x * 0.5 + i * 0.25
            \\    y = y * 0.25 + x * 0.5 + i
            \\    x = x + y * 0.002
            \\    y = y - x * 0.003
            \\    x = x * 0.999 + y * 0.5
            \\    y = y * 0.998 + x * 0.25
            \\    x = x - y * 0.01
            \\    y = y - x * 0.01
            \\    if i == 450 then s = s + 0.5 end
            \\    s = s + 1
            \\    t.n = t.n + 1
            \\    a[3] = a[3] + 1
            \\    local r = iotype(i)
            \\    if r == nil then k = k + 1 end
            \\  end
            \\  return k, s
            \\end
            \\for rep = 1, 3 do run(500) end
            \\print(run(6000))
            \\print(t.n, a[3])
        , "6000\t6000.5\n7500\t7503\n", .{ .committed_exits = committed, .hotloop = (trace_mod.TraceConfig{}).hotloop });
    }
}

/// Under `--jit-native` a committed trace whose page does not compile is
/// skipped by the anchor walk and its anchor gated, as an entry-replay one
/// is (while Phase 1 had no native restore a committed trace entered on
/// tier 1a there, at several times tier 0's instructions). The fixture's root
/// stitches at the host call and its page bails in `proveKinds` (TODO.md,
/// "native bails that keep a committed trace off its anchor"); if that is
/// fixed, another unsupported shape is needed here.
fn expectUnsupportedCommittedSkipped(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    const ts = &vm.trace;
    var unsupported: usize = 0;
    for (ts.registry.cache.items) |t| {
        if (t.native != .unsupported) continue;
        try testing.expectEqual(DeoptMode.committed, t.code.deopt_mode);
        unsupported += 1;
    }
    if (unsupported == 0) return error.TestFixtureCompilesNatively;
    try testing.expectEqual(ts.registry.cache.items.len, unsupported);
    try testing.expectEqual(@as(u64, 0), ts.entries);
    try testing.expect(ts.dispatch_gates.get(.native_unsupported) > 0);
}

test "doc 89: a committed trace whose native page does not compile is skipped under native, not run on tier 1a" {
    // The second warm-up commits the root on its last lap, so the next
    // call meets the root's entry patch before any back-edge walk: a
    // stitched root is patched at commit, and the patch must not be the
    // door the walk closed (`installPending`).
    inline for (.{ "for rep = 1, 30 do run(200) end", "run(56)", "run(57)", "run(58)" }) |warm| {
        try expectProgramTuned(unsupported_root_head ++ warm ++ "\nprint(run(4000))", "4000\t2072.8517958461875\t6725.228656433289\t2\n", .{ .committed_exits = true, .hotloop = (trace_mod.TraceConfig{}).hotloop, .inspect = expectUnsupportedCommittedSkipped });
    }
}

const unsupported_root_head =
    \\local iotype = io.type
    \\local function run(n)
    \\  local s, k, x, y, z = "", 0, 0.5, 1.5, 2
    \\  for i = 1, n do
    \\    x = x * 0.5 + i * 0.25
    \\    y = y * 0.25 + x * 0.5 + i
    \\    z = (z * 3 + i) % 1000
    \\    x = x + z * 0.001 + y * 0.002
    \\    y = y - x * 0.003 + z * 0.004
    \\    x = x * 0.999 + z * 0.5
    \\    y = y * 0.998 + z * 0.25
    \\    x = x - y * 0.01
    \\    y = y - x * 0.01
    \\    local r = iotype(z > 500 and s or i)
    \\    if r == nil then k = k + 1 end
    \\    x = x + k * 0.001
    \\    y = y + x * 0.0001
    \\  end
    \\  return k, x, y, z
    \\end
    \\
;

/// Whether some one-shot trace has an `op` instruction before (`before`)
/// or only after every one of its exit sites.
fn oneShotHas(vm: *Vm, op: trace_ir.IrOp, before: bool) bool {
    for (vm.trace.registry.cache.items) |t| {
        const c = &t.code;
        if (!isOneShot(c)) continue;
        var last_exit: usize = 0;
        for (c.instrs, 0..) |ins, i| {
            if (trace_ir.isExitSiteOp(ins.op)) last_exit = i;
        }
        for (c.instrs, 0..) |ins, i| {
            if (ins.op == op and (i < last_exit) == before) return true;
        }
    }
    return false;
}

test "doc 89 §6.16: a head with an inline append before a branch exit appends once and arms no handoff there" {
    // `push`'s append runs before its `flag` guard. The guard's exit replays
    // the call from pc 0 and the replay overwrites the appended slot in
    // bounds, so the value lands once; `exitIsPreEffect` keeps that exit off
    // the sibling handoff, committed or not.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode == .off or mode == .record_only) return;
            try testing.expect(try expectOneShotMerged(vm) > 0);
            try testing.expect(oneShotHas(vm, .astore_append, true));
            for (vm.trace.registry.native_physical.armedLinks()) |l| {
                if (l.kind != .sibling_handoff) continue;
                for (l.parent.code.instrs[0..l.slot_index]) |ins| try testing.expect(ins.op != .astore_append);
            }
        }
    };
    const src =
        \\local function push(t, k, flag)
        \\  t[k] = k * 2
        \\  if flag then return 1 end
        \\  return 2
        \\end
        \\local function drive(t, i, n, s)
        \\  if i > n then return s end
        \\  return drive(t, i + 1, n, s + push(t, i, i % 3 == 0))
        \\end
        \\local t = {}
        \\local s = drive(t, 1, 150, 0) + drive(t, 151, 300, 0)
        \\print(#t, s, t[1], t[150], t[300])
    ;
    inline for (.{ true, false }) |on| {
        try expectProgramTuned(src, "300\t500\t2\t300\t600\n", .{ .committed_exits = on, .inspect = Inspect.run });
    }
}

test "doc 89 §6.16: a head with an inline pure-write store before a branch exit stores the same value on replay" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode == .off or mode == .record_only) return;
            try testing.expect(try expectOneShotMerged(vm) > 0);
            try testing.expect(oneShotHas(vm, .hstore, true));
        }
    };
    const src =
        \\local function put(t, v, flag)
        \\  t.x = v
        \\  if flag then return 1 end
        \\  return 2
        \\end
        \\local function drive(t, n, s)
        \\  if n == 0 then return s end
        \\  return drive(t, n - 1, s + put(t, n, n % 3 == 0))
        \\end
        \\local t = { x = 0 }
        \\local s = drive(t, 150, 0) + drive(t, 150, 0)
        \\print(t.x, s)
    ;
    inline for (.{ true, false }) |on| {
        try expectProgramTuned(src, "1\t500\n", .{ .committed_exits = on, .inspect = Inspect.run });
    }
}

test "doc 89 §6.16: a head whose branch exit follows a read-modify-write applies the sunk store once" {
    // `t.x = t.x + 1` reads first, so its store is sunk below every guard:
    // the `flag` exit leaves it unapplied and the replay applies it once.
    // Applied at the exit too, the count would run past 300.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode == .off or mode == .record_only) return;
            try testing.expect(try expectOneShotMerged(vm) > 0);
            try testing.expect(oneShotHas(vm, .hstore, false));
            try testing.expect(!oneShotHas(vm, .hstore, true));
        }
    };
    const src =
        \\local function bump(t, flag)
        \\  t.x = t.x + 1
        \\  if flag then return 1 end
        \\  return 2
        \\end
        \\local function drive(t, n, s)
        \\  if n == 0 then return s end
        \\  return drive(t, n - 1, s + bump(t, n % 3 == 0))
        \\end
        \\local t = { x = 0 }
        \\local s = drive(t, 150, 0) + drive(t, 150, 0)
        \\print(t.x, s)
    ;
    inline for (.{ true, false }) |on| {
        try expectProgramTuned(src, "300\t500\n", .{ .committed_exits = on, .inspect = Inspect.run });
    }
}

test "doc 89 §6.16: a committed one-shot trace round-trips through the trace file" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode == .off or mode == .record_only) return;
            try testing.expect(try expectOneShotMerged(vm) > 0);
            const gpa = testing.allocator;
            const bytes = try vm.trace.encodeTraceFile(gpa);
            defer gpa.free(bytes);
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const file = try traceser.schema.TraceFile.decode(arena.allocator(), bytes);
            const cache = vm.trace.registry.cache.items;
            try testing.expectEqual(cache.len, file.traces.len);
            for (cache, file.traces) |t, d| {
                const c = &t.code;
                try testing.expectEqual(t.id, d.id);
                try testing.expectEqual(@backingInt(DeoptMode.committed), d.deopt_mode);
                for (c.instrs, d.instrs) |o, w| try testing.expectEqual(o.snap, w.snap);
                try testing.expectEqualSlices(trace_ir.SnapIdx, c.exit_snap_by_ord, d.exit_snap_by_ord);
                try testing.expectEqual(c.exit_snapshots.len, d.exit_snapshots.len);
                try testing.expectEqual(c.exit_snapshot_slots.len, d.exit_snapshot_slots.len);
            }
        }
    };
    try expectProgramTuned(ONE_SHOT_FIB, "17711\n", .{ .committed_exits = true, .inspect = Inspect.run });
}

/// How many one-shot traces a finished run refused with `one_shot_record`
/// (they keep entry replay), checking that nothing else refused one.
fn oneShotRecordRefusals(vm: *Vm) !usize {
    var n: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        const c = &t.code;
        if (!isOneShot(c)) continue;
        if (c.commit_refusal) |why| {
            try testing.expectEqual(exit_attach.CommitRefusal.one_shot_record, why);
            try testing.expectEqual(DeoptMode.entry_replay, c.deopt_mode);
            n += 1;
        } else {
            try testing.expectEqual(DeoptMode.committed, c.deopt_mode);
        }
        for (c.instrs) |ins| try testing.expectEqual(@as(trace_ir.SnapIdx, 0), ins.snap);
    }
    return n;
}

test "doc 89 §6.16 R3: a head whose sunk gmatch cursor store follows another store keeps entry replay" {
    // `sgm_setpos` is the one sunk store that can exit. After a sunk
    // read-modify-write, or after another iterator's cursor store, its exit
    // would replay what was already applied, so the trace is refused and
    // stays on entry replay; the program's result is the same on every leg.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode == .off or mode == .record_only) return;
            if (!vm.trace.config.committed_exits) return;
            try testing.expect(try oneShotRecordRefusals(vm) > 0);
            try testing.expect(oneShotHas(vm, .sgm_setpos, false));
        }
    };
    const rmw =
        \\local s1 = string.rep("ab ", 800)
        \\local it1, st1 = s1:gmatch("%a+")
        \\local t = { n = 0 }
        \\local function f(flag)
        \\  t.n = t.n + 1
        \\  local a = it1(st1)
        \\  if flag then return #a end
        \\  return #a + 1
        \\end
        \\local function drive(n, s)
        \\  if n == 0 then return s end
        \\  return drive(n - 1, s + f(n % 3 == 0))
        \\end
        \\print(drive(180, 0) + drive(170, 0), t.n, it1(st1))
    ;
    const two =
        \\local s1 = string.rep("ab ", 400)
        \\local s2 = string.rep("cd ", 400)
        \\local it1, st1 = s1:gmatch("%a+")
        \\local it2, st2 = s2:gmatch("%a+")
        \\local function f(flag)
        \\  local a = it1(st1)
        \\  local b = it2(st2)
        \\  if flag then return #a end
        \\  return #a + #b
        \\end
        \\local function drive(n, s)
        \\  if n == 0 then return s end
        \\  return drive(n - 1, s + f(n % 3 == 0))
        \\end
        \\print(drive(180, 0) + drive(170, 0), it1(st1), it2(st2))
    ;
    inline for (.{ true, false }) |on| {
        try expectProgramTuned(rmw, "934\t350\tab\n", .{ .committed_exits = on, .inspect = Inspect.run });
        try expectProgramTuned(two, "1168\tab\tcd\n", .{ .committed_exits = on, .inspect = Inspect.run });
    }
}

test "doc 89 §6.16: a head that allocates and inlines a callee commits with its budget and inlined exits merged" {
    // A real `guard_gc` (the concatenation's budget exit) and exits recorded
    // inside an inlined frame: `drive`'s head trace inlines `label`, so the
    // concatenation and `label`'s guards appear in a trace anchored in
    // another function. A loop trace with an inlined exit is refused
    // `no_snapshot`; a one-shot trace restores no record.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode == .off or mode == .record_only) return;
            try testing.expect(try expectOneShotMerged(vm) > 0);
            try testing.expect(oneShotHas(vm, .guard_gc, true));
            var protos: [2]?*const anyopaque = .{ null, null };
            for (vm.trace.registry.cache.items) |t| {
                var has = false;
                for (t.code.instrs) |ins| has = has or ins.op == .sconcat;
                if (!has) continue;
                const p: *const anyopaque = @ptrCast(t.code.anchor.proto);
                if (protos[0] == null) protos[0] = p else if (protos[0] != p) protos[1] = p;
            }
            // The concatenation was recorded under two functions' anchors.
            try testing.expect(protos[1] != null);
        }
    };
    const src =
        \\local function label(k, flag)
        \\  local s = "k" .. k
        \\  if flag then return #s end
        \\  return #s + 1
        \\end
        \\local function drive(n, s)
        \\  if n == 0 then return s end
        \\  return drive(n - 1, s + label(n, n % 3 == 0))
        \\end
        \\print(drive(150, 0) + drive(150, 0))
    ;
    inline for (.{ true, false }) |on| {
        try expectProgramTuned(src, "1184\n", .{ .committed_exits = on, .inspect = Inspect.run });
    }
}
fn expectNestedFrameRestore(vm: *Vm, mode: TraceMode) !void {
    if (mode == .off or mode == .record_only) return;
    try expectNativeRestored(vm, mode);
    try testing.expect(vm.trace.frame_restore_exits > 0);
    try testing.expect(vm.trace.frame_restore_frames >= 2 * vm.trace.frame_restore_exits);
}

test "F1: a branch in a nested callee resumes both frames past a sunk store" {
    try expectProgramTuned(
        \\local function inner(i)
        \\  if i % 7 == 0 then return 2 end
        \\  return 1
        \\end
        \\local function outer(i)
        \\  local n = inner(i)
        \\  return n + 10
        \\end
        \\local t, s = {0}, 0
        \\for i = 1, 700 do
        \\  t[1] = t[1] + 1
        \\  s = s + outer(i)
        \\end
        \\print(s, t[1])
    , "7800\t700\n", .{ .committed_exits = true, .inspect = expectNestedFrameRestore });
}
test "F1: an inlined comparison resumes the caller, not the metamethod's ret" {
    try expectProgramTuned(
        \\local M = {}
        \\M.__lt = function(x, y) return x.v < y.v end
        \\local function f(a, b) if a < b then return 1 end return 2 end
        \\local a, b = setmetatable({v=0}, M), setmetatable({v=5}, M)
        \\local s = 0
        \\for i = 1, 300 do
        \\  a.v = i % 50
        \\  s = s + f(a, b)
        \\end
        \\print(s)
    , "570\n", .{ .committed_exits = true, .inspect = expectNativeRestored });
}

test "M1 sub-case (f) VM: fused ordinary_guard into committed ramp under tight snapshot budget" {
    const Setup = struct {
        fn run(vm: *Vm) !void {
            vm.trace.config.snapshot_budget.max_records = 18;
            vm.trace.config.snapshot_budget.max_slots = 32;
        }
    };
    const def_cfg = trace_mod.TraceConfig{};
    try expectProgramTuned(
        \\local t = { 1, 2, 3, 4, 5, 6, 7 }
        \\local u = { 1, 2.5, 3, 4.25, 5 }
        \\local rec = { x = 1, y = 2.5, n = 0, c = 0 }
        \\local function pick(ok, v, w) return v, w end
        \\local function eh(e) return e + 0.5 end
        \\local function pc(f, i, x) local ok, v = pcall(f, i, x) if ok then return v end return v % 13 end
        \\local function xp(f, i, x) local ok, v = xpcall(f, eh, i, x) return v end
        \\local function f0(i, a)
        \\  return a * 3
        \\end
        \\do
        \\  local s, w = 0, 1.5
        \\  for i = 1, 900 do
        \\    rec.n = i
        \\    if t[i % 3 + 1] == 3 then
        \\      w = pc(f0, i, i)
        \\    end
        \\    if t[i % 7 + 1] > 1 then
        \\      for j = 1, 4 do
        \\        s = w + s
        \\      end
        \\      if i < 700 then
        \\      end
        \\    else
        \\      local v4 = u[i % 5 + 1]
        \\      s = xp(f0, i, v4)
        \\    end
        \\    if i % 2 == 1 then
        \\      local v5 = (select(2, pcall(f0, i, w)))
        \\      if i % 5 ~= 3 then
        \\      end
        \\    else
        \\      if t[i % 3 + 1] == 1 then
        \\      end
        \\    end
        \\    s = (s + (pick(pcall(f0, i, s)))) % 100003
        \\    w = xp(f0, i, i) % 1000
        \\  end
        \\end
        \\print(rec.n, rec.x)
    , "900\t1\n", .{ .hotloop = def_cfg.hotloop, .setup = Setup.run, .committed_exits = true });
}
