//! Doc 56 §4.3 (Phase 2): exit ATTACHABILITY and the RESUME PC.
//!
//! An exit is *attachable* when it could take the resume-coherent path
//! (§4.1): materialize the tier-0 state at a resume pc `P`, then continue
//! at `P` in a side trace or in tier-0. This module answers two pure
//! questions about a committed ordinary trace:
//!   * `classify` — may exit `e` take that path, and if not, why not;
//!   * `resumeOf` — which `P` it resumes at (the branch fix-up included).
//!
//! Both are pure functions of the immutable `TraceCode` (IR, ordinals,
//! exit snapshots, provenance) and its anchor proto's bytecode, so the
//! verdict is computed once at commit (`fillFacts`, through
//! `TraceCode.buildExitFacts`) and read by later
//! phases; nothing here can drift after commit. The module is inert: no
//! runtime path consults it yet.
//!
//! The rules, each fail-closed (an unknown shape is refused):
//!   1. the trace is ordinary (not precise), not peeled, and loop-anchored
//!      at a raw pc (one-shot head/cont anchors are refused);
//!   2. the exit is a side exit (`trace_ir.isSideExitInstr`: a side-exit
//!      guard or a typed load) with an ordinal and a snapshot;
//!   3. its provenance is a complete `.guard` entry at inline depth 0 in
//!      the anchor proto, and it is not a numeric-for loop-done exit;
//!   4. provenance, the guard's own pc and the snapshot name the same
//!      bytecode `B`;
//!   5. a branch guard's `B` is `jmp_if_true`/`jmp_if_false`, its polarity
//!      agrees with its op, and the not-taken successor is in range;
//!   6. (Q6) no instruction of `B` before the guard has an effect
//!      (`resumeClass` is not `.neutral`): re-executing `B` from its
//!      boundary snapshot must redo exactly what the trace did;
//!   7. every store after the guard from an EARLIER bytecode (ordinal
//!      below `B`'s — the sunk stores the adapter must apply first) is a
//!      kind the flush emitters model (`astore`/`hstore`/`gstore`/
//!      `ustore`), carries an ordinal, and reads only values computed by
//!      the guard (directly, as a constant, or through an address token
//!      whose own operands are);
//!   8. `P` is not a loop header, and a continuation started at `P`
//!      reaches an enclosing back-edge (`continuationReachesEnclosingBackEdge`,
//!      the loop-done continuation's own gate);
//!   9. `P` is not the CONSUMER half of a multret pair
//!      (`bytecode.isMultretConsumer`): tier-0 reads its count from the
//!      transient `Vm.reg_top` its producer stamped, which no side-trace
//!      entry carries (even when the exit record restores it).

const std = @import("std");
const bytecode = @import("bytecode.zig");
const trace_ir = @import("trace_ir.zig");
const trace_code = @import("trace_code.zig");
const trace_types = @import("trace_types.zig");
const trace_snapshot = @import("trace_snapshot.zig");

const Proto = bytecode.Proto;
const Instr = bytecode.Instr;
const IrOp = trace_ir.IrOp;
const IrInstr = trace_ir.IrInstr;
const Ref = trace_ir.Ref;
const TraceCode = trace_code.TraceCode;

/// Why an exit is or is not attachable. Reported in `--jit-stats` and the
/// jit-debug probe; tests pin each one.
pub const Verdict = enum(u8) {
    attachable,
    /// Rule 1: a precise or peeled trace, or a one-shot anchor.
    trace_shape,
    /// Rule 2: not a side exit, or no ordinal or snapshot.
    no_snapshot,
    /// Rule 3: provenance incomplete, missing, or not a guard's.
    no_provenance,
    /// Rule 3: inside an inlined frame, or not in the anchor proto.
    inlined,
    /// Rule 3: a numeric-for loop-done exit (the continuation machinery
    /// already owns those).
    loop_done,
    /// Rule 4: provenance, guard pc and snapshot disagree on `B`.
    resume_mismatch,
    /// Rule 5: a branch guard without a clean not-taken successor.
    branch_shape,
    /// Rule 6 (Q6): `B` made an effect before the guard.
    own_effect,
    /// Rule 7: an earlier bytecode's sunk effect the flush does not model.
    store_kind,
    /// Rule 7: a store after the guard with no ordinal.
    store_unordered,
    /// Rule 7: an earlier bytecode's sunk store reads a value the guard
    /// has not computed yet.
    store_operand,
    /// Rule 8: `P` is a loop header (the target would be that loop's root).
    resume_header,
    /// Rule 8: from `P` no enclosing back-edge is reached.
    no_back_edge,
    /// Rule 9: `P` consumes a multret producer's `reg_top`.
    multret_consumer,
    /// Doc 57 P3: a copy of the loop's own test left mid-trip by an
    /// instability unroll (`GuardRole.loop_test_copy`). Tier-0 replays the
    /// trip; no child is built for it.
    loop_test_copy,
};

/// How an IR op behaves when its bytecode is re-executed from the
/// boundary snapshot taken before it (Q6), or skipped past (rule 7).
pub const ResumeClass = enum {
    /// Leaves no guest-visible trace that re-executing its bytecode would
    /// not reproduce: values, loads, guards, address tokens, the pattern
    /// scratch writers, and the interning string producers.
    neutral,
    /// A heap store the flush emitters model (`astore`/`hstore`/`gstore`/
    /// `ustore`).
    flush_store,
    /// Any other effect.
    effect,
    /// Trace structure (φ rows, markers, terminals). Not a guest effect:
    /// skipped by the Q6 scan and the store scan. A peeled trace's lazy
    /// internal φ (doc 39) sits among its first reader's rows, before that
    /// bytecode's guards (doc 89 §6.14).
    structural,
};

/// The Q6 audit, as an exhaustive switch: a new `IrOp` fails to compile
/// until someone decides its class.
///
/// Why each neutral group is safe to precede a failing guard of its own
/// bytecode `B` (tier-0 then re-executes `B` from the boundary snapshot):
///   * pure values, loads, guards, address tokens (`aref`/`href`/`garow`/
///     `gcell`/`uref`): no state change at all;
///   * `smatch`/`sgmatch`: write only `heap.match_scratch`, which only the
///     same bytecode's projections read (`sgmatch` is read-only on the
///     iterator state; its position store is the separate `sgm_setpos`);
///   * the allocating string producers (`tostr_*`, `ssub`, …, `scap_str`):
///     doc 24 D2 — re-running a partial bytecode is id-neutral (its first
///     execution's intern misses become the re-run's hits), and the body's
///     `guard_gc` budget makes a collection before the re-run impossible.
///     This is the same argument today's anchor-coherent exits rely on.
pub fn resumeClass(op: IrOp) ResumeClass {
    return switch (op) {
        .slot_load,
        .konst,
        .add,
        .sub,
        .mul,
        .div,
        .idiv,
        .mod,
        .rem,
        .pow,
        .flogb,
        .fatan2,
        .band,
        .bor,
        .bxor,
        .shl,
        .shr,
        .sar,
        .neg,
        .not,
        .bnot,
        .iabs,
        .fabs,
        .imin,
        .imax,
        .fmin,
        .fmax,
        .eq,
        .ne,
        .lt,
        .le,
        .ult,
        .fsqrt,
        .fsin,
        .fcos,
        .fexp,
        .flog,
        .ftan,
        .fasin,
        .facos,
        .ffloor,
        .fceil,
        .ftrunc,
        .fmodf_frac,
        .int_of_float,
        .alen,
        .tlen,
        .blen,
        .bload,
        .guard_bytes,
        .slen,
        .scp,
        .scodes_step,
        .tbounds,
        .sfindp,
        .str2num_i,
        .str2num_f,
        .scap_int,
        => .neutral,
        .guard_int,
        .guard_float,
        .guard_number,
        .guard_true,
        .guard_false,
        .guard_is_nil,
        .guard_is_false,
        .guard_is_true,
        .guard_bool,
        .guard_step_up,
        .guard_step_down,
        .guard_for_nov,
        .guard_table,
        .guard_lane,
        .guard_bounds,
        .guard_present,
        .guard_fits,
        .guard_append,
        .guard_func,
        .guard_uvslot,
        .guard_hash,
        .guard_builtin,
        .guard_grid,
        .guard_stride,
        .guard_gcol,
        .guard_gpresent,
        .guard_string,
        .guard_gc,
        .guard_room,
        .guard_sid,
        .guard_absent,
        => .neutral,
        .aref, .href, .garow, .gcell, .uref => .neutral,
        .aload, .hload, .gload, .uload, .load_meta, .tis_frozen, .uvload, .tnext, .kvload => .neutral,
        .smatch, .sgmatch => .neutral,
        .tostr_int, .tostr_num, .ssub, .srev, .schar1, .srep2, .supper, .slower, .scap_str, .sjpart, .sjoin, .sconcat, .sdecode, .tconcat, .sgsub, .sfmt_arg, .sfmt => .neutral,
        .astore, .hstore, .gstore, .ustore => .flush_store,
        .bstore, .astore_append, .sgm_setpos, .tnew, .tset, .tset_run, .tclone, .tfreeze, .tinsert, .tremove, .tmove, .tsort, .tsetmt, .sencode => .effect,
        // Doc 63 §5.1: the host call is an effect. The checks around it
        // change nothing themselves; the call before them is what makes its
        // bytecode unsafe to re-run.
        .call_host => .effect,
        .guard_native, .guard_host_epoch, .host_result => .neutral,
        .loop, .phi, .preheader, .link, .terminal => .structural,
    };
}

/// Doc 56 §4.4 (Phase 3): the runtime state of one exit, one byte per
/// instruction in `TraceRecord.exit_side` (allocated only for traces with an
/// attachable exit). A pure function of the receipt stream: `noteTakenExit`
/// moves `none → wanted` at `hotexit` and `wanted → gave_up` at
/// `hotexit + tryside`; a bound child moves `wanted → attached`.
pub const ExitSide = enum(u8) {
    /// Today's anchor-coherent exit.
    none = 0,
    /// Hot: every firing takes the resume-coherent path, and the dispatcher
    /// records (or binds) a continuation at `P`.
    wanted = 1,
    /// A continuation at `P` serves this exit: every firing takes the
    /// resume-coherent path and chains into it.
    attached = 2,
    /// `tryside` firings passed without a child: back to the default path
    /// and today's routes, for good.
    gave_up = 3,

    /// Whether a firing takes the resume-coherent contract (§4.1).
    pub fn materializes(self: ExitSide) bool {
        return self == .wanted or self == .attached;
    }
};

/// Whether instruction `e`, after the failing exit `gi`, is a sunk store of
/// an EARLIER bytecode that the resume-coherent exit applies (§4.1 step 1):
/// a flush-kind store whose ordinal is set and below the guard's. Stores of
/// `B` itself (re-executed at `P`) and of later bytecodes are never applied,
/// except (doc 89 §6.17 P3) when the record the exit restores, the one-based
/// `si`, resumes past `B` (`post`): then `B`'s own apply too. `si` is the
/// record the caller writes (an exit's own `snap`, or `exitSideSnapIdx`),
/// never assumed from `gi`'s own name: an attachable exit can restore the
/// boundary record while its own is `post`. For an attachable exit rule 7
/// proved every such store is a flush kind with ready operands.
pub fn appliesAtExit(code: *const TraceCode, gi: usize, si: trace_ir.SnapIdx, e: usize) bool {
    if (e <= gi or e >= code.instrs.len) return false;
    const ins = code.instrs[e];
    if (resumeClass(ins.op) != .flush_store) return false;
    return ins.ord != 0 and ins.ord < storeBound(code, gi, si);
}

/// One past the last ordinal whose deferred stores exit `gi` applies when it
/// restores record `si`: the exit's own ordinal, one more at a `post` record.
fn storeBound(code: *const TraceCode, gi: usize, si: trace_ir.SnapIdx) u32 {
    return @as(u32, code.instrs[gi].ord) + @intFromBool(recordIsPost(code.exit_snapshots, si));
}

fn recordIsPost(snapshots: []const trace_snapshot.Snapshot, si: trace_ir.SnapIdx) bool {
    return si != 0 and si <= snapshots.len and snapshots[si - 1].post;
}

/// Doc 56 Phase 4: what the NATIVE resume-coherent exit `gi` reads for the
/// stores it applies (`appliesAtExit`), exactly what each store's leaf
/// emitter reads: the address token (an `aref`'s index, an `href`'s cell
/// pointer, a `gcell`'s flat index, a `ustore`'s `uref` cell pointer), the
/// table behind an `aref`/`gcell` (the adapter reloads the array base from
/// it), and the stored value. Calls `sink.need(ref)` per read; a ref may be
/// reported more than once. Constants and `uref`s are reported like any
/// other value; the adapter rebuilds them (constant pool, seed slot), so the
/// allocator need not keep them live. The exit snapshot's refs are the
/// other half of what the exit reads; callers walk those themselves.
///
/// `stores` is `flushStores(code)`.
pub fn forEachStoreRead(code: *const TraceCode, gi: usize, si: trace_ir.SnapIdx, stores: OrdIndex, sink: anytype) void {
    var it = stores.applied(code, gi, si);
    while (it.next()) |e| {
        const ins = code.instrs[e];
        sink.need(ins.a);
        sink.need(ins.b);
        switch (ins.op) {
            .astore => sink.need(code.instrs[ins.a].a),
            .gstore => {
                // `emitGStore` also raises the row's length from the row
                // token (row0) and the column.
                const gcell = code.instrs[ins.a];
                sink.need(gcell.a);
                sink.need(gcell.b);
                sink.need(code.instrs[gcell.a].a);
            },
            .hstore, .ustore => {},
            else => unreachable, // `appliesAtExit` admits only the four flush stores
        }
    }
}

/// The instructions of one trace an exit has to look at because they come
/// after it but may belong to an earlier bytecode. Every exit asks, and on a
/// trace whose stores were not sunk the answer is always none, so the index
/// also holds the smallest ordinal from each position on: a walk stops at
/// the first position no later member can matter from. A whole-trace pass
/// then costs O(n + exits × (log members + members walked)) instead of
/// O(exits × members).
pub const OrdIndex = struct {
    /// Ascending instruction indices.
    members: []const u32 = &.{},
    /// `floor[k]`: the smallest `key` of `members[k..]`.
    floor: []const u32 = &.{},

    /// The key of a member no walk ever has to stop for.
    const NEVER: u32 = std.math.maxInt(u32);

    /// The index of the instructions `keyOf` gives a key; null leaves one out.
    fn build(gpa: std.mem.Allocator, instrs: []const trace_ir.IrInstr, comptime keyOf: fn (trace_ir.IrInstr) ?u32) std.mem.Allocator.Error!OrdIndex {
        var count: usize = 0;
        for (instrs) |ins| count += @intFromBool(keyOf(ins) != null);
        if (count == 0) return .{};
        const members = try gpa.alloc(u32, count);
        errdefer gpa.free(members);
        const floor = try gpa.alloc(u32, count);
        var low: u32 = NEVER;
        var k = count;
        var i = instrs.len;
        while (i > 0) {
            i -= 1;
            const key = keyOf(instrs[i]) orelse continue;
            low = @min(low, key);
            k -= 1;
            members[k] = @intCast(i);
            floor[k] = low;
        }
        return .{ .members = members, .floor = floor };
    }

    pub fn deinit(self: OrdIndex, gpa: std.mem.Allocator) void {
        if (self.members.len == 0) return;
        gpa.free(self.members);
        gpa.free(self.floor);
    }

    /// The position of the first member after instruction `gi`.
    fn after(self: OrdIndex, gi: usize) usize {
        var lo: usize = 0;
        var hi = self.members.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.members[mid] <= gi) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// The stores `appliesAtExit` admits at exit `gi` restoring record `si`,
    /// in stream order. `self` is `flushStores(code)`.
    pub fn applied(self: OrdIndex, code: *const TraceCode, gi: usize, si: trace_ir.SnapIdx) Applied {
        return .{ .index = self, .instrs = code.instrs, .k = self.after(gi), .bound = storeBound(code, gi, si) };
    }

    pub const Applied = struct {
        index: OrdIndex,
        instrs: []const trace_ir.IrInstr,
        k: usize,
        bound: u32,

        pub fn next(self: *Applied) ?usize {
            while (self.k < self.index.members.len and self.index.floor[self.k] < self.bound) {
                const e: usize = self.index.members[self.k];
                self.k += 1;
                const ord = self.instrs[e].ord;
                if (ord != 0 and ord < self.bound) return e;
            }
            return null;
        }
    };
};

/// Every `.flush_store` instruction of `code` (the only ones `appliesAtExit`
/// can admit), for `OrdIndex.applied`. Caller `deinit`s it.
pub fn flushStores(gpa: std.mem.Allocator, code: *const TraceCode) std.mem.Allocator.Error!OrdIndex {
    return OrdIndex.build(gpa, code.instrs, struct {
        fn key(ins: trace_ir.IrInstr) ?u32 {
            if (resumeClass(ins.op) != .flush_store) return null;
            // `appliesAtExit` admits no store without an ordinal.
            return if (ins.ord == 0) OrdIndex.NEVER else ins.ord;
        }
    }.key);
}

/// What the per-exit rules ask about a trace's effects, once per trace
/// instead of one scan per exit.
const Effects = struct {
    /// The instructions `storeRule` can refuse at. One without an ordinal
    /// keeps the key 0, so no walk stops before it (`.store_unordered`).
    late: OrdIndex,
    /// By ordinal: the first guest effect of that bytecode, else `NEVER`.
    first: []const u32,

    fn build(gpa: std.mem.Allocator, instrs: []const trace_ir.IrInstr) std.mem.Allocator.Error!Effects {
        const late = try OrdIndex.build(gpa, instrs, struct {
            fn key(ins: trace_ir.IrInstr) ?u32 {
                return switch (resumeClass(ins.op)) {
                    .neutral, .structural => null,
                    .flush_store, .effect => ins.ord,
                };
            }
        }.key);
        errdefer late.deinit(gpa);
        var max_ord: usize = 0;
        for (instrs) |ins| max_ord = @max(max_ord, ins.ord);
        const first = try gpa.alloc(u32, max_ord + 1);
        @memset(first, OrdIndex.NEVER);
        for (instrs, 0..) |ins, i| {
            if (isGuestEffect(ins.op) and first[ins.ord] == OrdIndex.NEVER) first[ins.ord] = @intCast(i);
        }
        return .{ .late = late, .first = first };
    }

    fn deinit(self: Effects, gpa: std.mem.Allocator) void {
        self.late.deinit(gpa);
        gpa.free(self.first);
    }
};

/// `P` for an exit whose provenance resolves (rules 3–5), or the verdict
/// that stopped it.
pub const Resolved = union(enum) {
    pc: u32,
    refused: Verdict,
};

/// Precomputed per-trace indexes that make `fillFacts` linear-ish. The
/// oracle (`classify`) passes none and scans instead; the verdicts are
/// identical (pinned by a test).
const Ctx = struct {
    effects: ?*const Effects = null,
    /// One bit per anchor-proto pc: the target of some backward jump.
    headers: ?[]const u8 = null,
    /// The same for the leaf protos of framed exits met so far.
    leaves: ?*LeafHeaders = null,
    /// `innermostLoopAt` the place of a framed trace; the outer null means
    /// not computed.
    place_loop: ??bytecode.LoopExtent = null,
};

/// The loop-header bitmaps of the protos inlined exits leave in (doc 89
/// §6.19 E5), one per proto, built when first met. An OOM leaves a proto to
/// the scan, whose answer is the same.
const LeafHeaders = struct {
    gpa: std.mem.Allocator,
    maps: std.ArrayListUnmanaged(struct { proto: *const Proto, bits: []const u8 }) = .empty,

    fn deinit(self: *LeafHeaders) void {
        for (self.maps.items) |m| self.gpa.free(m.bits);
        self.maps.deinit(self.gpa);
    }

    fn of(self: *LeafHeaders, proto: *const Proto) ?[]const u8 {
        for (self.maps.items) |m| if (m.proto == proto) return m.bits;
        const bits = headerBits(self.gpa, proto) catch return null;
        self.maps.append(self.gpa, .{ .proto = proto, .bits = bits }) catch {
            self.gpa.free(bits);
            return null;
        };
        return bits;
    }
};

/// One bit per pc of `proto`: the target of some loop's back-edge. O(code).
fn headerBits(gpa: std.mem.Allocator, proto: *const Proto) std.mem.Allocator.Error![]const u8 {
    const bits = try gpa.alloc(u8, (proto.code.len + 7) / 8);
    @memset(bits, 0);
    for (proto.code, 0..) |ins, pc| {
        const t = bytecode.loopHeaderOf(ins, pc) orelse continue;
        bits[t >> 3] |= @as(u8, 1) << @intCast(t & 7);
    }
    return bits;
}

/// The attachability of instruction `idx` of `code`.
pub fn classify(code: *const TraceCode, idx: usize) Verdict {
    return classifyWith(code, idx, .{});
}

/// The resume pc of an attachable exit; null for every other instruction.
/// The uncached form of `TraceCode.exitResumePc`: it resolves through
/// `attachWith`, as the commit-time facts do, so the two never disagree
/// (doc 89 §6.15: an own-record exit's `P` is its record's pc, not
/// `resumeOf`'s).
pub fn resumePc(code: *const TraceCode, idx: usize) ?u32 {
    return switch (attachWith(code, idx, .{})) {
        .pc => |p| p,
        .refused => null,
    };
}

/// Doc 89 §6.15: whether exit `idx` of `code` attaches from its OWN record
/// rather than the boundary record at `B`: a side exit of a committed page
/// that restores its own record (`exitRestoresRecord`). The record already
/// leaves the slab coherent at its pc on every route, so that pc is the
/// exit's `P`, and the adapter restores the same record
/// (`TraceCode.exitSideSnapIdx`). A merged exit (`snap == 0`) keeps the
/// ordinal record and doc 56's rules. An `inline_effects` trace attaches
/// nothing (no exit-side child serves its exits, doc 89 §6.17 P2).
pub fn usesOwnRecord(code: *const TraceCode, idx: usize) bool {
    if (code.deopt_mode != .committed or code.inline_effects or idx >= code.instrs.len) return false;
    const ins = code.instrs[idx];
    if (!trace_ir.isSideExitInstr(ins)) return false;
    if (ins.snap == 0 or ins.snap > code.exit_snapshots.len) return false;
    return exitRestoresRecord(code, idx);
}

/// Doc 89 §6.19: the one-based boundary record of exit `idx` of `code`, when
/// the exit is a merged one (§6.6) whose bytecode sits in inlined frames.
/// Without its adapter such an exit replays the trace's entry; with it, the
/// slab and the frames are made coherent at the bytecode itself, so its child
/// starts inside the frames, past the prefix the parent already ran, as every
/// other merged exit's child does in the anchor's own frame. (A branch keeps
/// its `post` record and never merges.) Null for every other exit. O(1).
fn mergedFramedRecord(code: *const TraceCode, idx: usize) ?trace_ir.SnapIdx {
    if (code.deopt_mode != .committed or code.inline_effects or idx >= code.instrs.len) return null;
    if (code.instrs[idx].snap != 0) return null;
    const si = code.exitSnapIdx(idx) orelse return null;
    return if (code.exit_snapshots[si - 1].frames_len != 0) si else null;
}

fn classifyWith(code: *const TraceCode, idx: usize, ctx: Ctx) Verdict {
    return switch (attachWith(code, idx, ctx)) {
        .pc => .attachable,
        .refused => |v| v,
    };
}

/// The verdict and the resume pc in one pass: `.pc` exactly when the exit
/// is attachable, its refusal otherwise.
fn attachWith(code: *const TraceCode, idx: usize, ctx: Ctx) Resolved {
    if (code.isGlue() or code.inline_effects or code.peeled or trace_code.isOneShotAnchor(code.anchor.pc))
        return .{ .refused = .trace_shape };
    if (usesOwnRecord(code, idx)) return attachOwnRecord(code, idx, ctx);
    if (mergedFramedRecord(code, idx)) |si| return attachMergedFramed(code, idx, si, ctx);
    const si = code.exitSnapIdx(idx) orelse return .{ .refused = .no_snapshot };
    const p = switch (resumeOf(code, idx)) {
        .pc => |p| p,
        .refused => |v| return .{ .refused = v },
    };
    if (ownEffect(code, idx, si, ctx)) return .{ .refused = .own_effect };
    if (storeVerdict(code, idx, si, ctx)) |v| return .{ .refused = v };
    const proto = code.anchor.proto;
    if (isMultretConsumer(proto.code[p])) return .{ .refused = .multret_consumer };
    if (isLoopHeader(proto, p, ctx.headers)) return .{ .refused = .resume_header };
    if (!reachesEnclosingWith(code, p, ctx) and !isGlueAttachableLoopExit(code, idx, p))
        return .{ .refused = .no_back_edge };
    return .{ .pc = p };
}

/// Doc 89 §6.15 item 2: attachability of a committed exit from its own
/// record (`usesOwnRecord`). `P` is the record's resume pc. Commit
/// eligibility settled rules 4–7 for it (the record is exact at `P`: an own
/// effect refuses the commit, and the adapter applies `appliesAtExit`'s sunk
/// stores as `restoreExit` does), so what remains is rule 3's provenance
/// (complete, depth 0, the anchor proto, not a mid-trip copy), rule 9 and
/// the back-edge reach. Rule 3 admits both polarities of a numeric `for`
/// test (item 8): the loop-done `guard_true` attaches at its `post` record
/// past the loop, and any other `loop_done`-role guard stays refused; rule
/// 8 admits a header `P` only
/// for a `for_loop` test whose `post` record resumes at its own loop's header
/// (the loop-continuing polarity), when that header is not the parent's own
/// anchor (a root is never its own parent's child). A branch's `post` record
/// at a header stays refused: narrowing rule 8 for those cost nsieve-bit-fp
/// +16% instructions.
///
/// Doc 89 §6.19 E5: a record with inlined frames attaches under rules of its
/// own (`attachFramed`).
fn attachOwnRecord(code: *const TraceCode, idx: usize, ctx: Ctx) Resolved {
    if (!code.exit_prov_complete) return .{ .refused = .no_provenance };
    const gp = switch (code.provAt(@intCast(idx)) orelse return .{ .refused = .no_provenance }) {
        .guard => |g| g,
        .link_terminal => return .{ .refused = .no_provenance },
    };
    const proto = code.anchor.proto;
    const rec = code.exit_snapshots[code.instrs[idx].snap - 1];
    if (rec.frames_len != 0) return attachFramed(code, gp.role, rec, ctx);
    if (gp.inline_depth != 0 or gp.source_proto_id != proto.id) return .{ .refused = .inlined };
    if (gp.role == .loop_test_copy) return .{ .refused = .loop_test_copy };
    const p = rec.resume_pc;
    if (p >= proto.code.len or gp.source_pc >= proto.code.len) return .{ .refused = .resume_mismatch };
    const src = proto.code[gp.source_pc];
    const for_continue = src.op == .for_loop and rec.post and bytecode.loopHeaderOf(src, gp.source_pc) == p;
    if (gp.role == .loop_done and !for_continue and !code.isNumericForLoopDoneGuard(idx))
        return .{ .refused = .loop_done };
    if (isMultretConsumer(proto.code[p])) return .{ .refused = .multret_consumer };
    if (isLoopHeader(proto, p, ctx.headers)) {
        if (!for_continue or p == code.anchor.pc) return .{ .refused = .resume_header };
        // The test's own `for_loop` jumps back to `P`: the back-edge is
        // reached by construction.
        return .{ .pc = p };
    }
    if (!reachesEnclosingWith(code, p, ctx) and !isGlueAttachableLoopExit(code, idx, p))
        return .{ .refused = .no_back_edge };
    return .{ .pc = p };
}

/// Doc 89 §6.19: attachability of merged exit `idx` from its framed boundary
/// record `si` (`mergedFramedRecord`): the rules of a boundary record (rules
/// 6 and 7, which commit eligibility settles only for an exit that restores
/// its own record), then those of a framed one.
fn attachMergedFramed(code: *const TraceCode, idx: usize, si: trace_ir.SnapIdx, ctx: Ctx) Resolved {
    if (!code.exit_prov_complete) return .{ .refused = .no_provenance };
    const gp = switch (code.provAt(@intCast(idx)) orelse return .{ .refused = .no_provenance }) {
        .guard => |g| g,
        .link_terminal => return .{ .refused = .no_provenance },
    };
    if (ownEffect(code, idx, si, ctx)) return .{ .refused = .own_effect };
    if (storeVerdict(code, idx, si, ctx)) |v| return .{ .refused = v };
    return attachFramed(code, gp.role, code.exit_snapshots[si - 1], ctx);
}

/// Doc 89 §6.19 E5: attachability of an exit whose own record `rec` leaves
/// inside inlined frames. Its child starts in those frames, returns through
/// them on trace and goes on in the root's frame past the outermost call, so
/// the back-edge must be reached from there. (That `P` and every suspended
/// caller reach a return needs no test: the compiler ends every function with
/// one.) A role that belongs to a loop's own test stays refused, as does a
/// header `P`: a loop root of the leaf proto runs in its own frame, whose
/// base is not this one's.
/// The scan starts at the outermost pending instruction: the one after a
/// call, or the instruction itself that a metamethod's frame finishes, whose
/// edges it follows (a compare-and-branch that closes the loop reaches it; a
/// `ret_close` reaches nothing).
fn attachFramed(code: *const TraceCode, role: trace_types.GuardRole, rec: trace_snapshot.Snapshot, ctx: Ctx) Resolved {
    if (role == .loop_test_copy) return .{ .refused = .loop_test_copy };
    if (role == .loop_done) return .{ .refused = .loop_done };
    const frames = code.exit_frames[rec.frames_begin..][0..rec.frames_len];
    for (frames) |f| if (f.proto == null) return .{ .refused = .inlined };
    const leaf = frames[frames.len - 1].proto.?;
    // A trace's window is a `u16` (`Recorder.anchor_num_registers`).
    if (@as(u32, frames[frames.len - 1].base_off) + leaf.num_registers > std.math.maxInt(u16)) return .{ .refused = .inlined };
    const p = rec.resume_pc;
    if (p >= leaf.code.len or frames[0].caller_pc >= code.anchor.proto.code.len) return .{ .refused = .resume_mismatch };
    if (isMultretConsumer(leaf.code[p])) return .{ .refused = .multret_consumer };
    if (isLoopHeader(leaf, p, if (ctx.leaves) |l| l.of(leaf) else null)) return .{ .refused = .resume_header };
    if (!reachesEnclosingWith(code, frames[0].caller_pc, ctx)) return .{ .refused = .no_back_edge };
    return .{ .pc = p };
}

/// The inlined frames an attachable exit `idx`'s child starts in, outermost
/// first; empty for an exit in the root's frame or one that restores no
/// record.
pub fn exitFrames(code: *const TraceCode, idx: usize) []const trace_snapshot.FrameRecord {
    const si = if (usesOwnRecord(code, idx)) code.instrs[idx].snap else mergedFramedRecord(code, idx) orelse return &.{};
    const rec = code.exit_snapshots[si - 1];
    if (rec.frames_len == 0) return &.{};
    return code.exit_frames[rec.frames_begin..][0..rec.frames_len];
}

/// Doc 87 Phase 5a: whether a loop exit whose resume pc `p` has no enclosing
/// back-edge in `code.anchor.proto` can still attach as a Shape A glue seed:
///  - a `while`/`repeat` own-loop-test exit whose `p` lies strictly outside
///    the loop's static extent and can reach a `ret`;
///  - a generic-`for` (`tfor_loop`) non-nil type guard at `p == src_pc` whose
///    post-loop fallthrough `p + 1` has no enclosing back-edge and reaches a `ret`;
///  - doc 89 §6.15 item 8: a committed numeric `for`'s loop-done exit that
///    restores its own `post` record at the fall-through `p == src_pc + 1`,
///    with no enclosing back-edge from `p` and a `ret` reachable.
/// Random mid-body branches that jump to `ret` stay refused (`.no_back_edge`).
pub fn isGlueAttachableLoopExit(code: *const TraceCode, idx: usize, p: u32) bool {
    if (trace_code.anchorKind(code.anchor.pc) != .loop) return false;
    const proto = code.anchor.proto;
    const header = code.anchor.pc;
    const src_pc = code.anchorSourcePc(idx) orelse return false;
    if (src_pc >= proto.code.len) return false;
    const src = proto.code[src_pc];
    if (src.op == .tfor_loop) {
        if (src_pc != p) return false;
        if (bytecode.loopHeaderOf(src, src_pc) != header) return false;
        const post_pc = p + 1;
        if (post_pc >= proto.code.len) return false;
        if (continuationReachesEnclosingBackEdge(proto, post_pc, header)) return false;
        return continuationReachesReturn(proto, post_pc);
    }
    if (src.op == .for_loop) {
        if (code.deopt_mode != .committed or !code.isNumericForLoopDoneGuard(idx) or !usesOwnRecord(code, idx)) return false;
        if (bytecode.loopHeaderOf(src, src_pc) != header or p != src_pc + 1) return false;
        if (continuationReachesEnclosingBackEdge(proto, p, header)) return false;
        return continuationReachesReturn(proto, p);
    }
    if (!code.isOwnLoopTest(idx)) return false;
    const ext = bytecode.loopExtentFor(proto, header) orelse return false;
    if (p >= ext.start and p <= ext.end) return false;
    if (continuationReachesEnclosingBackEdge(proto, p, header)) return false;
    return continuationReachesReturn(proto, p);
}

/// Rules 3–5: the guard's bytecode `B` and its resume pc `P` — `B` itself
/// for every guard but a branch, the successor NOT taken on the recorded
/// path for a branch (LuaJIT's `rec_comp_fixup`). Requires an exit
/// snapshot (rule 2); callers check that first.
pub fn resumeOf(code: *const TraceCode, idx: usize) Resolved {
    const si = code.exitSnapIdx(idx) orelse return .{ .refused = .no_snapshot };
    if (!code.exit_prov_complete) return .{ .refused = .no_provenance };
    const gp = switch (code.provAt(@intCast(idx)) orelse return .{ .refused = .no_provenance }) {
        .guard => |g| g,
        .link_terminal => return .{ .refused = .no_provenance },
    };
    const proto = code.anchor.proto;
    if (gp.inline_depth != 0 or gp.source_proto_id != proto.id) return .{ .refused = .inlined };
    // Doc 57 P3: checked before the loop-done shapes, which refuse a copy.
    if (gp.role == .loop_test_copy) return .{ .refused = .loop_test_copy };
    // Doc 58: a `while`/`repeat` root's own condition guard is now an ORDINARY
    // exit and stays attachable — its resume pc is the post-loop pc, through
    // the branch fix-up below (LuaJIT's `rec_comp_fixup`), and exit-side serves
    // it like any other exit. Only the numeric/generic `for` loop-done keeps
    // its refusal, because the native loop-done link owns that exit.
    if (gp.role == .loop_done or code.isNumericForLoopDoneGuard(idx))
        return .{ .refused = .loop_done };
    const g = code.instrs[idx];
    const b = gp.source_pc;
    if (b >= proto.code.len) return .{ .refused = .resume_mismatch };
    if (trace_ir.guardSourcePc(g)) |sp| {
        if (sp != b) return .{ .refused = .resume_mismatch };
    }
    if (code.exit_snapshots[si - 1].frames_len != 0) return .{ .refused = .inlined };
    if (code.exit_snapshots[si - 1].resume_pc != b) return .{ .refused = .resume_mismatch };
    if (gp.role != .branch_cond) return .{ .pc = b };

    const cb = bytecode.condBranchOf(proto.code[b], b) orelse return .{ .refused = .branch_shape };
    if (!cb.cond.isCondition()) return .{ .refused = .branch_shape };
    const recorded_truthy = switch (g.op) {
        .guard_true => true,
        .guard_false => false,
        else => return .{ .refused = .branch_shape },
    };
    // The recorded path jumped iff the op jumps on the truthiness it saw;
    // the exit fires on the other truthiness, so it takes the other edge.
    const jumped = cb.jumpsOn(recorded_truthy);
    const want: trace_types.Polarity = if (jumped) .taken else .fallthrough;
    if (gp.polarity != want) return .{ .refused = .branch_shape };
    const fall: i64 = @as(i64, b) + 1;
    const p: i64 = if (jumped) fall else cb.target;
    if (p < 0 or p >= @as(i64, @intCast(proto.code.len))) return .{ .refused = .branch_shape };
    return .{ .pc = @intCast(p) };
}

/// Rule 6 (Q6): an instruction of the guard's own bytecode, before it,
/// that is a guest effect (`resumeClass` `.flush_store` or `.effect`; a
/// `.structural` row is trace shape). Ordinals are per bytecode execution
/// on the recorded path, so an unrolled copy of the same bytecode never
/// matches.
/// Doc 89 Phase 5: the first effect of exit `idx`'s own bytecode that runs
/// before it (what makes `ownEffect` hold), or null. The oracle scan; the
/// `--jit-debug` own-effect census reports it per site.
pub fn ownEffectOf(code: *const TraceCode, idx: usize) ?usize {
    const o = code.instrs[idx].ord;
    if (o == 0) return null;
    for (code.instrs[0..idx], 0..) |ins, e| {
        if (ins.ord == o and isGuestEffect(ins.op)) return e;
    }
    return null;
}

pub fn isGuestEffect(op: IrOp) bool {
    return switch (resumeClass(op)) {
        .flush_store, .effect => true,
        .neutral, .structural => false,
    };
}

/// Doc 89 §6.17 P3: an op whose every failing status raises. Tier 0 raises
/// at its bytecode with the effects made before it, so its exit runs
/// nothing again and may follow an effect of its own bytecode. The list is
/// by op, since the rule sees ops, not statuses: an op with any resuming
/// status (`tinsert`'s `.decline`, `tfreeze`'s and `tsetmt`'s tier 1a
/// failure, a string helper's zero word) stays under the rule for all of
/// them. Tier 1a's heapless and non-table fall-outs of `tnew`, `tset` and
/// `tclone` resume too; `irinterp`'s record restore asserts that no
/// resuming exit follows an own effect.
pub fn raisesOnly(op: IrOp) bool {
    return switch (op) {
        .tnew, .tclone, .tset, .tset_run, .call_host => true,
        else => false,
    };
}

/// Doc 89 §6.17 P3: whether exit site `ins` stands outside the own-effect
/// rule: its op only raises (`raisesOnly`), or its record resumes past its
/// bytecode (`post`; that bytecode's own deferred stores then apply at it,
/// `appliesAtExit`). `snapshots` is the trace's record store.
/// The finalize checks ask it of an exit restoring its own record (`snap`);
/// the attach and commit verdicts ask `ownEffect` with the record restored.
pub fn outsideOwnEffectRule(ins: trace_ir.IrInstr, snapshots: []const trace_snapshot.Snapshot) bool {
    return raisesOnly(ins.op) or recordIsPost(snapshots, ins.snap);
}

/// Doc 89 §6.17 P3: `ownEffectOf` for an exit under the rule; null for one
/// outside it. O(idx).
pub fn ownEffectBreach(code: *const TraceCode, idx: usize) ?usize {
    if (outsideOwnEffectRule(code.instrs[idx], code.exit_snapshots)) return null;
    return ownEffectOf(code, idx);
}

/// Doc 89 §6.17 P3: the first exit site of `instrs` that breaks the
/// own-effect rule (an effect of its own bytecode before it, and not
/// `outsideOwnEffectRule`), or null. One pass with a bit per ordinal, so
/// O(n) where asking `ownEffectBreach` per exit is O(n × exits). Ordinal 0
/// (ahead of the first boundary) is never under the rule.
pub fn firstOwnEffectBreach(instrs: []const trace_ir.IrInstr, snapshots: []const trace_snapshot.Snapshot) ?usize {
    var max_ord: u16 = 0;
    for (instrs) |ins| max_ord = @max(max_ord, ins.ord);
    var seen: [(@as(usize, std.math.maxInt(u16)) + 1) / 64]u64 = undefined;
    const words = @as(usize, max_ord) / 64 + 1;
    @memset(seen[0..words], 0);
    for (instrs, 0..) |ins, i| {
        if (ins.ord == 0) continue;
        const w = ins.ord / 64;
        const bit = @as(u64, 1) << @intCast(ins.ord % 64);
        if (trace_ir.isExitSiteOp(ins.op) and seen[w] & bit != 0 and !outsideOwnEffectRule(ins, snapshots)) return i;
        if (isGuestEffect(ins.op)) seen[w] |= bit;
    }
    return null;
}

/// Whether exit `idx`, restoring record `si`, follows an effect of its own
/// bytecode under the rule (`raisesOnly` ops and a `post` `si` are outside).
fn ownEffect(code: *const TraceCode, idx: usize, si: trace_ir.SnapIdx, ctx: Ctx) bool {
    if (raisesOnly(code.instrs[idx].op) or recordIsPost(code.exit_snapshots, si)) return false;
    const o = code.instrs[idx].ord;
    if (ctx.effects) |effects| return effects.first[o] < idx;
    for (code.instrs[0..idx]) |ins| {
        if (ins.ord == o and isGuestEffect(ins.op)) return true;
    }
    return false;
}

/// Rule 7: the stores after the guard that an earlier bytecode deferred,
/// for exit `idx` restoring record `si`. Stores of later bytecodes are never
/// applied at this exit, and stores of `B` itself (ordinal equal) only when
/// `si` resumes past `B` (doc 89 §6.17 P3, `post`; `appliesAtExit`).
fn storeVerdict(code: *const TraceCode, idx: usize, si: trace_ir.SnapIdx, ctx: Ctx) ?Verdict {
    const o = storeBound(code, idx, si);
    if (ctx.effects) |effects| {
        const late = effects.late;
        var k = late.after(idx);
        while (k < late.members.len and late.floor[k] < o) : (k += 1) {
            if (storeRule(code, idx, o, late.members[k])) |v| return v;
        }
        return null;
    }
    for (idx + 1..code.instrs.len) |e| {
        if (storeRule(code, idx, o, e)) |v| return v;
    }
    return null;
}

/// `o` is one past the last ordinal whose deferred stores exit `idx`
/// applies: the exit's own for a boundary record, one more for a `post`.
fn storeRule(code: *const TraceCode, idx: usize, o: u32, e: usize) ?Verdict {
    const ins = code.instrs[e];
    const class = resumeClass(ins.op);
    if (class == .neutral or class == .structural) return null;
    if (ins.ord >= o) return null;
    if (ins.ord == 0) return .store_unordered;
    if (class == .effect) return .store_kind;
    if (!operandReady(code, ins.a, idx) or !operandReady(code, ins.b, idx)) return .store_operand;
    return null;
}

/// Whether the value `r` is available when guard `gi` fails: computed
/// before it, a constant, or an address token the adapter can rebuild
/// from operands that are themselves available. A `uref` has no operands:
/// it reloads its cell pointer from the seed slot `aux` in the slab, which
/// the entry wrote and nothing overwrites, so like a `konst` it is always
/// rebuildable.
fn operandReady(code: *const TraceCode, r: Ref, gi: usize) bool {
    if (r < gi) return true;
    if (r >= code.instrs.len) return false;
    const ins = code.instrs[r];
    return switch (ins.op) {
        .konst, .uref => true,
        .aref, .href, .garow, .gcell => ins.a < r and ins.b < r and
            operandReady(code, ins.a, gi) and operandReady(code, ins.b, gi),
        else => false,
    };
}

/// Rule 9: `ins` reads `Vm.reg_top`, which only the instruction right
/// before it (its multret producer) sets. Resuming there after a
/// materialize would read a stale or garbage top.
const isMultretConsumer = bytecode.isMultretConsumer;

fn isLoopHeader(proto: *const Proto, p: u32, headers: ?[]const u8) bool {
    if (headers) |h| return (h[p >> 3] >> @intCast(p & 7)) & 1 != 0;
    for (proto.code, 0..) |ins, pc| {
        if (bytecode.loopHeaderOf(ins, pc) == p) return true;
    }
    return false;
}

/// Doc 15/38: whether a continuation recorded from `start_pc` can close at
/// an enclosing loop's back-edge (one whose target is at or before
/// `inner_anchor`) within a bounded forward scan. Shared by the loop-done
/// continuation arm (`trace_link.maybeArmContinuation`) and rule 8.
///
/// The scan covers 128 bytecodes, or, when `start_pc` lies inside the
/// loop headed at `inner_anchor`, up to that loop's own closer, whichever
/// reaches further. A mid-body exit's continuation runs to the end of
/// its own loop however long the body is (LuaJIT records a side trace
/// until it meets a trace start, with no distance bound), and the old flat
/// 128 refused every exit more than 128 bytecodes before the back-edge
/// (doc 89 Phase 4b: exit_pressure's first 50 of 64 branch exits). The
/// extent lookup is O(1), and the scan stays bounded by the loop's length.
pub fn continuationReachesEnclosingBackEdge(proto: *const Proto, start_pc: u32, inner_anchor: u32) bool {
    return reachesBackEdge(proto, start_pc, inner_anchor, bytecode.loopExtentFor(proto, inner_anchor));
}

/// Doc 89 §6.19 E1: `continuationReachesEnclosingBackEdge` from `start_pc`
/// for the place `code`'s anchor has in its root proto. A framed anchor's
/// place (`rootPc`) heads no loop, so the scan runs to the end of the
/// innermost loop that holds it instead.
pub fn reachesEnclosing(code: *const TraceCode, start_pc: u32) bool {
    return reachesEnclosingWith(code, start_pc, .{});
}

fn reachesEnclosingWith(code: *const TraceCode, start_pc: u32, ctx: Ctx) bool {
    const proto = code.anchor.proto;
    if (code.entry_frames.isEmpty()) return continuationReachesEnclosingBackEdge(proto, start_pc, code.anchor.pc);
    const place = code.rootPc();
    return reachesBackEdge(proto, start_pc, place, if (ctx.place_loop) |l| l else innermostLoopAt(proto, place));
}

/// The innermost loop of `proto` whose extent holds `pc`, or null. O(code).
fn innermostLoopAt(proto: *const Proto, pc: u32) ?bytecode.LoopExtent {
    var best: ?bytecode.LoopExtent = null;
    for (proto.code, 0..) |ins, i| {
        const header = bytecode.loopHeaderOf(ins, i) orelse continue;
        const ext = bytecode.loopExtentFor(proto, header) orelse continue;
        if (pc < ext.start or pc > ext.end) continue;
        if (best == null or ext.end - ext.start < best.?.end - best.?.start) best = ext;
    }
    return best;
}

/// The scan both of the above run: `extent` is the loop whose closer the
/// scan may go on to, past its 128 bytecodes.
fn reachesBackEdge(proto: *const Proto, start_pc: u32, inner_anchor: u32, extent: ?bytecode.LoopExtent) bool {
    var scan_limit: usize = @min(proto.code.len, @as(usize, @intCast(start_pc)) + 128);
    if (extent) |ext| {
        if (start_pc >= ext.start and start_pc <= ext.end)
            scan_limit = @max(scan_limit, @as(usize, ext.end) + 1);
    }
    var pc: usize = @intCast(start_pc);
    while (pc < scan_limit) : (pc += 1) {
        const ins = proto.code[pc];
        switch (ins.op) {
            .for_loop, .tfor_loop => {
                const target = @as(i64, @intCast(pc)) + 1 + ins.aux;
                if (target >= 0 and target <= @as(i64, @intCast(inner_anchor))) return true;
            },
            // An enclosing `while`/`repeat` loop's physical bottom is its
            // backward closer, which is what this forward scan meets — the
            // `loop` marker itself sits at the top, behind the scan. A `while`
            // closes with a `jmp` back to its condition; a `repeat` with a
            // condition branch back to its marker (doc 58 review r3 finding 4 —
            // a loop inside a `repeat` could never arm a continuation before),
            // as do the earlier links of a chained `repeat` test (doc 66).
            // The scan starts past the inner anchor, so a target at or before
            // it is necessarily backward and enclosing (rule Z-6: while-in-
            // while nests arm continuations like for-in-for ones).
            .jmp => {
                const target = @as(i64, @intCast(pc)) + 1 + ins.aux;
                if (target >= 0 and target <= @as(i64, @intCast(inner_anchor))) return true;
            },
            .ret, .ret_close, .halt => return false,
            else => if (bytecode.loopTestTargetOf(ins, pc)) |target| {
                if (target >= 0 and target <= @as(i64, @intCast(inner_anchor))) return true;
            },
        }
    }
    return false;
}

/// Doc 87 Phase 1: whether a glue recording started at `start_pc` (past a
/// numeric `for` loop that has no enclosing back-edge) can reach a `ret`
/// within the same bounded 128-instruction forward scan.
pub fn continuationReachesReturn(proto: *const Proto, start_pc: u32) bool {
    const scan_limit: usize = @min(proto.code.len, @as(usize, @intCast(start_pc)) + 128);
    var pc: usize = @intCast(start_pc);
    while (pc < scan_limit) : (pc += 1) {
        switch (proto.code[pc].op) {
            .ret => return true,
            .ret_close, .halt => return false,
            else => {},
        }
    }
    return false;
}

/// Doc 87 Phase 1: whether `caller_proto`'s bytecode starting at
/// `caller_resume_pc` can reach a v1 glue target (`for_prep`, `for_loop`,
/// `jfor_loop`, `call`, or an enclosing loop back-edge) before an unconditional
/// `ret`/`ret_close`/`halt`. Prevents arming doomed 2-return glue recordings
/// (e.g. a thin wrapper or a `ret_close` frame) that would only abort at the
/// caller's return and starve the caller's own `.cont` continuation.
const CallerScanResult = enum { target, ret_out, dead };

fn scanCallerForGlueTarget(caller_proto: *const Proto, caller_resume_pc: u32) CallerScanResult {
    const start: usize = @intCast(caller_resume_pc);
    const scan_limit: usize = @min(caller_proto.code.len, start + 128);
    var pc: usize = start;
    var furthest_skip: usize = 0;
    while (pc < scan_limit) : (pc += 1) {
        const ins = caller_proto.code[pc];
        switch (ins.op) {
            .for_prep, .for_loop, .jfor_loop, .loop, .jloop, .tfor_prep, .tfor_loop, .call => return .target,
            .jmp => {
                const target = @as(i64, @intCast(pc)) + 1 + ins.aux;
                if (target < @as(i64, @intCast(pc)) and target <= @as(i64, @intCast(start))) return .target;
                if (target > @as(i64, @intCast(pc))) {
                    const t: usize = @intCast(target);
                    if (t > furthest_skip) furthest_skip = t;
                }
            },
            .ret => {
                if (pc >= furthest_skip) return .ret_out;
            },
            .ret_close, .halt => {
                if (pc >= furthest_skip) return .dead;
            },
            else => {
                if (bytecode.condBranchOf(ins, pc)) |cb| {
                    if (cb.target < @as(i64, @intCast(pc)) and cb.target <= @as(i64, @intCast(start))) return .target;
                    if (cb.target > @as(i64, @intCast(pc))) {
                        const t: usize = @intCast(cb.target);
                        if (t > furthest_skip) furthest_skip = t;
                    }
                }
            },
        }
    }
    return .dead;
}

pub fn callerReachesGlueTarget(caller_proto: *const Proto, caller_resume_pc: u32) bool {
    return scanCallerForGlueTarget(caller_proto, caller_resume_pc) == .target;
}

/// Doc 87 Phase 5b: whether the poppable ancestor chain `pops` can reach a
/// glue target (loop or call) within `pops.len` returns. Allows thin wrappers
/// (e.g. `tick` / `AtAv`) whose post-call code immediately executes `ret` to
/// continue scanning in the next poppable ancestor.
pub fn ancestorChainReachesGlueTarget(pops: []const trace_code.GluePop) bool {
    for (pops, 0..) |pop, i| {
        switch (scanCallerForGlueTarget(pop.parent_proto, pop.parent_resume_pc)) {
            .target => return true,
            .ret_out => {
                if (i + 1 >= pops.len) return false;
            },
            .dead => return false,
        }
    }
    return false;
}

/// Doc 89 §6.1: why a trace or one of its exits cannot take the committed
/// contract. Reported by `--jit-stats` ("committed:") and pinned by tests.
pub const CommitRefusal = enum(u8) {
    /// The trace shape (`commitShapeRefusal`), in the order it is checked.
    /// Malformed Shape A link.
    glue,
    /// A function-head trace not closed by a `.terminal` (§6.16 R1; none
    /// is recorded, so this fails closed).
    head,
    /// A continuation trace not closed by a `.terminal` (likewise).
    cont,
    /// Loop-anchored but closed by none of `.loop`, `.link` and
    /// `.terminal`. A `.link` tail commits since §6.15 item 8 and a
    /// `.terminal` tail (a stitched loop root) since §6.16 item 5, so no
    /// recording reports this today; it fails closed.
    not_loop_closed,
    /// A body exit with no snapshot of its own: inside an inlined frame, a
    /// snapshot budget or OOM drop, or a bytecode with no eligible boundary.
    no_snapshot,
    /// An effect of the exit's own bytecode ran before it (until Phase 5).
    own_effect,
    /// An earlier bytecode's deferred effect restore cannot apply.
    store_kind,
    store_unordered,
    store_operand,
    /// The exit has a missing, stale or malformed multret top.
    multret_consumer,
    /// §6.16 R3: a one-shot trace with an exit after an effect that replay
    /// from the entry would repeat (`oneShotVerdict`). Recorded today only
    /// by a head that steps a gmatch iterator and has a store ahead of
    /// the cursor store in the IR (the sunk `sgm_setpos` is an exit site,
    /// flushed at the tail in recorded order: behind every inline store
    /// and every store sunk before the step); until one-shot own-record
    /// exits are served (R6).
    one_shot_record,
};

/// Doc 89 §6.1: the trace-level half of `commitEligible`.
pub fn commitShapeOk(code: *const TraceCode) bool {
    return commitShapeRefusal(code) == null;
}

/// Doc 89 §6.1: why the trace's shape keeps it off the committed contract,
/// or null when the shape commits. Split by shape so the census (`--jit-stats`
/// "committed:") shows which phase each refused trace waits for.
pub fn commitShapeRefusal(code: *const TraceCode) ?CommitRefusal {
    return shapeRefusal(code.anchor.pc, code.instrs, code.isGlue());
}

/// `commitShapeRefusal` over the parts it reads, for finalize, which asks
/// before the candidate's `TraceCode` exists (commit is mandatory for a
/// recording with inline effects, doc 89 §6.17 P2).
pub fn shapeRefusal(anchor_pc: u32, instrs: []const trace_ir.IrInstr, is_glue: bool) ?CommitRefusal {
    const n = instrs.len;
    if (is_glue) {
        if (n == 0 or trace_code.anchorKind(anchor_pc) != .loop) return .glue;
        const last = instrs[n - 1];
        if (last.op != .link or (last.a != @intFromEnum(trace_ir.LinkKind.glue_call) and last.a != @intFromEnum(trace_ir.LinkKind.glue_pop))) return .glue;
    }
    // Doc 89 §6.16 R1: a one-shot trace (doc 44: head or continuation
    // anchor, closed by a `.terminal`) commits with every exit merged to
    // its entry (`mergeEntryExits`). The terminal is not an exit.
    if (trace_code.isOneShotAnchor(anchor_pc)) {
        if (n != 0 and instrs[n - 1].op == .terminal) return null;
        return if (trace_code.isHeadAnchorPc(anchor_pc)) .head else .cont;
    }
    // Doc 89 Phase 8 (§6.15 item 8): a `.link` continuation commits; its
    // exits that resume at its own anchor or at an enclosing loop's header
    // are served from their own records (items 1–7), and its loop-dones
    // attach on the exit side like any other committed exit.
    // §6.16 item 5: a loop root that ends at a `.terminal` (trace
    // stitching: it runs once per entry, up to a host call) commits as the
    // one-shot family does, every exit merged (`mergeEntryExits`).
    if (n == 0) return .not_loop_closed;
    switch (instrs[n - 1].op) {
        .loop, .link, .terminal => {},
        else => return .not_loop_closed,
    }
    return null;
}

/// Doc 89 §6.1: whether exit site `gi` can restore the guest state at its
/// resume pc exactly — the STATE rules of attachability (a snapshot, no own
/// effect before it, every earlier deferred store applicable), not the
/// side-trace policy ones. Null when it can (or `gi` is no exit site); the
/// refusal otherwise. `snap == 0` with no ordinal is an entry-state exit
/// (prologue or preheader), which restores trivially. Assumes
/// `commitShapeOk`.
pub fn commitEligible(code: *const TraceCode, gi: usize) ?CommitRefusal {
    return commitEligibleWith(code, gi, .{});
}

fn commitEligibleWith(code: *const TraceCode, gi: usize, ctx: Ctx) ?CommitRefusal {
    const ins = code.instrs[gi];
    if (!trace_ir.isExitSiteOp(ins.op)) return null;
    // Before `mergeEntryExits`: a body exit with no record is one the
    // recorder or the optimizer could not give one (the trace is then not
    // committed). After it, on a committed trace, the same shape is a merged
    // entry exit, which restores trivially.
    if (ins.snap == 0) return if (ins.ord == 0 or code.deopt_mode == .committed) null else .no_snapshot;
    if (ins.snap > code.exit_snapshots.len) return .no_snapshot;
    if (ownEffect(code, gi, ins.snap, ctx)) return .own_effect;
    if (storeVerdict(code, gi, ins.snap, ctx)) |v| return switch (v) {
        .store_kind => .store_kind,
        .store_unordered => .store_unordered,
        .store_operand => .store_operand,
        else => unreachable, // storeRule returns only the three store verdicts
    };
    const rec = code.exit_snapshots[ins.snap - 1];
    const proto = rec.leaf(code).proto;
    if (!rec.validTop(proto.code[rec.resume_pc])) return .multret_consumer;
    return null;
}

/// Doc 89 §6.1: the first refusal over the whole trace, or null when every
/// exit site of it commits (finalize then gives it `DeoptMode.committed`).
/// O(n + exits × deferred effects that precede them), like `fillFacts`. An OOM refuses
/// (`no_snapshot`): conversion is an optimization, never required.
pub fn commitVerdict(gpa: std.mem.Allocator, code: *const TraceCode) ?CommitRefusal {
    if (commitShapeRefusal(code)) |why| return why;
    if (code.endsInTerminal()) return oneShotVerdict(code);
    const effects = Effects.build(gpa, code.instrs) catch return .no_snapshot;
    defer effects.deinit(gpa);
    const ctx: Ctx = .{ .effects = &effects };
    for (0..code.instrs.len) |i| {
        if (commitEligibleWith(code, i, ctx)) |r| return r;
    }
    return null;
}

/// Doc 89 §6.16 R2/R3: a one-shot trace commits with every exit replaying
/// its entry, so the per-exit record rules (`commitEligibleWith`) do not
/// apply: no exit restores a record. What must hold instead is that the
/// replay is exact, which it is when nothing that ran before an exit is
/// repeated wrongly by tier 0. The registers are written only at the
/// terminal. Two rules, both fail closed:
///   * an exit site after an `.effect`-class op other than `astore_append`
///     is refused (the replay overwrites an append in bounds, and
///     `exitIsPreEffect` keeps its exits off the handoff);
///   * an exit site that is itself a state effect (`sgm_setpos`: the sunk
///     cursor store can fail on a bad layout) is refused after any store.
///     A flush store before a GUARD is fine, because the recorder emits it
///     inline only when it is a pure write the replay repeats with the same
///     value, and sinks every other store below the last guard. The sunk
///     block is where that argument stops: a read-modify-write may sit
///     there, and an exit after it would replay it. (The recorder also
///     keeps that exit from firing: nothing on trace can change a state's
///     cursor cell between `sgmatch` and the flush, `recBSGmatchIter`.
///     This rule does not rest on it.)
/// O(n).
fn oneShotVerdict(code: *const TraceCode) ?CommitRefusal {
    var effect = false;
    var store = false;
    for (code.instrs) |ins| {
        if (trace_ir.isExitSiteOp(ins.op)) {
            if (effect) return .one_shot_record;
            if (store and trace_ir.isStateEffectOp(ins.op)) return .one_shot_record;
        }
        effect = effect or (resumeClass(ins.op) == .effect and ins.op != .astore_append);
        store = store or trace_ir.isStateEffectOp(ins.op);
    }
    return null;
}

/// Doc 89 §6.7: how many bytecodes of the current iteration a committed
/// exit's restore commits — the ones before its own (its ordinal is one-
/// based from the iteration's first bytecode), plus its own when the record
/// resumes past it. 0 for an entry-state exit. With `completed`, this is the
/// exit's progress: zero of both strikes like any zero-progress exit. A
/// peeled trace's body exit counts from the second iteration's first
/// bytecode (§6.14: iteration 1 is a completed iteration of its own).
pub fn exitWork(code: *const TraceCode, gi: usize) u32 {
    const ins = code.instrs[gi];
    if (ins.snap == 0 or ins.ord == 0) return 0;
    const post = code.exit_snapshots[ins.snap - 1].post;
    const first: u16 = if (code.isPeelBodyExit(gi)) code.peelOrd() + 1 else 1;
    return @as(u32, ins.ord -| first) + @intFromBool(post);
}

/// Doc 89 §6.7 / §6.14: whether committed exit `gi` (one that restores its
/// record, `exitRestoresRecord`) committed bytecodes of the failing
/// iteration (`exitWork > 0`), the receipt's progress bit. Every such exit
/// of an unpeeled trace did by construction, so it answers without the
/// work count; only a peeled trace's body exit at the steady iteration's
/// first bytecode can restore with none. O(1) without a load of the
/// exit's record on every committed exit of an unpeeled trace.
///
/// Phase 7: a budget exit (`TraceCode.isBudgetExit`) is not progress,
/// though its restore commits the bytecodes before the first allocation.
/// Under `gc_stress`, or near a threshold only tier-0's collection
/// clears, every entry ends there; counted as progress, each firing would
/// clear the anchor's penalty and the trace would turnstile instead of
/// gating, as doc 24 D3 has budget failures do. A committed trace is
/// ordinary, and an ordinary trace has a `guard_gc` exactly when it
/// allocates (finalize), so `alloc_bound` screens the rest without loading
/// the exit's instruction.
pub inline fn committedExitWorked(code: *const TraceCode, gi: usize) bool {
    if (code.alloc_bound != 0 and code.isBudgetExit(gi)) return false;
    if (!code.peeled) {
        if (std.debug.runtime_safety) std.debug.assert(exitWork(code, gi) > 0);
        return true;
    }
    return exitWork(code, gi) > 0;
}

/// Doc 89 §6.6 / §6.14: whether exit `gi` of a committed trace restores its
/// own record rather than replaying the iteration from the anchor: it names
/// a record, and that record does work past the iteration start or belongs
/// to a peeled trace's body. A body exit on a peeled trace's second trip
/// cannot replay, since the homes do not hold that trip's start state
/// there (iteration 1 is never written back before the first back-edge).
/// The one classifier for every tier and consumer (`exitReplaysEntry`).
///
/// Doc 89 §6.17 P2: an `inline_effects` trace has no iteration to replay
/// once an effect ran, and its boundary record at the iteration's first
/// bytecode can follow one (a host call, a `tnew` then `tset`), so the work
/// count does not classify its exits: every exit that names a record
/// restores it. The exits of it that replay are the ones with no record:
/// the prologue's entry loads, and a one-shot's merged pre-effect branch
/// guards (`mergeInlineEntryExits`). (Doc 89 §6.17 P3: its `guard_gc` is
/// lazy and names its bytecode's record, as every exit site does.)
pub fn exitRestoresRecord(code: *const TraceCode, gi: usize) bool {
    const ins = code.instrs[gi];
    if (ins.snap == 0) return false;
    if (code.inline_effects) return true;
    if (ins.ord == 0) return false;
    return exitWork(code, gi) > 0 or code.isPeelBodyExit(gi);
}

/// A branch guard of a one-shot `inline_effects` trace with no state effect
/// and no string allocation before it: `regs[]` is untouched there (a
/// one-shot writes its registers at the terminal).
fn isPreEffectBranch(code: *const TraceCode, ei: usize) bool {
    if (!code.inline_effects or !trace_code.isOneShotAnchor(code.anchor.pc)) return false;
    if (ei >= code.instrs.len) return false;
    const op = code.instrs[ei].op;
    if (op != .guard_true and op != .guard_false) return false;
    for (code.instrs[0..ei]) |prior| {
        if (trace_ir.isStateEffectOp(prior.op) or trace_ir.isStrAllocOp(prior.op)) return false;
    }
    return true;
}

/// Doc 89 §6.17 P2: is `ei` an exit of a one-shot `inline_effects` trace
/// that finalize merged to the entry (`mergeInlineEntryExits`)? It has no
/// record and an ordinal (an op ahead of the first boundary has neither),
/// and is a branch guard no effect precedes. Both tiers report it `.normal` at the
/// entry pc; natively it stages `slots[ei]`, which a `.sibling_handoff`
/// may arm, exactly like an ordinary one-shot branch guard. O(ei).
pub fn isMergedInlineExit(code: *const TraceCode, ei: usize) bool {
    if (ei >= code.instrs.len) return false;
    const ins = code.instrs[ei];
    return ins.snap == 0 and ins.ord != 0 and isPreEffectBranch(code, ei);
}

/// Doc 89 §6.17 P2: the merge of a one-shot `inline_effects` trace, at
/// finalize. Exactly the pre-effect branch guards whose record resumes at
/// the entry pc lose their record's name: replaying from the entry is
/// exact for them, and it is what doc 44's sibling handoff is built on.
/// Every other exit keeps its record (R2's merge-all would replay an inline
/// effect). A loop merges nothing: `mergeEntryExits`' rule is by ordinal,
/// and an inline effect loop's exits after an effect would replay it (the
/// measured merge lift, §6.17, is what would change that).
/// Returns the number merged. O(n) per guard; the prefix scan stops at the
/// first effect, after which no guard merges.
pub fn mergeInlineEntryExits(code: *TraceCode) u32 {
    std.debug.assert(code.inline_effects and code.deopt_mode == .committed);
    if (!trace_code.isOneShotAnchor(code.anchor.pc)) return 0;
    const entry_pc = trace_code.entryPc(code.anchor.pc);
    var merged: u32 = 0;
    for (code.instrs) |*ins| {
        if (trace_ir.isStateEffectOp(ins.op) or trace_ir.isStrAllocOp(ins.op)) break;
        if (ins.op != .guard_true and ins.op != .guard_false) continue;
        // `isMergedInlineExit` knows a merged exit by its ordinal.
        if (ins.ord == 0) continue;
        if (ins.snap == 0 or ins.snap > code.exit_snapshots.len) continue;
        if (code.exit_snapshots[ins.snap - 1].resume_pc != entry_pc) continue;
        ins.snap = 0;
        merged += 1;
    }
    return merged;
}

/// Doc 89 §6.6: where the iteration passes its first SNAPSHOT POINT, past
/// which no exit resumes at the iteration start.
const SnapshotPoint = struct {
    /// LuaJIT's discipline (`lj_record.c`: `needsnap` after a store or an
    /// effectful call, `lj_snap_add` at the loop start, a comparison's
    /// retargeted snapshot): the first ordinal with an instruction that has
    /// a guest effect (`resumeClass` `.flush_store` or `.effect`; a sunk
    /// store keeps its bytecode's ordinal wherever finalize placed it) or an
    /// exit whose record resumes past its bytecode (`post`: a condition
    /// test's not-taken successor, a numeric `for`'s loop exit or body
    /// re-entry). Structural rows (φ, markers, terminals) are trace shape,
    /// not guest effects. By ordinal, since a sunk store sits below the
    /// guards that precede it in bytecode order.
    ord: u16 = std.math.maxInt(u16),
    /// The first instruction that produces a carried slot's next value (a
    /// slot φ's update). An exit past it that resumed at the iteration start
    /// would need the slot's old value, so the update could not land in the
    /// slot's home (§6.5): LuaJIT pays that copy (its loop snapshot names the
    /// PHI's left ref); mahina keeps the exit on its own record instead,
    /// which resumes at `P` just as exactly and needs no old value. By
    /// instruction index, since an exit of the producer's own bytecode that
    /// precedes it needs the old value only until then.
    producer: usize = std.math.maxInt(usize),
};

/// The iteration's first snapshot point (`SnapshotPoint`). O(n).
fn firstSnapshotPoint(code: *const TraceCode) SnapshotPoint {
    var sp: SnapshotPoint = .{};
    for (code.instrs) |ins| {
        if (ins.op == .phi and ins.aux != trace_ir.PHI_INTERNAL) {
            if (ins.b >= 0) sp.producer = @min(sp.producer, @as(usize, @intCast(ins.b)));
            continue;
        }
        if (ins.ord == 0 or ins.ord >= sp.ord) continue;
        const point = switch (resumeClass(ins.op)) {
            .flush_store, .effect => true,
            .neutral, .structural => ins.snap != 0 and trace_ir.isExitSiteOp(ins.op) and
                ins.snap <= code.exit_snapshots.len and code.exit_snapshots[ins.snap - 1].post,
        };
        if (point) sp.ord = ins.ord;
    }
    return sp;
}

/// Doc 89 §6.6: point every exit of committed trace `code` that no snapshot
/// point precedes (`firstSnapshotPoint`) at the iteration start instead
/// of its own record (`snap = 0`, `work = 0`). This is LuaJIT's merged
/// snapshot: a guard recorded before the iteration's first effect exits to
/// the loop snapshot, and the interpreter re-executes the pure bytecodes
/// since. Re-executing them from the iteration-start state is exact, since
/// they read only that state and write only registers, so the exit
/// stays anchor-coherent. That keeps every anchor-entry consumer sound for it
/// (sibling trial, sibling handoff), and a trace whose bounds or append
/// guard fails on every entry hands off to the sibling that fits, as an
/// entry-replay trace does (doc 47's fill-then-reuse convergence).
///
/// The exit's own record must be a boundary record (`post` false): a
/// `post` exit has committed its own bytecode's control transfer. An exit
/// at the effect point's own ordinal still merges when the point comes
/// after it; commit refuses an effect of the exit's bytecode before it
/// (`own_effect`), except at an exit outside the rule (doc 89 §6.17 P3: a
/// raise-only op), which is then not merged. An exit must precede every
/// carried slot's producer, so a merged exit never keeps an update out of
/// its home. Runs on a trace `commitVerdict` accepted,
/// where every body exit site names a record, so `snap == 0` with an
/// ordinal now means exactly "merged". The ordinal records stay
/// (`exit_snap_by_ord`, doc 56's adapters read them). Returns the number
/// merged. O(n).
///
/// §6.16 R2: a one-shot trace (any anchor, closed by a `.terminal`: a
/// doc 44 head or continuation, or a stitched loop root, item 5) merges
/// every exit. Its registers are written only at the terminal, so the
/// entry state is intact at each exit, a `post` branch exit and an exit
/// past a writeback φ's producer included,
/// and replaying from the entry is what doc 44's sibling walk, head-sibling
/// want and handoff are built on (`oneShotVerdict` checks the effects).
pub fn mergeEntryExits(code: *TraceCode) u32 {
    std.debug.assert(code.deopt_mode == .committed and !code.inline_effects);
    if (code.endsInTerminal()) {
        var all: u32 = 0;
        for (code.instrs) |*ins| {
            if (!trace_ir.isExitSiteOp(ins.op) or ins.snap == 0) continue;
            ins.snap = 0;
            all += 1;
        }
        return all;
    }
    const sp = firstSnapshotPoint(code);
    var merged: u32 = 0;
    // Whether an effect at the point's ordinal came before this
    // instruction. No effect has a lower ordinal, so only an exit at that
    // ordinal can follow an effect of its own bytecode.
    var point_effect_before = false;
    for (code.instrs, 0..) |*ins, i| {
        defer point_effect_before = point_effect_before or (ins.ord == sp.ord and isGuestEffect(ins.op));
        if (!trace_ir.isExitSiteOp(ins.op) or ins.snap == 0 or ins.ord == 0) continue;
        if (ins.ord > sp.ord or i >= sp.producer) continue;
        if (ins.ord == sp.ord and point_effect_before) continue;
        // §6.14: a peeled body exit always restores its record.
        if (code.isPeelBodyExit(i)) continue;
        if (code.exit_snapshots[ins.snap - 1].post) continue;
        ins.snap = 0;
        merged += 1;
    }
    return merged;
}

/// Fill every exit's verdict and resume pc into `facts` (one entry per
/// instruction), once, at commit, for `TraceCode.buildExitFacts`. Cost:
/// O(n + proto code + g·(log s + d)) for n instructions, g side-exit guards,
/// s stores and effects and d of them walked per exit (`OrdIndex`), against
/// O(n·g) for the scanning oracle.
///
/// FAIL-SOFT, like `buildBridgeCandMemo`: false on OOM, and the caller then
/// leaves the whole table unbuilt (every reader falls back to the oracle),
/// never a partial one. A trace with no exit snapshots has no attachable
/// exit and allocates nothing.
pub fn fillFacts(gpa: std.mem.Allocator, code: *const TraceCode, facts: []trace_code.ExitFacts) bool {
    std.debug.assert(facts.len == code.instrs.len);
    // An `inline_effects` trace attaches nothing (`attachWith`'s first test).
    if (code.exit_snapshots.len == 0 or code.inline_effects or code.isGlue()) return true;
    const effects = Effects.build(gpa, code.instrs) catch return false;
    defer effects.deinit(gpa);
    const proto = code.anchor.proto;
    const headers = headerBits(gpa, proto) catch return false;
    defer gpa.free(headers);
    var leaves: LeafHeaders = .{ .gpa = gpa };
    defer leaves.deinit();
    const ctx: Ctx = .{
        .effects = &effects,
        .headers = headers,
        .leaves = &leaves,
        .place_loop = if (code.entry_frames.isEmpty()) null else @as(?bytecode.LoopExtent, innermostLoopAt(proto, code.rootPc())),
    };
    for (facts, 0..) |*f, i| switch (attachWith(code, i, ctx)) {
        .pc => |p| {
            f.attachable = true;
            f.resume_pc = p;
            f.framed = exitFrames(code, i).len != 0;
        },
        .refused => {},
    };
    return true;
}

test {
    _ = @import("trace_exit_attach_test.zig");
}
