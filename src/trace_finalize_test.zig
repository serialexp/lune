const std = @import("std");
const finalizer = @import("trace_finalize.zig");
const ir = @import("trace_ir.zig");
const types = @import("trace_types.zig");
const code = @import("trace_code.zig");

const scratch_proto: bytecode.Proto = .{ .code = &.{}, .name = "scratch" };

// A scratch-only fixture deliberately proves finalize needs no Recorder import.
const Scratch = struct {
    instrs: std.ArrayListUnmanaged(ir.IrInstr) = .empty,
    consts: std.ArrayListUnmanaged(@import("value.zig").Value) = .empty,
    entry_slots: std.ArrayListUnmanaged(u16) = .empty,
    input_seeds: std.ArrayListUnmanaged(code.InputSeed) = .empty,
    exit_prov: std.ArrayListUnmanaged(?types.ExitProvenance) = .empty,
    rec_path: std.ArrayListUnmanaged(types.ProgramPoint) = .empty,
    lane_pins: std.ArrayListUnmanaged(code.LanePin) = .empty,
    pending_stores: std.ArrayListUnmanaged(struct { op: ir.IrOp, aref: ir.Ref, value: ir.Ref, lane_ord: i32, ord: u16 = 0 }) = .empty,
    reg_map: []const struct { state: enum { undef, input, def }, ref: ir.Ref } = &.{},
    peel: ?struct { slots: []const struct { phi_ref: ?ir.Ref }, records_ok: bool = true } = null,
    guard_gc_ref: ?ir.Ref = null,
    alloc_count: u32 = 0,
    anchor_num_registers: u16 = 1,
    link_target: ?u32 = null,
    link_root: ?u32 = null,
    link_kind: ir.LinkKind = .inner_root,
    terminal_close: ?struct { kind: ir.TerminalKind, resume_pc: u32, top: u16 = 0 } = null,
    pending_link_provenance: ?types.ExitProvenance = null,
    rec_path_ok: bool = true,
    // Not maskable, so the dead-φ filter keeps every φ unless a test says
    // otherwise.
    anchor: types.AnchorKey = .{ .proto = &scratch_proto, .pc = 0, .proto_id = scratch_proto.id },
    unrolled_while: bool = false,
    unroll_used: u8 = 0,
    entry_state: @import("trace_recorder.zig").EntryState = .unbound,
    side_src: ?types.ExitKey = .{ .trace_id = 12, .exit_instr = 2 },
    // Doc 45 D2: finalize reads the precise flag and, when set, hands the
    // builder's snapshot arrays to the code. The fixture stays entry-replay.
    precise: bool = false,
    snap_builder: @import("trace_snapshot.zig").Builder = .{ .gpa = undefined, .budget = .{} },
    // Doc 63 §5.1: the precise recording's host call sites.
    host_sites: std.ArrayListUnmanaged(ir.HostCallSite) = .empty,
    // Doc 56 §4.2: the ordinary recording's exit-snapshot state. The
    // default fixture has no body bytecodes (`cur_ord == 0`), so finalize
    // attaches no exit snapshots.
    snap_builder_init: bool = false,
    cur_ord: u16 = 0,
    exit_ord_overflow: bool = false,
    exit_snap_by_ord: std.ArrayListUnmanaged(ir.SnapIdx) = .empty,
    src_by_ord: std.ArrayListUnmanaged(types.ProgramPoint) = .empty,
    src_by_ord_ok: bool = true,

    fn deinit(self: *Scratch, gpa: std.mem.Allocator) void {
        inline for (.{ "instrs", "consts", "entry_slots", "input_seeds", "exit_prov", "rec_path", "pending_stores", "lane_pins", "exit_snap_by_ord", "src_by_ord", "host_sites" }) |field|
            @field(self, field).deinit(gpa);
    }

    /// finalize's jitdbg probes (`-Djit-debug`, doc 89 Phase 5's
    /// own-effect census); the fixture prints nothing.
    pub fn dbg(_: *const Scratch, comptime _: []const u8, _: anytype) void {}
};

test "finalize owns code independently and excludes synthetic fingerprint slots" {
    const gpa = std.testing.allocator;
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    try scratch.instrs.appendSlice(gpa, &.{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .guard_int, .a = 0 },
        .{ .op = .slot_load, .aux = 1 },
        .{ .op = .guard_float, .a = 2 },
    });
    try scratch.entry_slots.append(gpa, 0);
    try scratch.input_seeds.append(gpa, .{ .kind = .global, .source = 0, .slot = 1 });
    scratch.rec_path_ok = false;
    var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
    defer candidate.deinit(gpa);
    const frozen = candidate.getCode().?;
    try std.testing.expectEqual(ir.IrOp.loop, frozen.instrs[4].op);
    try std.testing.expectEqual(@as(usize, 1), frozen.entry_guards.len);
    try std.testing.expectEqual(@as(u16, 0), frozen.entry_guards[0].slot);
    try std.testing.expect(!frozen.rec_path_complete);
    try std.testing.expect(frozen.bridge_cand_built);
    try std.testing.expect(frozen.off_frame_built);
    try std.testing.expectEqual(@as(u64, 12), candidate.side_src.?.trace_id);
    scratch.instrs.items[0].aux = 99;
    scratch.input_seeds.items[0].source = 99;
    try std.testing.expectEqual(@as(i32, 0), frozen.instrs[0].aux);
    try std.testing.expectEqual(@as(u32, 0), frozen.inputs[0].source);
}

test "finalize optimizes an empty loop and preserves candidate ownership" {
    const gpa = std.testing.allocator;
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    var candidate = try finalizer.finalize(gpa, &scratch, .{});
    defer candidate.deinit(gpa);
    var frozen = candidate.take().?;
    defer frozen.deinit(gpa);
    try std.testing.expectEqual(ir.IrOp.loop, frozen.instrs[frozen.instrs.len - 1].op);
}

test "finalizer allocation failures clean nonempty candidate arrays" {
    // Sweep beyond all fixture/finalization allocation sites. Metadata and
    // optimizer failures may be fail-soft, so success is valid at any index.
    for (0..40) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const gpa = failing.allocator();
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        scratch.instrs.appendSlice(gpa, &.{
            .{ .op = .slot_load, .aux = 0 },
            .{ .op = .guard_int, .a = 0 },
            .{ .op = .guard_lane, .a = 0, .aux = 0 },
        }) catch continue;
        scratch.entry_slots.append(gpa, 0) catch continue;
        scratch.input_seeds.append(gpa, .{ .kind = .global, .source = 0, .slot = 1 }) catch continue;
        // Doc 48: exercise the fail-soft lane-pin finalization path under
        // allocator failure (codex round-2 — the pin list's append AND
        // toOwnedSlice failure legs must not leak).
        scratch.lane_pins.append(gpa, .{ .guard_ref = 2, .table_id = 7 }) catch continue;
        var candidate = finalizer.finalize(gpa, &scratch, .{ .optimize = false }) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        candidate.deinit(gpa);
    }
}

// ---------------------------------------------------------------------------
// Doc 56 §4.2: exit snapshots through finalize
// ---------------------------------------------------------------------------

const trace_snapshot = @import("trace_snapshot.zig");
const Value = @import("value.zig").Value;
const bytecode = @import("bytecode.zig");

/// Fill `scratch` with an ordinary recording that carries two exit
/// snapshots (the tropt doc 56 fold fixture, before phis/loop):
///   ord 1: `%2 = mul r1, r1` and `%3 = add r1, r1` (snapshot-only values)
///   ord 2: `guard_int %0` — a runtime guard; its snapshot restores r2 = %2
///   ord 3: `guard_int %4` on a konst — folded by tropt; restores r3 = %3
/// Snapshot record 1 belongs to ord 2, record 2 to ord 3. The builder uses
/// `builder_gpa` (so an allocation sweep can fail only finalize's own
/// allocations).
fn exitSnapScratch(gpa: std.mem.Allocator, builder_gpa: std.mem.Allocator, scratch: anytype, proto: *const bytecode.Proto, ord3_ref: ir.Ref) !void {
    try scratch.instrs.appendSlice(gpa, &.{
        .{ .op = .slot_load, .aux = 0 }, // %0
        .{ .op = .slot_load, .aux = 1 }, // %1
        .{ .op = .mul, .a = 1, .b = 1, .ord = 1 }, // %2
        .{ .op = .add, .a = 1, .b = 1, .ord = 1 }, // %3
        .{ .op = .konst, .aux = 0, .ord = 2 }, // %4 = 5
        .{ .op = .guard_int, .a = 0, .ord = 2 }, // %5
        .{ .op = .guard_int, .a = 4, .ord = 3 }, // %6
    });
    try scratch.consts.append(gpa, Value.int(5));
    try scratch.entry_slots.append(gpa, 0);
    scratch.anchor = .{ .proto = proto, .pc = 0, .proto_id = proto.id };
    scratch.anchor_num_registers = 4;
    scratch.snap_builder = trace_snapshot.Builder.init(builder_gpa, .{});
    scratch.snap_builder_init = true;
    _ = try scratch.snap_builder.addSparse(1, 4, &.{.{ .slot = 2, .ref = 2 }});
    _ = try scratch.snap_builder.addSparse(2, 4, &.{.{ .slot = 3, .ref = ord3_ref }});
    scratch.cur_ord = 3;
    try scratch.exit_snap_by_ord.appendSlice(gpa, &.{ 0, 0, 1, 2 });
}

fn exitProto() bytecode.Proto {
    return .{ .code = &exit_proto_code, .name = "exit-snap-finalize", .id = 56 };
}
var exit_proto_code = [_]bytecode.Instr{ bytecode.Instr.op0(.halt), bytecode.Instr.op0(.halt), bytecode.Instr.op0(.halt) };

test "doc 56 finalize: an unoptimized recording keeps every exit snapshot as recorded" {
    const gpa = std.testing.allocator;
    const proto = exitProto();
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    try exitSnapScratch(gpa, gpa, &scratch, &proto, 3);
    defer scratch.snap_builder.deinit();
    var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
    defer candidate.deinit(gpa);
    const c = candidate.getCode().?;
    try std.testing.expectEqual(@as(usize, 2), c.exit_snapshots.len);
    try std.testing.expectEqualSlices(ir.SnapIdx, &.{ 0, 0, 1, 2 }, c.exit_snap_by_ord);
    try std.testing.expectEqual(@as(?ir.SnapIdx, 1), c.exitSnapIdx(5));
    try std.testing.expectEqual(@as(?ir.SnapIdx, 2), c.exitSnapIdx(6));
    try std.testing.expectEqual(@as(?ir.SnapIdx, null), c.exitSnapIdx(2)); // not a side exit
    // The code owns its copy: the builder is reusable.
    scratch.snap_builder.reset();
    try std.testing.expectEqual(@as(u32, 3), c.exit_snapshot_slots[1].ref);
}

test "doc 56 finalize: tropt drops a folded guard's snapshot and finalize compacts the store" {
    const gpa = std.testing.allocator;
    const proto = exitProto();
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    try exitSnapScratch(gpa, gpa, &scratch, &proto, 3);
    defer scratch.snap_builder.deinit();
    var candidate = try finalizer.finalize(gpa, &scratch, .{});
    defer candidate.deinit(gpa);
    const c = candidate.getCode().?;
    // Ord 3's only exit folded away: its record is gone, ord 2's record is
    // renumbered to 1, and its ref names the committed `mul`.
    try std.testing.expectEqual(@as(usize, 1), c.exit_snapshots.len);
    try std.testing.expectEqualSlices(ir.SnapIdx, &.{ 0, 0, 1, 0 }, c.exit_snap_by_ord);
    try std.testing.expectEqual(@as(usize, 1), c.exit_snapshot_slots.len);
    try std.testing.expectEqual(@as(u32, 1), c.exit_snapshots[0].resume_pc);
    const ss = c.exit_snapshot_slots[0];
    try std.testing.expectEqual(@as(u16, 2), ss.slot);
    try std.testing.expectEqual(ir.IrOp.mul, c.instrs[ss.ref].op);
    var add_kept = false;
    for (c.instrs) |ins| add_kept = add_kept or ins.op == .add;
    try std.testing.expect(!add_kept);
    // The kept guard still finds it.
    var found = false;
    for (0..c.instrs.len) |i| if (c.exitSnapIdx(i)) |si| {
        try std.testing.expectEqual(ir.IrOp.guard_int, c.instrs[i].op);
        try std.testing.expectEqual(@as(ir.SnapIdx, 1), si);
        found = true;
    };
    try std.testing.expect(found);
}

test "doc 56 finalize: a snapshot naming a ref at or after its exit drops them all" {
    const gpa = std.testing.allocator;
    const proto = exitProto();
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    // Ord 3's exit is instr 6; a snapshot ref of 6 is not defined there.
    try exitSnapScratch(gpa, gpa, &scratch, &proto, 6);
    defer scratch.snap_builder.deinit();
    var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
    defer candidate.deinit(gpa);
    const c = candidate.getCode().?;
    try std.testing.expectEqual(@as(usize, 0), c.exit_snapshots.len);
    try std.testing.expectEqual(@as(usize, 0), c.exit_snapshot_slots.len);
    try std.testing.expectEqual(@as(usize, 0), c.exit_snap_by_ord.len);
    // The trace itself is unaffected.
    try std.testing.expectEqual(ir.IrOp.loop, c.instrs[c.instrs.len - 1].op);
}

test "doc 56 finalize: ordinal-overflowed and snapshot-less recordings attach no exit snapshots" {
    const gpa = std.testing.allocator;
    const proto = exitProto();
    for (0..2) |case| {
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        try exitSnapScratch(gpa, gpa, &scratch, &proto, 3);
        defer scratch.snap_builder.deinit();
        switch (case) {
            0 => scratch.exit_ord_overflow = true,
            1 => scratch.snap_builder_init = false,
            else => unreachable,
        }
        var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
        defer candidate.deinit(gpa);
        const c = candidate.getCode().?;
        try std.testing.expectEqual(@as(usize, 0), c.exit_snapshots.len);
        try std.testing.expectEqual(@as(usize, 0), c.exit_snap_by_ord.len);
    }
}

test "doc 56 finalize: allocation failures with exit snapshots never leak" {
    // Every finalize allocation fails in turn, on both the optimize and the
    // dupe paths; the exit snapshots are fail-soft, so success is fine too.
    for ([_]bool{ false, true }) |optimize| {
        for (0..60) |fail_index| {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const gpa = failing.allocator();
            const proto = exitProto();
            var scratch: Scratch = .{};
            defer scratch.deinit(std.testing.allocator);
            try exitSnapScratch(std.testing.allocator, std.testing.allocator, &scratch, &proto, 3);
            defer scratch.snap_builder.deinit();
            var candidate = finalizer.finalize(gpa, &scratch, .{ .optimize = optimize }) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                continue;
            };
            candidate.deinit(gpa);
        }
    }
}

test "doc 56 exitSnapshotsValid rejects each malformed shape" {
    var instrs = [_]ir.IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // 0
        .{ .op = .mul, .a = 0, .b = 0, .ord = 1 }, // 1
        .{ .op = .guard_int, .a = 0, .ord = 1 }, // 2
        .{ .op = .loop }, // 3
    };
    const Case = struct { snaps: [1]trace_snapshot.Snapshot, slots: [1]trace_snapshot.SnapshotSlot, by_ord: [2]ir.SnapIdx, regs: u16 = 4, guest: [3]bytecode.Instr = @splat(bytecode.Instr.opAB(.ret, 0, 1)) };
    const good: Case = .{
        .snaps = .{.{ .resume_pc = 1, .slots_begin = 0, .slots_len = 1, .register_count = 4 }},
        .slots = .{.{ .slot = 2, .ref = 1 }},
        .by_ord = .{ 0, 1 },
    };
    const S = struct {
        fn check(ins: []const ir.IrInstr, cs: Case) bool {
            var c = cs;
            return finalizer.exitSnapshotsValid(ins, .{ .snapshots = &c.snaps, .snapshot_slots = &c.slots }, &c.by_ord, c.regs, &c.guest);
        }
    };
    try std.testing.expect(S.check(&instrs, good));

    var bad = good;
    bad.snaps[0].top = 1;
    try std.testing.expect(!S.check(&instrs, bad)); // stale on a fixed return
    bad.guest[1] = bytecode.Instr.opAB(.ret, 0, bytecode.all_results);
    try std.testing.expect(S.check(&instrs, bad)); // empty result, not absent
    bad.snaps[0].top = 0;
    try std.testing.expect(!S.check(&instrs, bad));
    bad = good;
    bad.snaps[0].resume_pc = 3; // outside the anchor proto's code
    try std.testing.expect(!S.check(&instrs, bad));
    bad = good;
    bad.snaps[0].register_count = 5; // not the anchor window width
    bad.regs = 4;
    try std.testing.expect(!S.check(&instrs, bad));
    bad = good;
    bad.slots[0].slot = 4; // slot outside the window
    try std.testing.expect(!S.check(&instrs, bad));
    bad = good;
    bad.slots[0].ref = 9; // ref outside the stream
    try std.testing.expect(!S.check(&instrs, bad));
    bad = good;
    bad.slots[0].ref = 2; // ref is the guard itself: not defined at its exit
    try std.testing.expect(!S.check(&instrs, bad));
    bad = good;
    bad.by_ord[0] = 1; // ordinal 0 must mean "none"
    try std.testing.expect(!S.check(&instrs, bad));
    bad = good;
    bad.by_ord[1] = 2; // names a record that does not exist
    try std.testing.expect(!S.check(&instrs, bad));
    bad = good;
    bad.snaps[0].slots_len = 2; // vector runs past the flat array
    try std.testing.expect(!S.check(&instrs, bad));

    // An instruction whose ordinal is past the table.
    instrs[1].ord = 2;
    try std.testing.expect(!S.check(&instrs, good));
    instrs[1].ord = 1;
    // An empty ordinal table is invalid (it always holds ordinal 0).
    try std.testing.expect(!finalizer.exitSnapshotsValid(&instrs, .{ .snapshots = &.{}, .snapshot_slots = &.{} }, &.{}, 4, &good.guest));
}

/// Which of `slots` the dead-φ filter keeps for `scratch`, as a bitmask.
fn keptPhis(scratch: *const Scratch, slots: u16) u64 {
    var buf: [finalizer.PHI_LIVE_WORDS]u64 = undefined;
    const live = finalizer.phiLiveRow(scratch, &buf);
    var kept: u64 = 0;
    for (0..slots) |s| {
        if (finalizer.phiWritebackKept(scratch, @intCast(s), live)) kept |= @as(u64, 1) << @intCast(s);
    }
    return kept;
}

test "doc 61 §5 site 2: the dead-φ filter keeps what some resume pc reads, only on a maskable proto" {
    const gpa = std.testing.allocator;
    // pc 0 is the anchor, pc 1 a numeric `for_loop` whose loop-done exit
    // the trace records, pc 2 the post-loop pc, pc 3 a `.link` target. R0
    // is read at entry; R1 is live at the anchor, R5 only at the `for_loop`
    // (its operands and the body), R2 only after the loop, R3 only at the
    // link target, R4 nowhere.
    var bc = [_]bytecode.Instr{ bytecode.Instr.op0(.halt), bytecode.Instr.opAx(.for_loop, 0, 0), bytecode.Instr.op0(.halt), bytecode.Instr.op0(.halt) };
    const bits = [_]u64{ 0b000010, 0b100000, 0b000100, 0b001000 };
    var proto: bytecode.Proto = .{ .code = &bc, .name = "phi-live", .id = 61, .num_registers = 6, .reg_live = .{ .words = 1, .bits = &bits }, .maskable = true };
    var scratch: Scratch = .{ .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, .anchor_num_registers = proto.num_registers };
    defer scratch.deinit(gpa);
    try scratch.entry_slots.append(gpa, 0);
    try std.testing.expectEqual(@as(u64, 0b000011), keptPhis(&scratch, 6));

    // A loop-done `guard_true` adds its exit pc's row: the linked flush
    // writes the φ set and resumes after the loop.
    const loop_done: types.ExitProvenance = .{ .guard = .{ .source_proto_id = proto.id, .source_pc = 1, .role = .loop_done, .operand = .a, .polarity = .taken } };
    try scratch.instrs.append(gpa, .{ .op = .guard_true, .aux = 2 });
    try scratch.exit_prov.append(gpa, loop_done);
    try std.testing.expectEqual(@as(u64, 0b000111), keptPhis(&scratch, 6));
    // An inlined callee's loop-done does not resume in this frame.
    scratch.exit_prov.items[0].?.guard.inline_depth = 1;
    try std.testing.expectEqual(@as(u64, 0b000011), keptPhis(&scratch, 6));
    scratch.exit_prov.items[0] = loop_done;
    // A zero-trip skip (`guard_false`) fails into the loop, a coarse exit.
    scratch.instrs.items[0].op = .guard_false;
    try std.testing.expectEqual(@as(u64, 0b000011), keptPhis(&scratch, 6));
    scratch.instrs.items[0].op = .guard_true;

    // A `.link` close resumes at its target instead of the anchor.
    scratch.link_target = 3;
    try std.testing.expectEqual(@as(u64, 0b001101), keptPhis(&scratch, 6));
    scratch.link_target = null;

    // An allocating trace filters exactly like this one: masking keeps its
    // roots tier-identical (doc 61 §9b, retiring doc 24 D3's full flush).
    scratch.alloc_count = 1;
    try std.testing.expectEqual(@as(u64, 0b000111), keptPhis(&scratch, 6));
    // A precise recording loads every window slot at entry, so every φ is
    // an entry slot and stays.
    const before = scratch.entry_slots.items.len;
    for (1..6) |slot| try scratch.entry_slots.append(gpa, @intCast(slot));
    try std.testing.expectEqual(@as(u64, 0b111111), keptPhis(&scratch, 6));
    scratch.entry_slots.shrinkRetainingCapacity(before);
    scratch.alloc_count = 0;

    // Every φ stays when the frame is rooted whole or the trace is a
    // one-shot head (doc 44).
    proto.maskable = false;
    try std.testing.expectEqual(@as(u64, 0b111111), keptPhis(&scratch, 6));
    proto.maskable = true;
    scratch.terminal_close = .{ .kind = .return_interp, .resume_pc = 0 };
    try std.testing.expectEqual(@as(u64, 0b111111), keptPhis(&scratch, 6));
}

test "doc 89 §6.19 E10: a framed trace writes back no slot of the frames it started in" {
    // A root window of two registers, and slots read at entry on both sides
    // of its end: a read keeps slot 1, and no read or missing row keeps
    // slots 2 and 3, whose frame is gone at the `.link`.
    const gpa = std.testing.allocator;
    var entry_slots: std.ArrayListUnmanaged(u16) = .empty;
    defer entry_slots.deinit(gpa);
    try entry_slots.appendSlice(gpa, &.{ 1, 2 });
    const rec = .{ .root_num_registers = @as(u16, 2), .anchor_num_registers = @as(u16, 8), .entry_slots = entry_slots };
    const dead = [_]u64{0};
    try std.testing.expect(!finalizer.phiWritebackKept(&rec, 0, &dead));
    try std.testing.expect(finalizer.phiWritebackKept(&rec, 0, null));
    try std.testing.expect(finalizer.phiWritebackKept(&rec, 1, &dead));
    try std.testing.expect(!finalizer.phiWritebackKept(&rec, 2, &dead));
    try std.testing.expect(!finalizer.phiWritebackKept(&rec, 3, null));
}

test "doc 61 §5 site 2: a branch whose deopt crosses a for_loop keeps the slots a composite bridge takes from E" {
    const gpa = std.testing.allocator;
    // pc 1's `jmp_if_false` falls through to pc 2 or jumps to the
    // `for_loop` at pc 3 (base R2), whose continue edge returns to pc 1. No
    // register is live anywhere; R0 is read at entry.
    var bc = [_]bytecode.Instr{
        bytecode.Instr.op0(.halt),
        bytecode.Instr.opAx(.jmp_if_false, 0, 1),
        bytecode.Instr.op0(.halt),
        bytecode.Instr.opAx(.for_loop, 2, -3),
    };
    const bits = [_]u64{ 0, 0, 0, 0 };
    var proto: bytecode.Proto = .{ .code = &bc, .name = "phi-bridge", .id = 63, .num_registers = 6, .reg_live = .{ .words = 1, .bits = &bits }, .maskable = true };
    var scratch: Scratch = .{ .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, .anchor_num_registers = proto.num_registers };
    defer scratch.deinit(gpa);
    try scratch.entry_slots.append(gpa, 0);
    const branch: types.ExitProvenance = .{ .guard = .{ .source_proto_id = proto.id, .source_pc = 1, .role = .branch_cond, .operand = .a, .polarity = .fallthrough } };
    try scratch.instrs.append(gpa, .{ .op = .guard_false, .aux = 2 });
    try scratch.exit_prov.append(gpa, branch);

    // Recorded falling through, the guard fails onto the jump edge, across
    // the `for_loop`: R2 (index) and R5 (loop variable) are kept.
    try std.testing.expectEqual(@as(u64, 0b100101), keptPhis(&scratch, 6));
    // Recorded jumping, it fails onto pc 2, which crosses nothing.
    scratch.exit_prov.items[0].?.guard.polarity = .taken;
    try std.testing.expectEqual(@as(u64, 0b000001), keptPhis(&scratch, 6));
    scratch.exit_prov.items[0] = branch;
    // The walk declines at the trace's own anchor before reaching the loop.
    scratch.anchor.pc = 3;
    try std.testing.expectEqual(@as(u64, 0b000001), keptPhis(&scratch, 6));
    scratch.anchor.pc = 0;
    // An inlined callee's branch does not walk this frame's code.
    scratch.exit_prov.items[0].?.guard.inline_depth = 1;
    try std.testing.expectEqual(@as(u64, 0b000001), keptPhis(&scratch, 6));
}

test "doc 61 §5 site 2: the dead-φ filter has no width cap" {
    // A 300-register frame (five row words): R299 dead at the anchor is
    // dropped, R0 live is kept.
    const gpa = std.testing.allocator;
    var bc = [_]bytecode.Instr{bytecode.Instr.op0(.halt)};
    var bits: [5]u64 = @splat(0);
    bits[0] = 1;
    const proto: bytecode.Proto = .{ .code = &bc, .name = "wide", .id = 62, .num_registers = 300, .reg_live = .{ .words = 5, .bits = &bits }, .maskable = true };
    var scratch: Scratch = .{ .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, .anchor_num_registers = proto.num_registers };
    defer scratch.deinit(gpa);
    var buf: [finalizer.PHI_LIVE_WORDS]u64 = undefined;
    const live = finalizer.phiLiveRow(&scratch, &buf);
    try std.testing.expect(finalizer.phiWritebackKept(&scratch, 0, live));
    try std.testing.expect(!finalizer.phiWritebackKept(&scratch, 299, live));
}

// ---------------------------------------------------------------------------
// Doc 63 §5.2: host calls and coherent snapshots through finalize
// ---------------------------------------------------------------------------

/// A three-register window and a call at B = 1: `r0 = r0(r1)`.
const host_b: u32 = 1;
const host_site: ir.HostCallSite = .{ .a = 0, .nargs = 1, .nwanted = 1, .b_pc = host_b };

/// The well-formed run, all of bytecode ordinal 1, records S_B = 1 (it
/// restores r2 from %0, so a restore is visible), C_B = 2, C_B1 = 3:
///   %0..%2 slot_load r0..r2 (the prologue: no ordinal), %3 guard_gc (S_B:
///   doc 89 §6.17 P3, the lazy guard a host call takes first),
///   %4 guard_native %0 k0 (S_B), %5 call_host site 0 (C_B),
///   %6 guard_host_epoch site 0 (C_B1), %7 host_result site 0 [0] (C_B1).
const host_instrs = [_]ir.IrInstr{
    .{ .op = .slot_load, .aux = 0 },
    .{ .op = .slot_load, .aux = 1 },
    .{ .op = .slot_load, .aux = 2 },
    .{ .op = .guard_gc, .snap = 1, .ord = 1 },
    .{ .op = .guard_native, .a = 0, .aux = 0, .snap = 1, .ord = 1 },
    .{ .op = .call_host, .a = 0, .snap = 2, .ord = 1 },
    .{ .op = .guard_host_epoch, .a = 0, .snap = 3, .ord = 1 },
    .{ .op = .host_result, .a = 0, .aux = 0, .ty = .int, .snap = 3, .ord = 1 },
};

const host_snaps = [_]trace_snapshot.Snapshot{
    .{ .resume_pc = host_b, .slots_begin = 0, .slots_len = 1, .register_count = 3 },
    .{ .resume_pc = host_b, .slots_begin = 0, .slots_len = 0, .register_count = 3, .coherent = true },
    .{ .resume_pc = host_b + 1, .slots_begin = 0, .slots_len = 0, .register_count = 3, .coherent = true, .post = true },
};

fn hostScratch(gpa: std.mem.Allocator, scratch: *Scratch, proto: *const bytecode.Proto) !void {
    try scratch.instrs.appendSlice(gpa, &host_instrs);
    try scratch.consts.append(gpa, Value.int(0));
    try scratch.host_sites.append(gpa, host_site);
    scratch.anchor = .{ .proto = proto, .pc = 0, .proto_id = proto.id };
    scratch.anchor_num_registers = 3;
    scratch.precise = true;
    scratch.guard_gc_ref = 3;
    scratch.snap_builder = trace_snapshot.Builder.init(gpa, .{});
    scratch.snap_builder_init = true;
    try std.testing.expectEqual(@as(ir.SnapIdx, 1), try scratch.snap_builder.addSparse(host_b, 3, &.{.{ .slot = 2, .ref = 0 }}));
    try std.testing.expectEqual(@as(ir.SnapIdx, 2), try scratch.snap_builder.addCoherent(host_b, 3, false));
    try std.testing.expectEqual(@as(ir.SnapIdx, 3), try scratch.snap_builder.addCoherent(host_b + 1, 3, true));
    // The host bytecode's boundary record is S_B.
    scratch.cur_ord = 1;
    try scratch.exit_snap_by_ord.appendSlice(gpa, &.{ 0, 1 });
}

fn hostProto() bytecode.Proto {
    return .{ .code = &exit_proto_code, .name = "host-finalize", .id = 63, .num_registers = 3 };
}

test "doc 63 finalize: a well-formed host run commits with its sites and coherent snapshots" {
    const gpa = std.testing.allocator;
    const proto = hostProto();
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    try hostScratch(gpa, &scratch, &proto);
    defer scratch.snap_builder.deinit();
    var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
    defer candidate.deinit(gpa);
    const c = candidate.getCode().?;
    try std.testing.expect(c.inline_effects);
    try std.testing.expectEqualSlices(ir.HostCallSite, &.{host_site}, c.host_sites);
    try std.testing.expectEqual(@as(usize, 3), c.exit_snapshots.len);
    try std.testing.expect(!c.exit_snapshots[0].coherent);
    try std.testing.expect(c.exit_snapshots[1].coherent and c.exit_snapshots[2].coherent);
    try std.testing.expect(c.exit_snapshots[2].post and !c.exit_snapshots[1].post);
    // The code owns its copy of the sites.
    scratch.host_sites.items[0].b_pc = 99;
    try std.testing.expectEqual(host_b, c.host_sites[0].b_pc);
}

test "doc 63 finalize: the placement rule rejects each malformed host run" {
    // The well-formed run passes; each case breaks exactly one clause.
    try std.testing.expect(finalizer.hostPlacementValid(&host_instrs, &host_snaps, &.{host_site}));

    const Case = struct { name: []const u8, at: ?usize = null, ins: ir.IrInstr = undefined, site: ir.HostCallSite = host_site, extra_site: bool = false, snap_at: ?usize = null, snap: trace_snapshot.Snapshot = undefined };
    const cases = [_]Case{
        .{ .name = "coherent snapshot on a non-host op", .at = 4, .ins = .{ .op = .guard_native, .a = 0, .aux = 0, .snap = 2 } },
        .{ .name = "call_host without guard_native", .at = 4, .ins = .{ .op = .guard_int, .a = 0, .snap = 1 } },
        .{ .name = "call_host through a full snapshot", .at = 5, .ins = .{ .op = .call_host, .a = 0, .snap = 1 } },
        .{ .name = "call_host's coherent snapshot resumes at B + 1", .at = 5, .ins = .{ .op = .call_host, .a = 0, .snap = 3 } },
        .{ .name = "epoch guard resumes at B", .at = 6, .ins = .{ .op = .guard_host_epoch, .a = 0, .snap = 2 } },
        .{ .name = "epoch guard missing", .at = 6, .ins = .{ .op = .host_result, .a = 0, .aux = 0, .ty = .int, .snap = 3 } },
        .{ .name = "result of unknown type", .at = 7, .ins = .{ .op = .host_result, .a = 0, .aux = 0, .ty = .unknown, .snap = 3 } },
        .{ .name = "result out of order", .at = 7, .ins = .{ .op = .host_result, .a = 0, .aux = 1, .ty = .int, .snap = 3 } },
        .{ .name = "result names another site", .at = 7, .ins = .{ .op = .host_result, .a = 1, .aux = 0, .ty = .int, .snap = 3 } },
        .{ .name = "call names a site out of order", .at = 5, .ins = .{ .op = .call_host, .a = 1, .snap = 2 } },
        .{ .name = "fewer results than wanted", .site = .{ .a = 0, .nargs = 1, .nwanted = 2, .b_pc = host_b } },
        .{ .name = "S_B does not resume at B", .site = .{ .a = 0, .nargs = 1, .nwanted = 1, .b_pc = 0 } },
        .{ .name = "arguments overrun the window", .site = .{ .a = 1, .nargs = 2, .nwanted = 1, .b_pc = host_b } },
        .{ .name = "results overrun the window", .site = .{ .a = 2, .nargs = 0, .nwanted = 2, .b_pc = host_b } },
        .{ .name = "a site no call names", .extra_site = true },
        .{ .name = "guard_native's snapshot is coherent", .snap_at = 0, .snap = .{ .resume_pc = host_b, .slots_begin = 0, .slots_len = 0, .register_count = 3, .coherent = true } },
    };
    for (cases) |c| {
        var instrs = host_instrs;
        if (c.at) |at| instrs[at] = c.ins;
        var snaps = host_snaps;
        if (c.snap_at) |at| snaps[at] = c.snap;
        const sites = [_]ir.HostCallSite{ c.site, host_site };
        const n_sites: usize = if (c.extra_site) 2 else 1;
        if (finalizer.hostPlacementValid(&instrs, &snaps, sites[0..n_sites])) {
            std.debug.print("accepted: {s}\n", .{c.name});
            return error.TestUnexpectedResult;
        }
    }

    // A stray coherent exit after the run: an ordinary guard through C_B1.
    var tail: [host_instrs.len + 1]ir.IrInstr = undefined;
    @memcpy(tail[0..host_instrs.len], &host_instrs);
    tail[host_instrs.len] = .{ .op = .guard_int, .a = 7, .snap = 3 };
    try std.testing.expect(!finalizer.hostPlacementValid(&tail, &host_snaps, &.{host_site}));
}

test "doc 63 tier-1a: until Phase 2c a host run fails closed at guard_native, through S_B" {
    const gpa = std.testing.allocator;
    const proto = hostProto();
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    try hostScratch(gpa, &scratch, &proto);
    defer scratch.snap_builder.deinit();
    var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
    defer candidate.deinit(gpa);
    const c = candidate.getCode().?;

    // A heap, so the `guard_gc` before the call passes.
    var heap = @import("gc.zig").Heap.init(gpa);
    defer heap.deinit();
    var regs = [_]Value{ Value.int(10), Value.int(20), Value.int(30) };
    var values: [16]Value = undefined;
    const r = @import("irinterp.zig").executeValuesCtx(.{ .heap = &heap }, c, &regs, values[0..c.instrs.len]);
    // The exit is the guard, before the call: a full precise resume at B,
    // so tier-0 makes the call itself, once.
    try std.testing.expectEqual(@import("trace_exec.zig").ExitReason.committed, r.exit_reason);
    try std.testing.expectEqual(@as(u32, 4), r.exit_instr);
    try std.testing.expectEqual(@as(u32, 1), r.snapshot_id);
    try std.testing.expectEqual(@as(u32, 0), r.runtime_error);
    try std.testing.expectEqual(host_b, c.exit_snapshots[r.snapshot_id - 1].resume_pc);
    // S_B was restored: r2 now holds %0's value.
    try std.testing.expectEqual(@as(i64, 10), regs[2].asInt());
    try std.testing.expectEqual(@as(i64, 20), regs[1].asInt());
}

test "doc 63 native admission: host runs stay on tier-1a, and only host ops take coherent snapshots" {
    const nativegen = @import("nativegen.zig");
    if (!nativegen.is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const proto = hostProto();
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    try hostScratch(gpa, &scratch, &proto);
    defer scratch.snap_builder.deinit();
    var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
    defer candidate.deinit(gpa);
    const c = candidate.getCode().?;
    // Host ops are lowered from Phase 3. (The control at the end shows the
    // same trace shape compiles without them.)
    // A precise body's `guard_gc` needs a heap to compile at all, and its
    // exits the arena's restore trampoline.
    var heap = @import("gc.zig").Heap.init(gpa);
    defer heap.deinit();
    var arena = @import("nativegen_mcode.zig").McodeArena.init(gpa);
    defer arena.deinit();
    try std.testing.expect(nativegen.compileInto(gpa, &arena, c, 0, null, &heap) == null);

    // A coherent snapshot on any other op is refused even without host ops
    // (a hand-built trace that skipped finalize): `guard_int %0` through C_B1.
    // Nothing allocates and no host site is left, so there is no `guard_gc`
    // (doc 89 §6.17 P3).
    var instrs = [_]ir.IrInstr{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .slot_load, .aux = 1 },
        .{ .op = .slot_load, .aux = 2 },
        .{ .op = .guard_int, .a = 0, .snap = 3 },
        .{ .op = .loop },
    };
    var stray = c.*;
    stray.instrs = &instrs;
    stray.host_sites = &.{};
    try std.testing.expect(nativegen.compileInto(gpa, &arena, &stray, 0, null, &heap) == null);
    // Control: the same guard through S_B compiles. Its r1 and r2 are dead
    // loads, so this also pins the allocator's debug check skipping their
    // undefined homes.
    instrs[3].snap = 1;
    var ct = nativegen.compileInto(gpa, &arena, &stray, 0, null, &heap) orelse return error.NativeBailedUnexpectedly;
    ct.deinit();

    // Doc 89 §6.17 P3: admission keeps finalize's guard-first rule too. A
    // `tnew` ahead of its `guard_gc` (bound 1, the bytecode's record) is
    // refused; the same two ops in the other order compile.
    var alloc_instrs = [_]ir.IrInstr{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .slot_load, .aux = 1 },
        .{ .op = .slot_load, .aux = 2 },
        .{ .op = .tnew, .ty = .heap, .snap = 1, .ord = 1 },
        .{ .op = .guard_gc, .aux = 1, .snap = 1, .ord = 1 },
        .{ .op = .loop },
    };
    var alloc_page = c.*;
    alloc_page.instrs = &alloc_instrs;
    alloc_page.host_sites = &.{};
    try std.testing.expect(nativegen.compileInto(gpa, &arena, &alloc_page, 0, null, &heap) == null);
    std.mem.swap(ir.IrInstr, &alloc_instrs[3], &alloc_instrs[4]);
    var ct2 = nativegen.compileInto(gpa, &arena, &alloc_page, 0, null, &heap) orelse return error.NativeBailedUnexpectedly;
    ct2.deinit();

    // And finalize's own-effect rule: a guard resuming at S_B, the `tnew`'s
    // own boundary, after the `tnew` is refused (resuming would allocate
    // twice); the same guard ahead of the `tnew` compiles.
    try std.testing.expect(c.inline_effects and !c.exit_snapshots[0].post);
    var own_instrs = [_]ir.IrInstr{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .slot_load, .aux = 1 },
        .{ .op = .slot_load, .aux = 2 },
        .{ .op = .guard_gc, .aux = 1, .snap = 1, .ord = 1 },
        .{ .op = .tnew, .ty = .heap, .snap = 1, .ord = 1 },
        .{ .op = .guard_int, .a = 0, .snap = 1, .ord = 1 },
        .{ .op = .loop },
    };
    var own_page = c.*;
    own_page.instrs = &own_instrs;
    own_page.host_sites = &.{};
    try std.testing.expect(nativegen.compileInto(gpa, &arena, &own_page, 0, null, &heap) == null);
    std.mem.swap(ir.IrInstr, &own_instrs[4], &own_instrs[5]);
    var ct3 = nativegen.compileInto(gpa, &arena, &own_page, 0, null, &heap) orelse return error.NativeBailedUnexpectedly;
    ct3.deinit();
}

test "doc 63 finalize: placement and site-ownership failures refuse the candidate" {
    const gpa = std.testing.allocator;
    const proto = hostProto();
    {
        // A precise recording whose run breaks the rule.
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        try hostScratch(gpa, &scratch, &proto);
        defer scratch.snap_builder.deinit();
        scratch.instrs.items[6].snap = 2; // the epoch guard resumes at B
        try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &scratch, .{ .optimize = false }));
    }
    {
        // Doc 89 §6.17 P3: a run with no `guard_gc` before its call (the
        // guard replaced by a second load).
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        try hostScratch(gpa, &scratch, &proto);
        defer scratch.snap_builder.deinit();
        scratch.instrs.items[3] = .{ .op = .slot_load, .aux = 0 };
        scratch.guard_gc_ref = null;
        try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &scratch, .{ .optimize = false }));
    }
    {
        // Doc 89 §6.17 P3: an allocation with no `guard_gc` before it, and
        // no host site: three loads, then a `tnew` in bytecode
        // ordinal 1 with its record. Refused for the allocation alone.
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        try scratch.instrs.appendSlice(gpa, host_instrs[0..3]);
        try scratch.instrs.append(gpa, .{ .op = .tnew, .ty = .heap, .snap = 1, .ord = 1 });
        scratch.anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
        scratch.anchor_num_registers = 3;
        scratch.precise = true;
        scratch.alloc_count = 1;
        scratch.snap_builder = trace_snapshot.Builder.init(gpa, .{});
        scratch.snap_builder_init = true;
        defer scratch.snap_builder.deinit();
        try std.testing.expectEqual(@as(ir.SnapIdx, 1), try scratch.snap_builder.addSparse(host_b, 3, &.{.{ .slot = 2, .ref = 0 }}));
        scratch.cur_ord = 1;
        try scratch.exit_snap_by_ord.appendSlice(gpa, &.{ 0, 1 });
        try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &scratch, .{ .optimize = false }));
    }
    {
        // Doc 89 §6.17 P3: the lazy `guard_gc` is a body exit site, so one
        // with an ordinal and no record is refused like any other.
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        try hostScratch(gpa, &scratch, &proto);
        defer scratch.snap_builder.deinit();
        scratch.instrs.items[3].snap = 0;
        try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &scratch, .{ .optimize = false }));
    }
    {
        // Host sites on an ordinary recording.
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        try scratch.host_sites.append(gpa, host_site);
        try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &scratch, .{ .optimize = false }));
    }
}

test "doc 89 §6.17 P3: an inline-effects recording with a guard, or a declining helper, after an own effect is refused" {
    const gpa = std.testing.allocator;
    const proto = hostProto();
    // %0..%2 slot_load r0..r2, %3 guard_gc (bound 1), %4 tnew, then %5 in
    // the same bytecode (ordinal 1, its boundary record 1, or record 2,
    // which resumes past it).
    const Case = struct { op: ir.IrInstr, ok: bool };
    const cases = [_]Case{
        // A guard after the `tnew`: its record would make the table again.
        .{ .op = .{ .op = .guard_int, .a = 0, .snap = 1, .ord = 1 }, .ok = false },
        // A helper that declines (resumes): the same.
        .{ .op = .{ .op = .tinsert, .a = 4, .b = 0, .snap = 1, .ord = 1 }, .ok = false },
        // A raise-only op: nothing runs again.
        .{ .op = .{ .op = .tset, .a = 4, .b = 0, .aux = 1, .snap = 1, .ord = 1 }, .ok = true },
        // A guard whose record resumes past the bytecode.
        .{ .op = .{ .op = .guard_int, .a = 0, .snap = 2, .ord = 1 }, .ok = true },
    };
    for (cases) |case| {
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        try scratch.instrs.appendSlice(gpa, host_instrs[0..4]);
        try scratch.instrs.append(gpa, .{ .op = .tnew, .ty = .heap, .snap = 1, .ord = 1 });
        try scratch.instrs.append(gpa, case.op);
        scratch.anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
        scratch.anchor_num_registers = 3;
        scratch.precise = true;
        scratch.alloc_count = 1;
        scratch.guard_gc_ref = 3;
        scratch.snap_builder = trace_snapshot.Builder.init(gpa, .{});
        scratch.snap_builder_init = true;
        defer scratch.snap_builder.deinit();
        try std.testing.expectEqual(@as(ir.SnapIdx, 1), try scratch.snap_builder.addSparse(host_b, 3, &.{.{ .slot = 2, .ref = 0 }}));
        try std.testing.expectEqual(@as(ir.SnapIdx, 2), try scratch.snap_builder.addSparseExt(host_b + 1, 3, &.{.{ .slot = 2, .ref = 0 }}, true));
        scratch.cur_ord = 1;
        try scratch.exit_snap_by_ord.appendSlice(gpa, &.{ 0, 1 });
        if (case.ok) {
            var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
            candidate.deinit(gpa);
        } else {
            try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &scratch, .{ .optimize = false }));
        }
    }
}

test "doc 89 §6.17 P1: a precise candidate with a record-less body exit site is refused" {
    const gpa = std.testing.allocator;
    const proto = hostProto();
    // %0..%2 slot_load r0..r2 (pre-body: no ordinal, no record), %3
    // guard_gc and %4 tnew in bytecode ordinal 1; the guard keeps its
    // record either way, so the refusal is the `tnew`'s.
    inline for (.{ true, false }) |with_record| {
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        try scratch.instrs.appendSlice(gpa, host_instrs[0..4]);
        try scratch.instrs.append(gpa, .{ .op = .tnew, .ty = .heap, .snap = if (with_record) 1 else 0, .ord = 1 });
        scratch.anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
        scratch.anchor_num_registers = 3;
        scratch.precise = true;
        scratch.guard_gc_ref = 3;
        scratch.alloc_count = 1;
        scratch.snap_builder = trace_snapshot.Builder.init(gpa, .{});
        scratch.snap_builder_init = true;
        defer scratch.snap_builder.deinit();
        try std.testing.expectEqual(@as(ir.SnapIdx, 1), try scratch.snap_builder.addSparse(host_b, 3, &.{.{ .slot = 2, .ref = 0 }}));
        scratch.cur_ord = 1;
        try scratch.exit_snap_by_ord.appendSlice(gpa, &.{ 0, 1 });
        if (with_record) {
            var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
            defer candidate.deinit(gpa);
            const c = candidate.getCode().?;
            try std.testing.expect(c.inline_effects);
            try std.testing.expectEqual(@as(usize, 1), c.exit_snapshots.len);
        } else {
            try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &scratch, .{ .optimize = false }));
        }
    }
}

test "doc 89 §6.17 P2: an inline-effects candidate whose shape cannot commit is refused, not handed to entry replay" {
    // The recording of the test above with its records in place, at a
    // head anchor and closed as a loop: a one-shot anchor needs a
    // `.terminal` tail to commit. Falling back to entry replay would run
    // the `tnew` again, so finalize fails and the recording aborts.
    const gpa = std.testing.allocator;
    const proto = hostProto();
    inline for (.{ @as(u32, 0), code.FUNC_HEAD_PC }) |anchor_pc| {
        var scratch: Scratch = .{};
        defer scratch.deinit(gpa);
        try scratch.instrs.appendSlice(gpa, host_instrs[0..4]);
        try scratch.instrs.append(gpa, .{ .op = .tnew, .ty = .heap, .snap = 1, .ord = 1 });
        scratch.anchor = .{ .proto = &proto, .pc = anchor_pc, .proto_id = proto.id };
        scratch.anchor_num_registers = 3;
        scratch.precise = true;
        scratch.guard_gc_ref = 3;
        scratch.alloc_count = 1;
        scratch.snap_builder = trace_snapshot.Builder.init(gpa, .{});
        scratch.snap_builder_init = true;
        defer scratch.snap_builder.deinit();
        try std.testing.expectEqual(@as(ir.SnapIdx, 1), try scratch.snap_builder.addSparse(host_b, 3, &.{.{ .slot = 2, .ref = 0 }}));
        scratch.cur_ord = 1;
        try scratch.exit_snap_by_ord.appendSlice(gpa, &.{ 0, 1 });
        if (anchor_pc == 0) {
            var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
            defer candidate.deinit(gpa);
            const c = candidate.getCode().?;
            try std.testing.expect(c.inline_effects);
            try std.testing.expectEqual(trace_snapshot.DeoptMode.committed, c.deopt_mode);
        } else {
            try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &scratch, .{ .optimize = false }));
        }
    }
}

// ---------------------------------------------------------------------------
// Doc 63 §5.1 / §5.8: tier-1a runs a finalized host run through its coherent exits
// ---------------------------------------------------------------------------

const irinterp = @import("irinterp.zig");
const trace_exec = @import("trace_exec.zig");
const function = @import("function.zig");
const gc = @import("gc.zig");
const RegWindow = @import("regwindow.zig").RegWindow;

/// The shim tier-1a calls in place of tier-0's host arm: counts its calls,
/// bumps the epoch on one of them, and either returns one result or a status.
const FakeHost = struct {
    calls: u32 = 0,
    result: Value = Value.int(42),
    /// The call that bumps the epoch (0 = none), and the call that fails.
    bump_at: u32 = 0,
    status_at: u32 = 0,
    status: u32 = 3,
    heap: *gc.Heap = undefined,

    fn run(ctx: *anyopaque, record: *anyopaque, site: u32, regs: RegWindow) u32 {
        _ = record;
        std.debug.assert(site == 0);
        const self: *FakeHost = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.calls == self.bump_at) self.heap.host_epoch += 1;
        if (self.calls == self.status_at) return self.status;
        regs.set(host_site.a, self.result);
        return 0;
    }
};

fn nopNative(ctx: *anyopaque, args: []const Value) anyerror!Value {
    _ = ctx;
    _ = args;
    return Value.nil();
}

/// Finalizes the well-formed host run with a `loop` closing it, with `callee`
/// as its guarded native, and runs it under tier-1a. `host` is the shim the
/// dispatcher would bind (null: a trace run without one).
fn runHostRun(gpa: std.mem.Allocator, host: ?*FakeHost, callee: *function.Native, regs: RegWindow, values: []Value) !trace_exec.ExecResult {
    const proto = hostProto();
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    try hostScratch(gpa, &scratch, &proto);
    defer scratch.snap_builder.deinit();
    scratch.consts.items[0] = Value.heap(&callee.header);
    var candidate = try finalizer.finalize(gpa, &scratch, .{ .optimize = false });
    defer candidate.deinit(gpa);
    const c = candidate.getCode().?;
    var heap = gc.Heap.init(gpa);
    defer heap.deinit();
    if (host) |h| h.heap = &heap;
    const ctx: irinterp.ExecCtx = .{
        .heap = &heap,
        .host_call = if (host) |h| .{ .ctx = h, .record = @ptrCast(@constCast(c)), .run = &FakeHost.run } else null,
    };
    return irinterp.executeCtx(ctx, c, regs, values);
}

/// A window with `r0` = the callee and `r1`, `r2` = ints, as the trace's
/// `slot_load`s read them.
fn hostWindow(callee: *function.Native, tags: []u8, payloads: []u64) RegWindow {
    const regs = RegWindow.of(tags, payloads);
    regs.set(0, Value.heap(&callee.header));
    regs.set(1, Value.int(1));
    regs.set(2, Value.int(2));
    return regs;
}

test "doc 63 tier-1a: a failing host call exits at call_host as a precise error" {
    const gpa = std.testing.allocator;
    const callee = try function.Native.create(gpa, &nopNative, "host");
    defer callee.destroy(gpa);
    var tags: [4]u8 = @splat(0);
    var payloads: [4]u64 = @splat(0);
    var values: [16]Value = undefined;
    var fake: FakeHost = .{ .status_at = 1 };
    const r = try runHostRun(gpa, &fake, callee, hostWindow(callee, &tags, &payloads), &values);
    try std.testing.expectEqual(@as(u32, 1), fake.calls);
    try std.testing.expectEqual(@as(u32, 5), r.exit_instr); // call_host
    try std.testing.expectEqual(trace_exec.ExitReason.raise, r.exit_reason);
    try std.testing.expectEqual(@as(u32, 3), r.runtime_error);
    try std.testing.expectEqual(@as(usize, 0), r.completed);
}

test "doc 63 tier-1a: guard_native refuses a disturbed native and a run without a shim, before any call" {
    const gpa = std.testing.allocator;
    const callee = try function.Native.create(gpa, &nopNative, "host");
    defer callee.destroy(gpa);
    var values: [16]Value = undefined;
    {
        callee.disturbs = 1;
        defer callee.disturbs = 0;
        var tags: [4]u8 = @splat(0);
        var payloads: [4]u64 = @splat(0);
        var fake: FakeHost = .{};
        const r = try runHostRun(gpa, &fake, callee, hostWindow(callee, &tags, &payloads), &values);
        try std.testing.expectEqual(@as(u32, 0), fake.calls);
        try std.testing.expectEqual(@as(u32, 4), r.exit_instr); // guard_native
        try std.testing.expectEqual(trace_exec.ExitReason.committed, r.exit_reason);
    }
    {
        var tags: [4]u8 = @splat(0);
        var payloads: [4]u64 = @splat(0);
        const r = try runHostRun(gpa, null, callee, hostWindow(callee, &tags, &payloads), &values);
        try std.testing.expectEqual(@as(u32, 4), r.exit_instr);
        try std.testing.expectEqual(trace_exec.ExitReason.committed, r.exit_reason);
    }
}

test "doc 63 tier-1a: a callback that moves the epoch exits at B + 1 with its results in the window" {
    const gpa = std.testing.allocator;
    const callee = try function.Native.create(gpa, &nopNative, "host");
    defer callee.destroy(gpa);
    var tags: [4]u8 = @splat(0);
    var payloads: [4]u64 = @splat(0);
    var values: [16]Value = undefined;
    var fake: FakeHost = .{ .bump_at = 1 };
    const r = try runHostRun(gpa, &fake, callee, hostWindow(callee, &tags, &payloads), &values);
    try std.testing.expectEqual(@as(u32, 1), fake.calls);
    try std.testing.expectEqual(@as(u32, 6), r.exit_instr); // guard_host_epoch
    try std.testing.expectEqual(trace_exec.ExitReason.committed, r.exit_reason);
    try std.testing.expectEqual(@as(u32, 3), r.snapshot_id); // C_B1
    try std.testing.expectEqual(Value.int(42), RegWindow.of(&tags, &payloads).get(0));
}

test "doc 63 tier-1a: a result of the wrong type exits at B + 1 before it is used" {
    const gpa = std.testing.allocator;
    const callee = try function.Native.create(gpa, &nopNative, "host");
    defer callee.destroy(gpa);
    var tags: [4]u8 = @splat(0);
    var payloads: [4]u64 = @splat(0);
    var values: [16]Value = undefined;
    var fake: FakeHost = .{ .result = Value.float(1.5) };
    const r = try runHostRun(gpa, &fake, callee, hostWindow(callee, &tags, &payloads), &values);
    try std.testing.expectEqual(@as(u32, 1), fake.calls);
    try std.testing.expectEqual(@as(u32, 7), r.exit_instr); // host_result
    try std.testing.expectEqual(trace_exec.ExitReason.committed, r.exit_reason);
}
