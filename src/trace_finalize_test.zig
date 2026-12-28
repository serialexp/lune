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
    reg_map: []const SlotBinding = &.{},
    glue_meta: ?code.GlueMeta = null,
    glue_unused_shift: u16 = 0,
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

    const SlotBinding = struct { state: enum { undef, input, def }, ref: ir.Ref };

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

// Doc 89 F2 G1–G4/G7: recording scratch, not a VM mode that manufactures
// invalid guest state. The reserve was 30 slots but only 6 + 10 are used.
const GlueScratch = struct {
    const anchor_code = [_]bytecode.Instr{ halt, halt, halt };
    const parent_code = [_]bytecode.Instr{ halt, halt, halt, halt, halt, call, halt, halt, halt };
    const ancestor_code = [_]bytecode.Instr{ call, halt };
    const leaf_code = [_]bytecode.Instr{ halt, halt, halt, halt };
    const halt = bytecode.Instr.op0(.halt);
    const call = bytecode.Instr.opABC(.call, 0, 0, 1);
    const anchor: bytecode.Proto = .{ .name = "glue anchor", .code = &anchor_code, .id = 891, .num_registers = 3 };
    const parent: bytecode.Proto = .{ .name = "glue middle", .code = &parent_code, .id = 892, .num_registers = 6 };
    const ancestor: bytecode.Proto = .{ .name = "glue ancestor", .code = &ancestor_code, .id = 893, .num_registers = 10 };
    const leaf: bytecode.Proto = .{ .name = "glue temporary push", .code = &leaf_code, .id = 894, .num_registers = 4 };
    const target: bytecode.Proto = .{ .name = "glue link target", .code = &leaf_code, .id = 895, .num_registers = 30 };

    fn closeWithCall(s: *Scratch) void {
        const gm = &s.glue_meta.?;
        gm.push_count = 1;
        gm.target_base_shift = ancestor.num_registers;
        gm.target_proto = &target;
        gm.pushes[0] = .{ .callee_proto = &target, .call_pc = 0, .callee_slot = 0, .ret_dest = 0, .ret_count = 1, .base_off = ancestor.num_registers };
        s.link_kind = .glue_call;
        s.pending_link_provenance.?.link_terminal = .{ .source_proto_id = target.id, .source_pc = 1 };
    }
    const map = blk: {
        var bindings: [15]Scratch.SlotBinding = @splat(.{ .state = .undef, .ref = 0 });
        bindings[14] = .{ .state = .def, .ref = 5 };
        break :blk bindings;
    };
    const body = [_]ir.IrInstr{
        .{ .op = .slot_load, .aux = 32 }, // %0: entry callee r2
        .{ .op = .slot_load, .aux = 33 }, // %1: synthetic seed (also a restore destination)
        .{ .op = .slot_load, .aux = 25 }, // %2: middle caller r1, possibly a closure
        .{ .op = .guard_int, .a = 0, .ord = 1, .snap = 1 },
        .{ .op = .guard_int, .a = 0, .ord = 3, .snap = 2 }, // a pure prefix can replay through one pop
        .{ .op = .add, .a = 0, .b = 1, .ord = 4, .snap = 2 }, // %5: first terminal writeback producer
        .{ .op = .guard_int, .a = 5, .ord = 4, .snap = 2 },
        .{ .op = .guard_int, .a = 5, .ord = 5, .snap = 3 }, // shared, post retarget
        .{ .op = .guard_room, .ord = 6, .snap = 2, .aux = (ir.RoomAux{ .frames = 0, .extent = 8 }).encode() },
        .{ .op = .guard_int, .a = 5, .ord = 7, .snap = 4 },
        .{ .op = .guard_int, .a = 5, .ord = 7, .snap = 5 }, // shared vector AND frame stack
        .{ .op = .guard_int, .a = 5, .ord = 8, .snap = 6 },
    };

    fn init(gpa: std.mem.Allocator, s: *Scratch) !void {
        s.anchor = .{ .proto = &anchor, .pc = 0, .proto_id = anchor.id };
        s.anchor_num_registers = 33;
        s.glue_unused_shift = 14;
        s.glue_meta = .{ .pop_count = 2, .total_pop_shift = 16, .target_base_shift = 0, .target_proto = &ancestor };
        s.glue_meta.?.pops[0] = .{ .parent_proto = &parent, .parent_resume_pc = 6, .shift = 6, .ret_dest = 0, .ret_count = 1 };
        s.glue_meta.?.pops[1] = .{ .parent_proto = &ancestor, .parent_resume_pc = 1, .shift = 10, .ret_dest = 0, .ret_count = 1 };
        s.link_target = 1;
        s.link_kind = .glue_pop;
        s.pending_link_provenance = .{ .link_terminal = .{ .source_proto_id = ancestor.id, .source_pc = 1 } };
        s.reg_map = &map;
        // Finish appends the writeback and link without allocating through
        // its allocator: the fault sweep uses a different GPA from scratch.
        try s.instrs.ensureTotalCapacity(gpa, body.len + 2);
        try s.instrs.appendSlice(gpa, &body);
        try s.entry_slots.appendSlice(gpa, &.{ 32, 25 });
        try s.input_seeds.append(gpa, .{ .kind = .global, .source = 0, .slot = 33 });
        s.snap_builder_init = true;
        s.cur_ord = 8;
        try s.exit_snap_by_ord.appendSlice(gpa, &.{ 0, 1, 0, 2, 2, 2, 2, 4, 6 });
        const b = &s.snap_builder;
        _ = try b.addSparse(1, 3, &.{.{ .slot = 32, .ref = 0 }});
        const middle = try b.addSparse(6, 6, &.{.{ .slot = 26, .ref = 0 }});
        b.records.items[middle - 1].pops = 1;
        _ = try b.addShared(middle, 8, true);
        const pushed = try b.addFramed(2, 4, &.{ .{ .slot = 33, .ref = 0 }, .{ .slot = 37, .ref = 1 } }, false, &.{.{
            .proto = &leaf,
            .proto_id = leaf.id,
            .caller_pc = 6,
            .base_off = 34,
            .closure = 2,
            .ret_dest = 0,
            .ret_count = 1,
        }});
        b.records.items[pushed - 1].pops = 1;
        _ = try b.addShared(pushed, 3, true);
        const bottom = try b.addSparse(1, 10, &.{.{ .slot = 14, .ref = 5 }});
        b.records.items[bottom - 1].pops = 2;
    }

    fn expectCommitted(c: *const code.TraceCode) !void {
        const t = std.testing;
        try t.expectEqual(trace_snapshot.DeoptMode.committed, c.deopt_mode);
        try t.expect(!c.inline_effects);
        try t.expectEqual(@as(usize, 6), c.exit_snapshots.len);
        try t.expectEqual(@as(usize, 1), c.exit_frames.len);
        try t.expectEqual(@as(usize, 5), c.exit_snapshot_slots.len);
        try t.expectEqualSlices(ir.SnapIdx, &.{ 0, 1, 0, 2, 2, 2, 2, 4, 6 }, c.exit_snap_by_ord);
        const Expected = struct { pops: u8, pushes: u8, proto: *const bytecode.Proto, pc: u32, base: u32, extent: u32 };
        const expected = [_]Expected{
            .{ .pops = 0, .pushes = 0, .proto = &anchor, .pc = 1, .base = 16, .extent = 19 },
            .{ .pops = 1, .pushes = 0, .proto = &parent, .pc = 6, .base = 10, .extent = 16 },
            .{ .pops = 1, .pushes = 0, .proto = &parent, .pc = 8, .base = 10, .extent = 16 },
            .{ .pops = 1, .pushes = 1, .proto = &leaf, .pc = 2, .base = 20, .extent = 24 },
            .{ .pops = 1, .pushes = 1, .proto = &leaf, .pc = 3, .base = 20, .extent = 24 },
            .{ .pops = 2, .pushes = 0, .proto = &ancestor, .pc = 1, .base = 0, .extent = 10 },
        };
        for (c.exit_snapshots, expected) |rec, want| {
            const l = rec.leaf(c);
            try t.expectEqual(want.pops, rec.pops);
            try t.expectEqual(want.pushes, rec.frames_len);
            try t.expectEqual(want.pops != 0 or want.pushes != 0, rec.hasMotion());
            try t.expect(l.proto == want.proto);
            try t.expectEqual(want.pc, rec.resume_pc);
            try t.expectEqual(want.base, l.base);
            try t.expectEqual(want.extent, rec.slabExtent(c));
        }
        try t.expectEqual(c.exit_snapshots[1].slots_begin, c.exit_snapshots[2].slots_begin);
        try t.expectEqual(c.exit_snapshots[3].slots_begin, c.exit_snapshots[4].slots_begin);
        try t.expectEqual(c.exit_snapshots[3].frames_begin, c.exit_snapshots[4].frames_begin);
        try t.expectEqual(@as(u32, 20), c.exit_frames[0].base_off);
        try t.expectEqual(@as(u16, 2), c.exit_frames[0].closure);
        for (c.exit_snapshot_slots, [_]u16{ 18, 12, 19, 23, 0 }, [_]ir.Ref{ 0, 0, 0, 1, 5 }) |row, slot, ref| {
            try t.expectEqual(slot, row.slot);
            try t.expectEqual(ref, row.ref);
        }
        // The seed and intermediate destination overlap in this geometry.
        // A separate .glue_call case distinguishes the rebase paths.
        try t.expectEqual(@as(u16, 19), c.inputs[0].slot);
        try t.expectEqual(@as(i32, 19), c.instrs[1].aux);
        try t.expectEqual(@as(i32, 18), c.instrs[0].aux);
        try t.expectEqual(@as(i32, 11), c.instrs[2].aux);
        try t.expectEqualSlices(u16, &.{ 18, 11 }, c.entry_slots);
        try t.expectEqual(@as(usize, body.len + 2), c.instrs.len);
        try t.expectEqual(ir.IrOp.phi, c.instrs[body.len].op);
        try t.expectEqual(5, c.instrs[body.len].b); // The producer itself cannot merge.
        try t.expectEqual(ir.IrOp.link, c.instrs[body.len + 1].op);
        try t.expectEqual(@as(u8, 1), c.glue.?.sequenceCount());
        try t.expectEqual(@as(u8, 0), c.glue.?.push_count);
        try t.expectEqual(std.math.maxInt(u64) - 1, c.glue.?.lastEntrySequence());
        try t.expectEqual(@as(u8, 0), c.exit_snapshots[c.instrs[8].snap - 1].frames_len);
        for (c.instrs[3..body.len], [_]ir.SnapIdx{ 0, 0, 2, 2, 3, 2, 4, 5, 6 }) |ins, si|
            try t.expectEqual(si, ins.snap);
        try t.expect(c.exitReplaysEntry(4)); // ordinal record has a pop; it does NOT authorize motion
        try t.expect(!c.exitReplaysEntry(6));
    }

    fn expectReplay(c: *const code.TraceCode) !void {
        try std.testing.expectEqual(trace_snapshot.DeoptMode.entry_replay, c.deopt_mode);
        for (c.instrs) |ins| try std.testing.expectEqual(@as(ir.SnapIdx, 0), ins.snap);
        try std.testing.expectEqual(@as(u8, 0), c.glue.?.exit_pushes);
        try std.testing.expectEqual(@as(u16, 0), c.glue.?.scratch_end);
    }
};

test "doc 89 F2: finalize one glue link with shared intermediate records and unused reservation" {
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |on| {
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        var candidate = try finalizer.finalize(gpa, &s, .{ .committed_exits = on });
        defer candidate.deinit(gpa);
        // Finalization takes a copy; shared vectors are rebased in owned storage only.
        try std.testing.expectEqual(@as(u16, 37), s.snap_builder.slots.items[3].slot);
        try std.testing.expectEqual(@as(u32, 34), s.snap_builder.frames.items[0].base_off);
        if (on) try GlueScratch.expectCommitted(candidate.getCode().?) else try GlueScratch.expectReplay(candidate.getCode().?);
    }
}

test "doc 89 F2: a malformed glue record refuses the whole conversion" {
    const gpa = std.testing.allocator;
    const Broken = enum {
        pop_prefix,
        coherent,
        slot_below_survivor,
        slot_at_extent,
        slot_vector,
        pc_in_anchor_only,
        pc_in_parent_only,
        wrong_parent_width,
        wrong_leaf_pc,
        caller_pc_at_end,
        push_base_at_survivor,
        push_overlaps_survivor,
        push_overlaps_anchor,
        wrong_link_kind,
        parent_resume_at_end,
        return_outside_parent,
        wrong_shift,
        frame_identity,
        closure_at_use,
        closure_at_ordinal_use,
        value_at_use,
        own_name,
        ordinal_name,
        no_record,
    };
    for (std.enums.values(Broken)) |broken| {
        errdefer std.testing.failPrint("malformed glue case: {s}", .{@tagName(broken)});
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        const b = &s.snap_builder;
        switch (broken) {
            .pop_prefix => b.records.items[1].pops = 3,
            .coherent => {
                b.records.items[1].coherent = true;
                b.records.items[1].slots_len = 0;
            },
            .slot_below_survivor => b.slots.items[1].slot = 23, // rebased 9, B = 10
            .slot_at_extent => b.slots.items[1].slot = 30, // rebased 16, one past the middle window
            .slot_vector => b.records.items[1].slots_len = 5,
            .pc_in_anchor_only => b.records.items[5].resume_pc = 2,
            .pc_in_parent_only => b.records.items[0].resume_pc = 6,
            .wrong_parent_width => b.records.items[1].register_count = 3,
            .wrong_leaf_pc => b.records.items[3].resume_pc = 4,
            .caller_pc_at_end => b.frames.items[0].caller_pc = 9,
            .push_base_at_survivor => b.frames.items[0].base_off = 24,
            .push_overlaps_survivor => {
                b.frames.items[0].base_off = 29; // B=10, width 6; pushed base 15
                // Keep the sparse rows valid for the new extent so only the
                // overlap (not an out-of-bounds slot) can refuse the record.
                b.slots.items[2].slot = 26;
                b.slots.items[3].slot = 32;
            },
            .push_overlaps_anchor => {
                b.records.items[3].pops = 0;
                b.records.items[4].pops = 0;
                b.frames.items[0].caller_pc = 2;
                b.frames.items[0].base_off = 32; // rebased 18; the anchor spans [16, 19)
                b.slots.items[3].slot = 35;
            },
            .wrong_link_kind => s.link_kind = .glue_call, // no terminal pushes
            .parent_resume_at_end => s.glue_meta.?.pops[0].parent_resume_pc = 9,
            .return_outside_parent => s.glue_meta.?.pops[0].ret_dest = 6,
            .wrong_shift => {
                s.glue_meta.?.pops[0].shift = 7;
                s.glue_meta.?.total_pop_shift = 17;
            },
            .frame_identity => b.frames.items[0].proto_id = GlueScratch.parent.id,
            .closure_at_use => b.frames.items[0].closure = 9,
            .closure_at_ordinal_use => {
                // Own records still name valid values. Only the ordinal name
                // points to the push whose closure has not been loaded yet.
                b.frames.items[0].closure = 8;
                s.exit_snap_by_ord.items[4] = 4;
            },
            .value_at_use => b.slots.items[3].ref = 9,
            .own_name => s.instrs.items[10].snap = 7,
            .ordinal_name => s.exit_snap_by_ord.items[7] = 7,
            .no_record => s.instrs.items[8].snap = 0, // guard_room in the body
        }
        var candidate = try finalizer.finalize(gpa, &s, .{});
        defer candidate.deinit(gpa);
        const c = candidate.getCode().?;
        try GlueScratch.expectReplay(c);
        try std.testing.expectEqual(ir.IrOp.link, c.instrs[c.instrs.len - 1].op);
        if (broken != .no_record) {
            try std.testing.expectEqual(@as(usize, 0), c.exit_snapshots.len);
            try std.testing.expectEqual(@as(usize, 0), c.exit_frames.len);
            try std.testing.expectEqual(@as(usize, 0), c.exit_snapshot_slots.len);
            try std.testing.expectEqual(@as(usize, 0), c.exit_snap_by_ord.len);
        }
    }
}

test "doc 89 F2: glue finalization allocation faults never leave a partly committed page" {
    const gpa = std.testing.allocator;
    var count: std.testing.FailingAllocator = .init(gpa, .{});
    {
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        var candidate = try finalizer.finalize(count.allocator(), &s, .{});
        defer candidate.deinit(count.allocator());
        try GlueScratch.expectCommitted(candidate.getCode().?);
    }
    var replay = false;
    var memo_miss = false;
    for (0..count.allocations) |i| {
        errdefer std.testing.failPrint("glue allocation fault: {d}", .{i});
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = i });
        const fault = failing.allocator();
        {
            var candidate = finalizer.finalize(fault, &s, .{}) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expect(failing.has_induced_failure);
                try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                continue;
            };
            defer candidate.deinit(fault);
            const c = candidate.getCode().?;
            if (c.deopt_mode == .committed) {
                try GlueScratch.expectCommitted(c);
                if (!c.exit_facts_built) {
                    memo_miss = true;
                    try std.testing.expectEqual(@as(usize, 0), c.exit_facts.len);
                    try std.testing.expect(!c.exitAttachable(6));
                }
            } else {
                replay = true;
                try GlueScratch.expectReplay(c);
            }
            try std.testing.expect(failing.has_induced_failure);
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    try std.testing.expect(replay and memo_miss);
}

test "doc 89 F2: alias and verifier do not allocate seed slots or hide a writer gap" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |gap| {
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        GlueScratch.closeWithCall(&s);
        s.input_seeds.items[0] = .{ .kind = .upvalue_slot_alias, .source = 0, .slot = 14, .callee_slot = 15 };
        try s.input_seeds.append(gpa, .{ .kind = .upvalue_cell, .source = 0, .slot = 33, .callee_slot = 25 });
        try s.input_seeds.append(gpa, .{ .kind = .upvalue_cell, .source = 1, .slot = 33, .callee_slot = 25, .verify = true });
        try s.input_seeds.append(gpa, .{ .kind = .global, .source = 1, .slot = if (gap) 35 else 34 });
        if (gap) {
            try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &s, .{}));
        } else {
            var candidate = try finalizer.finalize(gpa, &s, .{});
            defer candidate.deinit(gpa);
            const inputs = candidate.getCode().?.inputs;
            try std.testing.expectEqual(@as(u16, 0), inputs[0].slot);
            try std.testing.expectEqual(@as(u16, 1), inputs[0].callee_slot);
            try std.testing.expectEqual(@as(u16, 40), inputs[1].slot);
            try std.testing.expectEqual(inputs[1].slot, inputs[2].slot);
            try std.testing.expectEqual(@as(u16, 41), inputs[3].slot);
        }
    }
}

test "doc 89 F2: terminal seed relocation does not move an intermediate restore destination" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |overflow| {
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        GlueScratch.closeWithCall(&s);
        // The terminal pushes a wide callee: 40 is the first seed slot,
        // and the intermediate slots still strip only the unused 14.
        // Malformed scratch with a non-dense seed index must not overflow
        // the addition of 7, even though there is just one seed.
        if (overflow) s.input_seeds.items[0].slot = 65529;
        if (overflow) {
            try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &s, .{}));
        } else {
            var candidate = try finalizer.finalize(gpa, &s, .{});
            defer candidate.deinit(gpa);
            const c = candidate.getCode().?;
            try std.testing.expectEqual(trace_snapshot.DeoptMode.committed, c.deopt_mode);
            try std.testing.expectEqual(@as(u16, 40), c.inputs[0].slot);
            try std.testing.expectEqual(@as(i32, 40), c.instrs[1].aux);
            try std.testing.expectEqual(@as(u16, 19), c.exit_snapshot_slots[2].slot);
            try std.testing.expectEqual(@as(u16, 23), c.exit_snapshot_slots[3].slot);
            try std.testing.expectEqual(@as(u32, 20), c.exit_frames[0].base_off);
        }
    }
}

test "doc 89 F2: pop-only dynamic scratch is dense up to the caller-local top" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |hole| {
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        var caller_code = GlueScratch.parent_code;
        caller_code[7] = bytecode.Instr.opAB(.ret, 2, bytecode.all_results);
        var caller = GlueScratch.parent;
        caller.code = &caller_code;
        s.glue_meta.?.pops[0].parent_proto = &caller;
        const rows = [_]trace_snapshot.SnapshotSlot{ .{ .slot = 30, .ref = 0 }, .{ .slot = 31, .ref = 1 } };
        const b = &s.snap_builder;
        const si = try b.addBoundary(7, 6, rows[0..if (hole) 1 else 2], false, &.{}, 9);
        b.records.items[si - 1].pops = 1;
        s.instrs.items[11].snap = si;
        var candidate = try finalizer.finalize(gpa, &s, .{});
        defer candidate.deinit(gpa);
        const c = candidate.getCode().?;
        if (hole) {
            try GlueScratch.expectReplay(c);
            try std.testing.expectEqual(@as(usize, 0), c.exit_snapshots.len);
        } else {
            try std.testing.expectEqual(trace_snapshot.DeoptMode.committed, c.deopt_mode);
            const rec = c.exit_snapshots[c.instrs[11].snap - 1];
            try std.testing.expectEqual(@as(u16, 9), rec.top);
            try std.testing.expectEqual(@as(u8, 1), rec.pops);
            try std.testing.expect(rec.leaf(c).proto == &caller);
            try std.testing.expectEqual(@as(u32, 18), rec.slabExtent(c));
            try std.testing.expectEqual(@as(u16, 18), c.glue.?.scratch_end);
        }
    }
}

test "doc 89 F2: glue descriptor stages a pushed closure and an overlapping boxed swap" {
    const t = std.testing;
    const gpa = t.allocator;
    const ngalloc = @import("nativegen_alloc.zig");
    const restore = @import("nativegen_restore.zig");
    const artifact = @import("nativegen_artifact.zig");
    const layout = @import("nativegen_layout.zig");

    var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
    defer s.snap_builder.deinit();
    defer s.deinit(gpa);
    try GlueScratch.init(gpa, &s);
    var candidate = try finalizer.finalize(gpa, &s, .{});
    defer candidate.deinit(gpa);
    var c = candidate.getCode().?.*;
    try t.expectEqual(trace_snapshot.DeoptMode.committed, c.deopt_mode);

    // Model two invariant boxed inputs in the seed area of a one-pass link.
    // A temporary pushed window reuses one of these cells; both tags and
    // payloads must come from BEFORE the parallel move. No generated code
    // is needed to exercise the descriptor builder and its restore routine.
    var instrs = [_]ir.IrInstr{
        .{ .op = .slot_load, .aux = 19 },
        .{ .op = .slot_load, .aux = 20 },
        .{ .op = .guard_false, .a = 0, .ord = 2, .snap = 1 },
        .{ .op = .link, .a = @backingInt(ir.LinkKind.glue_pop), .aux = 1 },
    };
    var snaps = [_]trace_snapshot.Snapshot{.{ .resume_pc = 2, .pops = 1, .frames_len = 1, .register_count = 4, .slots_begin = 0, .slots_len = 2 }};
    var rows = [_]trace_snapshot.SnapshotSlot{ .{ .slot = 19, .ref = 1 }, .{ .slot = 20, .ref = 0 } };
    var frames = [_]trace_snapshot.FrameRecord{c.exit_frames[0]};
    frames[0].closure = 1;
    c.instrs = &instrs;
    c.exit_snapshots = &snaps;
    c.exit_snapshot_slots = &rows;
    c.exit_frames = &frames;
    var locs = [_]ngalloc.Loc{ .{ .slab = 19 }, .{ .slab = 20 }, .{ .slab = 0 }, .{ .slab = 0 } };
    var last_use = [_]u32{ 2, 2, 2, 3 };
    var slot_ids = [_]i32{ 0, 1, -1, -1 };
    var slots = [_]ngalloc.SlotInfo{
        .{ .slot = 19, .class = .invariant, .kind = .boxed, .home = locs[0], .load_ref = 0, .store_ref = -1, .lane = -1, .coalesced = false },
        .{ .slot = 20, .class = .invariant, .kind = .boxed, .home = locs[1], .load_ref = 1, .store_ref = -1, .lane = -1, .coalesced = false },
    };
    const alloc: ngalloc.Alloc = .{ .loc = &locs, .last_use = &last_use, .slot_id_of_ref = &slot_ids, .slots = &slots, .spill_count = 0, .used_callee_saved = 0 };
    const kinds = [_]artifact.Kind{ .boxed, .boxed, .none, .none };
    const desc = (try restore.build(gpa, &c, &kinds, &alloc)) orelse return error.NoGlueRestore;
    defer desc.destroy(gpa);
    const exit = desc.find(2) orelse return error.NoGlueRestore;
    try t.expectEqual(@as(u32, 1), exit.snap);
    try t.expectEqual(@as(u32, 1), exit.closures_len);
    try t.expectEqual(@as(u32, 1), exit.stores_len);
    try t.expectEqual(artifact.RestoreStoreOp.slab_moves, desc.stores[desc.store_refs[exit.stores_begin]].op);

    const closure = try function.Closure.create(gpa, &GlueScratch.leaf, 0);
    defer closure.destroy(gpa);
    const address: usize = @intFromPtr(&closure.header);
    const address_bits: u64 = address;
    var tags: [25]u8 = @splat(layout.TAG_INT);
    var payloads: [25]u64 = @splat(731);
    tags[19] = layout.TAG_BOOL;
    payloads[19] = 1;
    tags[20] = layout.TAG_HEAP;
    payloads[20] = address_bits;
    var result = std.mem.zeroes(artifact.NativeResult);
    result.exit_instr = 2;
    const regs = std.mem.zeroes(artifact.ExitRegs);
    const spill = [_]u64{0};
    restore.restoreExit(&tags, &payloads, &result, desc, &regs, &spill);
    try t.expectEqual(@as(u32, 1), result.snapshot_id);
    try t.expectEqual(@as(u64, 1), desc.fired[desc.indexOf(2).?]);
    try t.expectEqual(@as(u8, 1), result.closures_set);
    try t.expectEqual(address, result.exit_closures[0]);
    try t.expectEqualSlices(u8, &.{ layout.TAG_INT, layout.TAG_HEAP, layout.TAG_BOOL, layout.TAG_INT }, tags[18..22]);
    try t.expectEqualSlices(u64, &.{ 731, address_bits, 1, 731 }, payloads[18..22]);

    // A structurally valid, earlier closure ref still needs a native source.
    // This fault changes allocator availability only, not the record or IR.
    slot_ids[1] = -1;
    try t.expectError(error.Unrestorable, restore.build(gpa, &c, &kinds, &alloc));
    try t.expect(!c.exitReplaysEntry(2));
}

test "doc 89 F2: final relocated seed fits exactly at the u16 slab boundary" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |one_over| {
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        GlueScratch.closeWithCall(&s);
        var target = GlueScratch.target;
        target.num_registers = 65524; // width + 10 = 65534, leaving one seed
        // This validation path needs no extra slab slot even at capacity.
        try s.input_seeds.append(gpa, .{ .kind = .upvalue_slot_alias, .source = 0, .slot = 14, .callee_slot = 15 });
        s.glue_meta.?.target_proto = &target;
        s.glue_meta.?.pushes[0].callee_proto = &target;
        if (one_over) {
            try s.input_seeds.append(gpa, .{ .kind = .global, .source = 1, .slot = 34 });
            try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &s, .{}));
        } else {
            var candidate = try finalizer.finalize(gpa, &s, .{});
            defer candidate.deinit(gpa);
            const c = candidate.getCode().?;
            try std.testing.expectEqual(trace_snapshot.DeoptMode.committed, c.deopt_mode);
            try std.testing.expectEqual(@as(u16, 65534), c.inputs[0].slot);
            try std.testing.expectEqual(@as(i32, 65534), c.instrs[1].aux);
        }
    }
}

test "doc 89 F2: capture budgets count shared records, not repeated copies of their rows" {
    const gpa = std.testing.allocator;
    var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{ .max_records = 6, .max_slots = 5, .max_depth = 1 }) };
    defer s.snap_builder.deinit();
    defer s.deinit(gpa);
    try GlueScratch.init(gpa, &s);
    const b = &s.snap_builder;
    try std.testing.expectEqual(@as(usize, 6), b.records.items.len);
    try std.testing.expectEqual(@as(usize, 5), b.slots.items.len);
    try std.testing.expectEqual(@as(usize, 1), b.frames.items.len);
    try std.testing.expectError(error.SnapshotLimit, b.addShared(4, 0, false));
    b.budget.max_records += 1;
    try std.testing.expectError(error.SnapshotLimit, b.addSparse(1, 10, &.{.{ .slot = 15, .ref = 5 }}));
    const too_deep = [_]trace_snapshot.FrameRecord{ b.frames.items[0], b.frames.items[0] };
    try std.testing.expectError(error.SnapshotLimit, b.addFramed(1, 4, &.{}, false, &too_deep));
    try std.testing.expectEqual(@as(usize, 6), b.records.items.len);
    try std.testing.expectEqual(@as(usize, 5), b.slots.items.len);
    try std.testing.expectEqual(@as(usize, 1), b.frames.items.len);
    var candidate = try finalizer.finalize(gpa, &s, .{});
    defer candidate.deinit(gpa);
    try GlueScratch.expectCommitted(candidate.getCode().?);
}

test "doc 89 F2: recorder retargets a caller branch after one pop and refuses an exposed alias" {
    const recorder = @import("trace_recorder.zig");
    const gpa = std.testing.allocator;
    const ret = bytecode.Instr.opAB(.ret, 0, bytecode.all_results);
    const branch = bytecode.Instr.opAx(.jmp_if_false, 3, 1);
    const callee: bytecode.Proto = .{
        .name = "returning callee",
        .id = 896,
        .code = &.{ret},
        .num_registers = 3,
        .reg_live = .{ .words = 1, .bits = &.{7} },
    };
    const caller: bytecode.Proto = .{
        .name = "surviving caller",
        .id = 897,
        .code = &.{ GlueScratch.halt, GlueScratch.call, branch, GlueScratch.halt, GlueScratch.halt },
        .num_registers = 6,
        .reg_live = .{ .words = 1, .bits = &.{ 63, 63, 63, 63, 63 } },
    };
    const Case = enum { plain, no_commit, aliased };
    for (std.enums.values(Case)) |case| {
        var s: recorder.RecordingSession = .{};
        defer s.deinit(gpa);
        try s.reset(gpa, .{ .proto = &callee, .pc = 0, .proto_id = callee.id }, 33);
        s.kind = .glue;
        s.options.committed_exits = case != .no_commit;
        s.anchor_abs_base = 100;
        s.glue_reserved_shift = 30;
        s.base_off = 30;
        s.glue_avail_pop_count = 2;
        s.glue_avail_pops[0] = .{ .parent_proto = &caller, .parent_resume_pc = 2, .shift = 6, .ret_dest = 1, .ret_count = 2 };
        s.glue_avail_pops[1] = .{ .parent_proto = &GlueScratch.ancestor, .parent_resume_pc = 1, .shift = 10, .ret_dest = 0, .ret_count = 1 };
        // The observed open cell is read-only at entry. A pop exposes slot
        // 124, but leaves slot 123 in the still-suspended ancestor.
        s.glue_max_open_upval_slot = if (case == .aliased) 124 else 123;
        const result_ref = try s.refOf(0);
        const dropped_ref = try s.refOf(2);
        s.defineSlotAbs(30, result_ref);
        s.defineSlotAbs(32, dropped_ref);
        s.defineSlotAbs(23, dropped_ref); // suspended: must never be a row
        s.multret_top = 1; // one dynamic result; fixed demand pads slot 26 with nil
        s.recordInstr(ret, .empty, &callee, 1, Value.nil());
        if (case == .aliased) {
            try std.testing.expectEqual(@as(?recorder.AbortReason, .aliased_input), s.abort_reason);
            try std.testing.expect(!s.active);
            continue;
        }
        try std.testing.expect(s.active);
        try std.testing.expectEqual(@as(u8, 1), s.glue_pops_used);
        try std.testing.expectEqual(@as(u32, 24), s.base_off);
        // A guard emitted before the next boundary belongs to the ret, even
        // though the live recorder has already copied results and moved down.
        const late_guard = try s.emit(.{ .op = .guard_int, .a = result_ref });
        if (case == .plain) {
            const si = s.instrs.items[late_guard].snap;
            try std.testing.expect(si != 0);
            const frozen = s.snap_builder.records.items[si - 1];
            try std.testing.expectEqual(@as(u8, 0), frozen.pops);
            try std.testing.expectEqual(@as(u16, 3), frozen.register_count);
            try std.testing.expectEqual(@as(u32, 0), frozen.resume_pc);
            try std.testing.expectEqual(@as(u16, 2), frozen.top);
            const frozen_rows = s.snap_builder.slots.items[frozen.slots_begin..][0..frozen.slots_len];
            try std.testing.expectEqual(@as(usize, 2), frozen_rows.len);
            try std.testing.expectEqual(@as(u16, 30), frozen_rows[0].slot);
            try std.testing.expectEqual(@as(u16, 32), frozen_rows[1].slot);
        }

        const tag_int = @import("nativegen_layout.zig").TAG_INT;
        var tags: [6]u8 = @splat(tag_int);
        var payloads: [6]u64 = @splat(1);
        s.recordInstr(branch, RegWindow.of(&tags, &payloads), &caller, 3, Value.nil());
        try std.testing.expect(s.active);
        const guard = s.instrs.items[s.instrs.items.len - 1];
        try std.testing.expectEqual(ir.IrOp.guard_true, guard.op);
        const by_ord = s.exit_snap_by_ord.items[2];
        if (case == .no_commit) {
            try std.testing.expectEqual(@as(ir.SnapIdx, 0), by_ord);
            try std.testing.expectEqual(@as(ir.SnapIdx, 0), guard.snap);
            try std.testing.expectEqual(@as(usize, 0), s.snap_builder.records.items.len);
            continue;
        }
        try std.testing.expect(by_ord != 0 and guard.snap != 0 and by_ord != guard.snap);
        const pre = s.snap_builder.records.items[by_ord - 1];
        const post = s.snap_builder.records.items[guard.snap - 1];
        try std.testing.expectEqual(@as(u8, 1), pre.pops);
        try std.testing.expectEqual(pre.pops, post.pops);
        try std.testing.expectEqual(@as(u32, 2), pre.resume_pc);
        try std.testing.expectEqual(@as(u32, 4), post.resume_pc); // outside the anchor proto
        try std.testing.expect(post.post and !pre.post);
        try std.testing.expectEqual(pre.slots_begin, post.slots_begin);
        const rows = s.snap_builder.slots.items[post.slots_begin..][0..post.slots_len];
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqual(@as(u16, 25), rows[0].slot);
        try std.testing.expectEqual(result_ref, rows[0].ref);
        try std.testing.expectEqual(@as(u16, 26), rows[1].slot);
        const nil = s.instrs.items[rows[1].ref];
        try std.testing.expectEqual(ir.IrOp.konst, nil.op);
        try std.testing.expect(s.consts.items[@intCast(nil.aux)].isNil());
    }
}

test "doc 89 F2: guard_room fires before a pushed image at either one-short wall" {
    const t = std.testing;
    const gpa = t.allocator;
    const executor = @import("irinterp.zig");
    var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
    defer s.snap_builder.deinit();
    defer s.deinit(gpa);
    try GlueScratch.init(gpa, &s);
    // Add genuine depth demand; there is no frame image for the proposed
    // push in the room guard's own one-pop record.
    const guard: u32 = 8;
    s.instrs.items[guard].aux = (ir.RoomAux{ .frames = 1, .extent = 12 }).encode();
    var candidate = try finalizer.finalize(gpa, &s, .{});
    defer candidate.deinit(gpa);
    const c = candidate.getCode().?;
    try GlueScratch.expectCommitted(c);
    const si = c.instrs[guard].snap;
    var tags: [24]u8 = @splat(@backingInt(@import("value.zig").Tag.int));
    var payloads: [24]u64 = @splat(7);
    // %0 is loaded from slot 18 and written to the survivor's slot 12.
    payloads[18] = 42;
    const regs = RegWindow.of(&tags, &payloads);
    var values: [GlueScratch.body.len + 2]Value = undefined;
    for ([_]executor.ExecCtx.Room{
        .{ .depth_left = 1, .slots_left = 12 },
        .{ .depth_left = 0, .slots_left = 12 },
        .{ .depth_left = 1, .slots_left = 11 },
    }, 0..) |room, i| {
        payloads[12] = 7;
        const got = executor.executeCtx(.{ .room = room }, c, regs, &values);
        if (i == 0) {
            try t.expectEqual(@as(u32, @intCast(c.instrs.len - 1)), got.exit_instr);
            try t.expectEqual(@as(u64, 7), payloads[12]);
            continue;
        }
        try t.expectEqual(trace_exec.ExitReason.committed, got.exit_reason);
        try t.expectEqual(guard, got.exit_instr);
        try t.expectEqual(si, got.snapshot_id);
        const rec = c.exit_snapshots[si - 1];
        try t.expectEqual(@as(u8, 1), rec.pops);
        try t.expectEqual(@as(u8, 0), rec.frames_len);
        try t.expect(!got.closures_set);
        try t.expectEqual(@as(u64, 42), payloads[12]);
        try t.expectEqual(@as(u64, 7), payloads[20]);
    }
}

test "doc 89 F2: glue seed density validation refuses gaps without rebasing and leaves scratch untouched" {
    const gpa = std.testing.allocator;
    var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
    defer s.snap_builder.deinit();
    defer s.deinit(gpa);
    try GlueScratch.init(gpa, &s);
    // Keep all ancestor prefix slots live so glue_unused_shift == 0 and slot_bound == orig_limit (33).
    s.glue_unused_shift = 0;
    try s.input_seeds.append(gpa, .{ .kind = .global, .source = 1, .slot = 40 });
    try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &s, .{}));
    try std.testing.expectEqual(@as(u16, 33), s.input_seeds.items[0].slot);
    try std.testing.expectEqual(@as(u16, 40), s.input_seeds.items[1].slot);
    try std.testing.expectEqual(@as(i32, 32), s.instrs.items[0].aux);
    try std.testing.expectEqual(@as(u16, 32), s.entry_slots.items[0]);
}

test "doc 89 F2: verifying upvalue_cell requires an upvalue_cell writer and assertWellFormed uses writer count" {
    const gpa = std.testing.allocator;
    {
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        GlueScratch.closeWithCall(&s);
        // Slot 33 holds a .global writer, not an .upvalue_cell writer; must refuse without mutating `s`.
        try s.input_seeds.append(gpa, .{ .kind = .upvalue_cell, .source = 1, .slot = 33, .callee_slot = 25, .verify = true });
        try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &s, .{}));
        try std.testing.expectEqual(@as(u16, 33), s.input_seeds.items[0].slot);
        try std.testing.expectEqual(@as(u16, 25), s.input_seeds.items[1].callee_slot);
    }
    {
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        GlueScratch.closeWithCall(&s);
        s.input_seeds.items[0] = .{ .kind = .upvalue_slot_alias, .source = 0, .slot = 14, .callee_slot = 15 };
        try s.input_seeds.append(gpa, .{ .kind = .upvalue_cell, .source = 0, .slot = 33, .callee_slot = 25 });
        try s.input_seeds.append(gpa, .{ .kind = .upvalue_cell, .source = 1, .slot = 33, .callee_slot = 25, .verify = true });
        // Only 1 writer seed (at slot 33 -> 40); slot_load reading slot 33 passes assertWellFormed.
        var candidate = try finalizer.finalize(gpa, &s, .{});
        defer candidate.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 40), candidate.getCode().?.instrs[1].aux);
    }
}

test "doc 89 F2: secondary glue seed and instruction slots below glue_unused_shift are refused cleanly" {
    const gpa = std.testing.allocator;
    const Case = enum {
        callee_slot_upval_cell,
        callee_slot_alias,
        callee_slot_callee_upval,
        table_reg_hash_cell,
        ir_slot_load,
        ir_uref,
        ir_href,
        ir_guard_uvslot,
        entry_slot,
    };
    for ([_]Case{
        .callee_slot_upval_cell,
        .callee_slot_alias,
        .callee_slot_callee_upval,
        .table_reg_hash_cell,
        .ir_slot_load,
        .ir_uref,
        .ir_href,
        .ir_guard_uvslot,
        .entry_slot,
    }) |c| {
        var s: Scratch = .{ .snap_builder = trace_snapshot.Builder.init(gpa, .{}) };
        defer s.snap_builder.deinit();
        defer s.deinit(gpa);
        try GlueScratch.init(gpa, &s);
        GlueScratch.closeWithCall(&s);
        switch (c) {
            .callee_slot_upval_cell => s.input_seeds.items[0] = .{ .kind = .upvalue_cell, .source = 0, .slot = 33, .callee_slot = 13 },
            .callee_slot_alias => s.input_seeds.items[0] = .{ .kind = .upvalue_slot_alias, .source = 0, .slot = 14, .callee_slot = 13 },
            .callee_slot_callee_upval => s.input_seeds.items[0] = .{ .kind = .callee_upvalue, .source = 0, .slot = 33, .callee_slot = 13 },
            .table_reg_hash_cell => s.input_seeds.items[0] = .{ .kind = .hash_cell, .source = 0, .slot = 33, .table_reg = 13 },
            .ir_slot_load => s.instrs.items[0] = .{ .op = .slot_load, .aux = 13 },
            .ir_uref => s.instrs.items[0] = .{ .op = .uref, .aux = 13 },
            .ir_href => s.instrs.items[0] = .{ .op = .href, .a = 0, .b = 0, .aux = 13 },
            .ir_guard_uvslot => s.instrs.items[0] = .{ .op = .guard_uvslot, .a = 0, .aux = (ir.UvslotAux{ .index = 0, .slot = 13 }).encode() },
            .entry_slot => s.entry_slots.items[0] = 13,
        }
        try std.testing.expectError(error.InvalidSnapshotMetadata, finalizer.finalize(gpa, &s, .{}));
        // Validation refused before mutating `rec`: unrelated slots retain their pre-rebase values.
        try std.testing.expectEqual(@as(i32, 33), s.instrs.items[1].aux);
        try std.testing.expectEqual(@as(u16, 25), s.entry_slots.items[1]);
    }
}

test "loopSeedsClean rejects carried callee seeds on .loop traces" {
    // Carried slot 0 (written by phi from slot 1); slot 2 invariant; slot 3 identity phi.
    const instrs = [_]ir.IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // 0
        .{ .op = .slot_load, .aux = 1 }, // 1
        .{ .op = .slot_load, .aux = 2 }, // 2
        .{ .op = .slot_load, .aux = 3 }, // 3
        .{ .op = .phi, .b = 1, .aux = 0 }, // 4: slot 0 carried
        .{ .op = .phi, .b = 3, .aux = 3 }, // 5: slot 3 identity writeback
        .{ .op = .loop },
    };
    // Direct carried callee seeds: all three kinds must be rejected.
    try std.testing.expect(!finalizer.loopSeedsClean(&instrs, &.{
        .{ .kind = .callee_upvalue, .source = 0, .slot = 10, .callee_slot = 0 },
    }));
    try std.testing.expect(!finalizer.loopSeedsClean(&instrs, &.{
        .{ .kind = .upvalue_slot_alias, .source = 0, .slot = 2, .callee_slot = 0 },
    }));
    try std.testing.expect(!finalizer.loopSeedsClean(&instrs, &.{
        .{ .kind = .upvalue_cell, .source = 0, .slot = 10, .callee_slot = 0 },
    }));
    // Transitive carried callee chain (carried 0 -> synthetic 10 -> consumer).
    try std.testing.expect(!finalizer.loopSeedsClean(&instrs, &.{
        .{ .kind = .callee_upvalue, .source = 0, .slot = 10, .callee_slot = 0 },
        .{ .kind = .callee_upvalue, .source = 0, .slot = 11, .callee_slot = 10 },
    }));
    // Invariant callee slot 2, identity-written slot 3, anchor upvalue_cell, and
    // hash_cell on a carried table slot are all accepted.
    try std.testing.expect(finalizer.loopSeedsClean(&instrs, &.{
        .{ .kind = .callee_upvalue, .source = 0, .slot = 10, .callee_slot = 2 },
        .{ .kind = .callee_upvalue, .source = 0, .slot = 11, .callee_slot = 3 },
        .{ .kind = .upvalue_slot_alias, .source = 0, .slot = 0, .callee_slot = 2 },
        .{ .kind = .upvalue_cell, .source = 0, .slot = 12, .callee_slot = code.UPVALUE_CELL_ANCHOR },
        .{ .kind = .hash_cell, .source = 0, .slot = 13, .table_reg = 0 },
    }));
}
