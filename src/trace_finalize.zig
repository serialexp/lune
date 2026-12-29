//! Freeze recorder scratch into an owned, unpublished code candidate.
//! No coordinator, registry, recorder, or native-code imports.
const std = @import("std");
const tropt = @import("tropt.zig");
const gc = @import("gc.zig");
const ir = @import("trace_ir.zig");
const types = @import("trace_types.zig");
const code_mod = @import("trace_code.zig");
const TraceCode = code_mod.TraceCode;
const Ref = ir.Ref;
const IrInstr = ir.IrInstr;
const PHI_INTERNAL = ir.PHI_INTERNAL;
const ExitProvenance = types.ExitProvenance;
const ExitProvEntry = types.ExitProvEntry;
const ProgramPoint = types.ProgramPoint;
const exitProvEntryLess = types.exitProvEntryLess;
const EntryGuard = code_mod.EntryGuard;
const EntryGuardType = code_mod.EntryGuardType;
const InputSeed = code_mod.InputSeed;
const trace_snapshot = @import("trace_snapshot.zig");
const trace_exit_attach = @import("trace_exit_attach.zig");
const jitdbg = @import("jitdbg.zig");
pub const RecordingCandidate = @import("trace_candidate.zig").RecordingCandidate;

pub const Options = struct {
    optimize: bool = true,
    /// Doc 89: `Config.committed_exits`. A trace every exit of which is
    /// commit-eligible gets `DeoptMode.committed`; any other keeps its
    /// mode, and its exits' own records are dropped.
    committed_exits: bool = true,
};

/// Words in the widest liveness row: `Proto.num_registers` is a `u16`.
pub const PHI_LIVE_WORDS = (std.math.maxInt(u16) + 64) / 64;

/// Doc 61 §5 (site 2, the dead-φ filter): the registers the loop-close φ set
/// must deliver, as the union of `Proto.reg_live` at every pc where tier-0
/// or a linked trace reads the φ-written register file. Null = keep every φ.
///
/// The φ set is consumed in three places:
///  - the close's resume pc: the anchor for a `.loop` close (the next
///    iteration, and every coarse deopt re-run from the loop header) or the
///    `.link` target;
///  - each numeric-`for` loop-done exit's resume pc. The linked loop-done
///    flush (`irinterp.flushNumericForLoopDone`, nativegen's
///    `emitLinkedLoopDoneSnapshot`) writes the φ set and resumes after the
///    loop. Its guards are exactly the depth-0 `.loop_done` `guard_true`s
///    sourced at a `for_loop` (unrolled mid-trip copies are
///    `.loop_test_copy`; a zero-trip skip is a `guard_false` whose failure
///    enters the loop, an ordinary coarse exit). Taken as live-in at the
///    guard's exit pc, the post-loop pc the flush resumes at. Live-in at the
///    `for_loop` would also keep the loop body's registers, which the flush
///    never hands to;
///  - a composite bridge (doc 17 A-vii-d.1) out of a branch guard whose
///    `CompositeWalk` crosses a `for_loop`. The bridge stands in for that
///    `for_loop`, so `compositeContinueProof` demands φs for the slots it
///    writes, `a` and `a+3`, whether or not they are live; without them the
///    proof fails closed and the edge is lost. Every slot the bridge's
///    successor reads besides those is live at the walk's landing pc, which
///    the exit snapshot covers (`bridgeMatchesExitSnapshot`). Where traces
///    will bind is unknown here, so the walk runs to its end.
///
/// A register dead at all of them is rewritten by tier-0 before any read,
/// so writing it back each iteration is a store nothing observes. Leaving
/// its slab copy stale is sound only where the collector masks the frame
/// (`maskable`); a captured register is live at every pc, so it is kept.
/// An allocating trace filters the same way: masking, not doc 24 D3's
/// full-write-set flush, keeps its roots tier-identical (doc 61 §9b). A
/// precise one filters the same way (until doc 89 §6.17 P3 it loaded every
/// slot at entry, and a slot read at entry is always kept).
/// Every φ stays when the trace is a one-shot head (its φ rows are the
/// terminal writeback set, doc 44).
/// `rec` is the recorder or a finalize fixture; `loopCloseDefeat` mirrors
/// finalize's filter through this and `phiWritebackKept`.
pub fn phiLiveRow(rec: anytype, buf: *[PHI_LIVE_WORDS]u64) ?[]const u64 {
    if (rec.terminal_close != null) return null;
    if (@hasField(@TypeOf(rec.*), "glue_meta")) {
        if (rec.glue_meta != null) return null;
    }
    const proto = rec.anchor.proto;
    if (!proto.maskable) return null;
    const live = &proto.reg_live;
    std.debug.assert(live.available());
    const resume_pc = rec.link_target orelse rec.anchor.pc;
    if (resume_pc >= proto.code.len) return null;
    const row = buf[0..live.words];
    @memcpy(row, live.row(resume_pc));
    for (rec.exit_prov.items, 0..) |maybe, idx| {
        const gp = switch (maybe orelse continue) {
            .guard => |g| g,
            .link_terminal => continue,
        };
        if (gp.inline_depth != 0 or gp.source_proto_id != proto.id) continue;
        if (gp.source_pc >= proto.code.len) return null;
        const guard = rec.instrs.items[idx];
        switch (gp.role) {
            .loop_done => {
                if (guard.op != .guard_true) continue;
                if (proto.code[gp.source_pc].op != .for_loop) continue;
                const exit_pc = ir.guardExitPc(guard) orelse return null;
                if (exit_pc >= proto.code.len) return null;
                for (row, live.row(exit_pc)) |*w, l| w.* |= l;
            },
            .branch_cond => {
                if (guard.op != .guard_true and guard.op != .guard_false) continue;
                var walk = code_mod.CompositeWalk.init(proto.code, gp.source_pc, gp.polarity) orelse continue;
                while (walk.current()) |pc| {
                    if (pc == rec.anchor.pc or !walk.step()) break;
                }
                const flp = walk.crossed_for_loop orelse continue;
                const a = proto.code[flp].a;
                for ([_]usize{ a, @as(usize, a) + 3 }) |slot| {
                    if (slot / 64 < row.len) row[slot / 64] |= @as(u64, 1) << @intCast(slot % 64);
                }
            },
            else => {},
        }
    }
    return row;
}

/// The anchor proto's own window in `rec` (`root_num_registers`), or the
/// entry window for a glue recording and a fixture, which have one count.
fn rootNumRegisters(rec: anytype) u16 {
    if (@hasField(@TypeOf(rec.*), "root_num_registers")) return rec.root_num_registers;
    return rec.anchor_num_registers;
}

/// Whether anchor-window slot `slot`, defined by the recording, gets a φ
/// writeback at the close. `live` is `phiLiveRow`'s answer. A slot the trace
/// read at entry is always kept.
/// Except above the root's own window (doc 89 §6.19 E10): a framed trace
/// reads its callees' windows at entry, and those frames are gone at its
/// `.link`.
pub fn phiWritebackKept(rec: anytype, slot: u16, live: ?[]const u64) bool {
    if (slot >= rootNumRegisters(rec)) return false;
    if (std.mem.indexOfScalar(u16, rec.entry_slots.items, slot) != null) return true;
    const row = live orelse return true;
    if (slot / 64 >= row.len) return true;
    return (row[slot / 64] >> @intCast(slot % 64)) & 1 != 0;
}

fn isCarriedPhiSlot(instrs: []const ir.IrInstr, slot: u16) bool {
    for (instrs) |ins| {
        if (ins.op != .phi or ins.aux < 0) continue;
        if (@as(u16, @intCast(ins.aux)) != slot) continue;
        const b = instrs[ins.b];
        if (b.op == .slot_load and b.aux == ins.aux) continue;
        return true;
    }
    return false;
}

/// Fail-closed finalization invariant for `.loop` traces: no `.callee_upvalue`,
/// `.upvalue_slot_alias`, or non-anchor `.upvalue_cell` seed may depend
/// (directly or transitively through another `.callee_upvalue` seed) on a
/// loop-carried `phi` slot. Zero heap allocation.
pub fn loopSeedsClean(instrs: []const ir.IrInstr, inputs: []const InputSeed) bool {
    for (inputs) |seed| {
        const dep_slot: ?u16 = switch (seed.kind) {
            .callee_upvalue, .upvalue_slot_alias => seed.callee_slot,
            .upvalue_cell => if (seed.callee_slot != code_mod.UPVALUE_CELL_ANCHOR) seed.callee_slot else null,
            else => null,
        };
        const dep = dep_slot orelse continue;
        if (isCarriedPhiSlot(instrs, dep)) return false;
    }
    return true;
}

inline fn seedIsWriter(seed: InputSeed) bool {
    return seed.kind != .upvalue_slot_alias and !(seed.kind == .upvalue_cell and seed.verify);
}

fn countWriterSeeds(seeds: []const InputSeed) usize {
    var count: usize = 0;
    for (seeds) |seed| {
        if (seedIsWriter(seed)) count += 1;
    }
    return count;
}

inline fn glueSlotValid(v: u16, orig: u16, unused: u16, nslot: usize) bool {
    return if (v < orig) v >= unused else v < nslot;
}

fn isUpvalueCellWriterSlot(seeds: []const InputSeed, idx: usize, orig_limit: u16, slot: u16, bits: *const [4]u64) bool {
    const w_idx = slot - orig_limit;
    if (w_idx < 256) return (bits[w_idx >> 6] & (@as(u64, 1) << @intCast(w_idx & 63))) != 0;
    var w: usize = 0;
    for (seeds[0..idx]) |prev| {
        if (!seedIsWriter(prev)) continue;
        if (w == w_idx) return prev.kind == .upvalue_cell;
        w += 1;
    }
    return false;
}

fn validateGlueInputs(rec: anytype, orig_limit: u16, unused: u16, slot_bound: usize) error{InvalidSnapshotMetadata}!usize {
    if (slot_bound > 65535) return error.InvalidSnapshotMetadata;
    var upval_cell_writers: [4]u64 = .{ 0, 0, 0, 0 };
    var next_slot: usize = orig_limit;
    for (rec.input_seeds.items, 0..) |seed, idx| {
        if (seed.kind == .upvalue_slot_alias) {
            if (seed.slot < unused or seed.slot >= orig_limit) return error.InvalidSnapshotMetadata;
        } else if (seed.kind == .upvalue_cell and seed.verify) {
            if (seed.slot < orig_limit or seed.slot >= next_slot) return error.InvalidSnapshotMetadata;
            if (!isUpvalueCellWriterSlot(rec.input_seeds.items, idx, orig_limit, seed.slot, &upval_cell_writers)) {
                return error.InvalidSnapshotMetadata;
            }
        } else {
            const w_idx = next_slot - orig_limit;
            if (seed.slot != next_slot or slot_bound + w_idx >= 65535) return error.InvalidSnapshotMetadata;
            if (seed.kind == .upvalue_cell and w_idx < 256) {
                upval_cell_writers[w_idx >> 6] |= @as(u64, 1) << @intCast(w_idx & 63);
            }
            next_slot += 1;
        }
        if ((seed.kind == .callee_upvalue or seed.kind == .upvalue_cell or seed.kind == .upvalue_slot_alias) and
            seed.callee_slot != code_mod.UPVALUE_CELL_ANCHOR)
        {
            if (!glueSlotValid(seed.callee_slot, orig_limit, unused, next_slot)) return error.InvalidSnapshotMetadata;
        }
        if (seed.kind == .hash_cell) {
            if (!glueSlotValid(seed.table_reg, orig_limit, unused, next_slot)) return error.InvalidSnapshotMetadata;
        }
    }
    for (rec.instrs.items) |ins| {
        if (ins.op == .slot_load or ins.op == .uref or (ins.op == .href and ins.aux >= 0)) {
            if (ins.aux < 0 or ins.aux > std.math.maxInt(u16)) return error.InvalidSnapshotMetadata;
            const raw: u16 = @intCast(ins.aux);
            if (!glueSlotValid(raw, orig_limit, unused, next_slot)) return error.InvalidSnapshotMetadata;
        } else if (ins.op == .guard_uvslot) {
            const ua = ir.UvslotAux.decode(ins.aux);
            if (!glueSlotValid(ua.slot, orig_limit, unused, next_slot)) return error.InvalidSnapshotMetadata;
        }
    }
    for (rec.entry_slots.items) |es| {
        if (!glueSlotValid(es, orig_limit, unused, next_slot)) return error.InvalidSnapshotMetadata;
    }
    return next_slot - orig_limit;
}

fn rebaseGlueInputs(rec: anytype, orig_limit: u16, unused: u16, actual_anchor_nreg: u16, slot_bound: usize) void {
    const seed_delta: i32 = @as(i32, @intCast(slot_bound)) - @as(i32, orig_limit);
    const Rebase = struct {
        inline fn slot(v: u16, orig: u16, un: u16, sdelta: i32) u16 {
            if (v < orig) {
                std.debug.assert(v >= un);
                return v - un;
            }
            return @intCast(@as(i32, v) + sdelta);
        }
    };
    for (rec.input_seeds.items) |*seed| {
        seed.slot = Rebase.slot(seed.slot, orig_limit, unused, seed_delta);
        if ((seed.kind == .callee_upvalue or seed.kind == .upvalue_cell or seed.kind == .upvalue_slot_alias) and
            seed.callee_slot != code_mod.UPVALUE_CELL_ANCHOR)
        {
            seed.callee_slot = Rebase.slot(seed.callee_slot, orig_limit, unused, seed_delta);
        }
        if (seed.kind == .hash_cell) {
            seed.table_reg = Rebase.slot(seed.table_reg, orig_limit, unused, seed_delta);
        }
    }
    for (rec.instrs.items) |*ins| {
        if (ins.op == .slot_load or ins.op == .uref or (ins.op == .href and ins.aux >= 0)) {
            const raw: u16 = @intCast(ins.aux);
            ins.aux = @intCast(Rebase.slot(raw, orig_limit, unused, seed_delta));
        } else if (ins.op == .uvload) {
            var ua = ir.UvloadAux.decode(ins.aux);
            ua.window = @intCast(actual_anchor_nreg);
            ins.aux = ua.encode();
        } else if (ins.op == .guard_uvslot) {
            var ua = ir.UvslotAux.decode(ins.aux);
            ua.slot = @intCast(Rebase.slot(ua.slot, orig_limit, unused, seed_delta));
            ins.aux = ua.encode();
        }
    }
    for (rec.entry_slots.items) |*es| {
        es.* = Rebase.slot(es.*, orig_limit, unused, seed_delta);
    }
}

/// `rec` is a mutable scratch pointer whose type is inferred at comptime.
/// Structural typing avoids importing the legacy Recorder/coordinator cycle.
/// No pointer into scratch survives. Appends sunk stores, phis and terminal:
/// call once per recording, then reset scratch on success OR failure (no retry).
/// Optimizer OOM falls back to duplication; region metadata and bridge memo
/// allocation failures are fail-soft. Program/constant lifetimes follow TraceCode.
pub fn finalize(gpa: std.mem.Allocator, rec: anytype, options: Options) !RecordingCandidate {
    if (rec.guard_gc_ref) |gr| {
        // Doc 24 D4 / doc 89 §6.17 P3: every recording creates the guard
        // lazily, at its first `.alloc` or (doc 63) before its first host
        // call. `aux == 0` is then legal only with a host site: the call can
        // allocate or collect, and the guard still enforces `!gc_stress` and
        // the due-GC check before it.
        std.debug.assert(rec.alloc_count > 0 or rec.host_sites.items.len > 0);
        rec.instrs.items[@intCast(gr)].aux = @intCast(rec.alloc_count);
    }
    // Doc 63 §5.6: `guard_host_epoch`'s `aux` holds the allocation count at its
    // site; the budget it checks is the worst case from there to the back-edge.
    if (rec.precise) {
        for (rec.instrs.items) |*ins| {
            if (ins.op != .guard_host_epoch) continue;
            std.debug.assert(@as(u32, @intCast(ins.aux)) <= rec.alloc_count);
            ins.aux = @intCast(rec.alloc_count - @as(u32, @intCast(ins.aux)));
        }
    }
    // Doc 45 D3: precise candidates keep a single guest-ordered stream — the
    // recorder refuses every deferral, so nothing may be waiting here.
    if (rec.precise) std.debug.assert(rec.pending_stores.items.len == 0);
    const no_sunk_stores = rec.pending_stores.items.len == 0;
    for (rec.pending_stores.items) |ps| {
        try rec.instrs.append(gpa, .{
            .op = ps.op,
            .a = ps.aref,
            .b = ps.value,
            .aux = ps.lane_ord,
            // Doc 56 §4.2: the deferring bytecode's ordinal, so "which sunk
            // stores precede this guard" is `store.ord < guard.ord` (`<=` at
            // an exit whose record resumes past its bytecode, doc 89 §6.17
            // P3).
            .ord = ps.ord,
        });
    }
    const glue_meta: ?code_mod.GlueMeta = if (@hasField(@TypeOf(rec.*), "glue_meta")) rec.glue_meta else null;
    const glue_unused_shift: u16 = if (@hasField(@TypeOf(rec.*), "glue_unused_shift")) rec.glue_unused_shift else 0;
    const flush_limit: usize = if (glue_meta) |gm| gm.flushLimit() else rootNumRegisters(rec);
    const orig_limit: u16 = rec.anchor_num_registers;
    if (glue_unused_shift > orig_limit) return error.InvalidSnapshotMetadata;
    const actual_anchor_nreg: u16 = if (glue_meta != null) orig_limit - glue_unused_shift else orig_limit;
    const slot_bound: usize = @max(@as(usize, actual_anchor_nreg), flush_limit);
    // Doc 87 Phase 1/5b: validate every glue's seeds and operands before any
    // rewrite so a refusal leaves `rec` untouched, then rebase when needed.
    const writer_count: usize = if (glue_meta != null)
        try validateGlueInputs(rec, orig_limit, glue_unused_shift, slot_bound)
    else
        countWriterSeeds(rec.input_seeds.items);
    if (glue_meta != null and (glue_unused_shift != 0 or slot_bound != orig_limit)) {
        rebaseGlueInputs(rec, orig_limit, glue_unused_shift, actual_anchor_nreg, slot_bound);
    }

    // Dead-at-every-resume slots get no φ (doc 61 §5, `phiLiveRow`).
    var live_buf: [PHI_LIVE_WORDS]u64 = undefined;
    const live = phiLiveRow(rec, &live_buf);
    var glue_caller_live: ?[]const u64 = null;
    if (glue_meta) |gm| {
        const cp = gm.ancestorProto();
        if (cp.maskable and cp.reg_live.available()) {
            const rpc: u32 = if (gm.push_count > 0) gm.pushes[0].call_pc + 1 else rec.link_target.?;
            if (rpc < cp.code.len) {
                const row = live_buf[0..cp.reg_live.words];
                @memcpy(row, cp.reg_live.row(rpc));
                glue_caller_live = row;
            }
        }
    }
    const phi_start: usize = if (glue_meta != null) glue_unused_shift else 0;
    const phi_end: usize = @min(rec.reg_map.len, phi_start + flush_limit);
    var map_slot: usize = phi_start;
    while (map_slot < phi_end) : (map_slot += 1) {
        const s = rec.reg_map[map_slot];
        if (s.state != .def) continue;
        const out_slot: u16 = @intCast(map_slot - phi_start);
        if (glue_meta) |gm| {
            const anc_nreg: u16 = gm.ancestorProto().num_registers;
            if (out_slot < anc_nreg) {
                const is_callee_slot = gm.push_count > 0 and out_slot == gm.pushes[0].callee_slot;
                if (!is_callee_slot and !phiWritebackKept(rec, out_slot, glue_caller_live)) continue;
            }
            // Pushed-callee slots (`anc_nreg .. flush_limit`) are ALL kept
            // so every pushed window initializes byte-identically to enterCallee.
        } else {
            if (!phiWritebackKept(rec, out_slot, live)) continue;
        }
        const steady_phi: Ref = if (rec.peel) |p| blk: {
            if (map_slot < p.slots.len) {
                if (p.slots[map_slot].phi_ref) |pr| break :blk pr;
            }
            break :blk 0;
        } else 0;
        try rec.instrs.append(gpa, .{
            .op = .phi,
            .a = steady_phi,
            .b = s.ref,
            .aux = @intCast(out_slot),
            .ty = rec.instrs.items[s.ref].ty,
        });
    }
    if (rec.terminal_close) |tc| {
        // Doc 44: the one-shot head-trace close — kind tag in `a`, the real
        // resume pc in `aux`, and in `b` the resolved dynamic window's end + 1
        // (0 = none; the consumers publish it as `reg_top`).
        try rec.instrs.append(gpa, .{ .op = .terminal, .a = @intFromEnum(tc.kind), .b = tc.top, .aux = @intCast(tc.resume_pc) });
    } else if (rec.link_target) |lt| {
        try rec.instrs.append(gpa, .{ .op = .link, .a = @intFromEnum(rec.link_kind), .aux = @intCast(lt) });
    } else {
        try rec.instrs.append(gpa, .{ .op = .loop });
    }

    const instrs = rec.instrs.items;
    const consts = rec.consts.items;
    const entry = rec.entry_slots.items;

    // Doc 44: head (terminal-closed) traces cache UNOPTIMIZED in P0, the
    // link-trace precedent — tropt's φ handling is loop-carried-shaped and
    // has not been audited for the one-shot writeback rows.
    // Doc 45 D3: PRECISE candidates take the dupe path too: their effects
    // are inline in guest order, which the optimizer's passes have not been
    // audited for (the dupe keeps instruction indices identity, so the
    // recorded `snap` values and captured refs are final as-is).
    //
    // Doc 56 §4.2: take ownership of the recording's sparse exit snapshots
    // BEFORE `tropt`, which roots the refs of the snapshots an exit still
    // uses, remaps them in place, and drops the rest.
    // Fail-soft metadata for an ordinary recording: a peel whose body
    // records are not exact on every trip (doc 89 §6.14, `records_ok`), an
    // overflowed ordinal space, or an OOM all leave the trace with none —
    // every exit then stays anchor-coherent only. Doc 89 §6.17: a precise
    // recording's records are how it exits, so for it each of these fails
    // the candidate (below, and the mandatory-record check).
    var exit_owned: ?trace_snapshot.Builder.Owned = null;
    var exit_by_ord: []ir.SnapIdx = &.{};
    errdefer if (exit_owned) |o| o.deinit(gpa);
    errdefer if (exit_by_ord.len != 0) gpa.free(exit_by_ord);
    if ((if (rec.peel) |p| p.records_ok else true) and !rec.exit_ord_overflow and rec.cur_ord != 0 and rec.snap_builder_init and rec.snap_builder.records.items.len != 0) {
        if (rec.precise) {
            const o = try rec.snap_builder.finalize(gpa);
            errdefer o.deinit(gpa);
            exit_by_ord = try gpa.dupe(ir.SnapIdx, rec.exit_snap_by_ord.items);
            exit_owned = o;
        } else if (rec.snap_builder.finalize(gpa)) |o| {
            if (gpa.dupe(ir.SnapIdx, rec.exit_snap_by_ord.items)) |m| {
                exit_owned = o;
                exit_by_ord = m;
            } else |_| o.deinit(gpa);
        } else |_| {}
    }
    // Strip the unused reserved prefix once per flat element. Even above
    // orig_limit these are real destinations, never synthetic inputs.
    if (glue_unused_shift != 0) if (exit_owned) |o| {
        for (o.snapshot_slots) |*ss| ss.slot = std.math.sub(u16, ss.slot, glue_unused_shift) catch return error.InvalidSnapshotMetadata;
        for (o.frames) |*f| f.base_off = std.math.sub(u32, f.base_off, glue_unused_shift) catch return error.InvalidSnapshotMetadata;
    };
    // A terminal trace merges every exit to entry. Inline records have no
    // consumer there, even via the ordinal map (attachment is anchor-only).
    if (rec.terminal_close != null) if (exit_owned) |o| {
        for (exit_by_ord) |*si| {
            if (si.* != 0 and o.snapshots[si.* - 1].frames_len != 0) si.* = 0;
        }
    };
    const exit_for_opt: tropt.ExitSnaps = if (exit_owned) |o|
        .{ .snapshots = o.snapshots, .slots = o.snapshot_slots, .frames = o.frames, .by_ord = exit_by_ord }
    else
        .{};

    const fields: tropt.Optimized = if (options.optimize and !rec.precise and rec.link_target == null and rec.peel == null and rec.terminal_close == null)
        tropt.optimize(gpa, instrs, consts, exit_for_opt) catch |e| switch (e) {
            error.OutOfMemory => try tropt.dupe(gpa, instrs, consts, entry),
        }
    else if (options.optimize and rec.precise)
        tropt.elideTableGuards(gpa, instrs, consts, entry, exit_for_opt) catch |e| switch (e) {
            error.OutOfMemory => try tropt.dupe(gpa, instrs, consts, entry),
        }
    else
        try tropt.dupe(gpa, instrs, consts, entry);
    errdefer {
        gpa.free(fields.instrs);
        gpa.free(fields.consts);
        gpa.free(fields.entry_slots);
    }
    defer fields.freeMap(gpa);

    if ((rec.link_target != null) != (rec.pending_link_provenance != null))
        @panic("commit: link_target / pending_link_provenance invariant violated");
    const link_term: ?ExitProvEntry = if (rec.pending_link_provenance) |lp|
        .{ .index = @intCast(fields.instrs.len - 1), .prov = lp }
    else
        null;
    var exit_prov_complete = true;
    var exit_prov_owned: []ExitProvEntry = &.{};
    if (buildExitProv(gpa, rec.exit_prov.items, fields.old_to_new, link_term)) |ok| {
        exit_prov_owned = ok;
    } else |_| {
        exit_prov_complete = false;
    }
    errdefer if (exit_prov_owned.len != 0) gpa.free(exit_prov_owned);

    var rec_path_complete = rec.rec_path_ok;
    const rec_path_owned: []ProgramPoint = if (rec.rec_path_ok and rec.rec_path.items.len != 0)
        (gpa.dupe(ProgramPoint, rec.rec_path.items) catch blk: {
            rec_path_complete = false;
            break :blk &.{};
        })
    else
        &.{};
    errdefer if (rec_path_owned.len != 0) gpa.free(rec_path_owned);

    // The ordinal → source map for the visualiser. Fail-soft and diagnostic:
    // an overflowed ordinal space would map late instructions to the wrong
    // bytecode, so it (like an OOM) commits no map at all.
    const src_by_ord_owned: []ProgramPoint = if (rec.src_by_ord_ok and !rec.exit_ord_overflow and rec.src_by_ord.items.len != 0)
        (gpa.dupe(ProgramPoint, rec.src_by_ord.items) catch &.{})
    else
        &.{};
    errdefer if (src_by_ord_owned.len != 0) gpa.free(src_by_ord_owned);

    assertWellFormed(fields.instrs, fields.consts.len, slot_bound, slot_bound + writer_count, rec.precise);

    var entry_guards: std.ArrayListUnmanaged(EntryGuard) = .empty;
    errdefer entry_guards.deinit(gpa);
    // One bit per `EntryGuardType` per window slot: the facts already
    // listed, so the dedupe below is one probe per guard, not a scan.
    const seen = try gpa.alloc(EntryGuardMask, actual_anchor_nreg);
    defer gpa.free(seen);
    @memset(seen, 0);
    for (fields.instrs, 0..) |ins, i| {
        const egt: ?EntryGuardType = switch (ins.op) {
            .guard_int => .int,
            .guard_float => .float,
            .guard_number => .number,
            .guard_table => .table,
            .guard_string => .string,
            .guard_bytes => .bytes,
            .guard_is_nil => .nil,
            .guard_is_false => .false_,
            .guard_is_true => .true_,
            .guard_bool => .boolean,
            else => null,
        };
        if (egt) |ty| {
            const ref: u32 = @intCast(ins.a);
            if (ref < i and fields.instrs[ref].op == .slot_load) {
                const slot: u16 = @intCast(fields.instrs[ref].aux);
                // A glue's seed slots are rebased above its real window
                // (`actual_anchor_nreg`), which can sit below the recorded
                // `anchor_num_registers`; only real window slots are entry
                // state (doc 89 §6.15).
                // One entry per fact: a second guard of the same type on
                // the slot (two consumers' guards on one load) adds no
                // check, and the glue wall would pay for it twice.
                if (slot < actual_anchor_nreg) {
                    const bit = entryGuardBit(ty);
                    if (seen[slot] & bit == 0) {
                        seen[slot] |= bit;
                        try entry_guards.append(gpa, .{ .slot = slot, .ty = ty });
                    }
                }
            }
        }
    }
    const guards_owned = try entry_guards.toOwnedSlice(gpa);
    errdefer gpa.free(guards_owned);

    const inputs_owned: []InputSeed = if (rec.input_seeds.items.len == 0)
        &.{}
    else
        try gpa.dupe(InputSeed, rec.input_seeds.items);
    errdefer if (inputs_owned.len != 0) gpa.free(inputs_owned);
    if (fields.instrs.len > 0 and fields.instrs[fields.instrs.len - 1].op == .loop and !loopSeedsClean(fields.instrs, inputs_owned)) {
        return error.InvalidSnapshotMetadata;
    }

    // Doc 48: commit the recorder's lane pins against the COMMITTED index
    // space. tropt compaction is an index-lifetime transition (codex
    // round-1 blocker): a recorder `guard_ref` must be
    // remapped through `old_to_new`, and a pin whose guard was eliminated is
    // dropped. The dupe path has a null map (identity). Eviction metadata is
    // fail-soft: an OOM leaves the trace pinless, which only suppresses
    // eviction — but a surviving pin must point at a `guard_lane`, asserted.
    var pins_owned: []code_mod.LanePin = &.{};
    if (rec.lane_pins.items.len != 0) {
        var pins: std.ArrayListUnmanaged(code_mod.LanePin) = .empty;
        // A successful toOwnedSlice empties the list, so this deinit is a
        // no-op there; on the append/toOwnedSlice OOM paths it frees the
        // partial buffer (codex round-2 blocker: a failed toOwnedSlice
        // leaves ownership with the list).
        defer pins.deinit(gpa);
        blk: {
            for (rec.lane_pins.items) |pin| {
                const committed: u32 = if (fields.old_to_new) |m|
                    (m[pin.guard_ref] orelse continue)
                else
                    pin.guard_ref;
                std.debug.assert(fields.instrs[committed].op == .guard_lane);
                pins.append(gpa, .{ .guard_ref = committed, .table_id = pin.table_id }) catch break :blk;
            }
            pins_owned = pins.toOwnedSlice(gpa) catch &.{};
        }
    }
    errdefer if (pins_owned.len != 0) gpa.free(pins_owned);

    // Doc 61 §7.1 item 3: every heap value in the FINAL pool, not just the
    // live `konst` users — serializers and non-`konst` readers (`guard_sid`,
    // `sgmatch`, `callee_global` keys) see the whole pool. Correctness
    // metadata: OOM fails the commit.
    var n_heap: usize = 0;
    for (fields.consts) |v| n_heap += @intFromBool(v.isHeap());
    const heap_consts_owned: []u32 = if (n_heap == 0) &.{} else try gpa.alloc(u32, n_heap);
    errdefer if (heap_consts_owned.len != 0) gpa.free(heap_consts_owned);
    {
        var k: usize = 0;
        for (fields.consts, 0..) |v, i| {
            if (!v.isHeap()) continue;
            heap_consts_owned[k] = @intCast(i);
            k += 1;
        }
    }

    var requires_unicode_pin = false;
    for (fields.instrs) |ins| {
        if (ins.op == .supper or ins.op == .slower) requires_unicode_pin = true;
    }

    // Doc 63 §5.1: host call sites exist only in a precise recording.
    var sites_owned: []ir.HostCallSite = &.{};
    errdefer if (sites_owned.len != 0) gpa.free(sites_owned);
    if (!rec.precise and rec.host_sites.items.len != 0) return error.InvalidSnapshotMetadata;
    if (rec.precise) {
        // Doc 45 D6 (P2): a precise page never closes `.link` (the recorder
        // refuses both link-close paths) and never peels (`maybeEnterPeel`
        // declines precise) — backstop the structural prohibitions here so a
        // future recording path can't silently violate them.
        std.debug.assert(rec.link_target == null);
        std.debug.assert(rec.peel == null);
        if (rec.host_sites.items.len != 0) sites_owned = try gpa.dupe(ir.HostCallSite, rec.host_sites.items);
    }

    // Doc 56 §4.2: tropt zeroed every ordinal whose exits it all removed
    // (their refs were not rooted, nor remapped), and doc 89 §6.6 every
    // committed exit whose record it could not root; compact the store down
    // to the records still named by an ordinal or an exit's `snap`, and
    // renumber both. Fail-soft: an OOM or an inconsistent map drops them all
    // (and with them every committed exit's record, so the trace keeps entry
    // replay). A precise recording skipped `tropt`, so every record it
    // committed is still named: there is nothing to compact, and its store
    // is never dropped.
    if (exit_owned) |o| if (!rec.precise) {
        if (compactExitSnapshots(gpa, o, exit_by_ord, fields.instrs)) |c| {
            if (c) |co| {
                o.deinit(gpa);
                exit_owned = if (co.snapshots.len != 0) co else null;
            }
        } else |_| {
            o.deinit(gpa);
            exit_owned = null;
        }
        if (exit_owned == null) {
            gpa.free(exit_by_ord);
            exit_by_ord = &.{};
        }
    };

    // Doc 56 §4.2: validate the exit snapshots against the COMMITTED stream
    // (after tropt's remap). Any defect drops them all — fail-soft, since an
    // ordinary exit without a snapshot merely stays anchor-coherent.
    if (exit_owned) |o| {
        if (!validateExits(fields.instrs, o, exit_by_ord, if (glue_meta != null) rec.anchor.proto.num_registers else rootNumRegisters(rec), rec.anchor.proto.code, if (glue_meta) |*gm| gm else null)) {
            if (rec.precise) return error.InvalidSnapshotMetadata;
            o.deinit(gpa);
            exit_owned = null;
            gpa.free(exit_by_ord);
            exit_by_ord = &.{};
        }
    }
    // Doc 89 §6.6: an ordinary trace without exit snapshots (none taken, or
    // dropped above) has no committed exit records either; `snap` must not
    // name a record that is not there.
    if (!rec.precise and exit_owned == null) {
        for (fields.instrs) |*ins| ins.snap = 0;
    }
    // Doc 89 §6.17: a precise trace's records are correctness metadata. Every
    // exit site of its body (an op with an ordinal; one ahead of the first
    // boundary fails pre-body with entry semantics) names a valid record — the side-exit guards, the fallible
    // helpers and the fallible effect ops alike: an OOM at a record-less
    // `tnew` or string helper would have nowhere to raise. And the host
    // runs keep their placement rule (doc 63 §5.2).
    if (rec.precise) {
        const snaps: []const trace_snapshot.Snapshot = if (exit_owned) |o| o.snapshots else &.{};
        for (fields.instrs) |ins| {
            if (ins.snap == 0 and ins.ord != 0 and ir.isExitSiteOp(ins.op)) return error.InvalidSnapshotMetadata;
        }
        if (!hostPlacementValid(fields.instrs, snaps, sites_owned)) return error.InvalidSnapshotMetadata;
        if (!gcGuardFirst(fields.instrs)) return error.InvalidSnapshotMetadata;
        // Doc 89 §6.17 P3: the own-effect rule every recording keeps. An
        // exit that resumes at its bytecode's boundary after an effect of
        // that bytecode would run the effect twice; a recording that holds
        // one aborts (no recorder site makes one: a hit is a recorder fix).
        if (trace_exit_attach.firstOwnEffectBreach(fields.instrs, snaps) != null) return error.InvalidSnapshotMetadata;
        // Doc 89 §6.17 P2: commit is mandatory for it, so a shape the
        // committed contract refuses fails the candidate here.
        if (trace_exit_attach.shapeRefusal(rec.anchor.pc, fields.instrs, glue_meta != null) != null) return error.InvalidSnapshotMetadata;
    }

    var code: TraceCode = .{
        .anchor = rec.anchor,
        .instrs = fields.instrs,
        .consts = fields.consts,
        .heap_consts = heap_consts_owned,
        .entry_slots = fields.entry_slots,
        .entry_guards = guards_owned,
        .inputs = inputs_owned,
        .upvalue_disjoint_check = code_mod.needsUpvalueDisjointCheck(inputs_owned),
        .exit_prov = exit_prov_owned,
        .exit_prov_complete = exit_prov_complete,
        .rec_path = rec_path_owned,
        .rec_path_complete = rec_path_complete,
        .src_by_ord = src_by_ord_owned,
        .alloc_bound = rec.alloc_count,
        .requires_unicode_pin = requires_unicode_pin,
        .unrolled_while = rec.unrolled_while,
        .peeled = rec.peel != null,
        .peel_marker = if (rec.peel != null) peelMarker(fields.instrs) else 0,
        .instunrolled = rec.unroll_used,
        .link_root = if (rec.link_target != null) rec.link_root else null,
        .for_alias = if (rec.entry_state == .for_alias) code_mod.ForAlias.ofAnchor(rec.anchor) else null,
        // Doc 89 §6.17 P2: a precise recording is a committed trace with
        // inline effects. Its records were checked above (mandatory), so
        // the mode is set here, not by `settleCommitted`.
        .deopt_mode = if (rec.precise) .committed else .entry_replay,
        .inline_effects = rec.precise,
        .no_sunk_stores = no_sunk_stores,
        .host_sites = sites_owned,
        // Snapshot ownership moves to the code (freed by its deinit, which
        // every candidate error path funnels through). No error return
        // exists past this literal, so the errdefers above cannot
        // double-free.
        .exit_snapshots = if (exit_owned) |o| o.snapshots else &.{},
        .exit_frames = if (exit_owned) |o| o.frames else &.{},
        .exit_snapshot_slots = if (exit_owned) |o| o.snapshot_slots else &.{},
        .exit_snap_by_ord = exit_by_ord,
        .glue = glue_meta,
        .entry_frames = if (@hasField(@TypeOf(rec.*), "entry_frames")) rec.entry_frames else .{},
        .lane_pins = pins_owned,
    };
    // Doc 89 §6.1: convert the whole trace or none of it. Before the memos
    // below, which must see the final snapshot store.
    if (comptime jitdbg.enabled) ownEffectCensus(rec, &code);
    if (!rec.precise) {
        if (std.debug.runtime_safety) assertGuardsFirst(&code);
        if (comptime jitdbg.enabled) commitRefusalCensus(rec, &code, options.committed_exits);
        settleCommitted(gpa, &code, options.committed_exits);
        if (code.glue) |*gm| if (code.deopt_mode == .committed) {
            for (code.exit_snapshots) |s| {
                gm.exit_pushes = @max(gm.exit_pushes, s.frames_len);
                if (s.top != 0) gm.scratch_end = @max(gm.scratch_end, @as(u16, @intCast(s.slabExtent(&code))));
            }
        };
    } else {
        // Doc 89 §6.17 P2: commit is mandatory for a recording with inline
        // effects, whatever `committed_exits` says: falling back to entry
        // replay would run its effects again. A shape that cannot commit
        // failed the candidate above (a recording abort), with
        // `validateSparse`, the mandatory-record check and (P3) the
        // own-effect rule.
        std.debug.assert(trace_exit_attach.commitShapeOk(&code));
        if (std.debug.runtime_safety) assertGcGuardFirst(&code);
        _ = trace_exit_attach.mergeInlineEntryExits(&code);
    }
    // First: every classifier below asks it per guard.
    code.buildFrameMemo(gpa);
    buildBridgeCandMemo(gpa, &code);
    // Doc 56 §4.3: each exit's static facts (attachability, resume pc,
    // loop-done and own-loop-test shape), once, from the final code.
    code.buildExitFacts(gpa);
    return RecordingCandidate.init(code, rec.side_src);
}

/// A set of `EntryGuardType`s, one bit each.
const EntryGuardMask = u16;

comptime {
    std.debug.assert(std.enums.values(EntryGuardType).len <= @bitSizeOf(EntryGuardMask));
}

fn entryGuardBit(ty: EntryGuardType) EntryGuardMask {
    return @as(EntryGuardMask, 1) << @intCast(@intFromEnum(ty));
}

/// Doc 89 §6.14: a peeled trace's `preheader` marker index (peeled traces
/// skip `tropt`, so the marker is the recorder's own and the only one).
fn peelMarker(instrs: []const IrInstr) u32 {
    for (instrs, 0..) |ins, i| if (ins.op == .preheader) return @intCast(i);
    unreachable; // `rec.peel` set ⇒ the marker was emitted
}

/// Doc 56 §4.2: an ordinary trace's exit snapshots, checked in the COMMITTED
/// index space (after `tropt`'s remap): structurally sound sparse vectors over
/// the anchor window, a well-formed ordinal table, every op's ordinal in
/// range, and every side-exit guard's snapshot refs defined before the guard
/// (a forward ref would write an undefined value at the exit).
pub fn exitSnapshotsValid(
    instrs: []const IrInstr,
    o: trace_snapshot.Builder.Owned,
    by_ord: []const ir.SnapIdx,
    register_count: u16,
    root_code: []const @import("bytecode.zig").Instr,
) bool {
    return validateExits(instrs, o, by_ord, register_count, root_code, null);
}

fn validateExits(
    instrs: []const IrInstr,
    o: trace_snapshot.Builder.Owned,
    by_ord: []const ir.SnapIdx,
    register_count: u16,
    root_code: []const @import("bytecode.zig").Instr,
    glue: ?*const code_mod.GlueMeta,
) bool {
    if (glue) |gm| {
        if (gm.pop_count == 0 or gm.pop_count > gm.pops.len or gm.push_count > gm.pushes.len or instrs.len == 0) return false;
        const last = instrs[instrs.len - 1];
        const kind: ir.LinkKind = if (gm.push_count == 0) .glue_pop else .glue_call;
        if (last.op != .link or last.a != @intFromEnum(kind)) return false;
        var shift: u32 = 0;
        for (gm.pops[0..gm.pop_count]) |pop| {
            if (pop.shift != pop.parent_proto.num_registers or pop.parent_resume_pc == 0 or pop.parent_resume_pc >= pop.parent_proto.code.len or
                @as(u32, pop.ret_dest) + pop.ret_count > pop.shift) return false;
            shift += pop.shift;
        }
        if (shift != gm.total_pop_shift or shift + register_count > 65535) return false;
    }
    if (!trace_snapshot.validateFramed(o.snapshots, o.snapshot_slots, o.frames, @intCast(root_code.len), glue)) return false;
    for (o.snapshots) |s| {
        const parent = if (s.pops == 0) null else glue.?.pops[s.pops - 1].parent_proto;
        if (glue != null and s.pops == 0 and s.frames_len != 0 and
            o.frames[s.frames_begin].base_off < @as(u32, glue.?.total_pop_shift) + register_count) return false;
        if (s.frames_len == 0 and s.register_count != (if (parent) |p| p.num_registers else register_count)) return false;
        const leaf = if (s.frames_len != 0) o.frames[s.frames_begin + s.frames_len - 1].proto.?.code else if (parent) |p| p.code else root_code;
        if (!s.validTop(leaf[s.resume_pc])) return false;
    }
    for (o.snapshot_slots) |ss| {
        if (ss.ref >= instrs.len) return false;
    }
    if (by_ord.len == 0 or by_ord[0] != 0) return false;
    for (by_ord) |si| {
        if (si > o.snapshots.len) return false;
    }
    for (instrs, 0..) |ins, i| {
        if (ins.ord >= by_ord.len) return false;
        // Doc 89 §6.6: a committed exit's own record, checked like the
        // boundary record below.
        if (ins.snap > o.snapshots.len) return false;
        if (!o.definedAt(ins.snap, i)) return false;
        if (!ir.isSideExitInstr(ins)) continue;
        const si = by_ord[ins.ord];
        if (si == 0) continue;
        if (!o.definedAt(si, i)) return false;
    }
    return true;
}

/// Doc 89 §6.1: give an ordinary trace `DeoptMode.committed` when the switch
/// is on and every exit site commits (`trace_exit_attach.commitVerdict`).
/// Otherwise its exits' own records (`IrInstr.snap`) are dropped and the
/// store compacted back to the ordinal records, so an ineligible trace is
/// what it was without the switch. The compaction is fail-soft: on OOM the
/// unnamed records stay (valid, merely unused).
/// Doc 89 Phase 5's inventory (`--jit-debug`): one line per exit site an
/// effect of its own bytecode precedes, with both ops, the bytecode,
/// whether the trace's shape would otherwise let it commit, whether it has
/// inline effects, and (§6.17 P3) whether the exit stands outside the rule
/// (`outsideOwnEffectRule`: a raise-only op or a `post` record).
fn ownEffectCensus(rec: anytype, code: *const TraceCode) void {
    const shape_ok = trace_exit_attach.commitShapeOk(code);
    for (code.instrs, 0..) |ins, gi| {
        if (!ir.isExitSiteOp(ins.op) or ins.ord == 0) continue;
        const e = trace_exit_attach.ownEffectOf(code, gi) orelse continue;
        const pp: ?types.ProgramPoint = if (ins.ord < code.src_by_ord.len) code.src_by_ord[ins.ord] else null;
        const proto = code.anchor.proto;
        const bc: []const u8 = if (pp) |p| (if (p.proto_id == proto.id and p.source_pc < proto.code.len) @tagName(proto.code[p.source_pc].op) else "inlined") else "?";
        const outside = trace_exit_attach.outsideOwnEffectRule(ins, code.exit_snapshots);
        rec.dbg("own-effect: anchor={d} exit=%{d} {s} after=%{d} {s} ord={d} bc={s} shape_ok={} inline={} outside={}", .{ code.anchor.pc, gi, @tagName(ins.op), e, @tagName(code.instrs[e].op), ins.ord, bc, shape_ok, code.inline_effects, outside });
    }
}

/// Doc 89 Phase 9's census (`--jit-debug`): why an ordinary recording will
/// not commit. A shape refusal prints its reason; a per-exit one names the
/// first exit that refuses, its op, its inline depth and its role, so the
/// population an exit inside an inlined frame keeps off the contract (no
/// boundary record there, §6.12) can be told from the rest. Read before
/// `settleCommitted` clears the records' names. O(n × exits).
fn commitRefusalCensus(rec: anytype, code: *const TraceCode, on: bool) void {
    if (!on) return;
    if (trace_exit_attach.commitShapeRefusal(code)) |why| {
        rec.dbg("commit-census: anchor={d} proto={s} refused={s} shape", .{ code.anchor.pc, code.anchor.proto.name, @tagName(why) });
        return;
    }
    if (code.endsInTerminal()) return;
    for (code.instrs, 0..) |ins, gi| {
        const why = trace_exit_attach.commitEligible(code, gi) orelse continue;
        var depth: u8 = 0;
        var role: []const u8 = "-";
        if (code.provAt(@intCast(gi))) |p| switch (p) {
            .guard => |g| {
                depth = g.inline_depth;
                role = @tagName(g.role);
            },
            .link_terminal => role = "link_terminal",
        };
        // A non-guard exit site (a fallible compare or arithmetic op) has no
        // provenance: its bytecode's program point says whether it ran in
        // an inlined frame.
        const in_anchor = ins.ord != 0 and ins.ord < code.src_by_ord.len and code.src_by_ord[ins.ord].proto_id == code.anchor.proto.id;
        rec.dbg("commit-census: anchor={d} proto={s} refused={s} exit=%{d} {s} ord={d} depth={d} role={s} in_anchor={}", .{ code.anchor.pc, code.anchor.proto.name, @tagName(why), gi, @tagName(ins.op), ins.ord, depth, role, in_anchor });
        return;
    }
}

/// Doc 89 §6.8 (Phase 5): LuaJIT's invariant that every guard of a bytecode
/// precedes its effect holds for every ordinary recording of a shape that
/// can commit. The recorder emits an append's guards before the append,
/// sinks every flush store and `sgm_setpos` below the guards, and records
/// the other effect ops only in precise mode, so no exit of such a trace
/// breaks the own-effect rule (`firstOwnEffectBreach`) and
/// `CommitRefusal.own_effect` cannot fire on it. Safe builds check it on
/// every finalize; the shapes it skips (peeled, head/continuation, glue)
/// convert in Phases 6 and 8. A recording with inline effects keeps the
/// same rule in every build (§6.17 P3: finalize refuses a breach).
fn assertGuardsFirst(code: *const TraceCode) void {
    if (!trace_exit_attach.commitShapeOk(code)) return;
    // §6.16 R4: a one-shot trace merges every exit, so `own_effect` cannot
    // refuse it; `oneShotVerdict` is its effect rule.
    if (code.endsInTerminal()) return;
    std.debug.assert(trace_exit_attach.firstOwnEffectBreach(code.instrs, code.exit_snapshots) == null);
}

/// Whether `op` links a heap object or can collect: the ops `emitAlloc`
/// emits, and the host call (doc 63).
fn allocatesOrCollects(op: ir.IrOp) bool {
    return op == .tnew or op == .tclone or op == .call_host or ir.isStrAllocOp(op);
}

/// Doc 89 §6.17 P3 (D8's first premise): a precise recording's `guard_gc`
/// precedes every op that allocates or can collect, and one exists when any
/// does. The recorder emits it before the first (`ensureAllocGuard`); a
/// candidate that breaks it fails finalize, so its first allocation or call
/// never runs unchecked.
pub fn gcGuardFirst(instrs: []const IrInstr) bool {
    for (instrs) |ins| {
        if (ins.op == .guard_gc) return true;
        if (allocatesOrCollects(ins.op)) return false;
    }
    return true;
}

/// Doc 89 §6.17 P3 (D8's proof, the rest): the lazy `guard_gc` of a trace
/// with inline effects has its bytecode's record and follows no effect of
/// that bytecode, so its record resumes the bytecode with nothing of it
/// done. No bytecode the recorder traces precisely stores before its first
/// allocating op or host call.
fn assertGcGuardFirst(code: *const TraceCode) void {
    for (code.instrs, 0..) |ins, gi| {
        if (ins.op != .guard_gc) continue;
        std.debug.assert(ins.ord != 0 and ins.snap != 0);
        std.debug.assert(trace_exit_attach.ownEffectBreach(code, gi) == null);
    }
}

fn settleCommitted(gpa: std.mem.Allocator, code: *TraceCode, on: bool) void {
    std.debug.assert(code.deopt_mode == .entry_replay);
    // Whether any exit named a record of its own, read before the merge
    // below clears the names: the records it leaves unnamed are compacted.
    var any = false;
    for (code.instrs) |ins| any = any or ins.snap != 0;
    if (on) {
        code.commit_refusal = trace_exit_attach.commitVerdict(gpa, code);
        if (code.commit_refusal == null) {
            code.deopt_mode = .committed;
            _ = trace_exit_attach.mergeEntryExits(code);
            // §6.16 R2: `mergeEntryExits` owns a one-shot trace's merge
            // (every exit site's name), and the store then compacts below
            // exactly as a refused trace's does.
            if (!code.endsInTerminal()) return;
        }
    }
    if (code.deopt_mode != .committed) {
        for (code.instrs) |*ins| ins.snap = 0;
    }
    if (!any or code.exit_snapshots.len == 0) return;
    const o: trace_snapshot.Builder.Owned = .{ .snapshots = code.exit_snapshots, .snapshot_slots = code.exit_snapshot_slots, .frames = code.exit_frames };
    const c = (compactExitSnapshots(gpa, o, code.exit_snap_by_ord, code.instrs) catch return) orelse return;
    o.deinit(gpa);
    code.exit_snapshots = c.snapshots;
    code.exit_snapshot_slots = c.snapshot_slots;
    code.exit_frames = c.frames;
}

/// Doc 56 §4.2 / doc 89 §6.6: compact an ordinary trace's exit snapshots
/// down to the records still named by an ordinal (`by_ord`) or by an exit
/// (`IrInstr.snap`), renumbering both in place. Null when every record is
/// still named (nothing to do); `error.InconsistentSnapshots` when a name is
/// out of range or a kept vector escapes the slot array (the caller drops
/// them all). `by_ord` and `instrs` are rewritten only on success.
fn compactExitSnapshots(
    gpa: std.mem.Allocator,
    o: trace_snapshot.Builder.Owned,
    by_ord: []ir.SnapIdx,
    instrs: []IrInstr,
) error{ OutOfMemory, InconsistentSnapshots }!?trace_snapshot.Builder.Owned {
    const n = o.snapshots.len;
    const keep = try gpa.alloc(bool, n);
    defer gpa.free(keep);
    @memset(keep, false);
    var kept: usize = 0;
    for (by_ord) |si| {
        if (si == 0) continue;
        if (si > n) return error.InconsistentSnapshots;
        kept += @intFromBool(!keep[si - 1]);
        keep[si - 1] = true;
    }
    for (instrs) |ins| {
        if (ins.snap == 0) continue;
        if (ins.snap > n) return error.InconsistentSnapshots;
        kept += @intFromBool(!keep[ins.snap - 1]);
        keep[ins.snap - 1] = true;
    }
    if (kept == n) return null;
    const remap = try gpa.alloc(ir.SnapIdx, n + 1);
    defer gpa.free(remap);
    const c = (try trace_snapshot.compactKept(gpa, o.snapshots, o.snapshot_slots, o.frames, keep, remap)) orelse
        return error.InconsistentSnapshots;
    for (by_ord) |*si| si.* = remap[si.*];
    for (instrs) |*ins| ins.snap = remap[ins.snap];
    return c;
}

/// Populate `code.bridge_cand` / `code.bridge_cand_built` by evaluating the
/// pure `isCompositeBridgeCandidate` classifier once per instruction index
/// (doc 17 §T.9) — the same classifier native lowering uses. Call once, at
/// commit, after the code is fully populated.
///
/// FAIL-SOFT by design: on OOM the memo is simply left unbuilt and
/// `isBridgeCandidate` falls back to the oracle, never an incomplete bitset.
/// There is deliberately no error return — a commit must never fail because
/// an accelerator could not be allocated.
pub fn buildBridgeCandMemo(gpa: std.mem.Allocator, code: *TraceCode) void {
    if (code.instrs.len == 0) {
        code.bridge_cand_built = true;
        return;
    }
    const bytes = gpa.alloc(u8, (code.instrs.len + 7) / 8) catch return;
    @memset(bytes, 0);
    for (0..code.instrs.len) |i| {
        if (code.classifyBridgeCandidate(i))
            bytes[i >> 3] |= @as(u8, 1) << @intCast(i & 7);
    }
    code.bridge_cand = bytes;
    code.bridge_cand_built = true;
}

/// Remap the recorder's dense, emission-indexed exit-provenance table (A-i.1)
/// into the committed trace's compact, sorted `[]ExitProvEntry`, keyed by
/// committed instruction index. `old_to_new` is `tropt`'s compaction map
/// (emission index → committed index, `null` for a dropped instr); pass `null`
/// for the identity map (the `dupe` path — link + unoptimized traces preserve
/// indices 1:1). Only non-`null` provenance whose instruction survived
/// compaction is carried over (the many-to-one dedup already happened at stamp
/// time).
///
/// `link_terminal` (A-i.4) carries the `.link` terminal's provenance and its
/// committed index. The `.link`/`.loop` terminal is appended directly to
/// `instrs` at commit — it never went through `emit`, so it has NO lockstep
/// `rec_exit_prov` slot; it is injected here as one extra entry. `null` for
/// every non-link trace (a `.loop` terminal is a back-edge, not an exit).
///
/// Returns a static empty slice when there is nothing to carry (no alloc).
/// Caller owns the result.
pub fn buildExitProv(
    gpa: std.mem.Allocator,
    rec_exit_prov: []const ?ExitProvenance,
    old_to_new: ?[]const ?Ref,
    link_terminal: ?ExitProvEntry,
) ![]ExitProvEntry {
    if (old_to_new) |m| std.debug.assert(m.len >= rec_exit_prov.len);
    var count: usize = if (link_terminal != null) 1 else 0;
    for (rec_exit_prov, 0..) |p, i| {
        if (p == null) continue;
        const survived = if (old_to_new) |m| m[i] != null else true;
        if (survived) count += 1;
    }
    if (count == 0) return &.{};
    const out = try gpa.alloc(ExitProvEntry, count);
    errdefer gpa.free(out);
    var k: usize = 0;
    for (rec_exit_prov, 0..) |p, i| {
        const prov = p orelse continue;
        const committed: u32 = if (old_to_new) |m| (m[i] orelse continue) else @intCast(i);
        out[k] = .{ .index = committed, .prov = prov };
        k += 1;
    }
    if (link_terminal) |lt| {
        out[k] = lt;
        k += 1;
    }
    std.debug.assert(k == count);
    // Committed indices are already ascending for guards/fused producers (neither is
    // hoisted into the preheader, so compaction preserves their relative order), but
    // sort defensively so `Trace.provAt`'s binary search is correct regardless of any
    // future LICM change.
    std.mem.sort(ExitProvEntry, out, {}, exitProvEntryLess);
    return out;
}

/// Doc 63 §5.2: the placement rule for host calls and coherent snapshots.
/// Each site's ops form one contiguous run,
/// `guard_native, call_host, guard_host_epoch, host_result × nwanted`, and:
///
/// - the k-th `call_host` names site k, and every site is named once;
/// - `guard_native` exits through the boundary record S_B, which resumes at
///   B (it is also the record the preflush applies, §5.5);
/// - `call_host` exits through a coherent snapshot resuming at B, the
///   guard and the results through coherent snapshots resuming at B + 1;
/// - result k has `aux == k` and a concrete observed type;
/// - the callee, argument and result registers lie inside the window;
/// - no other op references a coherent snapshot.
///
/// (That a `guard_gc` precedes the first `call_host` is `gcGuardFirst`'s.)
///
/// So between the call and every coherent exit only loads and compares run,
/// and the slab is exactly tier-0's state there: a `call_host` exit resumes
/// at the call (nothing ran), an epoch or result exit past it (resuming at
/// the call would run the callback twice). Assumes `exitSnapshotsValid`
/// passed (structure, and every `snap` in range).
pub fn hostPlacementValid(instrs: []const IrInstr, snapshots: []const trace_snapshot.Snapshot, sites: []const ir.HostCallSite) bool {
    var calls: usize = 0;
    var i: usize = 0;
    while (i < instrs.len) : (i += 1) {
        const ins = instrs[i];
        if (ins.snap > snapshots.len) return false;
        if (ins.snap != 0 and snapshots[ins.snap - 1].coherent and !ir.isHostCoherentOp(ins.op)) return false;
        switch (ins.op) {
            .guard_native => if (i + 1 >= instrs.len or instrs[i + 1].op != .call_host) return false,
            .call_host => {
                const run = hostRunLen(instrs, snapshots, sites, i, calls) orelse return false;
                calls += 1;
                i += run - 1;
            },
            // Only reachable outside a run: a run is skipped whole.
            .guard_host_epoch, .host_result => return false,
            else => {},
        }
    }
    return calls == sites.len;
}

/// The length of the host run whose `call_host` is at `at` (from the
/// `call_host` on), or null when it breaks `hostPlacementValid`'s rule.
fn hostRunLen(instrs: []const IrInstr, snapshots: []const trace_snapshot.Snapshot, sites: []const ir.HostCallSite, at: usize, nth: usize) ?usize {
    const call = instrs[at];
    if (call.a != nth or nth >= sites.len) return null;
    const site = sites[nth];
    if (at == 0) return null;
    const guard = instrs[at - 1];
    if (guard.op != .guard_native or guard.snap == 0) return null;
    const s_b = snapshots[guard.snap - 1];
    if (s_b.coherent or s_b.resume_pc != site.b_pc) return null;
    const window: u32 = s_b.register_count;
    if (@as(u32, site.a) + 1 + site.nargs > window or @as(u32, site.a) + site.nwanted > window) return null;
    if (!coherentAt(snapshots, call.snap, site.b_pc)) return null;

    const run: usize = 2 + @as(usize, site.nwanted);
    if (at + run > instrs.len) return null;
    const epoch = instrs[at + 1];
    if (epoch.op != .guard_host_epoch or epoch.a != nth or !coherentAt(snapshots, epoch.snap, site.b_pc + 1)) return null;
    for (0..site.nwanted) |k| {
        const r = instrs[at + 2 + k];
        if (r.op != .host_result or r.a != nth or r.aux != @as(i32, @intCast(k))) return null;
        if (r.ty == .unknown or !coherentAt(snapshots, r.snap, site.b_pc + 1)) return null;
    }
    return run;
}

fn coherentAt(snapshots: []const trace_snapshot.Snapshot, snap: ir.SnapIdx, resume_pc: u32) bool {
    if (snap == 0) return false;
    const s = snapshots[snap - 1];
    return s.coherent and s.resume_pc == resume_pc;
}

fn assertWellFormed(instrs: []const IrInstr, consts_len: usize, num_registers: usize, input_limit: usize, precise: bool) void {
    std.debug.assert(instrs.len >= 1);
    const last = instrs.len - 1;
    // The trace terminates in exactly one terminal: `.loop` (root/continuation
    // back-edge), `.link` (continuation hand-off to an inner root, doc 15), or
    // `.terminal` (one-shot close of a head-anchored trace, doc 44).
    std.debug.assert(instrs[last].op == .loop or instrs[last].op == .link or instrs[last].op == .terminal);
    for (instrs, 0..) |ins, i| {
        switch (ins.op) {
            .slot_load => std.debug.assert(ins.aux >= 0 and @as(usize, @intCast(ins.aux)) < input_limit),
            // Doc 43 P5: `uref`'s aux is a synthetic seed slot — same bound as
            // a slot_load (and always >= num_registers, but the tighter check
            // needs the recorder's seed layout, which finalize doesn't carry).
            .uref => std.debug.assert(ins.aux >= 0 and @as(usize, @intCast(ins.aux)) < input_limit),
            // `uload` reads its uref; `ustore` reads uref + value.
            .uload => std.debug.assert(ins.a < i),
            .ustore, .guard_absent => std.debug.assert(ins.a < i and ins.b < i),
            .konst => std.debug.assert(ins.aux >= 0 and @as(usize, @intCast(ins.aux)) < consts_len),
            .loop => std.debug.assert(i == last), // the only loop, and it is terminal
            // `.link` (doc 15): terminal hand-off to an inner root. Like `.loop`
            // it is the sole terminal; `aux` is the inner anchor pc, not an
            // operand ref, so nothing to bound-check beyond terminality; `a`
            // is a `LinkKind` tag (doc 56).
            .link => std.debug.assert(i == last and std.enums.fromInt(ir.LinkKind, ins.a) != null),
            // `.terminal` (doc 44): the one-shot head-trace close. Sole
            // terminal; `a` is a TerminalKind tag and `aux` the resume pc —
            // neither is an operand ref.
            .terminal => std.debug.assert(i == last),
            // binary ops read both `a` and `b`.
            .add, .sub, .mul, .div, .idiv, .mod, .rem, .pow, .flogb, .fatan2, .band, .bor, .bxor, .shl, .shr, .sar, .eq, .ne, .lt, .le, .ult, .imin, .imax, .fmin, .fmax => {
                std.debug.assert(ins.a < i and ins.b < i);
            },
            // unary ops and guards read `a` only.
            .neg, .not, .bnot, .iabs, .fabs, .guard_int, .guard_float, .guard_number, .guard_true, .guard_false, .guard_func => {
                std.debug.assert(ins.a < i);
            },
            // Doc 57: the primitive pins read `a` only.
            .guard_is_nil, .guard_is_false, .guard_is_true, .guard_bool => std.debug.assert(ins.a < i),
            // The step-direction guards read the step `a` only.
            .guard_step_up, .guard_step_down => std.debug.assert(ins.a < i),
            // The overflow guard reads its bound `a` and step `b`.
            .guard_for_nov => std.debug.assert(ins.a < i and ins.b < i),
            // `int_of_float` reads its sole float operand `a` (a prior node).
            .int_of_float => std.debug.assert(ins.a < i),
            // `alen`/`tlen` read their sole table operand `a` (a prior node).
            .alen, .tlen => std.debug.assert(ins.a < i),
            // `fsin`/`fcos`/`ffloor`/`fceil` read their sole numeric operand `a` (a prior node).
            .fsin, .fcos, .fexp, .flog, .ftan, .fasin, .facos, .ffloor, .fceil, .ftrunc, .fmodf_frac => std.debug.assert(ins.a < i),
            // Doc 24 D4: `tostr_*` read their guarded numeric operand,
            // `slen`/`guard_string` their string operand — all prior nodes.
            // Doc 26: `supper`/`slower` read their string operand like `srev`.
            .tostr_int, .tostr_num, .slen, .blen, .guard_bytes, .guard_string, .srev, .schar1, .supper, .slower, .sdecode => std.debug.assert(ins.a < i),
            .srep2, .sjpart, .sjoin, .sconcat, .sfmt, .scodes_step, .tbounds, .tnext => {
                std.debug.assert(ins.a < i);
                std.debug.assert(ins.b < i);
            },
            .kvload => {
                std.debug.assert(ins.a < i);
                std.debug.assert(ins.b <= 1);
            },
            // ssub's third operand rides `aux` as a Ref (doc 24 codex #4);
            // `scp` shares the three-operand encoding (doc 26 D3), as do
            // doc 30's `sfindp`/`smatch` (subject, init, pattern-in-aux).
            .ssub, .scp, .sfindp, .smatch, .tconcat, .sgsub => {
                std.debug.assert(ins.a < i);
                std.debug.assert(ins.b < i);
                std.debug.assert(ins.aux >= 0 and ins.aux < i);
            },
            // Doc 30 `sgmatch`: `a` = state ref; `aux` = konst-pool id
            // (an immediate, bounds-checked against the pool).
            .sgmatch => {
                std.debug.assert(ins.a < i);
                std.debug.assert(ins.aux >= 0 and @as(usize, @intCast(ins.aux)) < consts_len);
            },
            // Doc 30 projections: `a` = the match op ref; `b` = slot
            // immediate within the scratch geometry (never a ref).
            .scap_int, .scap_str => {
                std.debug.assert(ins.a < i);
                std.debug.assert(@as(usize, ins.b) < gc.MatchScratch.n_slots);
            },
            .sfmt_arg => {
                std.debug.assert(ins.a < i);
                std.debug.assert(@as(usize, ins.b) < gc.stage_max);
            },
            // Doc 30 str2num: unary on a proven-string ref.
            .str2num_i, .str2num_f => std.debug.assert(ins.a < i),
            // Doc 30 sgm_setpos: state ref + new-pos ref, both prior.
            .sgm_setpos => {
                std.debug.assert(ins.a < i);
                std.debug.assert(ins.b < i);
            },
            // Doc 30 guard_sid: string ref + konst-pool id immediate.
            .guard_sid => {
                std.debug.assert(ins.a < i);
                std.debug.assert(ins.aux >= 0 and @as(usize, @intCast(ins.aux)) < consts_len);
            },
            // `guard_gc` (doc 24 D3): operand-free; `aux` is the allocation
            // bound `A` — a positive count stamped by `commit()`. Doc 89
            // §6.17 P3: a precise body's host call takes the guard too, so
            // `aux == 0` is legal there when nothing else allocates (the
            // guard still enforces `!gc_stress` and the due-GC check;
            // `finalize` asserts the host site at its top).
            .guard_gc => std.debug.assert(if (precise) ins.aux >= 0 else ins.aux > 0),
            // `guard_room` (doc 89 §6.12): operand-free; `aux` is a `RoomAux`
            // whose high bit is clear, and precise traces inline nothing.
            .guard_room => std.debug.assert(!precise and ins.aux >= 0),
            // `guard_builtin` reads the callee ref `a`; `fsqrt` reads its float
            // operand `a` — both prior nodes.
            .guard_builtin, .fsqrt => std.debug.assert(ins.a < i),
            // `aref` pairs (table, index) into an address descriptor;
            // `astore`/`astore_append` read the `aref` (`a`) and the value (`b`).
            // `href` (table, key konst) and `hstore` (href, value) mirror them.
            .aref, .astore, .astore_append => {
                std.debug.assert(ins.a < i and ins.b < i);
                if (ins.op != .astore_append or ins.aux >= 0) std.debug.assert(ins.aux != ir.GRID_LANE);
            },
            .href, .hstore => std.debug.assert(ins.a < i and ins.b < i),
            // Grid cell access (doc 14, Phase 8): `garow` pairs (table,row),
            // `gcell` pairs (garow,col), `gstore` reads (gcell, value) — all two
            // prior operands. `gload` and the grid guards read one prior node.
            .garow, .gcell, .gstore, .guard_gcol => std.debug.assert(ins.a < i and ins.b < i),
            .gload, .guard_grid, .guard_stride, .guard_gpresent => std.debug.assert(ins.a < i),
            // `aload` and the array-access guards read one prior node
            // (the table value, or the `aref`). `guard_append` reads the `aref`.
            // `hload`/`guard_hash` read the `href` (`a`).
            .aload, .guard_lane => {
                std.debug.assert(ins.a < i);
                std.debug.assert(ins.aux != ir.GRID_LANE);
            },
            .guard_table, .guard_present, .guard_fits, .guard_append, .hload, .guard_hash => {
                std.debug.assert(ins.a < i);
            },
            // Doc 77 §5.1: `load_meta` reads its table (`a`).
            .load_meta, .tis_frozen => std.debug.assert(ins.a < i),
            // Doc 77 §6.6: `uvload` reads its closure (`a`).
            .uvload, .guard_uvslot => std.debug.assert(ins.a < i),
            // `guard_bounds` carries producer-dispatched semantics (doc 18 D3):
            // tier-1a selects the bounds rule from the producer op, so the
            // producer must be one of exactly two memory ops — `aref` (scalar
            // array key) or `garow` (grid row). Both are canonical-to-self in
            // `tropt` (never folded/CSE'd) and `a` is remapped through
            // compaction, so this holds post-optimization too; pin it so
            // malformed IR fails closed here rather than mis-dispatching.
            .guard_bounds => {
                std.debug.assert(ins.a < i);
                const producer = instrs[ins.a].op;
                std.debug.assert(producer == .aref or producer == .garow);
            },
            // φ: the init `a` is an ordinary backward ref (a < i); the update
            // `b` is the back-edge value and may reference a *later* node, like
            // an `exit_store.ref` — only required to precede the `loop` marker.
            // `aux` is the flush slot (a valid register) or the internal sentinel.
            .phi => {
                std.debug.assert(ins.a < i);
                std.debug.assert(ins.b < last);
                std.debug.assert(ins.aux == PHI_INTERNAL or
                    (ins.aux >= 0 and @as(usize, @intCast(ins.aux)) < num_registers));
                // Doc 39: a slot-bound φ's `a` is either 0 (unused — no
                // steady-state internal φ; the historical value) or the
                // slot's INTERNAL φ (the durable slot↔φ association a
                // peeled trace commits). Unambiguous: instruction 0 can
                // never be a φ (its `a < i` requires i > 0).
                if (ins.aux != PHI_INTERNAL and ins.a != 0) {
                    const assoc = instrs[@intCast(ins.a)];
                    std.debug.assert(assoc.op == .phi and assoc.aux == PHI_INTERNAL);
                }
            },
            // Doc 45 D3 `tnew`: operand-free identity-bearing allocation —
            // only legal in a PRECISE trace (its OOM leg needs the
            // per-bytecode snapshot + `.raise` contract; the snap
            // requirement itself is enforced by the finalize loop via
            // `requiresPreciseSnapshot`).
            .tnew => std.debug.assert(precise),
            // Doc 45 D3 `tset`/`tinsert`/`tmove`: precise-only ternary table ops.
            .bload => std.debug.assert(ins.a < i and ins.b < i),
            .bstore, .tset, .tinsert, .tmove => std.debug.assert(precise and ins.a < i and ins.b < i and ins.aux >= 0 and ins.aux < i),
            .tset_run => std.debug.assert(precise and ins.a < i and ins.b >= 1 and ins.b <= gc.stage_max and ins.aux >= 1),
            .tremove => std.debug.assert(precise and ins.a < i and ins.b < i),
            .tclone, .tfreeze, .tsort, .sencode => std.debug.assert(precise and ins.a < i),
            .tsetmt => std.debug.assert(precise and ins.a < i and ins.b < i),
            // Doc 63 §5.1: precise-only. `guard_native` reads the callee ref
            // and names a constant; the rest carry a site index, which the
            // placement check bounds (an error there, not an assert).
            .guard_native => std.debug.assert(precise and ins.a < i and ins.aux >= 0 and @as(usize, @intCast(ins.aux)) < consts_len),
            .call_host, .guard_host_epoch, .host_result => std.debug.assert(precise),
            // Preheader region boundary (Phase E1): a pure marker, no operands.
            // Structural invariants (at most one; before any φ) are asserted in
            // the global pass below.
            .preheader => {},
        }
    }
    // Preheader structural rules (Phase E1 / LICM): at most one marker, and no
    // `phi` may precede it (loop-carried values must run every iteration, but a
    // φ before the marker would be skipped on iterations 2+).
    var preheader_idx: ?usize = null;
    for (instrs, 0..) |ins, i| {
        if (ins.op == .preheader) {
            std.debug.assert(preheader_idx == null); // at most one
            preheader_idx = i;
        }
    }
    if (preheader_idx) |ph| {
        for (instrs[0..ph]) |ins| std.debug.assert(ins.op != .phi);
    }
    // Doc 77 §4.1: `guard_table` is the one place a trace checks a table's
    // metatable, so every table a raw hash access or absence test reaches
    // must be guarded before it — or be a metatable `load_meta` produced
    // (its fused exit proves a table, and a metamethod lookup is raw).
    if (std.debug.runtime_safety) {
        for (instrs, 0..) |ins, i| {
            const tab: ?Ref = switch (ins.op) {
                .guard_absent, .href, .tis_frozen, .tconcat, .tnext, .tlen, .tset, .tset_run, .tclone, .tfreeze, .tinsert, .tremove, .tmove, .tsort, .tsetmt => ins.a,
                .guard_hash => instrs[ins.a].a,
                else => null,
            };
            if (tab) |r| std.debug.assert(tableGuardedBefore(instrs, i, r));
            if (ins.op == .blen or ins.op == .bload or ins.op == .bstore or ins.op == .sdecode) {
                for (instrs[0..i]) |g| {
                    if (g.op == .guard_bytes and g.a == ins.a) break;
                } else std.debug.assert(instrs[ins.a].op == .sencode);
            }
            if (ins.op == .tmove) std.debug.assert(tableGuardedBefore(instrs, i, ins.b));
        }
        // Doc 77 §6.6: a `uvload` indexes its closure's cells, so the
        // closure's proto (which fixes the cell count) is pinned first.
        for (instrs, 0..) |ins, i| {
            if (ins.op == .uvload or ins.op == .guard_uvslot) std.debug.assert(funcGuardedBefore(instrs, i, ins.a));
        }
    }
}

/// Is `f` pinned to a proto by a `guard_func` before instruction `at`?
fn funcGuardedBefore(instrs: []const IrInstr, at: usize, f: Ref) bool {
    for (instrs[0..at]) |g| {
        if (g.op == .guard_func and g.a == f) return true;
    }
    return false;
}

/// Is `tab` a table by the time instruction `at` runs: a `load_meta`
/// result, or covered by an earlier `guard_table`?
fn tableGuardedBefore(instrs: []const IrInstr, at: usize, tab: Ref) bool {
    if (ir.opSpec(instrs[tab].op).result == .table) return true;
    for (instrs[0..at]) |g| {
        if (g.op == .guard_table and g.a == tab) return true;
    }
    return false;
}
