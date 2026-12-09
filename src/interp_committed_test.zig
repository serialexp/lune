//! Doc 89 (committed exits): a trace whose every exit commits restores each
//! exit's state at the exit's own resume pc instead of replaying the
//! iteration from the anchor. Phase 1 runs committed traces on tier-1a only.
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
const expectProgramTuned = util.expectProgramTuned;
const TraceMode = util.TraceMode;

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
    , "27090\t900\n", .{ .committed_exits = true, .inspect = expectCommittedFired });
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
    , "1530000\t45150.5\n", .{ .committed_exits = true, .inspect = expectCommittedFired });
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
    , "30379\t1.5\n", .{ .committed_exits = true, .inspect = expectCommittedFired });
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
    , "112840\n", .{ .committed_exits = true, .inspect = expectCommittedFired });
}

test "doc 89: a linked burst ends before a committed inner root" {
    // The post-while continuation links back into the while's root, which is
    // committed. The burst consumes its inner's exits with entry-replay
    // grammar, so it must end at the inner's anchor and let the dispatcher
    // enter the committed root (it once ran it in the burst and replayed a
    // committed exit's iteration: 21 instead of 16). The continuation itself
    // is `.link`-tailed, so it stays entry-replay with a shape refusal.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            try expectCommittedFired(vm, mode);
            if (mode == .off or mode == .record_only) return;
            for (vm.trace.registry.cache.items) |t| {
                if (t.code.deopt_mode != .entry_replay) continue;
                try testing.expectEqual(@as(?exit_attach.CommitRefusal, .trace_shape), t.code.commit_refusal);
            }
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
    , "27090\t900\n", .{ .inspect = Inspect.run });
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
                try testing.expectEqual(@intFromEnum(c.deopt_mode), d.deopt_mode);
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
                try testing.expectEqual(c.snapshots.len, d.snapshots.len);
                try testing.expectEqual(c.snapshot_slots.len, d.snapshot_slots.len);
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
