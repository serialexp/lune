//! Doc 89 §6.2 (Phase 2): `restoreExit` over hand-built descriptors. The
//! compile-time half (`build`) and the native trampoline are pinned end to
//! end by the committed-exit parity tests (`interp_committed_test.zig`).

const std = @import("std");
const testing = std.testing;
const value = @import("value.zig");
const layout = @import("nativegen_layout.zig");
const artifact = @import("nativegen_artifact.zig");
const restore = @import("nativegen_restore.zig");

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
    result.runtime_error = 0xdead;
    restore.restoreExit(&tags, &payloads, &result, &desc, &regs, &spill);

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
