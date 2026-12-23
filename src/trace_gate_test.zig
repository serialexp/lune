//! Tests for `trace.zig` — gate.
//!
//! Extracted verbatim from `trace.zig`; bodies are unchanged.
//! Shared harness lives in `trace_testutil.zig`.

const trace = @import("trace.zig");
const std = @import("std");
const bytecode = @import("bytecode.zig");
const arith = @import("arith.zig");
const value = @import("value.zig");
const function = @import("function.zig");
const regwindow = @import("regwindow.zig");
const RegWindow = regwindow.RegWindow;
const io = @import("io.zig");
const tropt = @import("tropt.zig");
const execlog = @import("execlog.zig");
const nativegen = @import("nativegen.zig");
const irinterp = @import("irinterp.zig");
const jitdbg = @import("jitdbg.zig");
const Value = value.Value;
const Proto = bytecode.Proto;
const Instr = bytecode.Instr;
const OpCode = bytecode.OpCode;
const table_mod = @import("table.zig");
const arr = @import("array.zig");
const testing = std.testing;
const trace_recorder = @import("trace_recorder.zig");

const AnchorKey = trace.AnchorKey;
const ExitKey = trace.ExitKey;
const IrInstr = trace.IrInstr;
const ProgramPoint = trace.ProgramPoint;
const RegionContext = trace.RegionContext;
const RegionId = trace.RegionId;
const RegionKey = trace.RegionKey;
const StructuralEdgeId = trace.StructuralEdgeId;
const Trace = trace.Trace;
const TraceState = trace.TraceState;

test "A-vii-c split: regionless onSideExit keeps the legacy gate; bare accountTraceRun is selection-only" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();
    // The A-vii-c ownership boundary (replacing the pre-flip A-ii.1 equivalence
    // pin): the `onSideExit` wrapper on a REGIONLESS trace reproduces the full
    // pre-flip behavior via `accountLegacyThrash` (strikes → gate at max_penalty;
    // a useful segment clears both), while bare `accountTraceRun` now touches
    // ONLY coverage + `hit_count` — never `penalty`/`gate`.
    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .code = &code, .name = "t", .num_registers = 1 };
    var t_wrap: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
            .instrs = &.{},
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 1,
    };
    var t_bare: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 1, .proto_id = proto.id },
            .instrs = &.{},
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 2,
    };

    // Feed exactly max_penalty low-yield events through both entry points.
    var i: u32 = 0;
    while (i < state.config.max_penalty) : (i += 1) {
        state.onSideExit(&t_wrap, 0, .entered);
        state.accountTraceRun(&t_bare, 0);
    }
    // The regionless wrapper gates exactly like the pre-flip machine; the bare
    // selection half no longer strikes at all.
    try testing.expect(state.isGated(t_wrap.code.anchor));
    try testing.expect(!state.isGated(t_bare.code.anchor));
    try testing.expectEqual(@as(u32, state.config.max_penalty), state.penalty.get(t_wrap.code.anchor).?);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(t_bare.code.anchor));
    try testing.expectEqual(@as(u64, 0), t_wrap.hit_count);
    try testing.expectEqual(@as(u64, 0), t_bare.hit_count);

    // A useful exit bumps hit_count through BOTH entry points, and clears the
    // wrapper anchor's penalty AND gate (legacy recovery semantics).
    state.onSideExit(&t_wrap, state.config.min_useful, .entered);
    state.accountTraceRun(&t_bare, state.config.min_useful);
    try testing.expectEqual(@as(u64, 1), t_wrap.hit_count);
    try testing.expectEqual(@as(u64, 1), t_bare.hit_count);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(t_wrap.code.anchor));
    try testing.expect(!state.isGated(t_wrap.code.anchor));
    try testing.expectEqual(@as(usize, 0), state.penalty.count());
    try testing.expectEqual(@as(usize, 0), state.gate.count());
}

test "A-vii-c gate machine: N=8 windows qualify+clear the owner, sub-N remainders strike, max_penalty gates and disarms" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    // A live self-loop region with a real owner anchor (the A-iv harness idiom).
    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .id = 61, .code = &code, .name = "gate", .num_registers = 1 };
    const rid: RegionId = @enumFromInt(3);
    try state.region_policy.region_defs.put(gpa, rid, .{
        .members = try gpa.dupe(StructuralEdgeId, &.{}),
        // pc 5 and 6 are member points only for the (4) teardown below.
        .member_points = try gpa.dupe(ProgramPoint, &.{ .{ .proto_id = 61, .source_pc = 0 }, .{ .proto_id = 61, .source_pc = 5 }, .{ .proto_id = 61, .source_pc = 6 } }),
        .owner = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
        .classifier = .{ .kind = .self_loop, .member_count = 1 },
        .armable = true,
    });
    try state.region_policy.source_exit_regions.put(gpa, .{ .trace_id = 9, .exit_instr = 0 }, try gpa.dupe(RegionId, &.{rid}));
    const owner: AnchorKey = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
    const exit: ExitKey = .{ .trace_id = 9, .exit_instr = 0 };
    const key: RegionKey = .{ .region_id = rid, .activation = 5 };
    // This test pins the design constant N = min_useful = 8 (doc 17 §A8-iii test 4).
    try testing.expectEqual(@as(u32, 8), state.config.min_useful);

    // (1) Seven traversals: no complete window — no flush, no qualification, no strike.
    state.setRegionContext(1, 5);
    _ = state.accountRegionProfit(exit, 7, .deferred);
    try testing.expect(!state.region_policy.region_profit.get(key).?.useful_window_seen);
    try testing.expectEqual(@as(u64, 0), state.region_policy.region_profit_flushes);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(owner));

    // Pre-seed a penalty AND an active gate on the owner: the full window must clear BOTH.
    state.penaltyEntry(owner).?.* = 3;
    state.gateAnchor(owner, .legacy_thrash);
    try testing.expect(state.isGated(owner));

    // (2) The eighth traversal completes exactly one N window: one useful flush,
    // qualification latched, owner penalty and gate both removed.
    _ = state.accountRegionProfit(exit, 1, .deferred);
    try testing.expect(state.region_policy.region_profit.get(key).?.useful_window_seen);
    try testing.expectEqual(@as(u64, 1), state.region_policy.region_profit_flushes);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(owner));
    try testing.expect(!state.isGated(owner));

    // (3) Exact-N exit: the observer-driven close right after a full window emits
    // NO zero-remainder flush (R2-1) and no spurious strike.
    state.observeRegionProgramPoint(61, 1, 1, 5);
    try testing.expectEqual(@as(usize, 0), state.regionProfitCount());
    try testing.expectEqual(@as(u64, 1), state.region_policy.region_profit_flushes);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(owner));

    // (4) Arm links, then repeated 1-traversal open/exit cycles each flush an
    // r=1 low-yield remainder striking the OWNER; at max_penalty the owner gates
    // and the gate install tears down the REGION's links (doc 64 §15, 1d): a
    // member-to-member link, a link into the gated owner, and a bridge stamped
    // with the region — each failing the other two tests — while an unrelated
    // link (another nest's) stays armed.
    const SHARED_EXIT: usize = 0;
    const own_slots = try gpa.alloc(usize, 3);
    defer gpa.free(own_slots);
    @memset(own_slots, 0xCCCC);
    const Fixture = struct {
        fn at(id: u32, p: *const Proto, proto_id: u32, pc: u32, slots: []usize, g: std.mem.Allocator) Trace {
            return .{
                .code = .{
                    .anchor = .{ .proto = p, .pc = pc, .proto_id = proto_id },
                    .instrs = &.{},
                    .consts = &.{},
                    .entry_slots = &.{},
                    .entry_guards = &.{},
                },
                .id = id,
                .native = .{ .compiled = .{ .page = undefined, .slots = slots, .gpa = g, .linked_entry = 0xDDDD } },
            };
        }
    };
    const other = Proto{ .id = 0, .code = &code, .name = "other", .num_registers = 1 };
    var m_parent = Fixture.at(73, &proto, 61, 5, own_slots[0..1], gpa); // member → member
    var m_child = Fixture.at(74, &proto, 61, 6, &.{}, gpa);
    var o_parent = Fixture.at(75, &other, 0, 8, own_slots[1..2], gpa); // outside → the owner
    var o_child = Fixture.at(76, &proto, 61, 0, &.{}, gpa);
    var b_parent = Fixture.at(77, &other, 0, 9, own_slots[2..3], gpa); // a bridge armed on rid
    var b_child = Fixture.at(78, &other, 0, 10, &.{}, gpa);
    const phys = &state.registry.native_physical;
    // On a failed expectation, never let `state.deinit` reset slots the
    // defers above already freed.
    defer phys.armed_links.clearRetainingCapacity();
    try phys.armed_links.append(gpa, .{ .parent = &m_parent, .slot_index = 0, .physical_slot = 0, .child = &m_child, .kind = .link_terminal });
    try phys.armed_links.append(gpa, .{ .parent = &o_parent, .slot_index = 0, .physical_slot = 0, .child = &o_child, .kind = .link_terminal });
    try phys.armed_links.append(gpa, .{ .parent = &b_parent, .slot_index = 0, .physical_slot = 0, .child = &b_child, .kind = .region_bridge, .region_id = rid });
    const parent_slots = try gpa.alloc(usize, 1);
    defer gpa.free(parent_slots);
    @memset(parent_slots, SHARED_EXIT);
    var link_parent: Trace = .{
        .code = .{
            .anchor = .{ .proto = undefined, .pc = 7, .proto_id = 0 }, // loop-kind pc: anchorKind() is read by the arm funnel (doc 44 D12b)
            .instrs = &.{},
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 71,
        .native = .{ .compiled = .{ .page = undefined, .slots = parent_slots, .gpa = gpa, .linked_entry = 0xAAAA } },
    };
    var link_child: Trace = .{
        .code = .{
            .anchor = .{ .proto = undefined, .pc = 7, .proto_id = 0 }, // loop-kind pc: anchorKind() is read by the arm funnel (doc 44 D12b)
            .instrs = &.{},
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 72,
        .native = .{ .compiled = .{ .page = undefined, .slots = &.{}, .gpa = gpa, .linked_entry = 0xBBBB } },
    };
    try testing.expect(try state.armNativeLink(&link_parent, 0, &link_child, .link_terminal));
    try testing.expectEqual(@as(usize, 4), phys.armed_links.items.len);

    var j: u32 = 0;
    while (j < state.config.max_penalty) : (j += 1) {
        state.setRegionContext(1, 5);
        _ = state.accountRegionProfit(exit, 1, .deferred);
        state.observeRegionProgramPoint(61, 1, 1, 5); // departure → r=1 remainder strike
    }
    try testing.expectEqual(@as(u32, state.config.max_penalty), state.penalty.get(owner).?);
    try testing.expect(state.isGated(owner));
    try testing.expectEqual(@as(usize, 1), phys.armed_links.items.len);
    try testing.expectEqual(&link_parent, phys.armed_links.items[0].parent);
    try testing.expectEqual(@as(usize, 0xBBBB), parent_slots[0]);
    for (own_slots) |s| try testing.expectEqual(SHARED_EXIT, s);
    try testing.expectEqual(@as(u64, 3), phys.native_link_disarms);
    phys.armed_links.clearRetainingCapacity();

    // (5) A-vii-c.1: the accounting boundary is CONSUMPTION, not membership. This
    // is the contract the A-vii-c review blocker turned on — physical membership
    // in a live region does NOT imply the region machine can gate a given receipt,
    // so suppressing the legacy machine on membership left a member's zero-work
    // and unclassified exits ungated by BOTH machines (measured shape: the
    // dispatcher's zero-iteration path at interp.zig, whose own comment reads
    // "apply the penalty"). Exactly one machine must account every receipt.
    var member_instrs = [_]IrInstr{ .{ .op = .slot_load, .aux = 0 }, .{ .op = .loop } };
    var member: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 1, .proto_id = proto.id },
            .instrs = &member_instrs,
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 9,
    };
    try state.region_policy.dest_entry_regions.put(gpa, 9, try gpa.dupe(RegionId, &.{rid}));
    // Doc 55 §2 invariant: arrival ⊇ dest (the destination step reads arrival).
    try state.region_policy.arrival_entry_regions.put(gpa, 9, try gpa.dupe(RegionId, &.{rid}));
    state.clearPenalties();
    state.clearDispatchGates();

    // (5a) CONSUMED — exit 0 is classified into the live region and carries nonzero
    // work, so the region window owns the verdict and the member anchor is untouched
    // even though the segment itself was low-yield.
    state.setRegionContext(1, 5);
    state.onSideExitReceipt(&member, 0, 0, 1, .deferred, .entered);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(member.code.anchor));
    try testing.expectEqual(@as(u64, 1), state.region_policy.region_profit.get(key).?.outer_traversals);

    // (5b) NOT consumed — same classified exit of the same live member, but zero
    // structural work. R2-1 keeps zero-work flushes silent, so if this did not fall
    // through to the legacy machine nothing would ever gate it: it must strike.
    state.onSideExitReceipt(&member, 0, 0, 0, .deferred, .entered);
    try testing.expectEqual(@as(u32, 1), state.penalty.get(member.code.anchor).?);

    // (5c) NOT consumed — nonzero work, but exit 1 is absent from the edge cache,
    // so no accumulator receives it. Also a strike.
    state.onSideExitReceipt(&member, 0, 1, 4, .deferred, .entered);
    try testing.expectEqual(@as(u32, 2), state.penalty.get(member.code.anchor).?);

    // (5d) An unconsumed USEFUL segment still recovers the anchor the legacy way,
    // and the selection half bumps hit_count on every useful receipt regardless of
    // which machine took the profitability verdict.
    state.onSideExitReceipt(&member, state.config.min_useful, 1, 0, .deferred, .entered);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(member.code.anchor));
    try testing.expectEqual(@as(u64, 1), member.hit_count);

    // (5e) Tombstoning the region makes even a nonzero-work classified exit
    // unconsumable (`openRegion` refuses a non-armable def) — so the member reverts
    // to the legacy machine immediately, without waiting for a physical rebuild.
    state.region_policy.region_defs.getPtr(rid).?.armable = false;
    state.setRegionContext(1, 5);
    state.onSideExitReceipt(&member, 0, 0, 1, .deferred, .entered);
    try testing.expectEqual(@as(u32, 1), state.penalty.get(member.code.anchor).?);
}

test "gate-fix consumption boundary: qualified activations own member barren receipts, unclassified member work credits, synthetic charges region-owned" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    // A live region whose membership footprint covers pcs {0, 1} of proto 62.
    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .id = 62, .code = &code, .name = "boundary", .num_registers = 1 };
    const rid: RegionId = @enumFromInt(4);
    try state.region_policy.region_defs.put(gpa, rid, .{
        .members = try gpa.dupe(StructuralEdgeId, &.{}),
        .member_points = try gpa.dupe(ProgramPoint, &.{
            .{ .proto_id = 62, .source_pc = 0 },
            .{ .proto_id = 62, .source_pc = 1 },
        }),
        .owner = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
        .classifier = .{ .kind = .self_loop, .member_count = 1 },
        .armable = true,
    });
    try state.region_policy.source_exit_regions.put(gpa, .{ .trace_id = 9, .exit_instr = 0 }, try gpa.dupe(RegionId, &.{rid}));
    var member_instrs = [_]IrInstr{ .{ .op = .slot_load, .aux = 0 }, .{ .op = .loop } };
    var member: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 1, .proto_id = proto.id },
            .instrs = &member_instrs,
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 9,
    };
    try state.registry.attach(&member); // traceById must resolve it (membership test)
    defer state.registry.detachAll(); // stack-backed traces: never destroy()
    var nonmember: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 5, .proto_id = proto.id },
            .instrs = &.{},
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 10,
    };
    const key: RegionKey = .{ .region_id = rid, .activation = 7 };

    // (a) UNQUALIFIED: classified zero-work receipt of the live member still
    // strikes legacy — an activation that never proves a useful window keeps
    // full pre-flip gating on its barren receipts (the A-vii-c blocker shape).
    state.setRegionContext(1, 7);
    _ = state.accountRegionProfit(.{ .trace_id = 9, .exit_instr = 0 }, 1, .deferred); // open, 1 traversal
    try testing.expect(!state.region_policy.region_profit.get(key).?.useful_window_seen);
    state.onSideExitReceipt(&member, 0, 0, 0, .deferred, .entered);
    try testing.expectEqual(@as(u32, 1), state.penalty.get(member.code.anchor).?);

    // (a') UNQUALIFIED: a synthetic zero charge on the member anchor strikes too.
    state.onSideExit(&member, 0, .entered);
    try testing.expectEqual(@as(u32, 2), state.penalty.get(member.code.anchor).?);

    // (b) Unclassified NONZERO-work member receipt (exit 1 absent from the edge
    // cache): credited to the LIVE accumulator instead of being dropped + struck.
    state.onSideExitReceipt(&member, 0, 1, 3, .deferred, .entered);
    try testing.expectEqual(@as(u64, 4), state.region_policy.region_profit.get(key).?.outer_traversals);
    try testing.expectEqual(@as(u32, 2), state.penalty.get(member.code.anchor).?); // no new strike

    // (c) Qualify: enough credited work to flush a full window clears the owner's
    // penalty (owner == (proto,0)) and latches the bit — AND the qualification
    // amnesty (codex MAJOR 1) clears the stale pre-qualification penalty on
    // EVERY member anchor, since the region machine owns those receipts from
    // here on and legacy clears can no longer reach them.
    _ = state.accountRegionProfit(.{ .trace_id = 9, .exit_instr = 0 }, state.config.min_useful, .deferred);
    try testing.expect(state.region_policy.region_profit.get(key).?.useful_window_seen);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(member.code.anchor));

    // (d) QUALIFIED: classified zero-work member receipt is now CONSUMED — an
    // intra-complex transition priced by the window/close verdicts, not legacy.
    state.onSideExitReceipt(&member, 0, 0, 0, .deferred, .entered);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(member.code.anchor)); // no strike

    // (d') QUALIFIED: unclassified zero-work member receipt likewise consumed.
    state.onSideExitReceipt(&member, 0, 1, 0, .deferred, .entered);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(member.code.anchor));

    // (e) QUALIFIED: the synthetic steering charge (`onSideExit(member, 0)`) is
    // region-owned — no legacy strike, no legacy clear.
    state.onSideExit(&member, 0, .entered);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(member.code.anchor));

    // (e') Consumed barren receipts are COUNTED (codex BLOCKER 2): the streak so
    // far is 3 — (d), (d'), (e) — and a sustained barren-only run flushes one
    // synthetic low-yield strike at max_barren_run, restarting the streak.
    try testing.expectEqual(@as(u32, 3), state.region_policy.region_profit.get(key).?.barren_run);
    const owner: AnchorKey = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
    var spins: u32 = 0;
    while (spins < state.config.max_barren_run - 3) : (spins += 1) state.onSideExit(&member, 0, .entered);
    try testing.expectEqual(@as(u32, 0), state.region_policy.region_profit.get(key).?.barren_run);
    try testing.expectEqual(@as(u32, 1), state.penalty.get(owner).?); // one decay strike on the OWNER
    // ...and credited work resets the streak AND (via a full window) the penalty.
    state.onSideExitReceipt(&member, 0, 1, state.config.min_useful, .deferred, .entered);
    try testing.expectEqual(@as(u32, 0), state.region_policy.region_profit.get(key).?.barren_run);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(owner));

    // (f) A trace anchored OUTSIDE the footprint stays legacy-gated even while
    // the qualified activation is live.
    state.onSideExit(&nonmember, 0, .entered);
    try testing.expectEqual(@as(u32, 1), state.penalty.get(nonmember.code.anchor).?);

    // (g) Departure close of a QUALIFIED activation: the sub-window remainder is
    // the activation's tail, not low-yield evidence (doc 55 §2) — it closes
    // without a flush and without a strike on the owner.
    try testing.expect(state.region_policy.region_profit.get(key).?.outer_traversals -
        state.region_policy.region_profit.get(key).?.window_base > 0); // a real tail
    const flushes_before = state.region_policy.region_profit_flushes;
    state.observeRegionProgramPoint(62, 5, 1, 7); // pc 5 ∉ footprint → close
    try testing.expectEqual(@as(usize, 0), state.regionProfitCount());
    try testing.expectEqual(flushes_before, state.region_policy.region_profit_flushes);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(owner));

    // (h) An UNQUALIFIED activation's remainder is still priced: a short
    // activation (total work < N) closes with a low-yield strike on the owner.
    state.setRegionContext(1, 8);
    const key8: RegionKey = .{ .region_id = rid, .activation = 8 };
    _ = state.accountRegionProfit(.{ .trace_id = 9, .exit_instr = 0 }, 1, .deferred);
    try testing.expect(!state.region_policy.region_profit.get(key8).?.useful_window_seen);
    const flushes_before_h = state.region_policy.region_profit_flushes;
    state.observeRegionProgramPoint(62, 5, 1, 8);
    try testing.expectEqual(@as(usize, 0), state.regionProfitCount());
    try testing.expect(state.region_policy.region_profit_flushes > flushes_before_h);
    try testing.expectEqual(@as(u32, 1), state.penalty.get(owner).?);
}

test "doc 89 §6.7: a committed exit's receipt reads like its entry-replay twin to a live region; only legacy sees its work" {
    // The Phase 3 gate question: a committed exit with `completed = 0` but
    // `work > 0` reports region work = 0. Does the region machine misread the
    // partial iteration as barren? Region work counts outer traversals, and
    // an entry-replay exit at the same point also reports 0 (tier-0 re-runs
    // the partial iteration), so the two must be indistinguishable to the
    // region machine. The exit's work reaches only the legacy thrash machine,
    // where §6.7 makes a partial iteration productive.
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .id = 64, .code = &code, .name = "committed_receipt", .num_registers = 1 };
    const rid: RegionId = @enumFromInt(6);
    try state.region_policy.region_defs.put(gpa, rid, .{
        .members = try gpa.dupe(StructuralEdgeId, &.{}),
        .member_points = try gpa.dupe(ProgramPoint, &.{
            .{ .proto_id = 64, .source_pc = 0 },
            .{ .proto_id = 64, .source_pc = 1 },
        }),
        .owner = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
        .classifier = .{ .kind = .self_loop, .member_count = 1 },
        .armable = true,
    });
    try state.region_policy.source_exit_regions.put(gpa, .{ .trace_id = 9, .exit_instr = 0 }, try gpa.dupe(RegionId, &.{rid}));
    try state.region_policy.source_exit_regions.put(gpa, .{ .trace_id = 11, .exit_instr = 0 }, try gpa.dupe(RegionId, &.{rid}));
    var committed_instrs = [_]IrInstr{ .{ .op = .slot_load, .aux = 0 }, .{ .op = .loop } };
    var committed: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 1, .proto_id = proto.id },
            .instrs = &committed_instrs,
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
            .deopt_mode = .committed,
        },
        .id = 9,
    };
    var replay_instrs = [_]IrInstr{ .{ .op = .slot_load, .aux = 0 }, .{ .op = .loop } };
    var replay: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 1, .proto_id = proto.id },
            .instrs = &replay_instrs,
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 11,
    };
    try state.registry.attach(&committed);
    try state.registry.attach(&replay);
    defer state.registry.detachAll(); // stack-backed traces: never destroy()
    const anchor = committed.code.anchor;
    const key: RegionKey = .{ .region_id = rid, .activation = 3 };

    // (a) UNQUALIFIED activation: neither twin's zero-completion receipt is
    // consumed, so each falls to legacy. The replay exit made no progress
    // and strikes; the committed exit's partial iteration is progress
    // (§6.7) and clears; a committed exit with no work strikes like replay.
    state.setRegionContext(1, 3);
    _ = state.accountRegionProfit(.{ .trace_id = 9, .exit_instr = 0 }, 1, .deferred); // open, 1 traversal
    try testing.expect(!state.region_policy.region_profit.get(key).?.useful_window_seen);
    state.onSideExitReceipt(&replay, 0, 0, 0, .deferred, .entered);
    try testing.expectEqual(@as(u32, 1), state.penalty.get(anchor).?);
    state.onCommittedExitReceipt(&committed, 0, 0, true, false);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(anchor));
    state.onCommittedExitReceipt(&committed, 0, 0, false, false);
    try testing.expectEqual(@as(u32, 1), state.penalty.get(anchor).?);
    try testing.expectEqual(@as(u64, 1), state.region_policy.region_profit.get(key).?.outer_traversals);

    // (b) Qualify the activation; the amnesty clears the member penalty.
    _ = state.accountRegionProfit(.{ .trace_id = 9, .exit_instr = 0 }, state.config.min_useful, .deferred);
    try testing.expect(state.region_policy.region_profit.get(key).?.useful_window_seen);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(anchor));
    const traversals = state.region_policy.region_profit.get(key).?.outer_traversals;
    const barren0 = state.region_policy.region_profit.get(key).?.barren_run;

    // (c) QUALIFIED: both twins' zero-completion receipts are consumed as
    // the same barren intra-region transition. The committed exit's work is
    // not credited as traversals, and neither strikes legacy.
    state.onSideExitReceipt(&replay, 0, 0, 0, .deferred, .entered);
    try testing.expectEqual(barren0 + 1, state.region_policy.region_profit.get(key).?.barren_run);
    state.onCommittedExitReceipt(&committed, 0, 0, true, false);
    try testing.expectEqual(barren0 + 2, state.region_policy.region_profit.get(key).?.barren_run);
    try testing.expectEqual(traversals, state.region_policy.region_profit.get(key).?.outer_traversals);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(anchor));

    // (d) Completed iterations credit the region identically: two each.
    state.onSideExitReceipt(&replay, 2, 0, 2, .deferred, .entered);
    try testing.expectEqual(traversals + 2, state.region_policy.region_profit.get(key).?.outer_traversals);
    try testing.expectEqual(@as(u32, 0), state.region_policy.region_profit.get(key).?.barren_run);
    state.onCommittedExitReceipt(&committed, 2, 0, true, false);
    try testing.expectEqual(traversals + 4, state.region_policy.region_profit.get(key).?.outer_traversals);
    try testing.expectEqual(@as(u32, 0), state.region_policy.region_profit.get(key).?.barren_run);
}

/// Doc 89 §6.15 item 5 (round 10): one state fed a materializing own-record
/// exit's firings, either as `.committed` rows charged by the forward rule
/// or as `.exit_side` rows. Region `rid` owns exit 0 of trace 9.
const ForwardTwin = struct {
    state: TraceState,
    code: [6]Instr = .{ Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil) },
    proto: Proto = undefined,
    instrs: [2]IrInstr = .{ .{ .op = .slot_load, .aux = 0 }, .{ .op = .loop } },
    t: Trace = undefined,

    const rid: RegionId = @enumFromInt(6);
    const key: RegionKey = .{ .region_id = rid, .activation = 3 };

    fn init(self: *ForwardTwin, gpa: std.mem.Allocator, with_region: bool) !void {
        self.* = .{ .state = TraceState.init(gpa) };
        self.proto = .{ .id = 64, .code = &self.code, .name = "forward_twin", .num_registers = 1 };
        self.t = .{
            .code = .{
                .anchor = .{ .proto = &self.proto, .pc = 1, .proto_id = self.proto.id },
                .instrs = &self.instrs,
                .consts = &.{},
                .entry_slots = &.{},
                .entry_guards = &.{},
                .deopt_mode = .committed,
            },
            .id = 9,
        };
        try self.state.registry.attach(&self.t);
        if (!with_region) return;
        try self.state.region_policy.region_defs.put(gpa, rid, .{
            .members = try gpa.dupe(StructuralEdgeId, &.{}),
            .member_points = try gpa.dupe(ProgramPoint, &.{
                .{ .proto_id = 64, .source_pc = 0 },
                .{ .proto_id = 64, .source_pc = 1 },
            }),
            .owner = .{ .proto = &self.proto, .pc = 0, .proto_id = self.proto.id },
            .classifier = .{ .kind = .self_loop, .member_count = 1 },
            .armable = true,
        });
        try self.state.region_policy.source_exit_regions.put(gpa, .{ .trace_id = 9, .exit_instr = 0 }, try gpa.dupe(RegionId, &.{rid}));
        self.state.setRegionContext(1, 3);
        _ = self.state.accountRegionProfit(.{ .trace_id = 9, .exit_instr = 0 }, 1, .deferred); // open
    }

    fn deinit(self: *ForwardTwin) void {
        self.state.registry.detachAll(); // stack-backed trace: never destroy()
        self.state.deinit();
    }

    /// One firing after `local` laps: the committed consumer's receipt
    /// under the forward rule, or the `.exit_side` consumer's
    /// (`consumeExitSide`: `local + 1` done, region work alike).
    fn fire(self: *ForwardTwin, local: usize, as_exit_side: bool) void {
        if (as_exit_side) {
            self.state.onSideExitReceipt(&self.t, local + 1, 0, local + 1, .deferred, .entered);
        } else {
            self.state.onCommittedExitReceipt(&self.t, local, 0, false, true);
        }
    }

    fn qualify(self: *ForwardTwin) void {
        _ = self.state.accountRegionProfit(.{ .trace_id = 9, .exit_instr = 0 }, self.state.config.min_useful, .deferred);
    }
};

fn expectTwinsAgree(a: *ForwardTwin, b: *ForwardTwin) !void {
    try testing.expectEqual(a.state.penalty.get(a.t.code.anchor), b.state.penalty.get(b.t.code.anchor));
    try testing.expectEqual(a.state.isGated(a.t.code.anchor), b.state.isGated(b.t.code.anchor));
    try testing.expectEqual(a.t.hit_count, b.t.hit_count);
    try testing.expectEqual(a.t.consec_refusals, b.t.consec_refusals);
    const ra = a.state.region_policy.region_profit.get(ForwardTwin.key);
    const rb = b.state.region_policy.region_profit.get(ForwardTwin.key);
    try testing.expectEqual(ra == null, rb == null);
    if (ra) |x| {
        const y = rb.?;
        try testing.expectEqual(x.outer_traversals, y.outer_traversals);
        try testing.expectEqual(x.barren_run, y.barren_run);
        try testing.expectEqual(x.useful_window_seen, y.useful_window_seen);
        try testing.expectEqual(x.useful_streak, y.useful_streak);
        try testing.expectEqual(x.frozen, y.frozen);
    }
}

test "doc 89 §6.15 item 5: a forward-charged committed firing reads exactly like the exit-side firing" {
    // Publishing an adapter turns an own-record exit's `.committed` firings
    // into `.exit_side` ones; the evidence must not change (round 7 finding
    // 6, round 10). Twin states, one per row kind, fed the same firings at
    // `local == 0` and `local > 0`, unqualified then qualified, and with no
    // region at all.
    const gpa = testing.allocator;
    for ([_]bool{ true, false }) |with_region| {
        var committed: ForwardTwin = undefined;
        try committed.init(gpa, with_region);
        defer committed.deinit();
        var exit_side: ForwardTwin = undefined;
        try exit_side.init(gpa, with_region);
        defer exit_side.deinit();

        const locals = [_]usize{ 0, 0, 3, 0, 1 };
        for (locals) |local| {
            committed.fire(local, false);
            exit_side.fire(local, true);
            try expectTwinsAgree(&committed, &exit_side);
        }
        if (with_region) {
            committed.qualify();
            exit_side.qualify();
            try expectTwinsAgree(&committed, &exit_side);
            for (locals) |local| {
                committed.fire(local, false);
                exit_side.fire(local, true);
                try expectTwinsAgree(&committed, &exit_side);
            }
            // The forward rule credits the interrupted iteration: no
            // barren run builds up from `local == 0` firings.
            try testing.expectEqual(@as(u32, 0), committed.state.region_policy.region_profit.get(ForwardTwin.key).?.barren_run);
        }
    }
}

test "doc 89 §6.15 item 5: without the forward rule a zero-lap committed firing is barren" {
    // The contrast the rule exists for: §6.7's charge credits whole laps
    // only, so the same `local == 0` firings advance a qualified region's
    // barren run.
    const gpa = testing.allocator;
    var twin: ForwardTwin = undefined;
    try twin.init(gpa, true);
    defer twin.deinit();
    twin.qualify();
    const barren0 = twin.state.region_policy.region_profit.get(ForwardTwin.key).?.barren_run;
    twin.state.onCommittedExitReceipt(&twin.t, 0, 0, true, false);
    twin.state.onCommittedExitReceipt(&twin.t, 0, 0, true, false);
    try testing.expectEqual(barren0 + 2, twin.state.region_policy.region_profit.get(ForwardTwin.key).?.barren_run);
}

test "A-vii-e.1 observer fast path: built on open, survive verdicts match the slow predicate, cleared on close" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    // A live region spanning two member points; open it via the canonical path
    // (accountRegionProfit → openRegion) so refreshObserverFast runs.
    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .id = 83, .code = &code, .name = "fastpath", .num_registers = 1 };
    const rid: RegionId = @enumFromInt(11);
    try state.region_policy.region_defs.put(gpa, rid, .{
        .members = try gpa.dupe(StructuralEdgeId, &.{}),
        .member_points = try gpa.dupe(ProgramPoint, &.{
            .{ .proto_id = 83, .source_pc = 2 },
            .{ .proto_id = 83, .source_pc = 5 },
        }),
        .owner = .{ .proto = &proto, .pc = 2, .proto_id = proto.id },
        .classifier = .{ .kind = .self_loop, .member_count = 1 },
        .armable = true,
    });
    try state.region_policy.source_exit_regions.put(gpa, .{ .trace_id = 9, .exit_instr = 0 }, try gpa.dupe(RegionId, &.{rid}));
    const exit: ExitKey = .{ .trace_id = 9, .exit_instr = 0 };
    const key: RegionKey = .{ .region_id = rid, .activation = 5 };

    state.setRegionContext(1, 5);
    _ = state.accountRegionProfit(exit, 3, .deferred);
    try testing.expect(state.region_policy.region_profit.contains(key));

    // (1) The cache is live and mirrors the accumulator's root context, with the
    // membership bitset holding exactly {2, 5} of the [2, 6) span.
    const f = state.region_policy.observer_fast orelse return error.MissingObserverFast;
    try testing.expectEqual(key, f.key);
    try testing.expectEqual(@as(u32, 1), f.root_frame_depth);
    try testing.expectEqual(@as(u64, 5), f.root_call_seq);
    try testing.expectEqual(@as(usize, 1), f.spans.len);
    try testing.expectEqual(@as(u32, 83), f.spans[0].proto_id);
    try testing.expectEqual(@as(u32, 2), f.spans[0].base_pc);
    try testing.expectEqual(@as(u32, 6), f.spans[0].limit_pc);
    try testing.expectEqual(@as(u64, 0b1001), f.spans[0].words[0]);

    // (2) Survive verdicts, all through the fast path: a member point at the root
    // frame, a member point again (idempotent), and ANY point in a deeper frame.
    state.observeRegionProgramPoint(83, 2, 1, 5);
    state.observeRegionProgramPoint(83, 5, 1, 5);
    state.observeRegionProgramPoint(99, 1234, 2, 77); // deeper frame: never a departure
    try testing.expect(state.region_policy.region_profit.contains(key));
    try testing.expectEqual(@as(u64, 0), state.region_policy.region_profit_flushes);

    // (3) A non-member pc closes even INSIDE the span bounds: pc 3 is in [2, 6)
    // but its bit is clear — remainder flush, cache cleared.
    state.observeRegionProgramPoint(83, 3, 1, 5);
    try testing.expect(!state.region_policy.region_profit.contains(key));
    try testing.expect(state.region_policy.observer_fast == null);
    try testing.expectEqual(@as(u64, 1), state.region_policy.region_profit_flushes);

    // (4) Re-open, then a sibling activation at the root depth (same depth,
    // different call_seq) closes even AT a member point — the activation-identity
    // half of the predicate.
    state.setRegionContext(1, 5);
    _ = state.accountRegionProfit(exit, 3, .deferred);
    try testing.expect(state.region_policy.observer_fast != null);
    state.observeRegionProgramPoint(83, 2, 1, 6);
    try testing.expect(!state.region_policy.region_profit.contains(key));
    try testing.expect(state.region_policy.observer_fast == null);
    try testing.expectEqual(@as(u64, 2), state.region_policy.region_profit_flushes);

    // (5) Shallower frames (codex e.1 review, MINOR): the accumulator opened at
    // depth 3 — a MEMBER point in a shallower frame survives (call_seq may
    // differ below the root; only equal-depth activations compete), while a
    // shallower NON-member point is a departure and closes.
    state.setRegionContext(3, 5);
    _ = state.accountRegionProfit(exit, 3, .deferred);
    try testing.expect(state.region_policy.observer_fast != null);
    state.observeRegionProgramPoint(83, 5, 2, 999); // member, depth 2 < 3: survives
    try testing.expect(state.region_policy.region_profit.contains(.{ .region_id = rid, .activation = 5 }));
    state.observeRegionProgramPoint(83, 4, 2, 999); // non-member, depth 2 < 3: closes
    try testing.expect(!state.region_policy.region_profit.contains(.{ .region_id = rid, .activation = 5 }));
    try testing.expectEqual(@as(u64, 3), state.region_policy.region_profit_flushes);

    // (6) Multi-accumulator disables the fast path AT the funnel: opening a
    // second activation through openRegion takes count 1→2 and the refresh
    // there must NULL the cache (the slow loop owns multi-victim ordering);
    // a funnel close back to one rebuilds it for the SURVIVOR.
    state.setRegionContext(1, 5);
    _ = state.accountRegionProfit(exit, 3, .deferred);
    try testing.expect(state.region_policy.observer_fast != null);
    state.setRegionContext(1, 78);
    _ = state.accountRegionProfit(exit, 3, .deferred);
    try testing.expectEqual(@as(usize, 2), state.regionProfitCount());
    try testing.expect(state.region_policy.observer_fast == null);
    state.closeRegion(.{ .region_id = rid, .activation = 5 }); // count 2→1: rebuilds for 78
    const f2 = state.region_policy.observer_fast orelse return error.MissingObserverFast;
    try testing.expectEqual(@as(u64, 78), f2.key.activation);
    state.closeRegion(.{ .region_id = rid, .activation = 78 });
    try testing.expect(state.region_policy.observer_fast == null);
}

test "A-vii-e.2 observer inline cache: only survive verdicts answer inline, and the key is the whole query" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    // Same shape as the e.1 test: members {2, 5} of proto 83, root activation
    // (depth 1, call_seq 5). e.2 adds the INLINE probe over that cache, so what
    // this pins is the boundary between "answered without a call" and "deferred
    // to the real observer" — a false is always safe, a true never is.
    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .id = 83, .code = &code, .name = "inline-fastpath", .num_registers = 1 };
    const rid: RegionId = @enumFromInt(11);
    try state.region_policy.region_defs.put(gpa, rid, .{
        .members = try gpa.dupe(StructuralEdgeId, &.{}),
        .member_points = try gpa.dupe(ProgramPoint, &.{
            .{ .proto_id = 83, .source_pc = 2 },
            .{ .proto_id = 83, .source_pc = 5 },
        }),
        .owner = .{ .proto = &proto, .pc = 2, .proto_id = proto.id },
        .classifier = .{ .kind = .self_loop, .member_count = 1 },
        .armable = true,
    });
    try state.region_policy.source_exit_regions.put(gpa, .{ .trace_id = 9, .exit_instr = 0 }, try gpa.dupe(RegionId, &.{rid}));
    const exit: ExitKey = .{ .trace_id = 9, .exit_instr = 0 };
    const key: RegionKey = .{ .region_id = rid, .activation = 5 };

    state.setRegionContext(1, 5);
    _ = state.accountRegionProfit(exit, 3, .deferred);
    try testing.expect(state.region_policy.region_profit.contains(key));

    // (1) A freshly built `observer_fast` leaves the inline cache COLD — it is
    // warmed by a survive verdict, never by the rebuild, so the first instruction
    // after any refresh always goes through the real observer.
    try testing.expect(state.region_policy.observer_fast != null);
    try testing.expect(state.region_policy.observer_hot.words == null);
    try testing.expect(!state.observeFast(83, 2, 1, 5));

    // (2) One slow survive verdict warms it; the identical query then answers
    // inline, as does the region's OTHER member point (same span, same key).
    state.observeRegionProgramPoint(83, 2, 1, 5);
    try testing.expect(state.region_policy.observer_hot.words != null);
    try testing.expect(state.observeFast(83, 2, 1, 5));
    try testing.expect(state.observeFast(83, 5, 1, 5));

    // (3) Everything the slow predicate would answer differently is DECLINED
    // inline, so the real observer keeps ownership of every close decision:
    //   - a non-member pc inside the span bounds (pc 3 ∈ [2,6), bit clear),
    //   - a pc outside the span, on both sides (the `-%` wrap must not alias),
    //   - a different proto, a sibling activation, a shallower depth.
    try testing.expect(!state.observeFast(83, 3, 1, 5));
    try testing.expect(!state.observeFast(83, 9, 1, 5));
    try testing.expect(!state.observeFast(83, 0, 1, 5));
    try testing.expect(!state.observeFast(84, 2, 1, 5));
    try testing.expect(!state.observeFast(83, 2, 1, 6));
    try testing.expect(!state.observeFast(83, 2, 0, 5));
    // None of those declines touched the accumulator — declining is not closing.
    try testing.expect(state.region_policy.region_profit.contains(key));
    try testing.expectEqual(@as(u64, 0), state.region_policy.region_profit_flushes);

    // A frame deeper than the region's root survives whatever its pc
    // (doc 89 §6.19 E9), and becomes the context like any survivor.
    try testing.expect(state.observeFast(84, 9, 2, 7));
    try testing.expectEqual(@as(u32, 2), state.region_policy.regionContext().?.depth);
    try testing.expectEqual(@as(u64, 7), state.region_policy.regionContext().?.call_seq);
    try testing.expect(state.region_policy.region_profit.contains(key));

    // (4) A survive verdict answered inline must still refresh the activation
    // context, exactly as the observer's own member-hit branch does.
    state.region_policy.clearContext();
    try testing.expect(state.observeFast(83, 5, 1, 5));
    try testing.expectEqual(@as(u32, 1), state.region_policy.regionContext().?.depth);
    try testing.expectEqual(@as(u64, 5), state.region_policy.regionContext().?.call_seq);

    // (5) The hot entry borrows the owning span's bitset, so it must die with it.
    // Closing the region frees those words; a stale `words` pointer here would be
    // a use-after-free on the very next instruction.
    state.observeRegionProgramPoint(83, 3, 1, 5); // non-member → close
    try testing.expect(!state.region_policy.region_profit.contains(key));
    try testing.expect(state.region_policy.observer_fast == null);
    try testing.expect(state.region_policy.observer_hot.words == null);
    try testing.expect(!state.observeFast(83, 2, 1, 5));

    // (6) …and so must the multi-accumulator disable: with two live accumulators
    // the slow loop owns victim ordering, so the inline cache may not answer.
    state.setRegionContext(1, 5);
    _ = state.accountRegionProfit(exit, 3, .deferred);
    state.observeRegionProgramPoint(83, 2, 1, 5); // warm
    try testing.expect(state.observeFast(83, 2, 1, 5));
    state.setRegionContext(1, 78);
    _ = state.accountRegionProfit(exit, 3, .deferred);
    try testing.expectEqual(@as(usize, 2), state.regionProfitCount());
    try testing.expect(state.region_policy.observer_hot.words == null);
    try testing.expect(!state.observeFast(83, 2, 1, 5));
    state.closeRegion(.{ .region_id = rid, .activation = 5 });
    state.closeRegion(.{ .region_id = rid, .activation = 78 });
}

test "A-vii-e.2 observer inline cache: differential — the accelerated call site is state-identical to the bare observer" {
    const gpa = testing.allocator;
    // The accelerator's whole contract is "the interpreter's call site behaves
    // exactly as it did before". Prove it differentially: two identically-built
    // states driven by the same query stream, one through the interp.zig call
    // site (`observeFast` first, real observer on a decline) and one through the
    // bare observer, must end in the same accumulator state with the same flush
    // history. A cache that answered even one verdict wrongly diverges here.
    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .id = 83, .code = &code, .name = "differential", .num_registers = 1 };
    const rid: RegionId = @enumFromInt(11);
    const exit: ExitKey = .{ .trace_id = 9, .exit_instr = 0 };

    // {proto_id, pc, depth, call_seq}; a null entry re-opens the region instead.
    const Query = ?struct { u32, u32, u32, u64 };
    const stream = [_]Query{
        .{ 83, 2, 1, 5 }, // member at the root activation — the warm case
        .{ 83, 5, 1, 5 }, // the span's other member
        .{ 83, 2, 1, 5 },
        .{ 99, 1234, 2, 77 }, // deeper frame: survives whatever the pc
        .{ 83, 5, 1, 5 },
        .{ 83, 5, 2, 5 }, // deeper frame at a member pc
        .{ 83, 3, 1, 5 }, // non-member INSIDE the span bounds → close
        .{ 83, 2, 1, 5 }, // nothing live: both are no-ops
        null, // re-open
        .{ 83, 5, 1, 5 },
        .{ 84, 5, 1, 5 }, // member pc, wrong proto → close
        null,
        .{ 83, 2, 1, 5 },
        .{ 83, 2, 1, 6 }, // sibling activation at the root depth → close
        null,
        .{ 83, 5, 1, 5 },
        .{ 83, 0, 1, 5 }, // below the span base (the `-%` wrap case) → close
        null,
        .{ 83, 2, 1, 5 },
        .{ 83, 9, 1, 5 }, // past the span limit → close
    };

    var states: [2]TraceState = .{ TraceState.init(gpa), TraceState.init(gpa) };
    defer for (&states) |*s| s.deinit();
    for (&states, 0..) |*state, which| {
        try state.region_policy.region_defs.put(gpa, rid, .{
            .members = try gpa.dupe(StructuralEdgeId, &.{}),
            .member_points = try gpa.dupe(ProgramPoint, &.{
                .{ .proto_id = 83, .source_pc = 2 },
                .{ .proto_id = 83, .source_pc = 5 },
            }),
            .owner = .{ .proto = &proto, .pc = 2, .proto_id = proto.id },
            .classifier = .{ .kind = .self_loop, .member_count = 1 },
            .armable = true,
        });
        try state.region_policy.source_exit_regions.put(gpa, .{ .trace_id = 9, .exit_instr = 0 }, try gpa.dupe(RegionId, &.{rid}));
        state.setRegionContext(1, 5);
        _ = state.accountRegionProfit(exit, 3, .deferred);

        for (stream) |maybe_q| {
            const q = maybe_q orelse {
                state.setRegionContext(1, 5);
                _ = state.accountRegionProfit(exit, 3, .deferred);
                continue;
            };
            // which == 0: the interp.zig call site, verbatim. which == 1: bare.
            if (which == 0) {
                if (state.regionProfitCount() != 0 and !state.observeFast(q[0], q[1], q[2], q[3]))
                    state.observeRegionProgramPoint(q[0], q[1], q[2], q[3]);
            } else {
                if (state.regionProfitCount() != 0)
                    state.observeRegionProgramPoint(q[0], q[1], q[2], q[3]);
            }
        }
    }

    try testing.expectEqual(states[1].regionProfitCount(), states[0].regionProfitCount());
    try testing.expectEqual(states[1].region_policy.region_profit_flushes, states[0].region_policy.region_profit_flushes);
    try testing.expectEqual(states[1].region_policy.region_profit_flushed_work, states[0].region_policy.region_profit_flushed_work);
    try testing.expectEqual(states[1].region_policy.regionContext().?.depth, states[0].region_policy.regionContext().?.depth);
    try testing.expectEqual(states[1].region_policy.regionContext().?.call_seq, states[0].region_policy.regionContext().?.call_seq);
    // The stream ends on a close, and it must be the same close on both sides.
    try testing.expectEqual(@as(usize, 0), states[0].regionProfitCount());
    try testing.expect(states[1].region_policy.region_profit_flushes > 0);
}

test "A-vii-e.1 observer fast path: an over-cap pc range declines the cache; the slow path still closes" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    // Member pcs 4M+ apart: the per-proto span exceeds the bitset range cap, so
    // refreshObserverFast must decline (no giant allocation, no u32 overflow) and
    // the slow scan must still deliver both verdicts.
    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .id = 84, .code = &code, .name = "sparse", .num_registers = 1 };
    const rid: RegionId = @enumFromInt(12);
    try state.region_policy.region_defs.put(gpa, rid, .{
        .members = try gpa.dupe(StructuralEdgeId, &.{}),
        .member_points = try gpa.dupe(ProgramPoint, &.{
            .{ .proto_id = 84, .source_pc = 0 },
            .{ .proto_id = 84, .source_pc = (1 << 22) + 1 },
        }),
        .owner = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
        .classifier = .{ .kind = .self_loop, .member_count = 1 },
        .armable = true,
    });
    try state.region_policy.source_exit_regions.put(gpa, .{ .trace_id = 9, .exit_instr = 0 }, try gpa.dupe(RegionId, &.{rid}));
    const exit: ExitKey = .{ .trace_id = 9, .exit_instr = 0 };
    const key: RegionKey = .{ .region_id = rid, .activation = 5 };

    state.setRegionContext(1, 5);
    _ = state.accountRegionProfit(exit, 3, .deferred);
    try testing.expect(state.region_policy.region_profit.contains(key));
    try testing.expect(state.region_policy.observer_fast == null); // declined, not mis-built

    state.observeRegionProgramPoint(84, (1 << 22) + 1, 1, 5); // member via slow path: survives
    try testing.expect(state.region_policy.region_profit.contains(key));
    state.observeRegionProgramPoint(84, 1, 1, 5); // non-member via slow path: closes
    try testing.expect(!state.region_policy.region_profit.contains(key));
    try testing.expectEqual(@as(u64, 1), state.region_policy.region_profit_flushes);
}

test "A-iv region_profit: windows persist across physical re-entry and observer closes only on departure" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .id = 41, .code = &code, .name = "region", .num_registers = 1 };
    const rid: RegionId = @enumFromInt(7);
    const points = try gpa.dupe(ProgramPoint, &.{.{ .proto_id = 41, .source_pc = 0 }});
    const members = try gpa.dupe(StructuralEdgeId, &.{});
    try state.region_policy.region_defs.put(gpa, rid, .{
        .members = members,
        .member_points = points,
        .owner = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
        .classifier = .{ .kind = .self_loop, .member_count = 1 },
        .armable = true,
    });
    const source_set = try gpa.dupe(RegionId, &.{rid});
    try state.region_policy.source_exit_regions.put(gpa, .{ .trace_id = 9, .exit_instr = 0 }, source_set);

    state.setRegionContext(1, 99);
    _ = state.accountRegionProfit(.{ .trace_id = 9, .exit_instr = 0 }, 3, .deferred);
    try testing.expectEqual(@as(usize, 1), state.regionProfitCount());
    const key: RegionKey = .{ .region_id = rid, .activation = 99 };
    try testing.expectEqual(@as(u64, 3), state.region_policy.region_profit.get(key).?.outer_traversals);

    // Physical retirement/re-arm does not touch region_profit: another receipt for
    // the same logical id resumes the same window and crosses N=8 exactly once.
    _ = state.accountRegionProfit(.{ .trace_id = 9, .exit_instr = 0 }, 5, .deferred);
    try testing.expectEqual(@as(u64, 8), state.region_policy.region_profit.get(key).?.outer_traversals);
    try testing.expectEqual(@as(u64, 8), state.region_policy.region_profit.get(key).?.window_base);
    try testing.expectEqual(@as(u64, 1), state.region_policy.region_profit_flushes);
    state.observeRegionProgramPoint(41, 0, 1, 99);
    try testing.expectEqual(@as(usize, 1), state.regionProfitCount());
    state.observeRegionProgramPoint(41, 1, 1, 99);
    try testing.expectEqual(@as(usize, 0), state.regionProfitCount());
    try testing.expectEqual(@as(u64, 1), state.region_policy.region_profit_flushes); // exact-N exit: no zero remainder
}

test "A-iv region_profit: activation cleanup drops only the dying activation" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();
    const a: RegionKey = .{ .region_id = @enumFromInt(1), .activation = 10 };
    const b: RegionKey = .{ .region_id = @enumFromInt(1), .activation = 11 };
    try state.region_policy.region_profit.put(gpa, a, .{ .outer_traversals = 2, .root_frame_depth = 1, .root_call_seq = 10 });
    try state.region_policy.region_profit.put(gpa, b, .{ .outer_traversals = 4, .root_frame_depth = 2, .root_call_seq = 11 });
    state.dropRegionActivation(11);
    try testing.expectEqual(@as(usize, 1), state.regionProfitCount());
    try testing.expect(state.region_policy.region_profit.contains(a));
    try testing.expectEqual(@as(u64, 1), state.region_policy.region_profit_flushes);
    try testing.expectEqual(@as(u64, 4), state.region_policy.region_profit_flushed_work);
}

test "A-iv region_profit: same-activation owner collision flushes old before replacement" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();
    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .id = 55, .code = &code, .name = "cardinality", .num_registers = 1 };
    const r1: RegionId = @enumFromInt(1);
    const r2: RegionId = @enumFromInt(2);
    inline for (.{ r1, r2 }) |rid| {
        try state.region_policy.region_defs.put(gpa, rid, .{
            .members = try gpa.dupe(StructuralEdgeId, &.{}),
            .member_points = try gpa.dupe(ProgramPoint, &.{.{ .proto_id = 55, .source_pc = 0 }}),
            .owner = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
            .classifier = .{ .kind = .self_loop, .member_count = 1 },
            .armable = true,
        });
    }
    const ctx: RegionContext = .{ .depth = 1, .call_seq = 77 };
    const old = state.openRegion(r1, ctx).?;
    state.region_policy.region_profit.getPtr(old).?.outer_traversals = 3;
    _ = state.openRegion(r2, ctx).?; // direct H-3 collision/replacement path
    try testing.expectEqual(@as(usize, 1), state.regionProfitCount());
    try testing.expect(state.region_policy.region_profit.contains(.{ .region_id = r2, .activation = 77 }));
    try testing.expectEqual(@as(u64, 1), state.region_policy.region_profit_flushes);
    try testing.expectEqual(@as(u64, 3), state.region_policy.region_profit_flushed_work);
}

// ---------------------------------------------------------------------------
// Doc 33 — entry refusal is candidate evidence, not anchor thrash.
// ---------------------------------------------------------------------------

test "doc 33: entry refusals neither strike nor gate the anchor" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .code = &code, .name = "refusal", .num_registers = 1 };
    var t: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
            .instrs = &.{},
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 1,
    };

    var i: u32 = 0;
    while (i < state.config.max_entry_refusals) : (i += 1)
        state.onSideExit(&t, 0, .entry_refusal);

    try testing.expectEqual(state.config.max_entry_refusals, t.consec_refusals);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(t.code.anchor));
    try testing.expect(!state.isGated(t.code.anchor));
}

test "doc 33: an entry refusal does not clear an existing strike" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .code = &code, .name = "no-clear", .num_registers = 1 };
    var t: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
            .instrs = &.{},
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 1,
    };

    state.onSideExit(&t, 0, .entered);
    state.onSideExit(&t, 0, .entered);
    const before = state.penalty.get(t.code.anchor).?;
    state.onSideExit(&t, 0, .entry_refusal);

    try testing.expectEqual(@as(u32, 2), before);
    try testing.expectEqual(before, state.penalty.get(t.code.anchor).?);
    try testing.expectEqual(@as(u32, 1), t.consec_refusals);
}

test "doc 33: alternating deopts and refusals gate on deopts alone" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .code = &code, .name = "alternate", .num_registers = 1 };
    var t: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
            .instrs = &.{},
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 1,
    };

    var i: u32 = 0;
    while (i < state.config.max_penalty) : (i += 1) {
        state.onSideExit(&t, 0, .entered);
        state.onSideExit(&t, 0, .entry_refusal);
    }

    try testing.expectEqual(state.config.max_penalty, state.penalty.get(t.code.anchor).?);
    try testing.expect(state.isGated(t.code.anchor));
}

test "doc 33: max consecutive refusals are tracked but do not suppress selection" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .code = &code, .name = "suppress", .num_registers = 1 };
    var refused: Trace = .{ .code = .{
        .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
        .instrs = &.{},
        .consts = &.{},
        .entry_slots = &.{},
        .entry_guards = &.{},
    }, .id = 1, .hit_count = 10 };
    try state.registry.attach(&refused);
    defer state.registry.detachAll();

    var i: u32 = 0;
    while (i < state.config.max_entry_refusals) : (i += 1)
        state.onSideExit(&refused, 0, .entry_refusal);

    // The counter saturates but the trace remains selectable — suppression
    // would deadlock (a skipped trace can never reset its counter).
    try testing.expect(refused.consec_refusals >= state.config.max_entry_refusals);
    try testing.expectEqual(&refused, state.findTrace(&proto, 0).?);
    try testing.expect(!state.isGated(refused.code.anchor));
}

test "doc 89 §6.15 item 8: a .link runs the most-hit sibling root its live state fits, and none it does not" {
    // Sibling roots at one header: an int root with more hits and a float
    // one. A committed root checks its entry types only where its body
    // reaches them on tier 1a, so the untyped pick would run a float state
    // through the int root. The `.link`'s run pick goes by contract.
    var state = TraceState.init(testing.allocator);
    defer state.deinit();
    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .code = &code, .name = "siblings", .num_registers = 2 };
    const anchor: AnchorKey = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
    var loop_tail = [_]IrInstr{.{ .op = .loop }};
    var int_guards = [_]trace.EntryGuard{.{ .slot = 1, .ty = .int }};
    var float_guards = [_]trace.EntryGuard{.{ .slot = 1, .ty = .float }};
    var int_root: Trace = .{ .code = .{ .anchor = anchor, .instrs = &loop_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &int_guards }, .id = 1, .hit_count = 50 };
    var float_root: Trace = .{ .code = .{ .anchor = anchor, .instrs = &loop_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &float_guards }, .id = 2, .hit_count = 5 };
    try state.registry.attach(&int_root);
    try state.registry.attach(&float_root);
    defer state.registry.detachAll();

    var tags = [_]u8{ 0, 0 };
    var payloads = [_]u64{ 0, 0 };
    const regs = RegWindow.of(&tags, &payloads);

    regs.set(1, Value.float(0.5));
    try testing.expectEqual(&float_root, state.findFittingLoopTrace(&proto, 0, regs).?);
    try testing.expectEqual(&int_root, state.findLoopTrace(&proto, 0).?); // the untyped pick
    regs.set(1, Value.int(3));
    try testing.expectEqual(&int_root, state.findFittingLoopTrace(&proto, 0, regs).?);
    // No sibling fits: no pick (the burst ends at the header and the
    // dispatcher's typed walk takes over).
    regs.set(1, Value.nil());
    try testing.expectEqual(@as(?*Trace, null), state.findFittingLoopTrace(&proto, 0, regs));
    // Two fitting roots: the most-hit one; equal hits, the first in cache
    // order (`findLoopTrace`'s tie rule).
    var int_twin: Trace = .{ .code = .{ .anchor = anchor, .instrs = &loop_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &int_guards }, .id = 3, .hit_count = 80 };
    try state.registry.attach(&int_twin);
    regs.set(1, Value.int(3));
    try testing.expectEqual(&int_twin, state.findFittingLoopTrace(&proto, 0, regs).?);
    int_twin.hit_count = 50;
    try testing.expectEqual(&int_root, state.findFittingLoopTrace(&proto, 0, regs).?);
    // A lone root the state does not fit is no pick either.
    state.registry.detachAll();
    try state.registry.attach(&float_root);
    try testing.expectEqual(@as(?*Trace, null), state.findFittingLoopTrace(&proto, 0, regs));
    regs.set(1, Value.float(1.5));
    try testing.expectEqual(&float_root, state.findFittingLoopTrace(&proto, 0, regs).?);
}

test "doc 89 §6.15 item 8 (round 14): a .link arms to the root its close validated while it lives" {
    // The ARM pick never reads live state: it is the recorded root
    // (`TraceCode.link_root`) even when a sibling has more hits, and the
    // cache's untyped pick once that root is gone or names no root here.
    var state = TraceState.init(testing.allocator);
    defer state.deinit();
    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .code = &code, .name = "arm", .num_registers = 2 };
    const header: AnchorKey = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
    const elsewhere: AnchorKey = .{ .proto = &proto, .pc = 1, .proto_id = proto.id };
    var loop_tail = [_]IrInstr{.{ .op = .loop }};
    var link_tail = [_]IrInstr{.{ .op = .link }};
    var int_root: Trace = .{ .code = .{ .anchor = header, .instrs = &loop_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} }, .id = 1, .hit_count = 50 };
    var float_root: Trace = .{ .code = .{ .anchor = header, .instrs = &loop_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} }, .id = 2, .hit_count = 5 };
    // A loop root at another header: a recorded id that resolves to it is
    // not a root of this header.
    var other_root: Trace = .{ .code = .{ .anchor = elsewhere, .instrs = &loop_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} }, .id = 3, .hit_count = 500 };
    var link: Trace = .{ .code = .{ .anchor = elsewhere, .instrs = &link_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{}, .link_root = 2 }, .id = 4 };
    try state.registry.attach(&int_root);
    try state.registry.attach(&float_root);
    try state.registry.attach(&other_root);
    try state.registry.attach(&link);
    defer state.registry.detachAll();

    try testing.expectEqual(&float_root, state.linkArmRoot(&link, &proto, 0).?);
    link.code.link_root = null;
    try testing.expectEqual(&int_root, state.linkArmRoot(&link, &proto, 0).?);
    link.code.link_root = 3;
    try testing.expectEqual(&int_root, state.linkArmRoot(&link, &proto, 0).?);
    // The recorded root retired: the untyped pick.
    link.code.link_root = 2;
    try testing.expect(state.registry.detach(&float_root));
    try testing.expectEqual(&int_root, state.linkArmRoot(&link, &proto, 0).?);
}

test "doc 89 §6.15 link contract part 5: a .link's recorded root resolves by id alone, and only while it is a root of that header" {
    // The hop top trusts this root without reading its contract, so there
    // is no fallback in it: a speculative close, an id at another header
    // and a retired root all yield null (the run pick then goes by
    // contract), never the cache's untyped pick.
    var state = TraceState.init(testing.allocator);
    defer state.deinit();
    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .code = &code, .name = "recorded", .num_registers = 2 };
    const header: AnchorKey = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
    const elsewhere: AnchorKey = .{ .proto = &proto, .pc = 1, .proto_id = proto.id };
    var loop_tail = [_]IrInstr{.{ .op = .loop }};
    var link_tail = [_]IrInstr{.{ .op = .link }};
    var hot_root: Trace = .{ .code = .{ .anchor = header, .instrs = &loop_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} }, .id = 1, .hit_count = 50 };
    var recorded: Trace = .{ .code = .{ .anchor = header, .instrs = &loop_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} }, .id = 2, .hit_count = 5 };
    var other_root: Trace = .{ .code = .{ .anchor = elsewhere, .instrs = &loop_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} }, .id = 3, .hit_count = 500 };
    var link: Trace = .{ .code = .{ .anchor = elsewhere, .instrs = &link_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{}, .link_root = 2 }, .id = 4 };
    try state.registry.attach(&hot_root);
    try state.registry.attach(&recorded);
    try state.registry.attach(&other_root);
    try state.registry.attach(&link);
    defer state.registry.detachAll();

    const none: ?*Trace = null;
    try testing.expectEqual(&recorded, state.linkRecordedRoot(&link, &proto, 0).?);
    link.code.link_root = null;
    try testing.expectEqual(none, state.linkRecordedRoot(&link, &proto, 0));
    link.code.link_root = 3;
    try testing.expectEqual(none, state.linkRecordedRoot(&link, &proto, 0));
    // A `.link` trace's id is not a root.
    link.code.link_root = 4;
    try testing.expectEqual(none, state.linkRecordedRoot(&link, &proto, 1));
    link.code.link_root = 2;
    try testing.expect(state.registry.detach(&recorded));
    try testing.expectEqual(none, state.linkRecordedRoot(&link, &proto, 0));
}

test "doc 89 §6.15 item 8: collectInnerRoots keeps the most-hit loop roots, ties in cache order, up to the cap" {
    var state = TraceState.init(testing.allocator);
    defer state.deinit();
    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .code = &code, .name = "roots", .num_registers = 1 };
    const header: AnchorKey = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
    var loop_tail = [_]IrInstr{.{ .op = .loop }};
    var link_tail = [_]IrInstr{.{ .op = .link }};
    const max = trace_recorder.RecordingSession.max_inner_roots;
    // Two more roots than the cap, and a `.link` trace at the header that is
    // no root. Hits in cache order: 3, 7, 7, 1, 9, 3, 0, 5, 7, 2.
    const hits = [_]u64{ 3, 7, 7, 1, 9, 3, 0, 5, 7, 2 };
    comptime std.debug.assert(hits.len == max + 2);
    var roots: [hits.len]Trace = undefined;
    for (&roots, hits, 0..) |*t, h, i| {
        t.* = .{ .code = .{ .anchor = header, .instrs = &loop_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} }, .id = @intCast(i + 1), .hit_count = h };
    }
    var not_root: Trace = .{ .code = .{ .anchor = header, .instrs = &link_tail, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} }, .id = 50, .hit_count = 1000 };
    try state.registry.attach(&roots[0]);
    try state.registry.attach(&not_root);
    for (roots[1..]) |*t| try state.registry.attach(t);
    defer state.registry.detachAll();

    var ctx: trace_recorder.RecordingSession.InstructionContext = .{};
    state.collectInnerRoots(&proto, 0, &ctx);
    // Most hits first, ties in cache order; the two least-hit (ids 7 and
    // 4, hits 0 and 1) are left out.
    const want = [_]u32{ 5, 2, 3, 9, 8, 1, 6, 10 };
    try testing.expectEqual(@as(usize, max), ctx.innerRoots().len);
    for (ctx.innerRoots(), want) |r, id| try testing.expectEqual(id, r.id);
}

test "doc 33: a body entry resets the refusal streak" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .code = &code, .name = "reset", .num_registers = 1 };
    var t: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
            .instrs = &.{},
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 1,
    };

    var i: u32 = 0;
    while (i < state.config.max_entry_refusals - 1) : (i += 1)
        state.onSideExit(&t, 0, .entry_refusal);
    state.onSideExit(&t, 0, .entered);

    try testing.expectEqual(@as(u32, 0), t.consec_refusals);
}

test "doc 33: a maxed refusal counter does not suppress the candidate from selection" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{Instr.op0(.load_nil)};
    const proto = Proto{ .code = &code, .name = "siblings", .num_registers = 1 };
    const anchor: AnchorKey = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
    // A trace with a maxed refusal counter is still selectable — suppression
    // deadlocks (a skipped trace can never be entered, so the counter can
    // never reset). The counter is observational, not a gate.
    var refused: Trace = .{ .code = .{
        .anchor = anchor,
        .instrs = &.{},
        .consts = &.{},
        .entry_slots = &.{},
        .entry_guards = &.{},
    }, .id = 1, .hit_count = 100, .consec_refusals = state.config.max_entry_refusals };
    var sibling: Trace = .{ .code = .{
        .anchor = anchor,
        .instrs = &.{},
        .consts = &.{},
        .entry_slots = &.{},
        .entry_guards = &.{},
    }, .id = 2, .hit_count = 1 };
    try state.registry.attach(&refused);
    try state.registry.attach(&sibling);
    defer state.registry.detachAll();

    // findTrace returns the highest-hit candidate; the maxed counter does not
    // exclude it. Both candidates remain eligible, and the anchor is not gated.
    try testing.expectEqual(&refused, state.findTrace(&proto, 0).?);
    try testing.expect(!state.isGated(anchor));
}

// ---------------------------------------------------------------------------
// Doc 31 — record vs dispatch gate split (D1) + clear-on-productive (D2).
// The unit half of the §6 matrix; the e2e ratchet regression lives in
// interp_native_test.zig, the entry-patch interactions in
// trace_entrypatch_test.zig.
// ---------------------------------------------------------------------------

test "doc 31 D2: any productive receipt clears the strike; only consecutive zeros gate" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .code = &code, .name = "t", .num_registers = 1 };
    var t: Trace = .{
        .code = .{
            .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
            .instrs = &.{},
            .consts = &.{},
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
        .id = 1,
    };
    const key = t.code.anchor;

    // The str_gmatch ratchet shape: productive receipts BELOW min_useful
    // (7-token instances) with an isolated designed-exit zero (exhaustion,
    // guard_gc admission) per instance. Under the old `completed >=
    // min_useful` clear the zeros ratcheted the penalty monotonically —
    // the productive receipts could never un-earn them (measured: 2.6%
    // native residency on a healthy trace). Now each productive receipt
    // resets the strike, so this alternation runs forever without gating.
    var i: u32 = 0;
    while (i < state.config.max_penalty * 4) : (i += 1) {
        state.onSideExit(&t, state.config.min_useful - 1, .entered); // productive, below min_useful
        state.onSideExit(&t, 0, .entered); // designed-exit zero
        try testing.expect(!state.isGated(key));
        try testing.expect((state.penalty.get(key) orelse 0) <= 1);
    }
    try testing.expectEqual(@as(usize, 0), state.gate.count());

    // Turnstile preserved: consecutive zeros with NO productive receipt in
    // between (gc_stress-shaped anchors, corrupted iterator state) still
    // reach max_penalty and gate exactly as before.
    var j: u32 = 0;
    while (j < state.config.max_penalty) : (j += 1) state.onSideExit(&t, 0, .entered);
    try testing.expect(state.isGated(key));

    // The clear is dispatch-only: pre-seed a record gate, then a single
    // productive receipt (even completed=1) clears penalty AND the dispatch
    // gate but never the record gate — productive dispatch is not evidence
    // about recording.
    state.gateRecordAnchor(key, .record_abort);
    state.onSideExit(&t, 1, .entered);
    try testing.expectEqual(@as(?u32, null), state.penalty.get(key));
    try testing.expect(!state.isGated(key));
    try testing.expectEqual(@as(usize, 0), state.gate.count());
    try testing.expect(state.record_gate.contains(key));
}

test "doc 31 D1: record and dispatch gates escalate and expire independently" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .code = &code, .name = "t", .num_registers = 1 };
    const key: AnchorKey = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };

    // One record strike: recording is barred through the cooldown; dispatch
    // never is.
    state.gateRecordAnchor(key, .record_abort);
    try testing.expect(state.isRecordGated(key));
    try testing.expect(!state.isGated(key));
    try testing.expect(state.recordingBarred(key));

    // Cooldown elapses: recording eligible again, but the map entry remains
    // (the onBackEdge retry probe depends on `contains`).
    state.tick = state.record_gate.get(key).?.retry_at;
    try testing.expect(!state.isRecordGated(key));
    try testing.expect(!state.recordingBarred(key));
    try testing.expect(state.record_gate.contains(key));

    // Record-map permanence (max_strikes) bars recording forever but never
    // dispatch: the committed traces keep running.
    var i: u32 = 0;
    while (i < state.config.max_strikes) : (i += 1) state.gateRecordAnchor(key, .record_abort);
    state.tick = std.math.maxInt(u64); // no cooldown can save it
    try testing.expect(state.isRecordGated(key));
    try testing.expect(!state.isGated(key));
    try testing.expect(state.recordingBarred(key));

    // Dispatch-map permanence bars BOTH (recordingBarred consults both
    // maps), and `gateNativeUnsupported` still writes the dispatch map —
    // the tier-1a-slower protection is intact.
    const key2: AnchorKey = .{ .proto = &proto, .pc = 1, .proto_id = proto.id };
    state.gateNativeUnsupported(key2);
    try testing.expect(state.gate.contains(key2));
    var k: u32 = 0;
    while (k < state.config.max_strikes) : (k += 1) state.gateAnchor(key2, .native_unsupported);
    try testing.expect(state.isGated(key2));
    try testing.expect(state.recordingBarred(key2));
    try testing.expect(!state.isRecordGated(key2)); // record map untouched
}

test "doc 89 round 18: an exit-side recording's abort does not strike the record gate; any other continuation's does" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .code = &code, .name = "t", .num_registers = 1 };
    const key: AnchorKey = .{ .proto = &proto, .pc = 1, .proto_id = proto.id };

    // Requested by a wanted exit: bounded by the exit's `tryside`.
    try state.rec.reset(gpa, key, 1);
    state.rec.kind = .continuation;
    state.rec.side_src = .{ .trace_id = 7, .exit_instr = 3 };
    state.syncRecordingBit();
    state.abort(.nyi_opcode);
    try testing.expect(!state.rec.active);
    try testing.expect(!state.record_gate.contains(key));

    // A continuation no exit asked for answers to the gate and strikes it.
    try state.rec.reset(gpa, key, 1);
    state.rec.kind = .continuation;
    state.syncRecordingBit();
    state.abort(.nyi_opcode);
    try testing.expect(state.isRecordGated(key));
}

test "doc 31: an aborted root recording retries after the record cooldown despite a stale hot counter" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();
    state.config.hotloop = 3;

    const proto = Proto{ .code = &.{}, .name = "t", .num_registers = 2 };
    const key: AnchorKey = .{ .proto = &proto, .pc = 7, .proto_id = proto.id };

    // Warm to hot: the third back-edge arms (the one-shot `== hotloop`
    // crossing).
    state.onBackEdge(&proto, 7, RegWindow.empty);
    state.onBackEdge(&proto, 7, RegWindow.empty);
    state.onBackEdge(&proto, 7, RegWindow.empty);
    try testing.expect(state.isRecording());

    // Simulate the abort's observable effect: the recording dies and the
    // anchor is record-gated (`abort()` → `gateRecordAnchor(.record_abort)`).
    state.stopRecordingForTest();
    state.gateRecordAnchor(key, .record_abort);

    // While the record cooldown runs, back-edges do NOT re-arm...
    state.onBackEdge(&proto, 7, RegWindow.empty);
    try testing.expect(!state.isRecording());

    // ...but once it elapses, the `contains` probe grants the one retry even
    // though the warming counter (now 5) is far past the `== hotloop`
    // crossing. Without record_gate in that probe an aborted ROOT recording
    // could never retry (doc 31 §3, review B3).
    state.tick = state.record_gate.get(key).?.retry_at;
    state.onBackEdge(&proto, 7, RegWindow.empty);
    try testing.expect(state.isRecording());
    try testing.expectEqual(@as(u32, 7), state.rec.anchor.pc);
}

test "doc 31: a pending continuation/replay-side request gated after creation is declined at start" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    const proto = Proto{ .code = &.{}, .name = "t", .num_registers = 2 };
    const key: AnchorKey = .{ .proto = &proto, .pc = 4, .proto_id = proto.id };

    // Continuation request created, then the anchor is gated before tier-0
    // reaches it: the request is consumed but no recording starts (doc 31
    // §3, review B3 — final eligibility check at `rec.reset` time).
    state.setPendingExitAnchor(key);
    state.gateAnchor(key, .legacy_thrash);
    state.maybeStartContinuation(&proto, 4);
    try testing.expect(!state.isRecording());
    try testing.expectEqual(@as(?AnchorKey, null), state.pending_exit_anchor);

    // Same for the replay-side path, with a RECORD gate this time — both
    // maps bar recording starts.
    state.clearDispatchGate(key);
    state.setPendingReplayAnchor(key);
    state.gateRecordAnchor(key, .record_abort);
    state.maybeStartReplaySide(&proto, 4);
    try testing.expect(!state.isRecording());
    try testing.expectEqual(@as(?AnchorKey, null), state.pending_replay_anchor);

    // Control: with both gates clear the same request DOES start a recording
    // — the decline above was the gate, not the plumbing.
    _ = state.record_gate.remove(key);
    state.noteGatesChanged();
    state.setPendingExitAnchor(key);
    state.maybeStartContinuation(&proto, 4);
    try testing.expect(state.isRecording());
}

test "doc 31 D1: clearCache drops the record gate (epoch boundary, leak-checked)" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    const proto = Proto{ .code = &.{}, .name = "t" };
    state.gateRecordAnchor(.{ .proto = &proto, .pc = 0, .proto_id = proto.id }, .record_abort);
    state.gateRecordAnchor(.{ .proto = &proto, .pc = 1, .proto_id = proto.id }, .commit_failure);
    try testing.expectEqual(@as(usize, 2), state.record_gate.count());
    state.clearCache();
    try testing.expectEqual(@as(usize, 0), state.record_gate.count());
    // `deinit` under std.testing.allocator leak-checks the map allocation
    // itself (doc 31 §6 test 9).
}

/// Entries of `state.bar_cache` that memoize `key` (0 or 1).
fn barEntriesFor(state: *const TraceState, key: AnchorKey) usize {
    const tab = state.bar_cache orelse return 0;
    var n: usize = 0;
    for (tab) |e| {
        if (e.proto == key.proto and e.pc == key.pc) n += 1;
    }
    return n;
}

test "bar memo: a barred continuation is remembered, and expiry or a gate change lets counting resume" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();
    state.config.enabled = true;

    const code = [_]Instr{ Instr.op0(.halt), Instr.op0(.halt), Instr.op0(.ret) };
    const proto = Proto{ .code = &code, .name = "t", .num_registers = 2 };
    const key: AnchorKey = .{ .proto = &proto, .pc = trace.CONT_PC_BIT | 1, .proto_id = proto.id };

    // Barred, no trace: the return is refused and memoized, not counted.
    state.gateRecordAnchor(key, .record_abort);
    state.onRetResume(&proto, 1, 0, 0, &code);
    try testing.expectEqual(@as(usize, 1), barEntriesFor(&state, key));
    try testing.expectEqual(@as(?u32, null), state.counters.get(key));
    // A memo hit refuses the same way (safe builds assert it against the maps).
    state.onRetResume(&proto, 1, 0, 0, &code);
    try testing.expectEqual(@as(?u32, null), state.counters.get(key));

    // The cooldown elapses: the memo no longer applies and the return counts.
    state.tick = state.record_gate.get(key).?.retry_at;
    state.onRetResume(&proto, 1, 0, 0, &code);
    try testing.expectEqual(@as(?u32, 1), state.counters.get(key));

    // Barred again and memoized; then the gate goes away early. The
    // generation retires the memo, so the next return counts at once.
    state.gateRecordAnchor(key, .record_abort);
    state.onRetResume(&proto, 1, 0, 0, &code);
    try testing.expectEqual(@as(?u32, 1), state.counters.get(key));
    _ = state.record_gate.remove(key);
    state.noteGatesChanged();
    state.onRetResume(&proto, 1, 0, 0, &code);
    try testing.expectEqual(@as(?u32, 2), state.counters.get(key));
}

test "bar memo: an abandoned head stays refused without counting" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();
    state.config.enabled = true;

    const code = [_]Instr{ Instr.op0(.halt), Instr.op0(.ret) };
    const proto = Proto{ .code = &code, .name = "h", .num_registers = 1 };
    const key: AnchorKey = .{ .proto = &proto, .pc = trace.FUNC_HEAD_PC, .proto_id = proto.id };

    var i: u32 = 0;
    while (i < state.config.max_strikes) : (i += 1) state.gateRecordAnchor(key, .record_abort);
    try testing.expect(state.recordingAbandoned(key));
    state.onCallEntry(&proto, 0, 0, &code);
    try testing.expectEqual(@as(usize, 1), barEntriesFor(&state, key));
    // Abandoned is forever: far past every window, calls are still refused.
    state.tick = std.math.maxInt(u64) / 2;
    state.onCallEntry(&proto, 0, 0, &code);
    try testing.expectEqual(@as(?u32, null), state.counters.get(key));
}

test "gate: striking an abandoned gate again leaves it and the gate generation alone" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    const proto = Proto{ .code = &.{}, .name = "t" };
    const key: AnchorKey = .{ .proto = &proto, .pc = 6, .proto_id = proto.id };

    // Up to abandonment every strike escalates and moves the generation.
    var i: u32 = 0;
    while (i < state.config.max_strikes) : (i += 1) {
        const gen = state.gate_gen;
        state.gateAnchor(key, .legacy_thrash);
        state.gateRecordAnchor(key, .record_abort);
        try testing.expect(state.gate_gen != gen);
    }
    try testing.expect(state.recordingAbandoned(key));
    const dispatch_gate = state.gate.get(key).?;
    const record_gate = state.record_gate.get(key).?;
    try testing.expectEqual(state.config.max_strikes, dispatch_gate.strikes);

    // Past it, a strike is a no-op on both maps: same entry, same
    // generation, so the bar memo and the settled return sites stand.
    const gen = state.gate_gen;
    state.tick += 1000;
    state.gateAnchor(key, .region_decay);
    state.gateRecordAnchor(key, .commit_failure);
    try testing.expectEqual(gen, state.gate_gen);
    try testing.expectEqual(dispatch_gate, state.gate.get(key).?);
    try testing.expectEqual(record_gate, state.record_gate.get(key).?);
    try testing.expect(state.isGated(key));
    try testing.expect(state.isRecordGated(key));

    // Removing the gate and striking again starts a fresh one.
    state.clearDispatchGate(key);
    try testing.expect(!state.isGated(key));
    state.gateAnchor(key, .legacy_thrash);
    try testing.expectEqual(@as(u32, 1), state.gate.get(key).?.strikes);
    try testing.expect(state.gate_gen != gen);
}

test "head want: another anchor's hot exit displaces a stale want; the same anchor's does not" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();
    state.config.hotexit = 2;

    const proto_a = Proto{ .code = &.{}, .name = "a", .num_registers = 1 };
    const proto_b = Proto{ .code = &.{}, .name = "b", .num_registers = 1 };
    const key_a: AnchorKey = .{ .proto = &proto_a, .pc = trace.FUNC_HEAD_PC, .proto_id = proto_a.id };
    const key_b: AnchorKey = .{ .proto = &proto_b, .pc = trace.FUNC_HEAD_PC, .proto_id = proto_b.id };
    var counts_a = [_]u8{ 0, 0, 0 };
    var counts_a2 = [_]u8{ 0, 0, 0 };
    var counts_b = [_]u8{ 0, 0, 0 };
    const empty: trace.TraceCode = .{ .anchor = key_a, .instrs = &.{}, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} };
    var ta: Trace = .{ .code = empty, .id = 1, .exit_counts = &counts_a };
    var ta2: Trace = .{ .code = empty, .id = 2, .exit_counts = &counts_a2 };
    var tb: Trace = .{ .code = empty, .id = 3, .exit_counts = &counts_b };
    tb.code.anchor = key_b;

    // `a`'s exit 1 gets hot and raises the want.
    state.noteTakenExit(&ta, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, null), state.wants_head_sibling);
    state.noteTakenExit(&ta, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, key_a), state.wants_head_sibling);
    try testing.expectEqual(@as(?ExitKey, .{ .trace_id = 1, .exit_instr = 1 }), state.head_want_src);

    // A second trace at the SAME anchor getting hot keeps the standing
    // want and its source: one want per anchor, first source wins.
    state.noteTakenExit(&ta2, 2, 0, .legacy);
    state.noteTakenExit(&ta2, 2, 0, .legacy);
    try testing.expectEqual(@as(?ExitKey, .{ .trace_id = 1, .exit_instr = 1 }), state.head_want_src);

    // No walk at `a` consumed it. `b`'s exit gets hot: the stale want must
    // not bar it. Before the fix it did, for the rest of the run.
    state.noteTakenExit(&tb, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, key_a), state.wants_head_sibling);
    state.noteTakenExit(&tb, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, key_b), state.wants_head_sibling);
    try testing.expectEqual(@as(?ExitKey, .{ .trace_id = 3, .exit_instr = 1 }), state.head_want_src);

    // Nothing is lost: `a`'s counter is saturated, so its next zero exit
    // takes the slot back.
    state.noteTakenExit(&ta, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, key_a), state.wants_head_sibling);
    try testing.expectEqual(@as(?ExitKey, .{ .trace_id = 1, .exit_instr = 1 }), state.head_want_src);

    // A barred anchor raises nothing and displaces nothing (doc 31 D1).
    state.gateRecordAnchor(key_b, .record_abort);
    state.noteTakenExit(&tb, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, key_a), state.wants_head_sibling);
}

test "side want: another anchor's hot exit displaces a stale want; the same anchor's does not" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();
    state.config.hotexit = 2;

    const proto = Proto{ .code = &.{}, .name = "t", .num_registers = 1 };
    const key_a: AnchorKey = .{ .proto = &proto, .pc = 2, .proto_id = proto.id };
    const key_b: AnchorKey = .{ .proto = &proto, .pc = 9, .proto_id = proto.id };
    var counts: [3][3]u8 = @splat(@splat(0));
    var traces: [3]Trace = undefined;
    for (&traces, &counts, [_]AnchorKey{ key_a, key_a, key_b }, 1..) |*t, *c, key, id| t.* = .{
        .code = .{ .anchor = key, .instrs = &.{}, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} },
        .id = @intCast(id),
        .exit_counts = c,
    };
    const ta, const ta2, const tb = .{ &traces[0], &traces[1], &traces[2] };

    // An exit that made progress asks for nothing, however hot.
    for (0..3) |_| state.noteTakenExit(ta, 0, 1, .legacy);
    try testing.expectEqual(@as(?AnchorKey, null), state.wants_side_trace);

    for (0..2) |_| state.noteTakenExit(ta, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, key_a), state.wants_side_trace);
    try testing.expectEqual(@as(?ExitKey, .{ .trace_id = 1, .exit_instr = 1 }), state.side_want_src);

    // Same anchor: the first source keeps the slot.
    for (0..3) |_| state.noteTakenExit(ta2, 2, 0, .legacy);
    try testing.expectEqual(@as(?ExitKey, .{ .trace_id = 1, .exit_instr = 1 }), state.side_want_src);

    // Another anchor in the same proto takes it once its exit is hot.
    state.noteTakenExit(tb, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, key_a), state.wants_side_trace);
    state.noteTakenExit(tb, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, key_b), state.wants_side_trace);
    try testing.expectEqual(@as(?ExitKey, .{ .trace_id = 3, .exit_instr = 1 }), state.side_want_src);

    // Nothing is lost: `a`'s next firing takes it back. A barred anchor
    // raises nothing and displaces nothing.
    state.noteTakenExit(ta, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, key_a), state.wants_side_trace);
    state.gateRecordAnchor(key_b, .record_abort);
    state.noteTakenExit(tb, 1, 0, .legacy);
    try testing.expectEqual(@as(?AnchorKey, key_a), state.wants_side_trace);
}

test "doc 88: loop_leave backoff counts own back-edges, not unrelated global ticks" {
    const gpa = testing.allocator;
    var state = TraceState.init(gpa);
    defer state.deinit();

    var code = [_]Instr{ Instr.op0(.load_nil), Instr.op0(.load_nil) };
    const proto = Proto{ .code = &code, .name = "t", .num_registers = 1 };
    const key: AnchorKey = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
    var tags = [_]u8{0};
    var payloads = [_]u64{0};
    const regs: @import("regwindow.zig").RegWindow = .{ .tags = &tags, .payloads = &payloads, .n = 1 };

    // Warm up past `hotloop` and exhaust `lleave_fast_retries` with `.loop_leave` aborts.
    try state.counters.put(gpa, key, state.config.hotloop);
    var k: u32 = 0;
    while (k < state.config.lleave_fast_retries) : (k += 1) {
        state.rec.active = true;
        state.rec.anchor = key;
        state.abort(.loop_leave);
    }
    // Past fast retries, `.loop_leave` backs off via `lleave_count.retry_at_count`
    // and never strikes `record_gate` or permanently abandons the anchor.
    try testing.expect(!state.record_gate.contains(key));
    try testing.expect(!state.recordingAbandoned(key));
    const st1 = state.lleave_count.get(key).?;
    try testing.expectEqual(state.config.lleave_fast_retries, st1.count);
    try testing.expect(st1.retry_at_count > state.counters.get(key).?);

    // Unrelated loops advancing global `tick` by 100k must NOT trigger a retry
    // on this anchor's very next single back-edge.
    state.tick += 100_000;
    state.onBackEdge(&proto, 0, regs);
    try testing.expect(!state.isRecording());

    // Advancing this anchor's OWN back-edges to `retry_at_count` arms a retry.
    const need = st1.retry_at_count - state.counters.get(key).?;
    var i: u32 = 0;
    while (i < need) : (i += 1) {
        state.onBackEdge(&proto, 0, regs);
    }
    try testing.expect(state.isRecording());
}
