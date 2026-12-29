//! Doc 56 §4.3 (Phase 2): pure tests for exit attachability and the
//! resume pc. Every rule in `trace_exit_attach` is pinned by a fixture
//! that breaks exactly that rule, and the commit-time memo is pinned
//! equal to the scanning oracle.

const std = @import("std");
const testing = std.testing;
const bytecode = @import("bytecode.zig");
const trace_ir = @import("trace_ir.zig");
const trace_code = @import("trace_code.zig");
const trace_types = @import("trace_types.zig");
const trace_snapshot = @import("trace_snapshot.zig");
const value = @import("value.zig");
const attach = @import("trace_exit_attach.zig");

const I = trace_ir.IrInstr;
const Instr = bytecode.Instr;
const Value = value.Value;
const Verdict = attach.Verdict;
const ExitProvEntry = trace_types.ExitProvEntry;
const GuardProvenance = trace_types.GuardProvenance;
const TraceCode = trace_code.TraceCode;

const PROTO_ID: u32 = 5602;

/// The guest loop the fixture was "recorded" from:
///
///   0: add               pre-loop
///   1: lt   r2 = r0<r1   loop header (the anchor)
///   2: jmp_if_false r2 → 6
///   3: add  r0 += k
///   4: set_index t[r0] = k
///   5: add
///   6: add               the join
///   7: jmp → 1           back-edge
///   8: ret
fn guestCode() [9]Instr {
    return .{
        Instr.opABC(.add, 3, 3, 3),
        Instr.opABC(.lt, 2, 0, 1),
        Instr.opAx(.jmp_if_false, 2, 3),
        Instr.opABC(.add, 0, 0, 3),
        Instr.opABC(.set_index, 4, 0, 3),
        Instr.opABC(.add, 5, 0, 3),
        Instr.opABC(.add, 5, 5, 3),
        // Doc 58: the loop's back-edge. A backward `jmp` is only a closer now,
        // so the fixture's enclosing loop is spelled with a real back-edge
        // whose header is the anchor (pc 1). Which of the three loop ops it is
        // does not matter to any rule under test — they all answer through
        // `bytecode.loopHeaderOf`.
        Instr.opAx(.for_loop, 0, -7),
        Instr.opAB(.ret, 0, 1),
    };
}

// Exits of the fixture trace (committed instruction indices).
const E_BRANCH = 4; // pc 2's branch: recorded truthy (fell through), exits to 6
const E_ADD = 7; // pc 3's result type
const E_BOUNDS = 9; // pc 4's bounds check
const E_LATE = 11; // pc 5's result type, below pc 4's sunk store

fn traceInstrs() [16]I {
    return .{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: n
        .{ .op = .slot_load, .aux = 2 }, // 2: t
        .{ .op = .lt, .a = 0, .b = 1, .ord = 1 }, // 3        pc 1
        .{ .op = .guard_true, .a = 3, .aux = 3, .ord = 2 }, // 4  pc 2
        .{ .op = .konst, .aux = 0, .ord = 3 }, // 5
        .{ .op = .add, .a = 0, .b = 5, .ord = 3 }, // 6        pc 3
        .{ .op = .guard_int, .a = 6, .aux = 4, .ord = 3 }, // 7
        .{ .op = .aref, .a = 2, .b = 6, .ord = 4 }, // 8       pc 4
        .{ .op = .guard_bounds, .a = 8, .ord = 4 }, // 9
        .{ .op = .add, .a = 6, .b = 5, .ord = 5 }, // 10       pc 5
        .{ .op = .guard_int, .a = 10, .aux = 6, .ord = 5 }, // 11
        .{ .op = .add, .a = 10, .b = 5, .ord = 6 }, // 12      pc 6
        .{ .op = .astore, .a = 8, .b = 6, .ord = 4 }, // 13    pc 4's sunk store
        .{ .op = .phi, .b = 12, .aux = 0 }, // 14
        .{ .op = .loop }, // 15
    };
}

fn guardProv(pc: u32, role: trace_types.GuardRole, pol: trace_types.Polarity) trace_types.ExitProvenance {
    return .{ .guard = .{ .source_proto_id = PROTO_ID, .source_pc = pc, .role = role, .operand = .a, .polarity = pol } };
}

/// Owns every array one fixture trace borrows, so each test can break one
/// rule by editing a field and then ask for `code()`.
const Fixture = struct {
    guest: [9]Instr = guestCode(),
    proto: bytecode.Proto = undefined,
    instrs: [16]I = traceInstrs(),
    consts: [1]Value = .{Value.int(1)},
    snaps: [4]trace_snapshot.Snapshot = .{
        .{ .resume_pc = 2, .slots_begin = 0, .slots_len = 1, .register_count = 6 },
        .{ .resume_pc = 3, .slots_begin = 1, .slots_len = 1, .register_count = 6 },
        .{ .resume_pc = 4, .slots_begin = 2, .slots_len = 1, .register_count = 6 },
        .{ .resume_pc = 5, .slots_begin = 3, .slots_len = 1, .register_count = 6 },
    },
    slots: [4]trace_snapshot.SnapshotSlot = .{
        .{ .slot = 0, .ref = 0 }, .{ .slot = 0, .ref = 0 },
        .{ .slot = 0, .ref = 6 }, .{ .slot = 0, .ref = 6 },
    },
    by_ord: [7]trace_ir.SnapIdx = .{ 0, 0, 1, 2, 3, 4, 0 },
    prov: [4]ExitProvEntry = .{
        .{ .index = E_BRANCH, .prov = guardProv(2, .branch_cond, .fallthrough) },
        .{ .index = E_ADD, .prov = guardProv(3, .operand_type, .neutral) },
        .{ .index = E_BOUNDS, .prov = guardProv(4, .bounds, .neutral) },
        .{ .index = E_LATE, .prov = guardProv(5, .operand_type, .neutral) },
    },

    /// Call once the fixture sits at its final address.
    fn init(self: *Fixture) void {
        self.proto = .{ .code = &self.guest, .name = "exit-attach", .id = PROTO_ID };
    }

    fn code(self: *Fixture) TraceCode {
        return .{
            .anchor = .{ .proto = &self.proto, .pc = 1, .proto_id = self.proto.id },
            .instrs = &self.instrs,
            .consts = &self.consts,
            .entry_slots = &.{},
            .entry_guards = &.{},
            .exit_prov = &self.prov,
            .exit_snapshots = &self.snaps,
            .exit_snapshot_slots = &self.slots,
            .exit_snap_by_ord = &self.by_ord,
        };
    }

    fn guardAt(self: *Fixture, idx: u32) *GuardProvenance {
        for (&self.prov) |*e| {
            if (e.index == idx) return &e.prov.guard;
        }
        unreachable;
    }
};

/// Every `exit_facts` reader of `memo` answers `idx` as the oracle does. An
/// unbuilt `oracle` (`exit_facts_built` false) asks each fact's oracle.
fn expectFactsAgree(oracle: *const TraceCode, memo: *const TraceCode, idx: usize) !void {
    try testing.expect(!oracle.exit_facts_built);
    try testing.expectEqual(attach.classify(oracle, idx) == .attachable, memo.exitAttachable(idx));
    try testing.expectEqual(oracle.exitResumePc(idx), memo.exitResumePc(idx));
    try testing.expectEqual(oracle.isNumericForLoopDoneGuard(idx), memo.isNumericForLoopDoneGuard(idx));
    try testing.expectEqual(oracle.isOwnLoopTest(idx), memo.isOwnLoopTest(idx));
    try testing.expectEqual(oracle.isSourceBranchGuard(idx), memo.isSourceBranchGuard(idx));
    try testing.expectEqual(oracle.isContinuationSeed(idx), memo.isContinuationSeed(idx));
}

/// The verdict for `idx`, asserting the memo (built on a copy) agrees with
/// the oracle — every test below therefore also pins memo equivalence.
fn verdict(f: *Fixture, idx: usize) !Verdict {
    const c = f.code();
    const v = attach.classify(&c, idx);
    var memo = f.code();
    memo.buildExitFacts(testing.allocator);
    defer if (memo.exit_facts.len != 0) testing.allocator.free(memo.exit_facts);
    try testing.expect(memo.exit_facts_built);
    try expectFactsAgree(&c, &memo, idx);
    return v;
}

fn expectAllMemoEqual(f: *Fixture) !void {
    const c = f.code();
    var memo = f.code();
    memo.buildExitFacts(testing.allocator);
    defer if (memo.exit_facts.len != 0) testing.allocator.free(memo.exit_facts);
    for (0..c.instrs.len + 9) |i| try expectFactsAgree(&c, &memo, i);
}

test "doc 56 attach: every exit of the base fixture is attachable, with its resume pc" {
    var f: Fixture = .{};
    f.init();
    const c = f.code();
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_BRANCH));
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_ADD));
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_BOUNDS));
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_LATE));
    // The branch resumes at its not-taken successor; the rest re-execute
    // their own bytecode.
    try testing.expectEqual(@as(?u32, 6), c.exitResumePc(E_BRANCH));
    try testing.expectEqual(@as(?u32, 3), c.exitResumePc(E_ADD));
    try testing.expectEqual(@as(?u32, 4), c.exitResumePc(E_BOUNDS));
    try testing.expectEqual(@as(?u32, 5), c.exitResumePc(E_LATE));
    // Non-exits and out-of-range indices.
    try testing.expectEqual(Verdict.no_snapshot, try verdict(&f, 6));
    try testing.expectEqual(Verdict.no_snapshot, try verdict(&f, 13));
    try testing.expectEqual(Verdict.no_snapshot, attach.classify(&c, 99));
    try testing.expectEqual(@as(?u32, null), c.exitResumePc(6));
    try expectAllMemoEqual(&f);
}

test "doc 56 attach: a branch that jumped on the recorded path resumes at its fall-through" {
    var f: Fixture = .{};
    f.init();
    // Recorded falsy: `jmp_if_false` jumped to 6, so the exit falls through to 3.
    f.instrs[E_BRANCH].op = .guard_false;
    f.guardAt(E_BRANCH).polarity = .taken;
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_BRANCH));
    try testing.expectEqual(@as(?u32, 3), f.code().exitResumePc(E_BRANCH));
    // The same through `jmp_if_true`: recorded truthy means it jumped.
    f = .{};
    f.init();
    f.guest[2].op = .jmp_if_true;
    f.guardAt(E_BRANCH).polarity = .taken;
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_BRANCH));
    try testing.expectEqual(@as(?u32, 3), f.code().exitResumePc(E_BRANCH));
}

test "doc 56 attach: a branch without a clean not-taken successor is refused" {
    var f: Fixture = .{};
    f.init();
    f.guardAt(E_BRANCH).polarity = .taken; // disagrees with guard_true + jmp_if_false
    try testing.expectEqual(Verdict.branch_shape, try verdict(&f, E_BRANCH));

    f = .{};
    f.init();
    f.guest[2].op = .jmp_if_not_nil; // not a truthiness branch
    try testing.expectEqual(Verdict.branch_shape, try verdict(&f, E_BRANCH));

    f = .{};
    f.init();
    f.instrs[E_BRANCH].op = .guard_int; // a branch role on a non-branch guard
    try testing.expectEqual(Verdict.branch_shape, try verdict(&f, E_BRANCH));

    f = .{};
    f.init();
    f.guest[2].aux = 40; // target past the end of the proto
    try testing.expectEqual(Verdict.branch_shape, try verdict(&f, E_BRANCH));
}

test "doc 56 attach: the trace shape gates every exit" {
    var f: Fixture = .{};
    f.init();
    var c = f.code();
    c.peeled = true;
    try testing.expectEqual(Verdict.trace_shape, attach.classify(&c, E_ADD));
    c = f.code();
    c.deopt_mode = .committed;
    c.inline_effects = true;
    try testing.expectEqual(Verdict.trace_shape, attach.classify(&c, E_ADD));
    c = f.code();
    c.anchor.pc = trace_code.FUNC_HEAD_PC;
    try testing.expectEqual(Verdict.trace_shape, attach.classify(&c, E_ADD));
    c = f.code();
    c.anchor.pc = trace_code.CONT_PC_BIT | 1;
    try testing.expectEqual(Verdict.trace_shape, attach.classify(&c, E_ADD));
}

test "doc 56 attach: an exit needs a snapshot and complete guard provenance at depth 0" {
    var f: Fixture = .{};
    f.init();
    f.by_ord[3] = 0; // ord 3 (E_ADD) lost its snapshot
    try testing.expectEqual(Verdict.no_snapshot, try verdict(&f, E_ADD));

    f = .{};
    f.init();
    var c = f.code();
    c.exit_prov_complete = false;
    try testing.expectEqual(Verdict.no_provenance, attach.classify(&c, E_ADD));

    f = .{};
    f.init();
    f.prov[1].index = 8; // E_ADD has no entry now
    try testing.expectEqual(Verdict.no_provenance, try verdict(&f, E_ADD));

    f = .{};
    f.init();
    f.prov[1].prov = .{ .link_terminal = .{ .source_proto_id = PROTO_ID, .source_pc = 3 } };
    try testing.expectEqual(Verdict.no_provenance, try verdict(&f, E_ADD));

    f = .{};
    f.init();
    f.guardAt(E_ADD).inline_depth = 1;
    try testing.expectEqual(Verdict.inlined, try verdict(&f, E_ADD));

    f = .{};
    f.init();
    f.guardAt(E_ADD).source_proto_id = PROTO_ID + 1;
    try testing.expectEqual(Verdict.inlined, try verdict(&f, E_ADD));

    f = .{};
    f.init();
    f.guardAt(E_ADD).role = .loop_done;
    try testing.expectEqual(Verdict.loop_done, try verdict(&f, E_ADD));
}

test "doc 56 attach: provenance, guard pc and snapshot must name the same bytecode" {
    var f: Fixture = .{};
    f.init();
    f.snaps[1].resume_pc = 2; // E_ADD's snapshot says pc 2
    try testing.expectEqual(Verdict.resume_mismatch, try verdict(&f, E_ADD));

    f = .{};
    f.init();
    f.instrs[E_ADD].aux = 6; // the guard's own pc says 5
    try testing.expectEqual(Verdict.resume_mismatch, try verdict(&f, E_ADD));

    f = .{};
    f.init();
    f.guardAt(E_BOUNDS).source_pc = 9; // past the proto
    try testing.expectEqual(Verdict.resume_mismatch, try verdict(&f, E_BOUNDS));
}

test "doc 56 attach (Q6): an effect of the guard's own bytecode before it refuses the exit" {
    var f: Fixture = .{};
    f.init();
    // pc 5 stores inline before its own guard.
    f.instrs[10] = .{ .op = .astore, .a = 8, .b = 6, .ord = 5 };
    try testing.expectEqual(Verdict.own_effect, try verdict(&f, E_LATE));
    // The same store from an EARLIER bytecode already ran: fine.
    f.instrs[10].ord = 3;
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_LATE));

    // An interning string producer is re-run neutral (doc 24 D2).
    f = .{};
    f.init();
    f.instrs[10] = .{ .op = .tostr_int, .a = 6, .ord = 5 };
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_LATE));

    // Every other effect kind refuses too.
    for ([_]trace_ir.IrOp{ .hstore, .gstore, .ustore, .astore_append, .sgm_setpos }) |op| {
        f = .{};
        f.init();
        f.instrs[10] = .{ .op = op, .a = 8, .b = 6, .ord = 5 };
        try testing.expectEqual(Verdict.own_effect, try verdict(&f, E_LATE));
    }
}

test "doc 89 Phase 5: ownEffectOf names the first effect of the exit's own bytecode before it" {
    var f: Fixture = .{};
    f.init();
    var c = f.code();
    try testing.expectEqual(@as(?usize, null), attach.ownEffectOf(&c, E_LATE));
    // pc 5 stores inline before its own guard: that store.
    f.instrs[10] = .{ .op = .astore, .a = 8, .b = 6, .ord = 5 };
    c = f.code();
    try testing.expectEqual(@as(?usize, 10), attach.ownEffectOf(&c, E_LATE));
    // An earlier bytecode's store, or a neutral producer of its own, is none.
    f.instrs[10].ord = 3;
    c = f.code();
    try testing.expectEqual(@as(?usize, null), attach.ownEffectOf(&c, E_LATE));
    f.instrs[10] = .{ .op = .tostr_int, .a = 6, .ord = 5 };
    c = f.code();
    try testing.expectEqual(@as(?usize, null), attach.ownEffectOf(&c, E_LATE));
}

test "doc 89 §6.17 P3: a post record applies its own bytecode's deferred stores and lifts the own-effect rule; a boundary record does neither" {
    var f: Fixture = .{};
    f.init();
    f.instrs[13].ord = 5; // E_LATE's own bytecode (pc 5) deferred the store
    var c = committedCode(&f);
    try testing.expectEqual(@as(trace_ir.SnapIdx, 4), c.instrs[E_LATE].snap);
    // The boundary record re-runs pc 5, which makes the store itself.
    try testing.expect(!attach.appliesAtExit(&c, E_LATE, 4, 13));
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitEligible(&c, E_LATE));
    // An effect of pc 5 before the exit refuses it there.
    f.instrs[10] = .{ .op = .astore, .a = 8, .b = 6, .ord = 5 };
    c = committedCode(&f);
    try testing.expectEqual(@as(?attach.CommitRefusal, .own_effect), attach.commitEligible(&c, E_LATE));

    // The record resumes past pc 5: nothing of pc 5 runs again, so its
    // deferred store applies at the exit and its inline effect is legal.
    f.snaps[3].resume_pc = 6;
    f.snaps[3].post = true;
    c = committedCode(&f);
    try testing.expect(attach.appliesAtExit(&c, E_LATE, 4, 13));
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitEligible(&c, E_LATE));
    // Keyed on the record restored, not on the exit's own name: asked for
    // a non-`post` record (record 3 stands in for one), the same exit
    // applies none of its own bytecode's stores.
    try testing.expect(!attach.appliesAtExit(&c, E_LATE, 3, 13));
    // The store now goes through rule 7 at this exit: a kind the flush
    // does not model refuses it, and only at the post record.
    f.instrs[13].op = .sgm_setpos;
    c = committedCode(&f);
    try testing.expectEqual(@as(?attach.CommitRefusal, .store_kind), attach.commitEligible(&c, E_LATE));
    f.snaps[3].post = false;
    f.snaps[3].resume_pc = 5;
    f.instrs[10] = .{ .op = .add, .a = 6, .b = 5, .ord = 5 };
    c = committedCode(&f);
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitEligible(&c, E_LATE));
    // A later bytecode's store applies at neither.
    f.instrs[13] = .{ .op = .astore, .a = 8, .b = 6, .ord = 6 };
    f.snaps[3].post = true;
    f.snaps[3].resume_pc = 6;
    c = committedCode(&f);
    try testing.expect(!attach.appliesAtExit(&c, E_LATE, 4, 13));
}

test "doc 89 §6.17 P3: an attachable exit restoring its boundary record keeps the own-effect rule and its own stores deferred, whatever its own record says" {
    // E_LATE names a `post` record of its own (record 4, past pc 5), but an
    // entry-replay page attaches it from the boundary record at pc 5
    // (record 3 moved there), which runs pc 5 again.
    var f: Fixture = .{};
    f.init();
    f.snaps[2].resume_pc = 5;
    f.by_ord[5] = 3;
    f.instrs[E_LATE].snap = 4;
    f.snaps[3].resume_pc = 6;
    f.snaps[3].post = true;
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_LATE));
    // An inline effect of pc 5 before the exit would run twice.
    f.instrs[10] = .{ .op = .astore, .a = 8, .b = 6, .ord = 5 };
    try testing.expectEqual(Verdict.own_effect, try verdict(&f, E_LATE));
    // A store pc 5 deferred is not applied there (pc 5 makes it), so rule
    // 7 does not judge it: a kind the flush does not model still attaches.
    f.instrs[10] = .{ .op = .add, .a = 6, .b = 5, .ord = 5 };
    f.instrs[13] = .{ .op = .sgm_setpos, .a = 8, .b = 6, .ord = 5 };
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_LATE));
}

test "doc 56 attach: an earlier bytecode's sunk store must be one the flush models" {
    var f: Fixture = .{};
    f.init();
    f.instrs[13].op = .sgm_setpos;
    try testing.expectEqual(Verdict.store_kind, try verdict(&f, E_LATE));
    // Exits at or before the deferring bytecode never apply it.
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_BOUNDS));
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_ADD));

    f.instrs[13].op = .astore_append;
    try testing.expectEqual(Verdict.store_kind, try verdict(&f, E_LATE));

    f = .{};
    f.init();
    f.instrs[13].ord = 0;
    try testing.expectEqual(Verdict.store_unordered, try verdict(&f, E_LATE));

    // The flush kinds all pass.
    for ([_]trace_ir.IrOp{ .hstore, .gstore, .ustore }) |op| {
        f = .{};
        f.init();
        f.instrs[13].op = op;
        try testing.expectEqual(Verdict.attachable, try verdict(&f, E_LATE));
    }
}

/// A fixed xorshift stream, so a failure reproduces.
const Stream = struct {
    x: u64,

    fn below(self: *Stream, n: u32) u32 {
        self.x ^= self.x << 13;
        self.x ^= self.x >> 7;
        self.x ^= self.x << 17;
        return @intCast(self.x % n);
    }
};

test "doc 89 §6.19: the store index walks exactly the stores appliesAtExit admits, in order" {
    const ops = [_]trace_ir.IrOp{ .add, .guard_int, .astore, .hstore, .gstore, .ustore, .astore_append, .phi };
    var s: Stream = .{ .x = 0x9e3779b97f4a7c15 };
    var f: Fixture = .{};
    f.init();
    f.snaps[1].post = true;
    var applied: usize = 0;
    for (0..200) |_| {
        var instrs: [40]I = undefined;
        // Ordinals rise with the stream, but a store may keep an earlier
        // bytecode's (sunk) or have none.
        for (&instrs, 0..) |*ins, i| {
            const late: u16 = @intCast(i / 4 + 1);
            ins.* = .{ .op = ops[s.below(ops.len)], .ord = switch (s.below(4)) {
                0 => 0,
                1 => @intCast(s.below(late) + 1),
                else => late,
            } };
        }
        var c = f.code();
        c.instrs = &instrs;
        const stores = try attach.flushStores(testing.allocator, &c);
        defer stores.deinit(testing.allocator);
        for (0..instrs.len) |gi| {
            // No record, a boundary record, a `post` one.
            for (0..3) |si| {
                var it = stores.applied(&c, gi, @intCast(si));
                for (0..instrs.len) |e| {
                    if (!attach.appliesAtExit(&c, gi, @intCast(si), e)) continue;
                    try testing.expectEqual(@as(?usize, e), it.next());
                    applied += 1;
                }
                try testing.expectEqual(@as(?usize, null), it.next());
            }
        }
    }
    try testing.expect(applied > 1000);
}

test "doc 89 §6.19: the indexed effect and store rules give the scanning oracle's verdicts" {
    // The fixture with its ops and ordinals shuffled: every rule about
    // effects and deferred stores fires somewhere, on both contracts.
    const ops = [_]trace_ir.IrOp{ .astore, .hstore, .astore_append, .tset, .add, .aref };
    var s: Stream = .{ .x = 0x2545f4914f6cdd1d };
    var seen: std.EnumSet(Verdict) = .empty;
    for (0..400) |round| {
        var f: Fixture = .{};
        f.init();
        if (round % 2 == 1) _ = committedCode(&f);
        for (0..3) |_| {
            const i = 5 + s.below(9);
            if (trace_ir.isExitSiteOp(f.instrs[i].op)) continue;
            f.instrs[i].op = ops[s.below(ops.len)];
            f.instrs[i].ord = @intCast(s.below(7));
        }
        for ([_]usize{ E_BRANCH, E_ADD, E_BOUNDS, E_LATE }) |e| {
            // An exit with an effect of its own before it, half the time.
            if (round % 4 >= 2) f.instrs[e].snap = 0;
            seen.insert(if (round % 2 == 1) try ownVerdict(&f, e) else try verdict(&f, e));
        }
    }
    for ([_]Verdict{ .attachable, .own_effect, .store_kind, .store_unordered, .store_operand }) |v| {
        try testing.expect(seen.contains(v));
    }
}

test "doc 56 attach: a sunk store's operands must be computed when the guard fails" {
    var f: Fixture = .{};
    f.init();
    f.instrs[13].b = 12; // the value is pc 6's add, after the guard
    try testing.expectEqual(Verdict.store_operand, try verdict(&f, E_LATE));
    // The same position holding a constant is always available.
    f.instrs[12] = .{ .op = .konst, .aux = 0, .ord = 6 };
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_LATE));

    // An address token after the guard rebuilds from ready operands.
    f = .{};
    f.init();
    f.instrs[12] = .{ .op = .aref, .a = 2, .b = 10, .ord = 6 };
    f.instrs[13].a = 12;
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_LATE));
    // ... but not when the guard's own result is one of them.
    f.instrs[12].b = E_LATE;
    try testing.expectEqual(Verdict.store_operand, try verdict(&f, E_LATE));

    // A `uref` after the guard has no operands: it reloads from its seed
    // slot, so it is always rebuildable.
    f = .{};
    f.init();
    f.instrs[12] = .{ .op = .uref, .aux = 7, .ord = 6 };
    f.instrs[13] = .{ .op = .ustore, .a = 12, .b = 6, .ord = 4 };
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_LATE));

    // The deepest real chain, `gstore → gcell → garow`, with both tokens
    // after the guard: walked down to ready operands.
    f = .{};
    f.init();
    f.instrs[12] = .{ .op = .garow, .a = 2, .b = 6, .ord = 6 };
    f.instrs[13] = .{ .op = .gcell, .a = 12, .b = 10, .ord = 6 };
    f.instrs[14] = .{ .op = .gstore, .a = 13, .b = 6, .ord = 4 };
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_LATE));
    // The guard's own result two levels down still refuses.
    f.instrs[12].b = E_LATE;
    try testing.expectEqual(Verdict.store_operand, try verdict(&f, E_LATE));
    try expectAllMemoEqual(&f);
}

test "doc 56 attach: the resume pc must not be a loop header and must reach a back-edge" {
    var f: Fixture = .{};
    f.init();
    // The branch's not-taken target is the loop header itself.
    f.guest[2].aux = -2;
    try testing.expectEqual(Verdict.resume_header, try verdict(&f, E_BRANCH));

    f = .{};
    f.init();
    // It leads to a `ret`: a continuation from there never closes.
    f.guest[6] = Instr.opAB(.ret, 0, 1);
    try testing.expectEqual(Verdict.no_back_edge, try verdict(&f, E_BRANCH));

    f = .{};
    f.init();
    // It jumps just past the loop's back-edge, onto the `ret`. Doc 58: a
    // `while` condition exit is no longer refused as a loop-done — the generic
    // back-edge rule decides, and a resume pc that falls straight into a `ret`
    // still has no enclosing back-edge to close against. (That a real
    // B2-shaped `while` condition IS attachable, with `P` = the post-loop pc,
    // is pinned in `interp_tier1a_test` and `compiler`.)
    f.guest[2].aux = 5;
    try testing.expectEqual(Verdict.no_back_edge, try verdict(&f, E_BRANCH));

    f = .{};
    f.init();
    // An inner loop headed at pc 5: pc 6 is its back-edge.
    f.guest[6] = Instr.opAx(.for_loop, 0, -2);
    try testing.expectEqual(Verdict.resume_header, try verdict(&f, E_LATE));
}

test "doc 89 Phase 4b: rule 8 scans a resume pc inside the anchor loop to the loop's own closer" {
    // `for` loop headed at pc 1 whose body is 300 bytecodes long: pc 0 is
    // the `for_prep`, pc 301 the `for_loop` back to pc 1, pc 302 the `ret`.
    const len = 303;
    const code = try testing.allocator.alloc(Instr, len);
    defer testing.allocator.free(code);
    code[0] = Instr.opAx(.for_prep, 0, 300);
    for (code[1..301]) |*ins| ins.* = Instr.opABC(.add, 5, 5, 3);
    code[301] = Instr.opAx(.for_loop, 0, -301);
    code[302] = Instr.opAB(.ret, 0, 1);
    var proto: bytecode.Proto = .{ .code = code, .name = "long-body", .id = PROTO_ID };
    try testing.expectEqual(@as(u32, 301), bytecode.loopExtentFor(&proto, 1).?.end);
    // 296 bytecodes before the closer: past the old flat 128-bytecode scan,
    // still inside the loop, so the continuation closes at its back-edge.
    try testing.expect(attach.continuationReachesEnclosingBackEdge(&proto, 5, 1));
    try testing.expect(attach.continuationReachesEnclosingBackEdge(&proto, 300, 1));
    // A `ret` between the resume pc and the closer still refuses it.
    code[200] = Instr.opAB(.ret, 0, 1);
    try testing.expect(!attach.continuationReachesEnclosingBackEdge(&proto, 5, 1));
    try testing.expect(attach.continuationReachesEnclosingBackEdge(&proto, 201, 1));
    code[200] = Instr.opABC(.add, 5, 5, 3);
    // Outside the anchor loop the flat bound still applies: the `ret` past
    // the closer is all a continuation from there meets.
    try testing.expect(!attach.continuationReachesEnclosingBackEdge(&proto, 302, 1));
    // Without a loop extent at the anchor (pc 0 is no loop entry once it is
    // not a `for_prep`), a start 296 bytecodes back stays out of reach.
    code[0] = Instr.opABC(.add, 3, 3, 3);
    try testing.expect(!attach.continuationReachesEnclosingBackEdge(&proto, 5, 1));
    try testing.expect(attach.continuationReachesEnclosingBackEdge(&proto, 200, 1));
}

test "doc 56 attach: the resume pc must not be the consumer half of a multret pair" {
    var f: Fixture = .{};
    f.init();
    // The branch resumes at pc 6; make it `f(g())`'s outer call, which
    // reads the transient `reg_top` its producer at pc 5 stamped.
    f.guest[5] = Instr.opABC(.call, 5, 1, bytecode.all_results);
    f.guest[6] = Instr.opABC(.call, 4, bytecode.all_results, 1);
    try testing.expectEqual(Verdict.multret_consumer, try verdict(&f, E_BRANCH));
    // `return g()`'s `ret` consumes the same way.
    f.guest[6] = Instr.opAB(.ret, 5, bytecode.all_results);
    try testing.expectEqual(Verdict.multret_consumer, try verdict(&f, E_BRANCH));
    // A fixed-count call or return at `P` reads no `reg_top`.
    f.guest[6] = Instr.opABC(.call, 4, 1, 1);
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_BRANCH));
    // Resuming AT the producer re-runs it, which stamps `reg_top` afresh.
    f.guest[3] = Instr.opABC(.call, 3, 1, bytecode.all_results);
    try testing.expectEqual(Verdict.attachable, try verdict(&f, E_ADD));
    try expectAllMemoEqual(&f);
}

test "doc 56 attach: the memo build is fail-soft under allocation failure" {
    var f: Fixture = .{};
    f.init();
    var fail_index: usize = 0;
    while (fail_index < 8) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const o = f.code();
        var c = f.code();
        c.buildExitFacts(failing.allocator());
        defer if (c.exit_facts.len != 0) failing.allocator().free(c.exit_facts);
        if (!c.exit_facts_built) try testing.expectEqual(@as(usize, 0), c.exit_facts.len);
        // Built or not, the answers are the oracle's.
        for (0..c.instrs.len) |i| try expectFactsAgree(&o, &c, i);
    }
    // A trace with no exit snapshots has no attachable exit, but its other
    // facts are still built, one entry per instruction.
    var o = f.code();
    o.exit_snapshots = &.{};
    var c = o;
    c.buildExitFacts(testing.allocator);
    defer testing.allocator.free(c.exit_facts);
    try testing.expect(c.exit_facts_built);
    try testing.expectEqual(c.instrs.len, c.exit_facts.len);
    try testing.expect(!c.exitAttachable(E_ADD));
    for (0..c.instrs.len + 9) |i| try expectFactsAgree(&o, &c, i);
}

/// The fixture as a committed trace: every exit names its bytecode's
/// boundary record, as the recorder gives a committed recording.
fn committedCode(f: *Fixture) TraceCode {
    for (&f.instrs) |*ins| {
        if (ins.ord != 0 and trace_ir.isExitSiteOp(ins.op)) ins.snap = f.by_ord[ins.ord];
    }
    var c = f.code();
    c.deopt_mode = .committed;
    return c;
}

/// Every body exit site of `c` up to ordinal `through` merged (`snap == 0`)
/// and every later one kept its bytecode's record.
fn expectMergedThrough(f: *const Fixture, c: *const TraceCode, through: u16) !void {
    for (c.instrs) |ins| {
        if (ins.ord == 0 or !trace_ir.isExitSiteOp(ins.op)) continue;
        const want: trace_ir.SnapIdx = if (ins.ord <= through) 0 else f.by_ord[ins.ord];
        try testing.expectEqual(want, ins.snap);
    }
}

test "doc 89 §6.6: exits before the iteration's first snapshot point merge to the iteration start" {
    var f: Fixture = .{};
    f.init();
    var c = committedCode(&f);
    // pc 4's sunk store (ordinal 4) is the first point. The exits up to its
    // ordinal resume at the anchor; pc 4's own bounds check comes before the
    // store, so it merges too.
    _ = attach.mergeEntryExits(&c);
    try expectMergedThrough(&f, &c, 4);
    for ([_]usize{ E_BRANCH, E_ADD, E_BOUNDS }) |e| {
        try testing.expectEqual(@as(trace_ir.SnapIdx, 0), c.instrs[e].snap);
        try testing.expectEqual(@as(u32, 0), attach.exitWork(&c, e));
        try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitEligible(&c, e));
    }
    // pc 5 follows the store: it keeps its own record and its work.
    try testing.expectEqual(f.by_ord[5], c.instrs[E_LATE].snap);
    try testing.expectEqual(@as(u32, 4), attach.exitWork(&c, E_LATE));
    // The ordinal records stay for doc 56's adapters.
    try testing.expectEqualSlices(trace_ir.SnapIdx, &.{ 0, 0, 1, 2, 3, 4, 0 }, c.exit_snap_by_ord);
}

test "doc 89 §6.6: a condition test's retargeted exit is a snapshot point" {
    var f: Fixture = .{};
    f.init();
    // pc 2's branch resumes at its not-taken successor: a `post` record.
    f.snaps[0].post = true;
    var c = committedCode(&f);
    // Only what precedes the branch's ordinal merges (pc 1's `lt` is no
    // exit site), and the branch keeps its record.
    _ = attach.mergeEntryExits(&c);
    try expectMergedThrough(&f, &c, 1);
    try testing.expectEqual(@as(u32, 2), attach.exitWork(&c, E_BRANCH));
    try testing.expectEqual(@as(u32, 2), attach.exitWork(&c, E_ADD));
}

test "doc 89 §6.6: an effect-free iteration merges every boundary exit" {
    var f: Fixture = .{};
    f.init();
    // No store: the body only reads and computes. Everything before the
    // carried slot's producer (pc 6's add, the φ's update) merges.
    f.instrs[13] = .{ .op = .konst, .aux = 0, .ord = 4 };
    var c = committedCode(&f);
    _ = attach.mergeEntryExits(&c);
    try expectMergedThrough(&f, &c, 5);
    try testing.expectEqual(@as(u32, 0), attach.exitWork(&c, E_LATE));
}

test "doc 89 §6.6: an exit past a carried slot's producer keeps its record, so the update stays in place" {
    var f: Fixture = .{};
    f.init();
    f.instrs[13] = .{ .op = .konst, .aux = 0, .ord = 4 };
    // The slot's next value is pc 3's add (instruction 6): its own result
    // check (instruction 7) comes after it and would need the old value.
    f.instrs[14].b = 6;
    var c = committedCode(&f);
    _ = attach.mergeEntryExits(&c);
    try testing.expectEqual(@as(trace_ir.SnapIdx, 0), c.instrs[E_BRANCH].snap);
    for ([_]usize{ E_ADD, E_BOUNDS, E_LATE }) |e| {
        try testing.expectEqual(f.by_ord[c.instrs[e].ord], c.instrs[e].snap);
        try testing.expect(attach.exitWork(&c, e) > 0);
    }
}

/// Doc 89 §6.14: the fixture guest's loop recorded as a PEELED trace —
/// iteration 1 (ordinals 1..7) behind the `preheader` marker, which carries
/// iteration 1's last ordinal, then the steady body (ordinals 8..) against
/// the slot φ. No guest effect anywhere: only the carried slot's producer
/// (instruction 10) bounds the merge.
const PeelFixture = struct {
    guest: [9]Instr = guestCode(),
    proto: bytecode.Proto = undefined,
    instrs: [14]I = .{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: n
        .{ .op = .lt, .a = 0, .b = 1, .ord = 1 }, // 2        pc 1, iteration 1
        .{ .op = .guard_true, .a = 2, .aux = 3, .ord = 2, .snap = 1 }, // 3  pre-roll exit
        .{ .op = .konst, .aux = 0, .ord = 3 }, // 4
        .{ .op = .add, .a = 0, .b = 4, .ord = 3 }, // 5        pc 3
        .{ .op = .guard_int, .a = 5, .aux = 4, .ord = 3, .snap = 2 }, // 6  pre-roll exit
        .{ .op = .preheader, .ord = 7 }, // 7: iteration 1 ends at ordinal 7
        .{ .op = .lt, .a = 5, .b = 1, .ord = 8 }, // 8        pc 1, iteration 2
        .{ .op = .guard_true, .a = 8, .aux = 3, .ord = 9, .snap = 3 }, // 9  body exit
        .{ .op = .add, .a = 5, .b = 4, .ord = 10 }, // 10      pc 3
        .{ .op = .guard_int, .a = 10, .aux = 4, .ord = 10, .snap = 4 }, // 11  body exit
        .{ .op = .phi, .b = 10, .aux = 0 }, // 12
        .{ .op = .loop }, // 13
    },
    consts: [1]Value = .{Value.int(1)},
    snaps: [4]trace_snapshot.Snapshot = .{
        .{ .resume_pc = 2, .slots_begin = 0, .slots_len = 0, .register_count = 6 },
        .{ .resume_pc = 3, .slots_begin = 0, .slots_len = 0, .register_count = 6 },
        .{ .resume_pc = 2, .slots_begin = 0, .slots_len = 0, .register_count = 6 },
        .{ .resume_pc = 3, .slots_begin = 0, .slots_len = 0, .register_count = 6 },
    },

    const PRE_BRANCH = 3;
    const PRE_ADD = 6;
    const BODY_BRANCH = 9;
    const BODY_ADD = 11;

    fn code(self: *PeelFixture) TraceCode {
        self.proto = .{ .code = &self.guest, .name = "exit-attach-peel", .id = PROTO_ID };
        return .{
            .anchor = .{ .proto = &self.proto, .pc = 1, .proto_id = self.proto.id },
            .instrs = &self.instrs,
            .consts = &self.consts,
            .entry_slots = &.{},
            .entry_guards = &.{},
            .exit_snapshots = &self.snaps,
            .exit_snapshot_slots = &.{},
            .deopt_mode = .committed,
            .peeled = true,
            .peel_marker = 7,
        };
    }
};

test "doc 89 §6.14: a peeled trace commits; body exits count from iteration 2 and always restore their record" {
    var f: PeelFixture = .{};
    var c = f.code();
    try testing.expect(attach.commitShapeOk(&c));
    try testing.expectEqual(@as(u16, 7), c.peelOrd());
    try testing.expect(!c.isPeelBodyExit(PeelFixture.PRE_BRANCH));
    try testing.expect(!c.isPeelBodyExit(PeelFixture.PRE_ADD));
    try testing.expect(c.isPeelBodyExit(PeelFixture.BODY_BRANCH));
    try testing.expect(c.isPeelBodyExit(PeelFixture.BODY_ADD));
    // Pre-roll exits count from the trace's first ordinal, body exits from
    // the steady iteration's (the marker's ordinal + 1).
    try testing.expectEqual(@as(u32, 1), attach.exitWork(&c, PeelFixture.PRE_BRANCH));
    try testing.expectEqual(@as(u32, 2), attach.exitWork(&c, PeelFixture.PRE_ADD));
    try testing.expectEqual(@as(u32, 1), attach.exitWork(&c, PeelFixture.BODY_BRANCH));
    try testing.expectEqual(@as(u32, 2), attach.exitWork(&c, PeelFixture.BODY_ADD));
    for ([_]usize{ PeelFixture.PRE_BRANCH, PeelFixture.PRE_ADD, PeelFixture.BODY_BRANCH, PeelFixture.BODY_ADD }) |e| {
        try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitEligible(&c, e));
    }

    // Both pre-roll exits precede the producer and every snapshot point:
    // they merge and replay iteration 1 from the entry state. The body's
    // branch precedes the producer too, but the homes do not hold the
    // steady iteration's start state there, so it keeps its record.
    try testing.expectEqual(@as(u32, 2), attach.mergeEntryExits(&c));
    try testing.expectEqual(@as(trace_ir.SnapIdx, 0), c.instrs[PeelFixture.PRE_BRANCH].snap);
    try testing.expectEqual(@as(trace_ir.SnapIdx, 0), c.instrs[PeelFixture.PRE_ADD].snap);
    try testing.expectEqual(@as(trace_ir.SnapIdx, 3), c.instrs[PeelFixture.BODY_BRANCH].snap);
    try testing.expectEqual(@as(trace_ir.SnapIdx, 4), c.instrs[PeelFixture.BODY_ADD].snap);
    try testing.expect(c.exitReplaysEntry(PeelFixture.PRE_BRANCH));
    try testing.expect(c.exitReplaysEntry(PeelFixture.PRE_ADD));
    try testing.expect(!c.exitReplaysEntry(PeelFixture.BODY_BRANCH));
    try testing.expect(!c.exitReplaysEntry(PeelFixture.BODY_ADD));
}

test "doc 89 §6.14: a body exit at the steady iteration's first bytecode does no work yet still restores its record" {
    var f: PeelFixture = .{};
    // The body branch moved to the steady iteration's first ordinal.
    f.instrs[PeelFixture.BODY_BRANCH].ord = 8;
    var c = f.code();
    try testing.expectEqual(@as(u32, 0), attach.exitWork(&c, PeelFixture.BODY_BRANCH));
    try testing.expect(attach.exitRestoresRecord(&c, PeelFixture.BODY_BRANCH));
    // The receipt's progress bit: no work, so only the run-once iteration
    // (its `completed`) counts; the body's add did work.
    try testing.expect(!attach.committedExitWorked(&c, PeelFixture.BODY_BRANCH));
    try testing.expect(attach.committedExitWorked(&c, PeelFixture.BODY_ADD));
    _ = attach.mergeEntryExits(&c);
    try testing.expect(!c.exitReplaysEntry(PeelFixture.BODY_BRANCH));
    // Unpeeled, the same ordinal counts from the trace's first bytecode.
    var u = f.code();
    u.peeled = false;
    try testing.expectEqual(@as(u32, 7), attach.exitWork(&u, PeelFixture.BODY_BRANCH));
}

/// Doc 89 §6.16: the fixture as a one-shot recording: anchored at
/// `anchor_pc` (a head or continuation anchor, or a loop's for a stitched
/// root), closed by a `.terminal`,
/// every exit naming its bytecode's record and the branch's record `post`.
fn oneShotCode(f: *Fixture, anchor_pc: u32) TraceCode {
    f.instrs[15].op = .terminal;
    f.snaps[0].resume_pc = 6;
    f.snaps[0].post = true;
    var c = committedCode(f);
    c.deopt_mode = .entry_replay;
    c.anchor.pc = anchor_pc;
    return c;
}

test "doc 89 §6.16 R1/R2: a one-shot trace commits, and every exit of it merges to the entry" {
    for ([_]u32{ trace_code.FUNC_HEAD_PC, trace_code.CONT_PC_BIT | 3 }) |anchor_pc| {
        var f: Fixture = .{};
        f.init();
        var c = oneShotCode(&f, anchor_pc);
        try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitShapeRefusal(&c));
        try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitVerdict(testing.allocator, &c));
        c.deopt_mode = .committed;
        // Every exit site that named a record: the `post` branch exit, the
        // exits at and past pc 4's sunk store, and the one past the φ's
        // producer. The loop rule (§6.6) keeps every one of those on its
        // record.
        var named: u32 = 0;
        for (c.instrs) |ins| named += @intFromBool(ins.snap != 0);
        try testing.expect(named >= 4);
        try testing.expectEqual(named, attach.mergeEntryExits(&c));
        for (c.instrs) |ins| try testing.expectEqual(@as(trace_ir.SnapIdx, 0), ins.snap);
        for ([_]usize{ E_BRANCH, E_ADD, E_BOUNDS, E_LATE }) |e| {
            try testing.expectEqual(@as(trace_ir.SnapIdx, 0), c.instrs[e].snap);
            try testing.expect(c.exitReplaysEntry(e));
            try testing.expect(!attach.exitRestoresRecord(&c, e));
            try testing.expect(!attach.usesOwnRecord(&c, e));
        }
        // Nothing serves a one-shot parent's exit (R6).
        try testing.expectEqual(Verdict.trace_shape, attach.classify(&c, E_BRANCH));
    }
    // The same instructions as a loop recording keep the `post` branch and
    // everything after it on their records.
    var f: Fixture = .{};
    f.init();
    f.snaps[0].resume_pc = 6;
    f.snaps[0].post = true;
    var loop = committedCode(&f);
    try testing.expectEqual(@as(u32, 0), attach.mergeEntryExits(&loop));
    try testing.expect(!loop.exitReplaysEntry(E_BRANCH));
}

test "doc 89 §6.16 R1/R2: the per-exit record rules do not gate a one-shot trace" {
    // An exit with no record (inside an inlined frame, a budget drop)
    // refuses a loop trace; a one-shot trace restores no record at all.
    var f: Fixture = .{};
    f.init();
    var c = oneShotCode(&f, trace_code.FUNC_HEAD_PC);
    f.instrs[E_ADD].snap = 0;
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitVerdict(testing.allocator, &c));
    c.anchor.pc = 1;
    f.instrs[15].op = .loop;
    try testing.expectEqual(@as(?attach.CommitRefusal, .no_snapshot), attach.commitVerdict(testing.allocator, &c));

    // An exit that resumes at a multret consumer likewise.
    f = .{};
    f.init();
    c = oneShotCode(&f, trace_code.FUNC_HEAD_PC);
    f.guest[3] = Instr.opABC(.call, 0, 1, bytecode.all_results);
    f.guest[4] = Instr.opABC(.call, 0, bytecode.all_results, 1);
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitVerdict(testing.allocator, &c));
}

test "doc 89 §6.16 R1: a one-shot anchor without a .terminal tail is refused; inline effects do not change the shape rule (§6.17 P2)" {
    var f: Fixture = .{};
    f.init();
    var c = oneShotCode(&f, trace_code.FUNC_HEAD_PC);
    f.instrs[15].op = .loop;
    try testing.expectEqual(@as(?attach.CommitRefusal, .head), attach.commitShapeRefusal(&c));
    c.anchor.pc = trace_code.CONT_PC_BIT | 3;
    try testing.expectEqual(@as(?attach.CommitRefusal, .cont), attach.commitShapeRefusal(&c));
    f.instrs[15].op = .link;
    try testing.expectEqual(@as(?attach.CommitRefusal, .cont), attach.commitVerdict(testing.allocator, &c));
    f.instrs[15].op = .terminal;
    c.deopt_mode = .committed;
    c.inline_effects = true;
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitShapeRefusal(&c));
    f.instrs[15].op = .loop;
    try testing.expectEqual(@as(?attach.CommitRefusal, .cont), attach.commitShapeRefusal(&c));
}

test "doc 89 §6.16 item 5: a loop anchor with a .terminal tail commits as a one-shot trace, every exit merged" {
    var f: Fixture = .{};
    f.init();
    var c = oneShotCode(&f, 1);
    try testing.expect(trace_code.anchorKind(c.anchor.pc) == .loop);
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitShapeRefusal(&c));
    // The one-shot rules judge it, not the per-exit record rules: an exit
    // with no record of its own does not refuse it (a loop trace's would,
    // `no_snapshot`), and an exit after a non-replayable effect does.
    f.instrs[E_ADD].snap = 0;
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitVerdict(testing.allocator, &c));
    const saved = f.instrs[5].op;
    f.instrs[5].op = .tset;
    try testing.expectEqual(@as(?attach.CommitRefusal, .one_shot_record), attach.commitVerdict(testing.allocator, &c));
    f.instrs[5].op = saved;
    // Every exit merges, a `post` branch exit included.
    var named: u32 = 0;
    for (f.instrs) |ins| named += @intFromBool(trace_ir.isExitSiteOp(ins.op) and ins.snap != 0);
    try testing.expect(named != 0);
    c.deopt_mode = .committed;
    try testing.expectEqual(named, attach.mergeEntryExits(&c));
    for (f.instrs) |ins| {
        if (trace_ir.isExitSiteOp(ins.op)) try testing.expectEqual(@as(@TypeOf(ins.snap), 0), ins.snap);
    }
    // Closed by nothing at all, it stays refused.
    c.deopt_mode = .entry_replay;
    f.instrs[15].op = .konst;
    try testing.expectEqual(@as(?attach.CommitRefusal, .not_loop_closed), attach.commitShapeRefusal(&c));
}

test "doc 89 §6.16 R3: a one-shot trace with an exit after a non-replayable effect keeps entry replay" {
    var f: Fixture = .{};
    f.init();
    var c = oneShotCode(&f, trace_code.FUNC_HEAD_PC);
    // Instruction 5 (pc 3's constant) stands in for the effect: exits 7, 9
    // and 11 follow it.
    const ops = [_]trace_ir.IrOp{ .tset, .tnew, .tinsert, .tsetmt, .sencode, .bstore, .call_host, .sgm_setpos };
    for (ops) |op| {
        try testing.expectEqual(attach.ResumeClass.effect, attach.resumeClass(op));
        f.instrs[5].op = op;
        try testing.expectEqual(@as(?attach.CommitRefusal, .one_shot_record), attach.commitVerdict(testing.allocator, &c));
    }
    // An append is overwritten in bounds by the replay.
    f.instrs[5].op = .astore_append;
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitVerdict(testing.allocator, &c));
    // A flush store is sunk below the guards, or a pure write the replay
    // repeats: before an exit or after, it does not refuse.
    f.instrs[5].op = .astore;
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitVerdict(testing.allocator, &c));
    f.instrs[5].op = .konst;
    // An effect after the last exit (index 11) runs only on the path that
    // completes.
    f.instrs[12].op = .tset;
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitVerdict(testing.allocator, &c));
    // The sunk block: `sgm_setpos` is a store that can exit. Alone, or
    // first, its exit leaves nothing applied. After another store (a
    // read-modify-write may be sunk there) its exit would replay that store.
    const tail13 = f.instrs[13].op;
    const Case = struct { a: trace_ir.IrOp, b: trace_ir.IrOp, refused: bool };
    for ([_]Case{
        .{ .a = .konst, .b = .sgm_setpos, .refused = false },
        .{ .a = .sgm_setpos, .b = .hstore, .refused = false },
        .{ .a = .hstore, .b = .sgm_setpos, .refused = true },
        .{ .a = .ustore, .b = .sgm_setpos, .refused = true },
        .{ .a = .astore_append, .b = .sgm_setpos, .refused = true },
        .{ .a = .sgm_setpos, .b = .sgm_setpos, .refused = true },
    }) |case| {
        f.instrs[12].op = case.a;
        f.instrs[13].op = case.b;
        const want: ?attach.CommitRefusal = if (case.refused) .one_shot_record else null;
        try testing.expectEqual(want, attach.commitVerdict(testing.allocator, &c));
    }
    f.instrs[13].op = tail13;
    // A loop recording is not judged by this rule.
    f.instrs[12].op = .add;
    f.instrs[5].op = .tset;
    c.anchor.pc = 1;
    f.instrs[15].op = .loop;
    try testing.expect(attach.commitVerdict(testing.allocator, &c) != @as(?attach.CommitRefusal, .one_shot_record));
}

test "doc 56 attach: the resume classes of the ops the rules lean on" {
    try testing.expectEqual(attach.ResumeClass.flush_store, attach.resumeClass(.astore));
    try testing.expectEqual(attach.ResumeClass.flush_store, attach.resumeClass(.ustore));
    try testing.expectEqual(attach.ResumeClass.effect, attach.resumeClass(.sgm_setpos));
    try testing.expectEqual(attach.ResumeClass.effect, attach.resumeClass(.tnew));
    try testing.expectEqual(attach.ResumeClass.structural, attach.resumeClass(.phi));
    try testing.expectEqual(attach.ResumeClass.neutral, attach.resumeClass(.smatch));
    try testing.expectEqual(attach.ResumeClass.neutral, attach.resumeClass(.guard_bounds));
}

/// Doc 89 §6.15: the fixture as a committed page whose exits keep their
/// bytecode's record (`committedCode`'s assignment), read as one view.
fn committedView(f: *Fixture) TraceCode {
    var c = f.code();
    c.deopt_mode = .committed;
    return c;
}

/// The verdict for `idx` of the committed view, asserting the memo agrees
/// with the oracle and the uncached `resumePc` with the memo's `P`.
fn ownVerdict(f: *Fixture, idx: usize) !Verdict {
    const c = committedView(f);
    const v = attach.classify(&c, idx);
    var memo = committedView(f);
    memo.buildExitFacts(testing.allocator);
    defer if (memo.exit_facts.len != 0) testing.allocator.free(memo.exit_facts);
    try testing.expect(memo.exit_facts_built);
    try expectFactsAgree(&c, &memo, idx);
    try testing.expectEqual(attach.resumePc(&c, idx), memo.exitResumePc(idx));
    return v;
}

/// `f` with pc 6 turned into the back-edge of an inner loop headed at pc 5,
/// and exit `E_LATE` re-sourced to that `for_loop`'s test: `op` at ordinal 6,
/// restoring record `snaps[3]` (resume pc `at`, `post`).
fn innerForTest(f: *Fixture, op: trace_ir.IrOp, at: u32, post: bool) void {
    f.guest[6] = Instr.opAx(.for_loop, 0, -2);
    _ = committedCode(f);
    f.instrs[E_LATE].op = op;
    f.instrs[E_LATE].ord = 6;
    f.instrs[E_LATE].snap = 4;
    f.snaps[3].resume_pc = at;
    f.snaps[3].post = post;
    const g = f.guardAt(E_LATE);
    g.source_pc = 6;
    g.role = .loop_done;
}

test "doc 89 §6.15: a committed exit that restores its own record attaches from it, at its record's pc" {
    var f: Fixture = .{};
    f.init();
    // The branch's record resumes at its not-taken successor (pc 6), as the
    // recorder retargets it: the same `P` doc 56 gives the exit.
    f.snaps[0].resume_pc = 6;
    f.snaps[0].post = true;
    _ = committedCode(&f);
    const c = committedView(&f);
    for ([_]usize{ E_BRANCH, E_ADD, E_BOUNDS, E_LATE }) |e| {
        try testing.expect(attach.usesOwnRecord(&c, e));
        try testing.expectEqual(c.instrs[e].snap, c.exitSideSnapIdx(e).?);
    }
    try testing.expectEqual(Verdict.attachable, try ownVerdict(&f, E_BRANCH));
    try testing.expectEqual(@as(?u32, 6), attach.resumePc(&c, E_BRANCH));
    // Every other exit's `P` is its record's pc.
    for ([_]usize{ E_ADD, E_BOUNDS, E_LATE }) |e| {
        try testing.expectEqual(Verdict.attachable, try ownVerdict(&f, e));
        try testing.expectEqual(@as(?u32, f.snaps[c.instrs[e].snap - 1].resume_pc), attach.resumePc(&c, e));
    }
    // A record at the branch itself (a boundary record) names pc 2, where
    // doc 56's rules would resume at the not-taken target: the record wins.
    f.snaps[0].resume_pc = 2;
    f.snaps[0].post = false;
    try testing.expectEqual(Verdict.attachable, try ownVerdict(&f, E_BRANCH));
    try testing.expectEqual(@as(?u32, 2), attach.resumePc(&c, E_BRANCH));
}

test "doc 89 §6.15: a for_loop test's continuing post record attaches at its own loop's header" {
    var f: Fixture = .{};
    f.init();
    // The inner loop's "loop again" exit: a `guard_false` whose post record
    // resumes at the inner header (pc 5), which is not the anchor.
    innerForTest(&f, .guard_false, 5, true);
    try testing.expectEqual(Verdict.attachable, try ownVerdict(&f, E_LATE));
    const c = committedView(&f);
    try testing.expectEqual(@as(?u32, 5), attach.resumePc(&c, E_LATE));
    try expectAllMemoEqual(&f);
}

test "doc 89 §6.15: a header record refuses unless it is a for_loop test continuing its own loop" {
    var f: Fixture = .{};
    f.init();
    // A boundary record AT a loop header: pc 5's type guard, once pc 5
    // heads the inner loop.
    f.guest[6] = Instr.opAx(.for_loop, 0, -2);
    _ = committedCode(&f);
    try testing.expectEqual(@as(u32, 5), f.snaps[f.instrs[E_LATE].snap - 1].resume_pc);
    try testing.expectEqual(Verdict.resume_header, try ownVerdict(&f, E_LATE));
    // The loop test's own record not resuming past it is no continuing
    // exit: rule 3 refuses it as a loop-done before rule 8 looks at `P`.
    f = .{};
    f.init();
    innerForTest(&f, .guard_false, 5, false);
    try testing.expectEqual(Verdict.loop_done, try ownVerdict(&f, E_LATE));

    // A branch's post record at a loop header: the inner one, and the
    // trace's own anchor.
    for ([_]u32{ 5, 1 }) |header| {
        f = .{};
        f.init();
        f.guest[6] = Instr.opAx(.for_loop, 0, -2);
        _ = committedCode(&f);
        f.snaps[0].resume_pc = header;
        f.snaps[0].post = true;
        try testing.expectEqual(Verdict.resume_header, try ownVerdict(&f, E_BRANCH));
    }

    // The anchor loop's own `for_loop` test continuing at the anchor: a
    // root is never its own parent's child.
    f = .{};
    f.init();
    _ = committedCode(&f);
    f.instrs[E_LATE].op = .guard_false;
    f.instrs[E_LATE].ord = 6;
    f.instrs[E_LATE].snap = 4;
    f.snaps[3] = .{ .resume_pc = 1, .slots_begin = 3, .slots_len = 1, .register_count = 6, .post = true };
    f.guardAt(E_LATE).source_pc = 7;
    f.guardAt(E_LATE).role = .loop_done;
    try testing.expectEqual(Verdict.resume_header, try ownVerdict(&f, E_LATE));
}

test "doc 89 §6.15 item 8: an inner numeric for's loop-done attaches at its post record; any other loop-done role refuses" {
    var f: Fixture = .{};
    f.init();
    // `guard_true` on the inner `for_loop` (pc 6): its exit leaves the loop
    // and restores its `post` record at the pc past the back-edge.
    innerForTest(&f, .guard_true, 7, true);
    f.instrs[E_LATE].aux = 7; // exit pc: source pc 6, the inner `for_loop`
    const c = committedView(&f);
    try testing.expect(c.isNumericForLoopDoneGuard(E_LATE));
    try testing.expectEqual(Verdict.attachable, try ownVerdict(&f, E_LATE));
    try testing.expectEqual(@as(?u32, 7), attach.resumePc(&c, E_LATE));
    // Not glue: an inner loop's loop-done is not the anchor loop's, and
    // its `P` (the anchor's back-edge) is still inside the anchor loop.
    try testing.expect(!attach.isGlueAttachableLoopExit(&c, E_LATE, 7));
    // A `loop_done` role on a guard that is no numeric `for`'s loop-done
    // (its exit pc names pc 5's add) keeps the refusal.
    f.instrs[E_LATE].aux = 6;
    const other = committedView(&f);
    try testing.expect(!other.isNumericForLoopDoneGuard(E_LATE));
    try testing.expectEqual(Verdict.loop_done, try ownVerdict(&f, E_LATE));
    // The role alone refuses too, whatever the record names.
    f.guardAt(E_LATE).source_pc = 5;
    try testing.expectEqual(Verdict.loop_done, try ownVerdict(&f, E_LATE));
}

test "doc 89 §6.15 item 8: the anchor loop's own loop-done attaches at its post-loop record" {
    var f: Fixture = .{};
    f.init();
    // `guard_true` on the anchor loop's `for_loop` (pc 7, header pc 1): its
    // exit leaves the loop and restores its `post` record past the back-edge.
    _ = committedCode(&f);
    f.instrs[E_LATE].op = .guard_true;
    f.instrs[E_LATE].aux = 8; // exit pc: source pc 7
    f.instrs[E_LATE].ord = 6;
    f.instrs[E_LATE].snap = 4;
    f.snaps[3].resume_pc = 8;
    f.snaps[3].post = true;
    const g = f.guardAt(E_LATE);
    g.source_pc = 7;
    g.role = .loop_done;
    try testing.expectEqual(Verdict.attachable, try ownVerdict(&f, E_LATE));
    const c = committedView(&f);
    try testing.expect(c.isNumericForLoopDoneGuard(E_LATE));
    try testing.expectEqual(@as(?u32, 8), attach.resumePc(&c, E_LATE));
    // Shape A glue: `P` reaches the `ret` with no enclosing back-edge, so
    // the exit is glue-attachable, at its post-loop pc only.
    try testing.expect(attach.isGlueAttachableLoopExit(&c, E_LATE, 8));
    try testing.expect(!attach.isGlueAttachableLoopExit(&c, E_LATE, 7));
    // On an entry-replay page the same exit, through its ordinal record,
    // keeps the loop-done refusal: the linked loop-done slot owns it, and
    // its glue too.
    f.by_ord[6] = 4;
    const ord = f.code();
    try testing.expect(ord.exitSnapIdx(E_LATE) != null);
    try testing.expectEqual(Verdict.loop_done, attach.classify(&ord, E_LATE));
    try testing.expect(!attach.isGlueAttachableLoopExit(&ord, E_LATE, 8));
}

test "doc 89 §6.15: an own record from an inlined frame or a mid-trip loop test copy refuses" {
    var f: Fixture = .{};
    f.init();
    _ = committedCode(&f);
    try testing.expectEqual(Verdict.attachable, try ownVerdict(&f, E_LATE));
    f.guardAt(E_LATE).inline_depth = 1;
    try testing.expectEqual(Verdict.inlined, try ownVerdict(&f, E_LATE));
    f.guardAt(E_LATE).inline_depth = 0;
    f.guardAt(E_LATE).source_proto_id = PROTO_ID + 1;
    try testing.expectEqual(Verdict.inlined, try ownVerdict(&f, E_LATE));
    f.guardAt(E_LATE).source_proto_id = PROTO_ID;
    f.guardAt(E_LATE).role = .loop_test_copy;
    try testing.expectEqual(Verdict.loop_test_copy, try ownVerdict(&f, E_LATE));
}

test "doc 89 §6.15: a merged exit keeps doc 56's ordinal rules and gains no own-record admission" {
    var f: Fixture = .{};
    f.init();
    // The continuing `for_loop` test the own record admits ...
    innerForTest(&f, .guard_false, 5, true);
    try testing.expectEqual(Verdict.attachable, try ownVerdict(&f, E_LATE));
    // ... merged (`snap == 0`) uses the ordinal record, which ordinal 6
    // does not have.
    f.instrs[E_LATE].snap = 0;
    const c = committedView(&f);
    try testing.expect(!attach.usesOwnRecord(&c, E_LATE));
    try testing.expectEqual(c.exitSnapIdx(E_LATE), c.exitSideSnapIdx(E_LATE));
    try testing.expect(try ownVerdict(&f, E_LATE) != Verdict.attachable);

    // A merged exit with an ordinal record classifies as on an
    // entry-replay page, `P` included.
    f = .{};
    f.init();
    _ = committedCode(&f);
    f.instrs[E_BRANCH].snap = 0;
    const m = committedView(&f);
    try testing.expect(!attach.usesOwnRecord(&m, E_BRANCH));
    const replay = f.code();
    try testing.expectEqual(attach.classify(&replay, E_BRANCH), try ownVerdict(&f, E_BRANCH));
    try testing.expectEqual(attach.resumePc(&replay, E_BRANCH), attach.resumePc(&m, E_BRANCH));
}

test "doc 89 §6.17 P2: an inline-effects exit restores exactly when it names a record" {
    // The branch guard sits in the iteration's first bytecode, on a
    // boundary record that resumes at the anchor: no work. An ordinary
    // committed trace replays the iteration there (`own_effect` forbids an
    // effect before it); an inline-effects trace may have run one (a host
    // call, a `tnew` then `tset`), so the record is restored.
    var f: Fixture = .{};
    f.init();
    f.instrs[E_BRANCH].ord = 1;
    f.by_ord[1] = 1;
    f.snaps[0].resume_pc = 1;
    var c = committedCode(&f);
    try testing.expectEqual(@as(trace_ir.SnapIdx, 1), c.instrs[E_BRANCH].snap);
    try testing.expectEqual(@as(u32, 0), attach.exitWork(&c, E_BRANCH));
    try testing.expect(!attach.exitRestoresRecord(&c, E_BRANCH));
    try testing.expect(c.exitReplaysEntry(E_BRANCH));
    try testing.expect(attach.exitRestoresRecord(&c, E_ADD));

    c.inline_effects = true;
    try testing.expect(attach.exitRestoresRecord(&c, E_BRANCH));
    try testing.expect(!c.exitReplaysEntry(E_BRANCH));
    try testing.expect(attach.exitRestoresRecord(&c, E_ADD));
    // Nothing serves its exits from a child, and a loop merges nothing.
    try testing.expect(!attach.usesOwnRecord(&c, E_BRANCH));
    try testing.expect(!attach.usesOwnRecord(&c, E_ADD));
    try testing.expectEqual(@as(u32, 0), attach.mergeInlineEntryExits(&c));
    try testing.expectEqual(@as(trace_ir.SnapIdx, 1), c.instrs[E_BRANCH].snap);
    try testing.expect(!attach.isMergedInlineExit(&c, E_BRANCH));
    // An exit that names no record replays, as the prologue's does.
    f.instrs[E_BRANCH].snap = 0;
    try testing.expect(!attach.exitRestoresRecord(&c, E_BRANCH));
    try testing.expect(c.exitReplaysEntry(E_BRANCH));
    try testing.expect(!attach.isMergedInlineExit(&c, E_BRANCH));
}

/// The fixture as a one-shot inline-effects recording at a head anchor: the
/// branch's record resumes at the entry pc, every other exit past it.
fn inlineOneShotCode(f: *Fixture) TraceCode {
    f.instrs[15].op = .terminal;
    var c = committedCode(f);
    c.anchor.pc = trace_code.FUNC_HEAD_PC;
    c.inline_effects = true;
    f.snaps[0].resume_pc = trace_code.entryPc(c.anchor.pc);
    return c;
}

test "doc 89 §6.17 P2: a one-shot inline-effects trace merges its pre-effect entry branches and nothing else" {
    {
        var f: Fixture = .{};
        f.init();
        var c = inlineOneShotCode(&f);
        try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitShapeRefusal(&c));
        try testing.expect(!attach.isMergedInlineExit(&c, E_BRANCH));
        try testing.expectEqual(@as(u32, 1), attach.mergeInlineEntryExits(&c));
        try testing.expectEqual(@as(trace_ir.SnapIdx, 0), c.instrs[E_BRANCH].snap);
        try testing.expect(attach.isMergedInlineExit(&c, E_BRANCH));
        try testing.expect(c.exitReplaysEntry(E_BRANCH));
        // The type and bounds guards keep their records and restore them.
        for ([_]usize{ E_ADD, E_BOUNDS, E_LATE }) |e| {
            try testing.expect(c.instrs[e].snap != 0);
            try testing.expect(!attach.isMergedInlineExit(&c, e));
            try testing.expect(attach.exitRestoresRecord(&c, e));
        }
    }
    {
        // A branch whose record resumes past the entry keeps it.
        var f: Fixture = .{};
        f.init();
        var c = inlineOneShotCode(&f);
        f.snaps[0].resume_pc = 6;
        try testing.expectEqual(@as(u32, 0), attach.mergeInlineEntryExits(&c));
        try testing.expect(attach.exitRestoresRecord(&c, E_BRANCH));
    }
    {
        // An effect before the branch: replaying from the entry would run
        // it again, so the branch keeps its record, and a record-less
        // branch there is not a merged exit.
        var f: Fixture = .{};
        f.init();
        var c = inlineOneShotCode(&f);
        f.instrs[2] = .{ .op = .astore, .a = 0, .b = 1 };
        try testing.expectEqual(@as(u32, 0), attach.mergeInlineEntryExits(&c));
        try testing.expect(attach.exitRestoresRecord(&c, E_BRANCH));
        f.instrs[E_BRANCH].snap = 0;
        try testing.expect(!attach.isMergedInlineExit(&c, E_BRANCH));
    }
    {
        // An exit with no record and no ordinal (a prologue entry load's
        // shape): not merged.
        var f: Fixture = .{};
        f.init();
        var c = inlineOneShotCode(&f);
        f.instrs[E_BRANCH].snap = 0;
        f.instrs[E_BRANCH].ord = 0;
        try testing.expect(!attach.isMergedInlineExit(&c, E_BRANCH));
    }
    {
        // A branch with a record but no ordinal is not merged: it keeps
        // the record, which `isMergedInlineExit` could not tell apart.
        var f: Fixture = .{};
        f.init();
        var c = inlineOneShotCode(&f);
        f.instrs[E_BRANCH].ord = 0;
        const snap = f.instrs[E_BRANCH].snap;
        try testing.expect(snap != 0);
        try testing.expectEqual(@as(u32, 0), attach.mergeInlineEntryExits(&c));
        try testing.expectEqual(snap, c.instrs[E_BRANCH].snap);
        try testing.expect(attach.exitRestoresRecord(&c, E_BRANCH));
    }
}

/// `f` committed, with exit `E_BOUNDS` merged (`snap == 0`) and the boundary
/// record of its bytecode two calls deep: `leaf` was called at pc 3 of the
/// root through `mid`.
const Framed = struct {
    f: Fixture = .{},
    leaf_code: [4]Instr = .{
        Instr.opABC(.add, 0, 0, 0),
        Instr.opABC(.set_index, 1, 0, 0),
        Instr.opABC(.add, 0, 0, 0),
        Instr.opAB(.ret, 0, 1),
    },
    mid_code: [3]Instr = .{ Instr.opABC(.add, 0, 0, 0), Instr.opABC(.call, 1, 1, 2), Instr.opAB(.ret, 0, 1) },
    leaf: bytecode.Proto = undefined,
    mid: bytecode.Proto = undefined,
    frames: [2]trace_snapshot.FrameRecord = undefined,

    fn init(self: *Framed) void {
        self.f.init();
        self.leaf = .{ .code = &self.leaf_code, .name = "leaf", .id = PROTO_ID + 1, .num_registers = 4 };
        self.mid = .{ .code = &self.mid_code, .name = "mid", .id = PROTO_ID + 2, .num_registers = 3 };
        self.frames = .{
            .{ .proto_id = self.mid.id, .proto = &self.mid, .base_off = 6, .caller_pc = 4, .closure = 0, .ret_dest = 5, .ret_count = 1 },
            .{ .proto_id = self.leaf.id, .proto = &self.leaf, .base_off = 8, .caller_pc = 2, .closure = 0, .ret_dest = 7, .ret_count = 1 },
        };
        _ = committedCode(&self.f);
        // The record of ordinal 4 (`E_BOUNDS`) and its provenance move into
        // the leaf.
        self.f.snaps[2].resume_pc = 1;
        self.f.snaps[2].frames_len = 2;
        self.f.instrs[E_BOUNDS].snap = 0;
        const g = self.f.guardAt(E_BOUNDS);
        g.inline_depth = 2;
        g.source_proto_id = self.leaf.id;
        g.source_pc = 1;
    }

    fn code(self: *Framed) TraceCode {
        var c = committedView(&self.f);
        c.exit_frames = &self.frames;
        return c;
    }

    /// The oracle's verdict for `E_BOUNDS`, which the memo must share.
    fn verdictOf(self: *Framed) !Verdict {
        const c = self.code();
        var memo = self.code();
        memo.buildExitFacts(testing.allocator);
        defer if (memo.exit_facts.len != 0) testing.allocator.free(memo.exit_facts);
        try testing.expect(memo.exit_facts_built);
        for (0..c.instrs.len) |i| try expectFactsAgree(&c, &memo, i);
        const v = attach.classify(&c, E_BOUNDS);
        try testing.expectEqual(v == .attachable, memo.exitIsFramed(E_BOUNDS));
        return v;
    }
};

test "doc 89 §6.19 E5: a merged exit in inlined frames attaches at its framed boundary record" {
    var x: Framed = .{};
    x.init();
    try testing.expectEqual(Verdict.attachable, try x.verdictOf());
    const c = x.code();
    // It restores that record on its exit side, though it names none.
    try testing.expect(!attach.usesOwnRecord(&c, E_BOUNDS));
    try testing.expectEqual(@as(?trace_ir.SnapIdx, 3), c.exitSideSnapIdx(E_BOUNDS));
    try testing.expectEqual(@as(?u32, 1), attach.resumePc(&c, E_BOUNDS));
    try testing.expectEqual(@as(usize, 2), attach.exitFrames(&c, E_BOUNDS).len);
    // The rest of the fixture's exits leave in the root's frame.
    try testing.expectEqual(@as(usize, 0), attach.exitFrames(&c, E_ADD).len);

    // The same exit restoring the record as its own attaches the same way.
    x.f.instrs[E_BOUNDS].snap = 3;
    try testing.expectEqual(Verdict.attachable, try x.verdictOf());
    const own = x.code();
    try testing.expectEqual(@as(?u32, 1), attach.resumePc(&own, E_BOUNDS));
}

test "doc 89 §6.19 F4b: an exit in protected and metamethod frames attaches" {
    const Kind = enum { pcall, xpcall, value_op, second, back_edge_compare };
    for (std.enums.values(Kind)) |k| {
        var x: Framed = .{};
        x.init();
        switch (k) {
            .pcall => x.frames[0].protect = .pcall,
            .xpcall => x.frames[1].protect = .xpcall,
            // The caller of a metamethod's frame is in flight at the pending
            // instruction, not one past it.
            .value_op => {
                x.frames[0].cont = .finish_op;
                x.frames[0].caller_pc = 3;
            },
            .second => {
                x.f.guest[4].op = .set_index2;
                x.frames[0].cont = .finish_op;
                x.frames[0].phase = 1;
            },
            // The pending instruction is itself what closes the loop, and
            // nothing after it does.
            .back_edge_compare => {
                x.f.guest[7] = Instr.opAx(.jlt, 0, -7);
                x.frames[0].cont = .finish_op;
                x.frames[0].caller_pc = 7;
            },
        }
        errdefer std.debug.print("kind: {s}\n", .{@tagName(k)});
        try testing.expectEqual(Verdict.attachable, try x.verdictOf());
        const c = x.code();
        try testing.expectEqual(@as(?u32, 1), attach.resumePc(&c, E_BOUNDS));
        // F3: the same exit at a multret consumer restores its record and
        // its top, and starts no child, whatever the frames.
        x.leaf_code[1] = Instr.opABC(.call, 1, bytecode.all_results, 1);
        try testing.expectEqual(Verdict.multret_consumer, try x.verdictOf());
        x.f.instrs[E_BOUNDS].snap = 3;
        x.f.snaps[2].top = 4;
        try testing.expectEqual(Verdict.multret_consumer, try x.verdictOf());
    }
}

test "doc 89 §6.19 E5: what refuses an exit in inlined frames" {
    const Break = enum { no_proto, own_effect, store_operand, header, multret, copy, loop_done, no_back_edge, ret_close, inline_effects, no_provenance };
    for (std.enums.values(Break)) |b| {
        var x: Framed = .{};
        x.init();
        const want: Verdict = switch (b) {
            .no_proto => w: {
                x.frames[0].proto = null;
                break :w .inlined;
            },
            // A merged exit restores a boundary record, so the rules of one
            // hold for it: an effect of its bytecode before it, and an
            // earlier store that is not ready.
            .own_effect => w: {
                x.f.instrs[5].op = .astore_append;
                x.f.instrs[5].ord = 4;
                break :w .own_effect;
            },
            .store_operand => w: {
                x.f.instrs[13] = .{ .op = .astore, .a = 8, .b = 12, .ord = 3 };
                break :w .store_operand;
            },
            .header => w: {
                x.leaf_code[2] = Instr.opAx(.for_loop, 0, -2);
                break :w .resume_header;
            },
            .multret => w: {
                x.leaf_code[1] = Instr.opAB(.ret, 0, bytecode.all_results);
                break :w .multret_consumer;
            },
            .copy => w: {
                x.f.guardAt(E_BOUNDS).role = .loop_test_copy;
                break :w .loop_test_copy;
            },
            .loop_done => w: {
                x.f.guardAt(E_BOUNDS).role = .loop_done;
                break :w .loop_done;
            },
            // The loop is left before the outermost call returns to it.
            .no_back_edge => w: {
                x.frames[0].caller_pc = 8;
                break :w .no_back_edge;
            },
            // A `__close` handler of the root's own return: the frame returns
            // once it is done.
            .ret_close => w: {
                x.f.guest[5] = Instr.opAB(.ret_close, 0, 1);
                x.frames[0].cont = .finish_op;
                x.frames[0].caller_pc = 5;
                break :w .no_back_edge;
            },
            .inline_effects => {
                var c = x.code();
                c.inline_effects = true;
                try testing.expectEqual(Verdict.trace_shape, attach.classify(&c, E_BOUNDS));
                continue;
            },
            .no_provenance => {
                var c = x.code();
                c.exit_prov_complete = false;
                try testing.expectEqual(Verdict.no_provenance, attach.classify(&c, E_BOUNDS));
                continue;
            },
        };
        errdefer std.debug.print("broken: {s}\n", .{@tagName(b)});
        try testing.expectEqual(want, try x.verdictOf());
    }
}

test "F3 top: a valid consumer commits but never attaches, even after entry merge" {
    var f: Fixture = .{};
    f.init();
    const c = committedCode(&f);
    f.guest[3] = Instr.opABC(.call, 3, bytecode.all_results, 1);
    const rec = &f.snaps[1];
    for ([_]u16{ 0, 4 }) |top| {
        rec.top = top;
        try testing.expectEqual(@as(?attach.CommitRefusal, .multret_consumer), attach.commitEligible(&c, E_ADD));
    }
    rec.top = 5; // zero arguments
    try testing.expect(attach.commitEligible(&c, E_ADD) == null);
    try testing.expectEqual(Verdict.multret_consumer, attach.classify(&c, E_ADD));
    f.instrs[E_ADD].snap = 0;
    try testing.expectEqual(Verdict.multret_consumer, attach.classify(&c, E_ADD));
}

test "F3 top: a return span starts at A, not after a callee" {
    for ([_]bytecode.OpCode{ .ret, .ret_close }) |op| {
        var f: Fixture = .{};
        f.init();
        const c = committedCode(&f);
        f.guest[3] = Instr.opABC(op, 3, bytecode.all_results, 0);
        const rec = &f.snaps[1];
        rec.top = 3;
        try testing.expectEqual(@as(?attach.CommitRefusal, .multret_consumer), attach.commitEligible(&c, E_ADD));
        rec.top = 4; // empty return
        try testing.expect(attach.commitEligible(&c, E_ADD) == null);
        try testing.expect(rec.hasMotion());
        try testing.expectEqual(Verdict.multret_consumer, attach.classify(&c, E_ADD));
    }
}

test "doc 89 F2: Shape A link tails are eligible, not one-shot terminals" {
    const Refusal = attach.CommitRefusal;
    for ([_]trace_ir.LinkKind{ .glue_pop, .glue_call }) |kind| {
        const body = [_]I{.{ .op = .link, .a = @backingInt(kind) }};
        try testing.expectEqual(@as(?Refusal, null), attach.shapeRefusal(1, &body, true));
        try testing.expectEqual(@as(?Refusal, .glue), attach.shapeRefusal(trace_code.FUNC_HEAD_PC, &body, true));
    }
    for ([_]I{ .{ .op = .loop }, .{ .op = .terminal }, .{ .op = .link, .a = @backingInt(trace_ir.LinkKind.inner_root) } }) |tail|
        try testing.expectEqual(@as(?Refusal, .glue), attach.shapeRefusal(1, &.{tail}, true));
    try testing.expectEqual(@as(?Refusal, .glue), attach.shapeRefusal(1, &.{}, true));
}

test "doc 89 F2: a recursive glue pop cannot masquerade as an anchor-relative guard" {
    const gpa = testing.allocator;
    var f: Fixture = .{};
    f.init();
    f.proto.num_registers = 6;
    var c = committedCode(&f);
    f.instrs[15] = .{ .op = .link, .a = @backingInt(trace_ir.LinkKind.inner_root), .aux = 1 };
    // Positive control: the same branch provenance and boundary record of a
    // non-glue link are accepted. No source identity or PC changes for the
    // recursive glue case, only the activation identity after the pop.
    try testing.expectEqual(Verdict.attachable, attach.classify(&c, E_BRANCH));
    try testing.expect(c.isAnchorFrameGuard(E_BRANCH));
    f.instrs[15].a = @backingInt(trace_ir.LinkKind.glue_pop);
    c.glue = .{ .pop_count = 1, .total_pop_shift = 6, .target_base_shift = 0, .target_proto = &f.proto };
    c.glue.?.pops[0] = .{ .parent_proto = &f.proto, .parent_resume_pc = 1, .shift = 6, .ret_dest = 0, .ret_count = 1 };
    f.snaps[0].pops = 1;
    try testing.expect(f.snaps[0].leaf(&c).proto == c.anchor.proto);
    try testing.expectEqual(f.guardAt(E_BRANCH).source_pc, f.snaps[0].resume_pc);
    for ([_]trace_ir.SnapIdx{ 1, 0 }) |own| {
        f.instrs[E_BRANCH].snap = own;
        try testing.expectEqual(Verdict.trace_shape, attach.classify(&c, E_BRANCH));
        try testing.expect(!c.isAnchorFrameGuard(E_BRANCH));
        try testing.expect(!c.isBridgeCandidate(E_BRANCH));
        try testing.expect(c.exitResumePc(E_BRANCH) == null);
        try testing.expect(!c.isGlueSeed(E_BRANCH));
        var memo = c;
        memo.buildFrameMemo(gpa);
        @import("trace_finalize.zig").buildBridgeCandMemo(gpa, &memo);
        memo.buildExitFacts(gpa);
        defer gpa.free(memo.off_frame);
        defer gpa.free(memo.bridge_cand);
        defer gpa.free(memo.exit_facts);
        try testing.expect(memo.off_frame_built and memo.bridge_cand_built and memo.exit_facts_built);
        try testing.expect(!memo.isAnchorFrameGuard(E_BRANCH));
        try testing.expect(!memo.isBridgeCandidate(E_BRANCH));
        try testing.expect(!memo.exitIsFramed(E_BRANCH));
        try testing.expect(!memo.isGlueSeed(E_BRANCH));
        try expectFactsAgree(&c, &memo, E_BRANCH);

        // Fail before the first allocation in each memo: classifiers must
        // still reject the uncached exit, not try an anchor-side path.
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
        const fault = failing.allocator();
        var uncached = c;
        uncached.buildFrameMemo(fault);
        @import("trace_finalize.zig").buildBridgeCandMemo(fault, &uncached);
        uncached.buildExitFacts(fault);
        defer fault.free(uncached.off_frame);
        defer fault.free(uncached.bridge_cand);
        defer fault.free(uncached.exit_facts);
        try testing.expect(!uncached.off_frame_built and !uncached.bridge_cand_built and !uncached.exit_facts_built);
        try testing.expect(!uncached.exitAttachable(E_BRANCH) and !uncached.isAnchorFrameGuard(E_BRANCH));
        try testing.expect(!uncached.isBridgeCandidate(E_BRANCH) and !uncached.isGlueSeed(E_BRANCH));
    }
}

test "doc 89 F2: body admission checks the survivor top, own effects and ordered stores" {
    const gpa = testing.allocator;
    var f: Fixture = .{};
    f.init();
    var c = committedCode(&f);
    c.deopt_mode = .entry_replay; // admission, not the already-committed fast path
    var caller_code: [12]Instr = @splat(Instr.op0(.halt));
    caller_code[10] = Instr.opABC(.call, 3, bytecode.all_results, 1);
    const caller: bytecode.Proto = .{ .name = "glue caller", .code = &caller_code, .num_registers = 6 };
    c.glue = .{ .pop_count = 1, .total_pop_shift = 6, .target_base_shift = 0, .target_proto = &caller };
    c.glue.?.pops[0] = .{ .parent_proto = &caller, .parent_resume_pc = 10, .shift = 6, .ret_dest = 0, .ret_count = 1 };
    f.instrs[15] = .{ .op = .link, .a = @backingInt(trace_ir.LinkKind.glue_pop), .aux = 10 };
    // %3 and %6 can decline too, not only the guards that follow them.
    f.instrs[3].snap = 1;
    f.instrs[6].snap = 2;
    f.instrs[10].snap = 4;
    f.instrs[12] = .{ .op = .konst, .aux = 0, .ord = 6 };
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitVerdict(gpa, &c));
    const rec = &f.snaps[3];
    rec.pops = 1;
    rec.resume_pc = 10; // this PC isn't in the anchor at all
    try testing.expectEqual(@as(?attach.CommitRefusal, .multret_consumer), attach.commitVerdict(gpa, &c));
    rec.top = 5;
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitVerdict(gpa, &c));
    f.instrs[8].snap = 0; // `aref` itself has no failure
    f.instrs[10].snap = 0; // but the value-producing `add` does
    try testing.expectEqual(@as(?attach.CommitRefusal, .no_snapshot), attach.commitVerdict(gpa, &c));
    f.instrs[10].snap = 4;
    rec.top = 0;
    rec.resume_pc = 9;

    const si: trace_ir.SnapIdx = 4;
    f.instrs[14] = .{ .op = .astore, .a = 8, .b = 6, .ord = 5 };
    // Store 13 was sunk before the return; store 14 belongs to the caller's
    // exiting bytecode. Inclusion is still by ordinal, not by frame.
    try testing.expect(attach.appliesAtExit(&c, E_LATE, si, 13));
    try testing.expect(!attach.appliesAtExit(&c, E_LATE, si, 14));
    rec.post = true;
    try testing.expect(attach.appliesAtExit(&c, E_LATE, si, 14));
    f.instrs[14].ord = 6;
    try testing.expect(!attach.appliesAtExit(&c, E_LATE, si, 14));
    f.instrs[12] = .{ .op = .add, .a = 6, .b = 6, .ord = 6, .snap = 4 };
    f.instrs[13].b = 12;
    try testing.expectEqual(@as(?attach.CommitRefusal, .store_operand), attach.commitEligible(&c, E_LATE));
    f.instrs[13].b = 6;
    rec.post = false;
    f.instrs[10] = .{ .op = .astore_append, .a = 8, .b = 6, .ord = 5, .snap = 4 };
    try testing.expectEqual(@as(?attach.CommitRefusal, .own_effect), attach.commitEligible(&c, E_LATE));
    rec.post = true;
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitEligible(&c, E_LATE));
}

test "doc 89 F2: an otherwise mergeable post-return branch keeps its post record" {
    const gpa = testing.allocator;
    var f: Fixture = .{};
    f.init();
    f.proto.num_registers = 6;
    var body = [_]I{
        .{ .op = .slot_load, .aux = 6 },
        .{ .op = .guard_true, .a = 0, .ord = 2, .snap = 1 },
        .{ .op = .link, .a = @backingInt(trace_ir.LinkKind.glue_pop), .aux = 1 },
    };
    var c = f.code();
    c.instrs = &body;
    c.glue = .{ .pop_count = 1, .total_pop_shift = 6, .target_base_shift = 0, .target_proto = &f.proto };
    c.glue.?.pops[0] = .{ .parent_proto = &f.proto, .parent_resume_pc = 2, .shift = 6, .ret_dest = 0, .ret_count = 1 };
    f.snaps[0].pops = 1;
    var ord = [_]trace_ir.SnapIdx{ 0, 0, 1 };
    c.exit_snap_by_ord = &ord;
    // No effects, φ moves, or other exits can explain the different
    // outcome. A logical pop alone still permits replay; post does not.
    try testing.expectEqual(@as(?attach.CommitRefusal, null), attach.commitVerdict(gpa, &c));
    c.deopt_mode = .committed;
    try testing.expectEqual(@as(u32, 1), attach.mergeEntryExits(&c));
    try testing.expect(c.exitReplaysEntry(1));
    try testing.expectEqual(@as(trace_ir.SnapIdx, 1), c.exit_snap_by_ord[2]);
    body[1].snap = 1;
    f.snaps[0].post = true;
    try testing.expectEqual(@as(u32, 0), attach.mergeEntryExits(&c));
    try testing.expect(!c.exitReplaysEntry(1));
    try testing.expectEqual(@as(trace_ir.SnapIdx, 1), body[1].snap);
}
