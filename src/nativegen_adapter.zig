//! Doc 56 §4.6.1 (Phase 4): native EXIT ADAPTERS.
//!
//! An adapter is what a native attachable exit runs instead of the ordinary
//! anchor-coherent exit once it is wanted or attached: it makes the slab the
//! tier-0 state at the exit's resume pc `P` — exactly what tier-1a's
//! `irinterp.materializeExitSide` does — and leaves through the exit's
//! exit-side cell in the parent's `slots`. Built after the parent was
//! compiled, from the exit location map alone (the allocator's output is
//! gone by then), so it is never a recompile of the parent.
//!
//! The sequence, in the order tier-1a's materializer defines:
//!   0. the closure of each inlined frame the record names (doc 89 §6.19 E6),
//!      into `result.exit_closures`, before any slab write can overwrite the
//!      slot one was loaded from. The child starts inside those frames and
//!      seeds its callees from there; none is pushed;
//!   1. every sunk store of an EARLIER bytecode (`appliesAtExit`; and of the
//!      exit's own at a `post` record, doc 89 §6.17 P3), in stream order,
//!      through the body's own leaf emitters;
//!   2. every carried home the snapshot does not restore from another value
//!      (the slab is stale for those; the ordinary exit's `deopt_exit` writes
//!      the same homes). Doc 89 §6.4: a slot the snapshot restores is left
//!      to step 3, so its home need not hold anything at the exit;
//!   3. the exit snapshot's slots;
//!   4. `completed`, reason `.exit_side`, an `.exit_side` ledger row, the
//!      final trace id, then `jmp` through the exit's exit-side cell in the
//!      parent's `slots`: the runtime while unarmed, the child's
//!      `ordinary_entry` once armed (Phase 5; a full ledger yields to the
//!      runtime instead, and a jump into a child resets `exit_reason`).
//!
//! The leaf emitters read a value's place through an `Alloc`. The adapter
//! builds a synthetic one: `loc` from the map rows; `slot_id_of_ref` all
//! `-1`, so array bases are reloaded from the table instead of a hoisted
//! base register (the same pointer during a native run, the B5 invariant);
//! and a `kinds` slice from the rows' `ir_kind`. A constant or a `uref` a
//! store reads is rebuilt into a spill cell above the parent's frame (the
//! constant pool; the seed slot the entry wrote, which nothing overwrites),
//! so every operand has an ordinary place.
//!
//! Register discipline: an adapter only writes rax, rcx, the XMM scratch
//! pair and memory. A value place is an allocatable register or a spill
//! cell, which nothing it writes clobbers, or a slab cell, which its own
//! slot writes can: those reads run first, staged when they overlap one
//! another's writes (steps 2 and 3 of `emitAdapter`).

const std = @import("std");
const x64 = @import("x64.zig");
const trace_code = @import("trace_code.zig");
const trace_exec = @import("trace_exec.zig");
const artifact = @import("nativegen_artifact.zig");
const ngalloc = @import("nativegen_alloc.zig");
const prove = @import("nativegen_prove.zig");
const emit = @import("nativegen_emit.zig");
const mcode = @import("nativegen_mcode.zig");
const exit_attach = @import("trace_exit_attach.zig");

const Trace = trace_code.TraceCode;
const Kind = artifact.Kind;
const ExitLoc = artifact.ExitLoc;
const ExitLocMap = artifact.ExitLocMap;
const SnapshotSlot = @import("trace_snapshot.zig").SnapshotSlot;
const ExitAdapter = artifact.ExitAdapter;
const CompiledTrace = artifact.CompiledTrace;
const NativeResult = artifact.NativeResult;
const McodeArena = mcode.McodeArena;
const Loc = ngalloc.Loc;
const Alloc = ngalloc.Alloc;

/// Why an adapter was not built (the exit then keeps the ordinary exit).
/// Counted per reason in `--jit-stats`; tests pin each one.
pub const Refusal = enum(u8) {
    /// The page has no exit-side stub for this exit: compiled without the
    /// option, not frameless, or the exit is not attachable.
    no_stub,
    /// No exit snapshot, or no exit location map (`ExitLocMap.built`).
    no_map,
    /// A value the adapter reads is not held at the exit (its life ended
    /// before it, it is placed after it, or it has no place at all).
    not_held,
    /// A restored value of a kind no slot flush can box.
    kind,
    /// Staging the constants would pass the trampoline's `SPILL_MAX`.
    spill,
    /// Emitting or mapping the code failed (other than out of memory).
    emit,
    /// Allocation failed (reported by the caller: `build`/`publish` return
    /// `error.OutOfMemory` itself).
    out_of_memory,
};

/// A refusal and, when one value caused it, that value's IR ref (for the
/// `exit-adapter:` probe).
pub const Refused = struct {
    why: Refusal,
    ref: ?u32 = null,

    fn at(why: Refusal, ref: usize) Refused {
        return .{ .why = why, .ref = @intCast(ref) };
    }
};

pub const Built = union(enum) {
    adapter: ExitAdapter,
    refused: Refused,
};

/// Build the adapter of attachable exit `gi` of `t` (compiled as `trace_id`,
/// with exit location map `map`). `target` is the exit's exit-side cell in
/// the parent's `slots` (`CompiledTrace.exitSideSlot`): the adapter ends by
/// jumping through it. `metadata_cell` is the exit's silent data cell
/// (`CompiledTrace.exit_side_metadata_cells[gi]`, doc 56 Phase 6): when
/// given, the adapter carries a silent switch of kind `.exit_side` and the
/// result's `site` describes it; null builds an adapter with no silent
/// path. Errors only on allocation failure.
pub fn build(gpa: std.mem.Allocator, arena: *McodeArena, t: *const Trace, trace_id: u32, map: *const ExitLocMap, gi: usize, target: *const usize, metadata_cell: ?*usize) std.mem.Allocator.Error!Built {
    if (comptime !mcode.is_x64_linux) return .{ .refused = .{ .why = .no_stub } };
    const si = t.exitSideSnapIdx(gi) orelse return .{ .refused = .{ .why = .no_map } };
    if (!map.built) return .{ .refused = .{ .why = .no_map } };
    const tr = arena.ensureTrampoline() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = .{ .why = .emit } },
    };

    var a = x64.Assembler.init(gpa);
    defer a.deinit();
    var silent: ?SilentEmission = null;
    var staged_moves: u16 = 0;
    if (try emitAdapter(gpa, &a, t, trace_id, map, gi, si, target, tr.shared_exit, metadata_cell, &silent, &staged_moves)) |r| return .{ .refused = r };
    try a.resolve();
    const page = arena.alloc(a.code.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = .{ .why = .emit } },
    };
    const site: ?artifact.SilentSite = if (silent) |s| .{
        .kind = .exit_side,
        .exit_instr = @intCast(gi),
        .check_off = @intCast(s.check_off),
        .resume_off = @intCast(s.resume_off),
        .epilogue_off = @intCast(a.labelOffset(s.epilogue)),
        .metadata_cell = metadata_cell.?,
    } else null;
    return .{ .adapter = .{ .exit = @intCast(gi), .page = page, .site = site, .staged_moves = staged_moves } };
}

/// Where the adapter's silent check was emitted (doc 56 Phase 6).
const SilentEmission = struct {
    check_off: usize,
    resume_off: usize,
    epilogue: x64.Label,
};

/// Publish exit `gi`'s adapter in `ct`'s exit-side cell, building it the
/// first time. A page keeps its adapters until it dies, so re-publishing
/// after a clear reuses the one already built.
pub fn publish(arena: *McodeArena, t: *const Trace, trace_id: u32, ct: *CompiledTrace, gi: u32) std.mem.Allocator.Error!?Refused {
    if (gi >= ct.exit_side_cells.len or !t.exitAttachable(gi)) return .{ .why = .no_stub };
    const cell = ct.exitSideSlot(gi) orelse return .{ .why = .no_stub };
    if (ct.exitAdapter(gi)) |ad| {
        ct.exit_side_cells[gi] = @intFromPtr(ad.page.code.ptr);
        return null;
    }
    const data_cell: ?*usize = if (gi < ct.exit_side_metadata_cells.len) &ct.exit_side_metadata_cells[gi] else null;
    switch (try build(ct.gpa, arena, t, trace_id, &ct.exit_locs, gi, &ct.slots[cell], data_cell)) {
        .refused => |r| return r,
        .adapter => |ad| {
            ct.exit_adapters.append(ct.gpa, ad) catch |e| {
                var owned = ad;
                owned.deinit();
                return e;
            };
            ct.exit_side_cells[gi] = @intFromPtr(ad.page.code.ptr);
            return null;
        },
    }
}

/// Send exit `gi` back to the ordinary exit (the adapter stays built).
pub fn unpublish(ct: *CompiledTrace, gi: u32) void {
    if (gi < ct.exit_side_cells.len) ct.exit_side_cells[gi] = 0;
}

/// Marks what the applied stores read (`exit_attach.forEachStoreRead`).
const NeedMarker = struct {
    needed: []bool,
    pub fn need(self: NeedMarker, ref: usize) void {
        self.needed[ref] = true;
    }
};

/// Emit the adapter body into `a`. Returns the refusal, or null when the
/// whole sequence was emitted.
fn emitAdapter(
    gpa: std.mem.Allocator,
    a: *x64.Assembler,
    t: *const Trace,
    trace_id: u32,
    map: *const ExitLocMap,
    gi: usize,
    si: @import("trace_ir.zig").SnapIdx,
    target: *const usize,
    shared_exit: usize,
    metadata_cell: ?*usize,
    silent_out: *?SilentEmission,
    staged_out: *u16,
) !?Refused {
    const n = t.instrs.len;
    const loc = try gpa.alloc(Loc, n);
    defer gpa.free(loc);
    for (loc) |*l| l.* = .{ .spill = 0 }; // never read: only placed refs are
    const kinds = try gpa.alloc(Kind, n);
    defer gpa.free(kinds);
    @memset(kinds, .none);
    const slot_id_of_ref = try gpa.alloc(i32, n);
    defer gpa.free(slot_id_of_ref);
    @memset(slot_id_of_ref, -1);
    const needed = try gpa.alloc(bool, n);
    defer gpa.free(needed);
    @memset(needed, false);
    const stores = try exit_attach.flushStores(gpa, t);
    defer stores.deinit(gpa);

    // 0. The inlined frames' closures.
    const s = t.exit_snapshots[si - 1];
    std.debug.assert(s.top == 0);
    const frames = t.exit_frames[s.frames_begin..][0..s.frames_len];
    for (frames, 0..) |f, i| {
        const off: i32 = @as(i32, @offsetOf(NativeResult, "exit_closures")) + @as(i32, @intCast(i)) * 8;
        const src: x64.Reg = switch (closurePlace(t, map, f.closure, gi) orelse return .at(.not_held, f.closure)) {
            .reg => |r| r,
            .spill => |cell| blk: {
                try a.movRegMem(.rax, .rsp, @as(i32, @intCast(cell)) * 8);
                break :blk .rax;
            },
            .slab => |slot| blk: {
                try a.movRegMem(.rax, .rsi, @as(i32, slot) * 8);
                break :blk .rax;
            },
            else => return .at(.kind, f.closure),
        };
        try a.movMemReg(.rdx, off, src);
    }
    if (frames.len != 0) try a.movByteMemImm(.rdx, @offsetOf(NativeResult, "closures_set"), 1);

    // Place every value the applied stores read. Constants and `uref`s are
    // staged into fresh cells above the frame first (rax only, before any
    // store runs).
    exit_attach.forEachStoreRead(t, gi, si, stores, NeedMarker{ .needed = needed });
    var next_spill: u32 = map.frame_words;
    for (needed, 0..) |want, ref| {
        if (!want) continue;
        const ins = t.instrs[ref];
        const row = map.find(ref);
        // A const-key aref has no place; `refBaseReg` rebuilds its index from
        // the trace (the Alloc below carries it), like a konst.
        if (prove.arefConstIdx(t, ref) != null) continue;
        switch (ins.op) {
            .konst, .uref => {
                if (next_spill >= mcode.SPILL_MAX) return .at(.spill, ref);
                const disp: i32 = @as(i32, @intCast(next_spill)) * 8;
                if (ins.op == .konst) {
                    const bits = t.consts[@intCast(ins.aux)].payload.bits;
                    try a.movRegImm64(.rax, @bitCast(bits));
                } else {
                    try a.movRegMem(.rax, .rsi, @as(i32, @intCast(ins.aux)) * 8);
                }
                try a.movMemReg(.rsp, disp, .rax);
                loc[ref] = .{ .spill = next_spill };
                next_spill += 1;
                // A `uref` is a cell pointer, only ever a store's base (read
                // through `refBaseReg`, which ignores kinds); a constant keeps
                // the kind the body gave it, which the store emitters branch
                // on when it is the stored value.
                if (ins.op == .uref) {
                    kinds[ref] = .ptr;
                } else {
                    const r = row orelse return .at(.not_held, ref);
                    if (r.ir_kind == .none) return .at(.kind, ref);
                    kinds[ref] = r.ir_kind;
                }
            },
            else => {
                const r = map.at(ref, gi) orelse return .at(.not_held, ref);
                loc[ref] = placeOf(r) orelse return .at(.not_held, ref);
                kinds[ref] = r.ir_kind;
            },
        }
    }
    const alloc: Alloc = .{
        .loc = loc,
        .last_use = &.{},
        .slot_id_of_ref = slot_id_of_ref,
        .slots = &.{},
        .spill_count = next_spill,
        .used_callee_saved = 0,
        .trace = t,
    };

    // 1. The earlier bytecodes' sunk stores (and the exit's own at a `post`
    //    record, `appliesAtExit`), in stream order.
    var applied = stores.applied(t, gi, si);
    while (applied.next()) |e| {
        const ins = t.instrs[e];
        switch (ins.op) {
            .astore => try emit.emitAStore(a, t, kinds, &alloc, ins, false, null), // exit stub
            .hstore, .ustore => try emit.emitHStore(a, kinds, &alloc, ins),
            .gstore => try emit.emitGStore(a, t, &alloc, ins, null),
            else => unreachable, // `appliesAtExit` admits only the flush stores
        }
    }

    // 2. The carried homes (what `deopt_exit` writes), except a slot the
    // snapshot restores from another value (doc 89 §6.4): step 3 writes it,
    // and the home need not hold anything there. On a committed page, also
    // except a slot dead at the resume pc, exactly as its native restore
    // does (`ngalloc.carriedHomeRow`, which also gates in-place updates).
    //
    // Steps 2 and 3 are planned before either is emitted, because a write
    // that reads the slab must see what the body left:
    //   * an untyped load of a slot the body never writes, restoring
    //     ANOTHER slot: a pass-through `move` the trace never typed
    //     (`local kidx = idx` in nsieve-bit-fp's `for k` link trace). The
    //     source's slab is its entry value, so its tag and payload are
    //     copied as they are;
    //   * a value whose place is a slab cell (`Loc.slab`).
    // Those run before every other write, which may overwrite the slots
    // they read. When one of them writes a slot a later one reads (the
    // record permutes slab-resident values: `t, u = u, t` on a one-pass
    // trace), they are a parallel move, staged through cells above the
    // frame; the native restore does the same (`RestoreStoreOp.slab_moves`).
    const snap_slots = t.exit_snapshot_slots[s.slots_begin..][0..s.slots_len];
    var writes: std.ArrayListUnmanaged(SlotWrite) = .empty;
    defer writes.deinit(gpa);
    for (map.carried) |c| {
        if (t.deopt_mode == .committed) {
            if (!ngalloc.carriedHomeRow(t, si, c.slot, c.ref)) continue;
        } else if (snapOverrides(snap_slots, c)) continue;
        const r = map.at(c.ref, gi) orelse return .at(.not_held, c.ref);
        const place = placeOf(r) orelse return .at(.not_held, c.ref);
        const k = flushKind(c.kind) orelse return .at(.kind, c.ref);
        try writes.append(gpa, .{ .slot = c.slot, .src = .{ .flush = .{ .kind = k, .loc = place } } });
    }

    // 3. The exit snapshot's slots, which override step 2.
    for (snap_slots) |ss| {
        const ref: usize = ss.ref;
        const rins = t.instrs[ref];
        if (copySource(t, map, ss)) |src| {
            try writes.append(gpa, .{ .slot = ss.slot, .src = .{ .copy = src } });
            continue;
        }
        if (rins.op == .konst) {
            try writes.append(gpa, .{ .slot = ss.slot, .src = .{ .konst = @intCast(rins.aux) } });
            continue;
        }
        const r = map.find(ref) orelse return .at(.not_held, ref);
        // Restored from its own invariant load: nothing in the body writes
        // the slot, so the slab is current.
        if (r.invariant_slot == ss.slot) continue;
        if (r.tag == .none and rins.op == .slot_load and ownCarried(map, ss.slot, ref)) {
            // A dead load of a carried slot, restoring that slot: its value
            // is the home step 2 writes.
            continue;
        }
        if (!r.holdsAt(gi)) return .at(.not_held, ref);
        const place = placeOf(r) orelse return .at(.not_held, ref);
        const k = flushKind(r.kind) orelse return .at(.kind, ref);
        try writes.append(gpa, .{ .slot = ss.slot, .src = .{ .flush = .{ .kind = k, .loc = place } } });
    }
    if (slabWritesCollide(writes.items)) {
        // Staged with rax and rcx only, like the store operands above.
        for (writes.items) |*w| {
            const src = w.slabSource() orelse continue;
            const cells: u32 = if (w.src == .copy) 2 else 1;
            if (next_spill + cells > mcode.SPILL_MAX) return .{ .why = .spill };
            const disp: i32 = @as(i32, @intCast(next_spill)) * 8;
            try a.movRegMem(.rax, .rsi, @as(i32, src) * 8);
            try a.movMemReg(.rsp, disp, .rax);
            switch (w.src) {
                .copy => {
                    try a.movzxRegMem8(.rcx, .rdi, src);
                    try a.movMemReg(.rsp, disp + 8, .rcx);
                    w.src = .{ .staged_copy = next_spill };
                },
                .flush => |fl| w.src = .{ .flush = .{ .kind = fl.kind, .loc = .{ .spill = next_spill } } },
                else => unreachable, // `slabSource`
            }
            next_spill += cells;
            staged_out.* += 1;
        }
    }
    for (writes.items) |w| if (w.slabSource() != null) try emitSlotWrite(a, t, w);
    for (writes.items) |w| if (w.slabSource() == null) try emitSlotWrite(a, t, w);

    // 4. The tail. `exit_instr` was written by the exit's own mini-stub.
    // The row reads its reason from `exit_reason`, so `.exit_side` is
    // written before the append.
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
    // Doc 56 Phase 6: the silent switch, once the slab is coherent at `P`
    // and `completed` is written (the silent path's exhausted return
    // reads both). The silent path never writes `exit_reason`, so a child
    // it jumps into runs under the wrapper's `.normal`. The check clobbers
    // rax and the flags; the reporting tail below reloads rax.
    const silent: ?x64.Label = if (metadata_cell) |cell| blk: {
        const l = try a.label();
        const check_off = try emit.emitSilentCheck(a, cell, l);
        silent_out.* = .{ .check_off = check_off, .resume_off = a.code.items.len, .epilogue = l };
        break :blk l;
    } else null;
    try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_reason"), @intFromEnum(trace_exec.ExitReason.exit_side));
    try emit.emitLedgerAppend(a, trace_id, .exit_side);
    try a.movMemImm32(.rdx, @offsetOf(NativeResult, "final_trace_id"), @bitCast(trace_id));
    // Doc 56 Phase 5: the exit-side cell holds `shared_exit` (unarmed) or
    // the armed child's `ordinary_entry`. A full ledger turns an armed jump
    // into a yield (row `.yielded`, rax = shared_exit), exactly like every
    // other chain source.
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(target))));
    try a.movRegMem(.rax, .rax, 0);
    try emit.emitForcedYieldCheck(a, shared_exit);
    // Into a child: its later rows and exits read `exit_reason`, which
    // every ordinary exit leaves at the wrapper's `.normal` — restore it.
    // The runtime path (unarmed or yield) keeps `.exit_side`.
    const out = try a.label();
    try a.movRegImm64(.rcx, @bitCast(@as(u64, shared_exit)));
    try a.cmpRegReg(.rax, .rcx);
    try a.jcc(.e, out);
    try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_reason"), @intFromEnum(trace_exec.ExitReason.normal));
    a.bind(out);
    try a.jmpReg(.rax);
    // The out-of-line silent epilogue (`.exit_side` accounting; it jumps
    // through the published metadata's `slot`, the exit-side cell).
    if (silent) |l| {
        a.bind(l);
        try emit.emitSilentEpilogue(a, .exit_side, metadata_cell.?, shared_exit, trace_id);
    }
    return null;
}

/// Whether the snapshot restores carried slot `c.slot` from a value other
/// than its own entry load (which step 2's home flush already writes).
fn snapOverrides(snap_slots: []const SnapshotSlot, c: artifact.CarriedHome) bool {
    for (snap_slots) |ss| {
        if (ss.slot == c.slot) return ss.ref != c.ref;
    }
    return false;
}

/// Whether `ref` is the entry load of carried slot `slot` (its home is
/// flushed in step 2).
fn ownCarried(map: *const ExitLocMap, slot: u16, ref: usize) bool {
    for (map.carried) |c| {
        if (c.slot == slot and c.ref == ref) return true;
    }
    return false;
}

/// Where frame closure `ref` is at exit `gi`, before the adapter has written
/// anything: its place, or the slab slot its invariant load names (nothing in
/// the body writes one). Null when neither holds it. A closure is always a
/// load or a computed value: the recorder guards the callee it read.
fn closurePlace(t: *const Trace, map: *const ExitLocMap, ref: usize, gi: usize) ?Loc {
    if (t.instrs[ref].op == .konst) return null;
    const r = map.find(ref) orelse return null;
    if (r.invariant_slot != ExitLoc.NO_SLOT) return .{ .slab = r.invariant_slot };
    if (!r.holdsAt(gi)) return null;
    return placeOf(r);
}

fn placeOf(r: ExitLoc) ?Loc {
    return switch (r.tag) {
        .reg => .{ .reg = @enumFromInt(r.payload) },
        .xmm => .{ .xmm = @enumFromInt(r.payload) },
        .spill => .{ .spill = r.payload / 8 },
        .slab => .{ .slab = @intCast(r.payload) },
        .konst, .none => null,
    };
}

/// The kind a slot flush boxes a value with, or null when it cannot. The
/// precise materializer's set: `.native` is a raw `*GcHeader` like `.func`
/// and boxes as a heap ref.
/// Step 3a: the slot whose tag and payload `ss` restores as they are — when
/// its value is a load of an invariant slot (never written by the body)
/// other than `ss.slot`, of a kind no flush can box. Null otherwise.
fn copySource(t: *const Trace, map: *const ExitLocMap, ss: SnapshotSlot) ?u16 {
    if (t.instrs[ss.ref].op != .slot_load) return null;
    const r = map.find(ss.ref) orelse return null;
    if (r.invariant_slot == ExitLoc.NO_SLOT or r.invariant_slot == ss.slot) return null;
    if (flushKind(r.kind) != null) return null;
    return r.invariant_slot;
}

/// Copy slot `src`'s tag and payload into slot `dst` (rax, rcx).
fn copySlot(a: *x64.Assembler, src: u16, dst: u16) !void {
    try a.movzxRegMem8(.rcx, .rdi, src);
    try a.movByteMemReg(.rdi, dst, .rcx);
    try a.movRegMem(.rax, .rsi, @as(i32, src) * 8);
    try a.movMemReg(.rsi, @as(i32, dst) * 8, .rax);
}

/// One slot an adapter writes: a carried home (step 2) or a slot the exit
/// snapshot restores (step 3).
const SlotWrite = struct {
    slot: u16,
    src: union(enum) {
        /// Slot `copy`'s tag and payload, as they are.
        copy: u16,
        /// The same, staged: payload in frame cell `staged_copy`, tag in
        /// the next.
        staged_copy: u32,
        /// The trace constant of this pool index.
        konst: u32,
        /// A value boxed as `kind` from `loc`.
        flush: struct { kind: Kind, loc: Loc },
    },

    /// The slab slot this write reads, or null when it reads none.
    fn slabSource(w: SlotWrite) ?u16 {
        return switch (w.src) {
            .copy => |s| s,
            .flush => |fl| if (fl.loc == .slab) fl.loc.slab else null,
            .staged_copy, .konst => null,
        };
    }
};

/// Whether the slab-reading writes, run in order, would hand one of them a
/// slot an earlier one already wrote (`nativegen_restore`'s
/// `slabRowsCollide`).
fn slabWritesCollide(writes: []const SlotWrite) bool {
    for (writes, 0..) |w, i| {
        if (w.slabSource() == null) continue;
        for (writes[i + 1 ..]) |r| {
            if (r.slabSource()) |s| if (s == w.slot) return true;
        }
    }
    return false;
}

fn emitSlotWrite(a: *x64.Assembler, t: *const Trace, w: SlotWrite) !void {
    switch (w.src) {
        .copy => |src| try copySlot(a, src, w.slot),
        .staged_copy => |cell| {
            const disp: i32 = @as(i32, @intCast(cell)) * 8;
            try a.movRegMem(.rcx, .rsp, disp + 8);
            try a.movByteMemReg(.rdi, w.slot, .rcx);
            try a.movRegMem(.rax, .rsp, disp);
            try a.movMemReg(.rsi, @as(i32, w.slot) * 8, .rax);
        },
        .konst => |ki| {
            // The compile-time Value, as the precise materializer writes it
            // (heap constants are trace-rooted and never move).
            const v = t.consts[ki];
            try a.movByteMemImm(.rdi, @as(i32, w.slot), @intFromEnum(v.tag));
            try a.movRegImm64(.rax, @bitCast(v.payload.bits));
            try a.movMemReg(.rsi, @as(i32, w.slot) * 8, .rax);
        },
        .flush => |fl| try emit.flushSlot(a, @as(i32, w.slot), fl.kind, ngalloc.locToPlace(fl.loc)),
    }
}

fn flushKind(k: Kind) ?Kind {
    return switch (k) {
        .int, .bool, .float, .ptr, .heap, .func => k,
        .native => .heap,
        .none, .aref, .href, .boxed, .nil => null,
    };
}

test {
    _ = @import("nativegen_adapter_test.zig");
}
