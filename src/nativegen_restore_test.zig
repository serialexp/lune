//! Doc 89 §6.2 (Phase 2): `restoreExit` over hand-built descriptors. The
//! compile-time half (`build`) and the native trampoline are pinned end to
//! end by the committed-exit parity tests (`interp_committed_test.zig`).

const std = @import("std");
const testing = std.testing;
const value = @import("value.zig");
const layout = @import("nativegen_layout.zig");
const artifact = @import("nativegen_artifact.zig");
const restore = @import("nativegen_restore.zig");

const nativegen = @import("nativegen.zig");
const ngalloc = @import("nativegen_alloc.zig");
const util = @import("nativegen_testutil.zig");
const trace_exec = @import("trace_exec.zig");
const trace_snapshot = @import("trace_snapshot.zig");
const bytecode = @import("bytecode.zig");
const function = @import("function.zig");

const Trace = @import("trace_code.zig").TraceCode;
const I = @import("trace_ir.zig").IrInstr;
const Value = value.Value;
const NativeResult = artifact.NativeResult;
const ExitRestoreDesc = artifact.ExitRestoreDesc;
const ExitRegs = artifact.ExitRegs;
const RestoreRow = artifact.RestoreRow;
const RestoreExit = artifact.RestoreExit;
const RestoreStore = artifact.RestoreStore;

fn zeroRegs() ExitRegs {
    return std.mem.zeroes(ExitRegs);
}

test "restoreExit writes every place kind and stamps the record" {
    var tags: [8]u8 = @splat(layout.TAG_NIL);
    var payloads: [8]u64 = @splat(0);
    // Slot 6 holds an invariant entry value the copy row reads.
    tags[6] = layout.TAG_BOOL;
    payloads[6] = 1;
    // Slot 7 is a slab-resident value (a prologue-only home).
    tags[7] = layout.TAG_INT;
    payloads[7] = 77;

    var regs = zeroRegs();
    regs.r12 = 12;
    regs.rbp = 5;
    regs.xmm[3] = @bitCast(@as(f64, 2.5)); // xmm5
    const spill = [_]u64{ 100, 101, 102 };
    var konst = [_]u64{@bitCast(@as(i64, -3))};

    var rows = [_]RestoreRow{
        .{ .slot = 0, .src = .{ .place = .copy, .aux = 6 } },
        .{ .slot = 1, .src = .{ .place = .payload, .tag = layout.TAG_INT, .aux = 7 } },
        .{ .slot = 2, .src = .{ .place = .reg, .tag = layout.TAG_INT, .aux = 12 } },
        .{ .slot = 3, .src = .{ .place = .xmm, .tag = layout.TAG_FLOAT, .aux = 5 } },
        .{ .slot = 4, .src = .{ .place = .spill, .tag = layout.TAG_INT, .aux = 2 } },
        .{ .slot = 5, .src = .{ .place = .konst, .tag = layout.TAG_INT, .aux = 0 } },
        // Overwrites the slot the slab-reading rows already read.
        .{ .slot = 7, .src = .{ .place = .reg, .tag = layout.TAG_INT, .aux = 5 } },
    };
    var exits = [_]RestoreExit{
        .{ .exit_instr = 3, .snap = 1, .rows_begin = 0, .rows_len = 0, .stores_begin = 0, .stores_len = 0 },
        .{ .exit_instr = 9, .snap = 4, .rows_begin = 0, .rows_len = rows.len, .stores_begin = 0, .stores_len = 0 },
    };
    var fired = [_]u64{ 0, 0 };
    const desc: ExitRestoreDesc = .{ .exits = &exits, .rows = &rows, .konst = &konst, .fired = &fired };

    var result = std.mem.zeroes(NativeResult);
    result.exit_instr = 9;
    result.snapshot_id = 1; // second descriptor entry
    result.runtime_error = 0xdead;
    restore.restoreExit(&tags, &payloads, &result, &desc, &regs, &spill);

    try testing.expectEqual(@as(u32, 9), result.exit_instr);
    try testing.expectEqual(@as(u32, 4), result.snapshot_id);
    try testing.expectEqualSlices(u64, &.{ 0, 1 }, &fired);
    // `runtime_error` is a raising exit's status, stored by its stub
    // before the restore runs, so the restore leaves it alone (doc 89
    // §6.17 P1).
    try testing.expectEqual(@as(u32, 0xdead), result.runtime_error);
    try testing.expectEqual(layout.TAG_BOOL, tags[0]);
    try testing.expectEqual(@as(u64, 1), payloads[0]);
    try testing.expectEqual(@as(u64, 77), payloads[1]);
    try testing.expectEqual(@as(u64, 12), payloads[2]);
    try testing.expectEqual(layout.TAG_FLOAT, tags[3]);
    try testing.expectEqual(@as(f64, 2.5), @as(f64, @bitCast(payloads[3])));
    try testing.expectEqual(@as(u64, 102), payloads[4]);
    try testing.expectEqual(@as(i64, -3), @as(i64, @bitCast(payloads[5])));
    try testing.expectEqual(@as(u64, 5), payloads[7]);
}

test "doc 89 §6.17 P1: preflushRecord writes one entry by index, and a coherent entry writes nothing" {
    var tags = [_]u8{ layout.TAG_NIL, layout.TAG_BOOL, layout.TAG_NIL };
    var payloads = [_]u64{ 0, 1, 0 };
    var regs = zeroRegs();
    regs.r12 = 41;
    const spill = [_]u64{ 7, 8 };
    var rows = [_]RestoreRow{
        .{ .slot = 0, .src = .{ .place = .reg, .tag = layout.TAG_INT, .aux = 12 } },
        .{ .slot = 2, .src = .{ .place = .spill, .tag = layout.TAG_INT, .aux = 1 } },
    };
    var exits = [_]RestoreExit{
        // The host call's S_B, flushed before the call.
        .{ .exit_instr = 4, .snap = 1, .rows_begin = 0, .rows_len = rows.len, .stores_begin = 0, .stores_len = 0 },
        // A coherent record (a host op's): no rows, no stores.
        .{ .exit_instr = 5, .snap = 2, .rows_begin = 0, .rows_len = 0, .stores_begin = 0, .stores_len = 0 },
    };
    var fired = [_]u64{ 0, 0 };
    const desc: ExitRestoreDesc = .{ .exits = &exits, .rows = &rows, .fired = &fired };

    restore.preflushRecord(&tags, &payloads, &desc, 1, &regs, &spill);
    try testing.expectEqualSlices(u8, &.{ layout.TAG_NIL, layout.TAG_BOOL, layout.TAG_NIL }, &tags);
    try testing.expectEqualSlices(u64, &.{ 0, 1, 0 }, &payloads);

    restore.preflushRecord(&tags, &payloads, &desc, 0, &regs, &spill);
    try testing.expectEqualSlices(u8, &.{ layout.TAG_INT, layout.TAG_BOOL, layout.TAG_INT }, &tags);
    try testing.expectEqualSlices(u64, &.{ 41, 1, 8 }, &payloads);
    // A preflush is no exit: nothing counts it as a restore.
    try testing.expectEqualSlices(u64, &.{ 0, 0 }, &fired);

    // The coherent entry restores as an exit too, and writes nothing.
    var result = std.mem.zeroes(NativeResult);
    result.exit_instr = 5;
    result.snapshot_id = 1; // second descriptor entry
    restore.restoreExit(&tags, &payloads, &result, &desc, &regs, &spill);
    try testing.expectEqual(@as(u32, 2), result.snapshot_id);
    try testing.expectEqualSlices(u64, &.{ 41, 1, 8 }, &payloads);
    try testing.expectEqualSlices(u64, &.{ 0, 1 }, &fired);
}

test "restoreExit runs an exit's slab moves as one parallel move" {
    // Slots 0 and 1 swap and slot 2 takes slot 0's old value, each a
    // different row kind; the row after them overwrites nothing they read.
    var tags = [_]u8{ layout.TAG_BOOL, layout.TAG_INT, layout.TAG_NIL, layout.TAG_NIL };
    var payloads = [_]u64{ 1, 22, 0, 0 };
    var regs = zeroRegs();
    regs.r12 = 9;
    var rows = [_]RestoreRow{
        .{ .slot = 0, .src = .{ .place = .payload, .tag = layout.TAG_INT, .aux = 1 } },
        .{ .slot = 1, .src = .{ .place = .copy, .aux = 0 } },
        .{ .slot = 2, .src = .{ .place = .copy, .aux = 0 } },
        .{ .slot = 3, .src = .{ .place = .reg, .tag = layout.TAG_INT, .aux = 12 } },
    };
    // The first three rows are the move; the exit's own span is the last.
    var stores = [_]RestoreStore{.{ .op = .slab_moves, .srcs = .{
        .{ .place = .konst, .aux = 0 },
        .{ .place = .konst, .aux = 3 },
        .{ .place = .konst, .aux = 0 },
        .{ .place = .konst, .aux = 0 },
    } }};
    var store_refs = [_]u32{0};
    var exits = [_]RestoreExit{.{ .exit_instr = 4, .snap = 1, .rows_begin = 3, .rows_len = 1, .stores_begin = 0, .stores_len = 1 }};
    var fired = [_]u64{0};
    var scratch_tags: [3]u8 = undefined;
    var scratch_payloads: [3]u64 = undefined;
    const desc: ExitRestoreDesc = .{ .exits = &exits, .rows = &rows, .store_refs = &store_refs, .stores = &stores, .fired = &fired, .scratch_tags = &scratch_tags, .scratch_payloads = &scratch_payloads };
    var result = std.mem.zeroes(NativeResult);
    result.exit_instr = 4;
    const spill = [_]u64{0};
    restore.restoreExit(&tags, &payloads, &result, &desc, &regs, &spill);
    try testing.expectEqualSlices(u8, &.{ layout.TAG_INT, layout.TAG_BOOL, layout.TAG_BOOL, layout.TAG_INT }, &tags);
    try testing.expectEqualSlices(u64, &.{ 22, 1, 1, 9 }, &payloads);
}

test "doc 89 §6.17 P1: a page is refused when a preflush writes a slot some row reads from the slab" {
    const gpa = testing.allocator;
    const reg: artifact.RestoreSrc = .{ .place = .reg, .tag = layout.TAG_INT, .aux = 12 };
    // Entry 0 is a preflush writing slots 2 (a copy of slot 0) and 3;
    // entry 1 is an exit reading slot 1 from the slab.
    var rows = [_]RestoreRow{
        .{ .slot = 2, .src = .{ .place = .copy, .aux = 0 } },
        .{ .slot = 3, .src = reg },
        .{ .slot = 4, .src = .{ .place = .payload, .tag = layout.TAG_INT, .aux = 1 } },
    };
    var exits = [_]RestoreExit{
        .{ .exit_instr = 4, .snap = 1, .rows_begin = 0, .rows_len = 2, .stores_begin = 0, .stores_len = 0 },
        .{ .exit_instr = 7, .snap = 2, .rows_begin = 2, .rows_len = 1, .stores_begin = 0, .stores_len = 0 },
    };
    const preflush = [_]bool{ true, false };
    const moves = [_]RestoreStore{.{ .op = .slab_moves, .srcs = @splat(.{ .place = .konst, .aux = 0 }) }};
    const cell = [_]RestoreStore{.{ .op = .cell, .srcs = @splat(.{ .place = .konst, .aux = 0 }) }};
    // No slab-reading row reads slot 2 or 3, slots 0 and 1 are untouched,
    // and another exit's parallel move is no sunk store.
    try testing.expect(try restore.preflushKeepsSlabReads(gpa, &exits, &preflush, &rows, &moves, &.{ 0, 1, 9 }));
    // With no preflush entry anything goes.
    rows[2].src.aux = 3;
    try testing.expect(try restore.preflushKeepsSlabReads(gpa, &exits, &.{ false, false }, &rows, &cell, &.{3}));
    // The later exit reads slot 3, which the preflush wrote from a register.
    try testing.expect(!try restore.preflushKeepsSlabReads(gpa, &exits, &preflush, &rows, &.{}, &.{}));
    rows[2].src.aux = 1;
    // The preflush itself reads a slot it writes: its second firing would
    // copy the first one's value.
    rows[0].src.aux = 3;
    try testing.expect(!try restore.preflushKeepsSlabReads(gpa, &exits, &preflush, &rows, &.{}, &.{}));
    rows[0].src.aux = 0;
    // The preflush writes a slot the page treats as never written.
    try testing.expect(!try restore.preflushKeepsSlabReads(gpa, &exits, &preflush, &rows, &.{}, &.{ 0, 3 }));
    // A sunk store on a page with a preflush.
    try testing.expect(!try restore.preflushKeepsSlabReads(gpa, &exits, &preflush, &rows, &cell, &.{}));
    // A preflush entry that needed a parallel move.
    exits[0].stores_len = 1;
    try testing.expect(!try restore.preflushKeepsSlabReads(gpa, &exits, &preflush, &rows, &moves, &.{}));
}

test "restoreExit applies a cell store before its rows, tag and payload only" {
    var tags: [2]u8 = @splat(layout.TAG_NIL);
    var payloads: [2]u64 = @splat(0);
    var cell: Value = Value.int(1);
    // The store's address is a seed slot's payload; a later row overwrites
    // that slot, which must not disturb the store.
    payloads[1] = @intFromPtr(&cell);
    var regs = zeroRegs();
    regs.r9 = 42;
    var stores = [_]RestoreStore{.{ .op = .cell, .srcs = .{
        .{ .place = .payload, .aux = 1 },
        .{ .place = .reg, .tag = layout.TAG_INT, .aux = 9 },
        .{ .place = .konst, .aux = 0 },
        .{ .place = .konst, .aux = 0 },
    } }};
    var store_refs = [_]u32{0};
    var rows = [_]RestoreRow{.{ .slot = 1, .src = .{ .place = .reg, .tag = layout.TAG_INT, .aux = 9 } }};
    var exits = [_]RestoreExit{.{ .exit_instr = 2, .snap = 1, .rows_begin = 0, .rows_len = 1, .stores_begin = 0, .stores_len = 1 }};
    var fired = [_]u64{0};
    const desc: ExitRestoreDesc = .{ .exits = &exits, .rows = &rows, .store_refs = &store_refs, .stores = &stores, .fired = &fired };
    var result = std.mem.zeroes(NativeResult);
    result.exit_instr = 2;
    const spill = [_]u64{0};
    restore.restoreExit(&tags, &payloads, &result, &desc, &regs, &spill);
    try testing.expect(cell.isInt());
    try testing.expectEqual(@as(i64, 42), cell.asInt());
    try testing.expectEqual(@as(u64, 42), payloads[1]);
}

test "doc 89 D3a: restoreExit reads the frame closures before a parallel move or a row overwrites their slots" {
    // Slot 0 holds one closure and is swapped with slot 1; slot 3 holds
    // another and an ordinary row overwrites it. Two more closures' sources
    // are a register and a constant.
    var tags = [_]u8{ layout.TAG_HEAP, layout.TAG_INT, layout.TAG_NIL, layout.TAG_HEAP };
    var payloads = [_]u64{ 0x1000, 22, 0, 0x3000 };
    var regs = zeroRegs();
    regs.r12 = 0x2000;
    var konst = [_]u64{0x4000};
    var rows = [_]RestoreRow{
        .{ .slot = 0, .src = .{ .place = .copy, .aux = 1 } },
        .{ .slot = 1, .src = .{ .place = .copy, .aux = 0 } },
        .{ .slot = 3, .src = .{ .place = .konst, .tag = layout.TAG_INT, .aux = 0 } },
    };
    var stores = [_]RestoreStore{.{ .op = .slab_moves, .srcs = .{
        .{ .place = .konst, .aux = 0 },
        .{ .place = .konst, .aux = 2 },
        .{ .place = .konst, .aux = 0 },
        .{ .place = .konst, .aux = 0 },
    } }};
    var store_refs = [_]u32{0};
    var closures = [_]artifact.RestoreSrc{
        .{ .place = .konst, .tag = layout.TAG_HEAP, .aux = 0 }, // another exit's
        .{ .place = .copy, .aux = 0 },
        .{ .place = .payload, .tag = layout.TAG_HEAP, .aux = 3 },
        .{ .place = .reg, .tag = layout.TAG_HEAP, .aux = 12 },
    };
    var exits = [_]RestoreExit{
        .{ .exit_instr = 2, .snap = 1, .rows_begin = 0, .rows_len = 0, .stores_begin = 0, .stores_len = 0, .closures_begin = 0, .closures_len = 1 },
        .{ .exit_instr = 4, .snap = 2, .rows_begin = 2, .rows_len = 1, .stores_begin = 0, .stores_len = 1, .closures_begin = 1, .closures_len = 3 },
    };
    var fired = [_]u64{ 0, 0 };
    var scratch_tags: [2]u8 = undefined;
    var scratch_payloads: [2]u64 = undefined;
    const desc: ExitRestoreDesc = .{ .exits = &exits, .rows = &rows, .store_refs = &store_refs, .stores = &stores, .closures = &closures, .konst = &konst, .fired = &fired, .scratch_tags = &scratch_tags, .scratch_payloads = &scratch_payloads };
    const spill = [_]u64{0};

    var result = std.mem.zeroes(NativeResult);
    result.exit_instr = 4;
    result.snapshot_id = 1;
    restore.restoreExit(&tags, &payloads, &result, &desc, &regs, &spill);
    for ([_]u64{ 0x1000, 0x3000, 0x2000 }, result.exit_closures) |want, got| {
        try testing.expectEqual(want, got);
    }
    try testing.expectEqualSlices(u8, &.{ layout.TAG_INT, layout.TAG_HEAP, layout.TAG_NIL, layout.TAG_INT }, &tags);
    try testing.expectEqualSlices(u64, &.{ 22, 0x1000, 0, 0x4000 }, &payloads);

    // A shallower record writes only its own prefix.
    result = std.mem.zeroes(NativeResult);
    result.exit_instr = 2;
    restore.restoreExit(&tags, &payloads, &result, &desc, &regs, &spill);
    try testing.expectEqual(@as(u64, 0x4000), result.exit_closures[0]);
    try testing.expect(result.exit_closures[1] == 0 and result.exit_closures[2] == 0);
}

test "doc 89 D3a: a native frame exit hands back its closures and restores past the anchor window" {
    if (comptime !nativegen.is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var callee = bytecode.Proto{ .code = &.{}, .name = "callee", .id = 7 };
    const outer = try function.Closure.create(gpa, &callee, 0);
    defer outer.destroy(gpa);
    const inner = try function.Closure.create(gpa, &callee, 0);
    defer inner.destroy(gpa);

    var code = [_]bytecode.Instr{ .{ .op = .jmp }, .{ .op = .jmp } };
    var proto = bytecode.Proto{ .code = &code, .num_registers = 4, .name = "anchor" };
    // The anchor window is slots 0..4. The entry inputs, slots 4 and 5, sit
    // where the first callee window starts.
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 4, .ord = 1 }, // 0: the outer frame's closure
        .{ .op = .guard_func, .a = 0, .aux = 7, .ord = 1 }, // 1
        .{ .op = .slot_load, .aux = 0, .ord = 1 }, // 2: the inner frame's closure
        .{ .op = .guard_func, .a = 2, .aux = 7, .ord = 1 }, // 3
        .{ .op = .slot_load, .aux = 5, .ord = 1 }, // 4: an int input
        .{ .op = .guard_int, .a = 4, .ord = 1 }, // 5
        .{ .op = .slot_load, .aux = 2, .ord = 1 }, // 6: x
        .{ .op = .guard_float, .a = 6, .ord = 1 }, // 7
        .{ .op = .slot_load, .aux = 3, .ord = 1 }, // 8: acc
        .{ .op = .guard_int, .a = 8, .ord = 1 }, // 9
        .{ .op = .ffloor, .a = 6, .ord = 2, .snap = 1 }, // 10
        .{ .op = .phi, .b = 10, .aux = 3, .ord = 2 }, // 11: acc = floor(x)
        .{ .op = .loop, .ord = 2 }, // 12
    };
    // The callee window swaps the two inputs, so each row overwrites a slot
    // another source reads: the int's row takes the outer closure's slot.
    // Slot 9 is the last of the innermost window (7 + 3).
    var slots = [_]trace_snapshot.SnapshotSlot{
        .{ .slot = 4, .ref = 4 },
        .{ .slot = 5, .ref = 0 },
        .{ .slot = 9, .ref = 6 },
    };
    var frames = [_]trace_snapshot.FrameRecord{
        .{ .proto_id = 7, .proto = &callee, .base_off = 4, .caller_pc = 1, .closure = 0, .ret_dest = 0, .ret_count = 1 },
        .{ .proto_id = 7, .proto = &callee, .base_off = 7, .caller_pc = 1, .closure = 2, .ret_dest = 0, .ret_count = 1 },
    };
    var snaps = [_]trace_snapshot.Snapshot{.{ .resume_pc = 1, .slots_begin = 0, .slots_len = slots.len, .register_count = 3, .frames_len = 2 }};
    var t = Trace{ .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, .instrs = &instrs, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} };
    t.deopt_mode = .committed;
    t.exit_snapshots = &snaps;
    t.exit_snapshot_slots = &slots;
    t.exit_frames = &frames;

    // 1e300 has no int floor, so the `ffloor` exits on the first pass.
    const init = [_]Value{
        Value.heap(&inner.header), Value.int(1), Value.float(1e300), Value.int(3),
        Value.heap(&outer.header), Value.int(55), Value.int(6), Value.int(7),
        Value.int(8), Value.int(9), Value.int(10), Value.int(11),
    };
    try util.expectMatch(&t, &init);

    var arena = nativegen.McodeArena.init(gpa);
    defer arena.deinit();
    var ct = nativegen.compileInto(gpa, &arena, &t, 0, null, null) orelse return error.NativeBailedUnexpectedly;
    defer ct.deinit();
    var regs = init;
    const r = try util.runNative(ct, &regs);
    try testing.expectEqual(trace_exec.ExitReason.committed, r.exit_reason);
    try testing.expectEqual(@as(u32, 1), r.snapshot_id);
    try testing.expect(r.exit_closures[0] == @intFromPtr(&outer.header));
    try testing.expect(r.exit_closures[1] == @intFromPtr(&inner.header));
    try testing.expectEqual(@as(i64, 55), regs[4].asInt());
    try testing.expect(regs[5].asHeap() == &outer.header);
    try testing.expectEqual(@as(f64, 1e300), regs[9].asFloat());
    // What the record does not name stands, inside the extent and past it.
    for ([_]usize{ 0, 1, 2, 3, 6, 7, 8, 10, 11 }) |i|
        try testing.expectEqual(init[i].payload.bits, regs[i].payload.bits);
}

/// `t = i + 1; u = t + 1; if not (u < limit) then exit; i = u`, whose exit
/// (%8) restores record 1. Nothing after %6 reads t (%5).
fn transientTrace(instrs: *[11]I, consts: *[1]Value, proto: *const bytecode.Proto) Trace {
    consts.* = .{Value.int(1)};
    instrs.* = .{
        .{ .op = .slot_load, .aux = 0, .ord = 1 }, // 0: i
        .{ .op = .slot_load, .aux = 1, .ord = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0, .ord = 1 }, // 2
        .{ .op = .guard_int, .a = 1, .ord = 1 }, // 3
        .{ .op = .konst, .aux = 0, .ord = 1 }, // 4
        .{ .op = .add, .a = 0, .b = 4, .ord = 1 }, // 5: t
        .{ .op = .add, .a = 5, .b = 4, .ord = 1 }, // 6: u
        .{ .op = .lt, .a = 6, .b = 1, .ord = 2 }, // 7
        .{ .op = .guard_true, .a = 7, .ord = 2, .snap = 1 }, // 8
        .{ .op = .phi, .b = 6, .aux = 0, .ord = 2 }, // 9
        .{ .op = .loop, .ord = 2 }, // 10
    };
    return .{ .anchor = .{ .proto = proto, .pc = 0, .proto_id = proto.id }, .instrs = instrs, .consts = consts, .entry_slots = &.{}, .entry_guards = &.{}, .deopt_mode = .committed };
}

test "doc 89 D3a: a frame closure is live to its exit, and one no source can name is unrestorable" {
    if (comptime !nativegen.is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var code = [_]bytecode.Instr{bytecode.Instr.op0(.halt)};
    var proto = bytecode.Proto{ .code = &code, .num_registers = 5, .name = "live" };
    var instrs: [11]I = undefined;
    var consts: [1]Value = undefined;
    var t = transientTrace(&instrs, &consts, &proto);
    var slots = [_]trace_snapshot.SnapshotSlot{.{ .slot = 4, .ref = 6 }};
    var frames = [_]trace_snapshot.FrameRecord{.{ .proto_id = 0, .proto = &proto, .base_off = 5, .caller_pc = 0, .closure = 5, .ret_dest = 0, .ret_count = 1 }};
    var snaps = [_]trace_snapshot.Snapshot{.{ .resume_pc = 0, .slots_begin = 0, .slots_len = 1, .register_count = 5 }};
    t.exit_snapshots = &snaps;
    t.exit_snapshot_slots = &slots;
    t.exit_frames = &frames;

    var kinds: [11]nativegen.Kind = undefined;
    var slot_of: [11]i32 = undefined;
    try testing.expect(nativegen.proveKinds(gpa, &t, &kinds, &slot_of));
    {
        var alloc = nativegen.analyze(gpa, &t, &kinds, &slot_of) orelse return error.AnalyzeBailed;
        defer alloc.deinit(gpa);
        try testing.expectEqual(@as(u32, 6), alloc.last_use[5]);
        const d = (try restore.build(gpa, &t, &kinds, &alloc)) orelse return error.NoRestoreEntry;
        defer d.destroy(gpa);
        try testing.expectEqual(@as(u32, 0), d.find(8).?.closures_len);
        // Slot 5 is past the anchor window, and this record has no frame.
        slots[0].slot = 5;
        try testing.expectError(error.Unrestorable, restore.build(gpa, &t, &kinds, &alloc));
        slots[0].slot = 4;
    }
    snaps[0].frames_len = 1;
    {
        var alloc = nativegen.analyze(gpa, &t, &kinds, &slot_of) orelse return error.AnalyzeBailed;
        defer alloc.deinit(gpa);
        try testing.expectEqual(@as(u32, 8), alloc.last_use[5]);
        // Held, but an int is no closure.
        try testing.expectError(error.Unrestorable, restore.build(gpa, &t, &kinds, &alloc));
    }

    // Nor does its adapter store an int as the frame's closure (§6.19 E6).
    var arena = nativegen.McodeArena.init(gpa);
    defer arena.deinit();
    const map: artifact.ExitLocMap = .{ .built = true };
    const target: usize = 0;
    const adapter = @import("nativegen_adapter.zig");
    switch (try adapter.build(gpa, &arena, &t, 0, &map, 8, &target, null)) {
        .refused => |r| try testing.expectEqual(adapter.Refusal.not_held, r.why),
        .adapter => |ad| {
            var owned = ad;
            owned.deinit();
            return error.AdapterForIntClosure;
        },
    }
}

test "doc 89 §6.18: a carried home row is live by the suspended anchor frame's own pc" {
    var code = [_]bytecode.Instr{ bytecode.Instr.op0(.halt), bytecode.Instr.op0(.halt), bytecode.Instr.op0(.halt) };
    // Registers 0 and 1 are live only at pc 1.
    const live = [_]u64{ 0, 0b11, 0 };
    var proto = bytecode.Proto{ .code = &code, .num_registers = 2, .name = "anchor", .reg_live = .{ .words = 1, .bits = &live }, .maskable = true };
    var frames = [_]trace_snapshot.FrameRecord{
        .{ .proto_id = 0, .proto = &proto, .base_off = 2, .caller_pc = 1, .closure = 0, .ret_dest = 1, .ret_count = 1 },
        .{ .proto_id = 0, .proto = &proto, .base_off = 2, .caller_pc = 2, .closure = 0, .ret_dest = 1, .ret_count = 1 },
    };
    var snaps = [_]trace_snapshot.Snapshot{
        .{ .resume_pc = 2, .slots_begin = 0, .slots_len = 0, .register_count = 2, .frames_begin = 0, .frames_len = 1 },
        .{ .resume_pc = 1, .slots_begin = 0, .slots_len = 0, .register_count = 2, .frames_begin = 1, .frames_len = 1 },
        .{ .resume_pc = 2, .slots_begin = 0, .slots_len = 0, .register_count = 2 },
    };
    const t = Trace{ .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, .instrs = &.{}, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{}, .exit_snapshots = &snaps, .exit_frames = &frames };
    try testing.expect(ngalloc.carriedHomeRow(&t, 1, 0, 0));
    // From the call base up a suspended caller's registers are the callee's.
    try testing.expect(!ngalloc.carriedHomeRow(&t, 1, 1, 0));
    // The innermost frame's pc says nothing about the anchor's registers.
    try testing.expect(!ngalloc.carriedHomeRow(&t, 2, 0, 0));
    try testing.expect(!ngalloc.carriedHomeRow(&t, 3, 0, 0));
}

test "ExitRestoreDesc.find is a binary search over exit_instr" {
    var exits = [_]RestoreExit{
        .{ .exit_instr = 1, .snap = 1, .rows_begin = 0, .rows_len = 0, .stores_begin = 0, .stores_len = 0 },
        .{ .exit_instr = 5, .snap = 2, .rows_begin = 0, .rows_len = 0, .stores_begin = 0, .stores_len = 0 },
        .{ .exit_instr = 8, .snap = 3, .rows_begin = 0, .rows_len = 0, .stores_begin = 0, .stores_len = 0 },
    };
    const desc: ExitRestoreDesc = .{ .exits = &exits };
    try testing.expectEqual(@as(u32, 2), desc.find(5).?.snap);
    try testing.expectEqual(@as(u32, 3), desc.find(8).?.snap);
    try testing.expect(desc.find(4) == null);
    try testing.expect(desc.find(9) == null);
}
