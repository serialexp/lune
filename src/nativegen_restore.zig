//! Doc 89 §6.2 (Phase 2): the NATIVE GENERIC RESTORE of a trace whose exits
//! restore their own records (`TraceCode.restoresRecords`: a committed
//! trace, or a precise one, §6.17).
//!
//! Such an exit (`exit_attach.exitRestoresRecord`) resumes tier-0 at its
//! own record's pc instead of replaying the iteration from the anchor.
//! Natively the state is spread over registers, spill cells and the slab,
//! so the exit cannot just jump back to the runtime: it stores `completed`,
//! stamps its reason, appends its ledger row and jumps to the arena's
//! shared restore trampoline (`McodeArena.ensureRestoreTrampoline`). The
//! trampoline saves the allocatable registers (`ExitRegs`) and calls
//! `restoreExit`, which reads this page's `ExitRestoreDesc` and writes the
//! slab exactly as tier-1a's `materializeExitRecord` does, plus the carried
//! homes tier-1a never needs (its registers ARE the iteration-start state; a
//! native body keeps carried slots in machine homes):
//!   0. the closures of the record's inlined frames (doc 89 §6.18 D3a), into
//!      `NativeResult.exit_closures` for the consumer's frame push. They come
//!      first because they write nothing in the slab, while a callee window's
//!      row may overwrite the input slot a closure is read from;
//!   1. the sunk stores of EARLIER bytecodes (`appliesAtExit`; and of the
//!      exit's own at a `post` record, doc 89 §6.17 P3), in stream order;
//!   2. the rows: every carried home the record does not name, then the
//!      record's own slots. Rows that read the slab (a copy of an invariant
//!      slot, a value whose place is a slab cell) run first, so every read
//!      sees the slab the body left; when one of them writes a slot a
//!      later one reads (a swap), they are read together and then written,
//!      as the last of step 1's stores (`RestoreStoreOp.slab_moves`).
//!
//! `build` resolves every source at compile time, so nothing scans IR when
//! an exit fires. When any value cannot be named (not held at the exit, a
//! kind no flush can box, a register the trampoline does not save) `build`
//! returns null and the compile falls back to tier-1a, which restores the
//! same record from its own value array.
//!
//! A coherent record (doc 63 §5.2: a host op's) has an entry with no steps:
//! the slab already holds the state to resume with.
//!
//! A host call's PREFLUSH (doc 63 §5.5) is the same write without an exit:
//! the body calls the arena's preflush trampoline on a passing
//! `guard_native`, which runs `preflushRecord` over that guard's own entry
//! and returns with every register as it was.
//!
//! The descriptor is data owned by the `CompiledTrace` (`restore`); its
//! address is baked into the page's exit tails.

const std = @import("std");
const trace_ir = @import("trace_ir.zig");
const trace_code = @import("trace_code.zig");
const exit_attach = @import("trace_exit_attach.zig");
const value = @import("value.zig");
const table = @import("table.zig");
const artifact = @import("nativegen_artifact.zig");
const ngalloc = @import("nativegen_alloc.zig");
const exitloc = @import("nativegen_exitloc.zig");
const boundary = @import("nativegen_boundary.zig");
const mcode = @import("nativegen_mcode.zig");
const layout = @import("nativegen_layout.zig");

const Trace = trace_code.TraceCode;
const Kind = artifact.Kind;
const Alloc = ngalloc.Alloc;
const Place = ngalloc.Place;
const ExitLoc = artifact.ExitLoc;
const NativeResult = artifact.NativeResult;
const ExitRestoreDesc = artifact.ExitRestoreDesc;
const ExitRegs = artifact.ExitRegs;
const RestoreSrc = artifact.RestoreSrc;
const RestoreRow = artifact.RestoreRow;
const RestoreStore = artifact.RestoreStore;
const RestoreExit = artifact.RestoreExit;
const Value = value.Value;

comptime {
    // The trampoline pushes nine GPRs over fourteen XMM words; `restoreExit`
    // reads them through this layout and finds the body's frame right above.
    std.debug.assert(@sizeOf(ExitRegs) == FRAME_BYTES);
    std.debug.assert(FRAME_BYTES == mcode.McodeArena.RESTORE_FRAME_BYTES);
    std.debug.assert(@offsetOf(ExitRegs, "r15") == 14 * 8);
    std.debug.assert(@offsetOf(ExitRegs, "rbp") == 22 * 8);
    std.debug.assert(@sizeOf(artifact.RestoreSrc) == 8);
}

/// The bytes the restore trampoline puts below the body's frame: the saved
/// XMM words, then the saved GPRs (`ExitRegs`).
pub const FRAME_BYTES: u32 = 184;

/// The GPRs the trampoline saves (the allocator's whole GPR pool: rbp and
/// r8–r15). Bit `n` is register number `n`.
pub const SAVED_GPRS: u16 = (1 << 5) | 0xFF00;
/// The XMMs the trampoline saves: xmm2..xmm15 (the allocator's pool; xmm0/1
/// are the emitters' scratch pair).
pub const FIRST_SAVED_XMM: u32 = 2;

/// Whether exit `gi` of `t` restores natively (doc 89 §6.2): the trace is
/// committed, the exit names its own record, that record does work past the
/// iteration start, and lowering emits the exit in the body. Every other
/// exit of a committed trace is the ordinary entry-replay exit.
pub fn committedExit(t: *const Trace, kinds: []const Kind, alloc: *const Alloc, gi: usize) bool {
    return ngalloc.committedExit(t, kinds, alloc.slots, alloc.slot_id_of_ref, gi);
}

pub const BuildError = std.mem.Allocator.Error || error{
    /// Some exit's state cannot be named natively (a value not held at
    /// the exit, a kind no flush can box, a register the trampoline does
    /// not save). The trace runs on tier-1a.
    Unrestorable,
};

/// Build the restore descriptor of record-restoring trace `t`, compiled
/// with allocation `alloc` (the exit view: a given-up ABI register's value
/// is in its shadow cell, as the stub head reloaded the register). Null
/// when no exit restores natively (every exit is an ordinary deopt).
pub fn build(gpa: std.mem.Allocator, t: *const Trace, kinds: []const Kind, alloc: *const Alloc) BuildError!?*ExitRestoreDesc {
    std.debug.assert(t.restoresRecords());
    // `commitVerdict` refuses glue traces (rule 1), so no boxed
    // pass-through ever reaches here. A peeled trace's steady-φ slots flush
    // from their steady homes, as the deopt flush does (§6.14).
    std.debug.assert(!t.isGlue());
    var b: Builder = .{ .gpa = gpa, .t = t, .kinds = kinds, .alloc = alloc };
    defer b.deinitScratch();
    const ok = b.run() catch |e| {
        b.deinitOut();
        return e;
    };
    if (!ok or b.exits.items.len == 0) {
        b.deinitOut();
        return if (ok) null else error.Unrestorable;
    }
    return try b.finish();
}

/// The C-ABI restore the trampoline calls (doc 89 §6.2). `regs` is the
/// trampoline's save area; `spill` is the body's frame (`[rsp + i*8]` at the
/// exit). Writes the exit's record id; the tail already stamped
/// `completed`, `exit_reason`, the ledger row and `final_trace_id`, and
/// `runtime_error` is the raise stub's status or `initResult`'s zero.
pub fn restoreExit(
    tags: [*]u8,
    payloads: [*]u64,
    result: *NativeResult,
    desc: *const ExitRestoreDesc,
    regs: *const ExitRegs,
    spill: [*]const u64,
) callconv(.c) void {
    const ei = result.snapshot_id; // RestoreTail.stamp, not yet the public id
    const e = desc.exits[ei];
    if (std.debug.runtime_safety) std.debug.assert(e.exit_instr == result.exit_instr);
    desc.fired[ei] +%= 1;
    result.snapshot_id = e.snap;
    const env: Env = .{ .tags = tags, .payloads = payloads, .desc = desc, .regs = regs, .spill = spill };
    // Before every slab write (module doc, step 0).
    if (e.closures_len != 0) result.closures_set = 1;
    for (desc.closures[e.closures_begin..][0..e.closures_len], result.exit_closures[0..e.closures_len]) |s, *c| {
        c.* = @intFromPtr(env.rowVal(s).asHeap());
    }
    for (desc.store_refs[e.stores_begin..][0..e.stores_len]) |si| applyStore(desc.stores[si], env);
    applyRows(e, env);
}

/// The C-ABI preflush the arena's preflush trampoline calls (doc 63 §5.5,
/// doc 89 §6.17): write entry `ei` of `desc` (a `guard_native`'s, baked by
/// the body) to the slab, as its exit would, and report nothing: the trace
/// goes on. `regs` and `spill` are as `restoreExit`'s. The entry is rows
/// only: a precise trace sinks no store (`TraceCode.no_sunk_stores`), and
/// the builder refuses a page whose preflush entry needs a parallel move
/// (`preflushKeepsSlabReads`). That also leaves `applyStore` with the one
/// caller it is inlined into.
pub fn preflushRecord(
    tags: [*]u8,
    payloads: [*]u64,
    desc: *const ExitRestoreDesc,
    ei: usize,
    regs: *const ExitRegs,
    spill: [*]const u64,
) callconv(.c) void {
    const e = desc.exits[ei];
    std.debug.assert(e.stores_len == 0 and e.closures_len == 0);
    applyRows(e, .{ .tags = tags, .payloads = payloads, .desc = desc, .regs = regs, .spill = spill });
}

/// One entry's rows, in order.
inline fn applyRows(e: RestoreExit, env: Env) void {
    const desc = env.desc;
    for (desc.rows[e.rows_begin..][0..e.rows_len]) |r| {
        if (r.src.place == .copy) {
            env.tags[r.slot] = env.tags[r.src.aux];
            env.payloads[r.slot] = env.payloads[r.src.aux];
        } else {
            env.tags[r.slot] = r.src.tag;
            env.payloads[r.slot] = env.word(r.src);
        }
    }
}

/// A parallel move over the slab (`RestoreStoreOp.slab_moves`): read
/// every row, then write.
inline fn slabMoves(env: Env, moves: []const RestoreRow) void {
    const scratch_tags = env.desc.scratch_tags[0..moves.len];
    const scratch_payloads = env.desc.scratch_payloads[0..moves.len];
    for (moves, scratch_tags, scratch_payloads) |r, *tag, *payload| {
        tag.* = if (r.src.place == .copy) env.tags[r.src.aux] else r.src.tag;
        payload.* = env.payloads[r.src.aux];
    }
    for (moves, scratch_tags, scratch_payloads) |r, tag, payload| {
        env.tags[r.slot] = tag;
        env.payloads[r.slot] = payload;
    }
}

/// What a source reads from.
const Env = struct {
    tags: [*]u8,
    payloads: [*]u64,
    desc: *const ExitRestoreDesc,
    regs: *const ExitRegs,
    spill: [*]const u64,

    fn word(self: Env, s: RestoreSrc) u64 {
        return switch (s.place) {
            .reg => self.regs.gpr(s.aux),
            .xmm => self.regs.xmm[s.aux - FIRST_SAVED_XMM],
            .spill => self.spill[s.aux],
            .payload => self.payloads[s.aux],
            .konst => self.desc.konst[s.aux],
            .copy => unreachable, // a row form, never an operand
        };
    }

    fn val(self: Env, s: RestoreSrc) Value {
        return .{ .tag = @enumFromInt(s.tag), .payload = .{ .bits = self.word(s) } };
    }

    /// The value a row's source names, `.copy` included.
    fn rowVal(self: Env, s: RestoreSrc) Value {
        if (s.place != .copy) return self.val(s);
        return .{ .tag = @enumFromInt(self.tags[s.aux]), .payload = .{ .bits = self.payloads[s.aux] } };
    }
};

/// One sunk store, exactly as the body's emitter would have written it
/// (and as tier-1a's `applySunkStore` does).
fn applyStore(st: RestoreStore, env: Env) void {
    switch (st.op) {
        .astore => {
            const tbl = table.Table.fromHeader(@ptrFromInt(env.word(st.srcs[0])));
            tbl.array.setInLane(@intCast(env.word(st.srcs[1])), env.val(st.srcs[2]));
        },
        .cell => {
            // Tag and payload only, as `emitHStore` writes them: the padding
            // bytes stay as they are.
            const cell: *Value = @ptrFromInt(env.word(st.srcs[0]));
            const v = env.val(st.srcs[1]);
            cell.tag = v.tag;
            cell.payload = v.payload;
        },
        .gstore => {
            const tbl = table.Table.fromHeader(@ptrFromInt(env.word(st.srcs[0])));
            const row: usize = @intCast(env.word(st.srcs[1]));
            const col: usize = @intCast(@as(i64, @bitCast(env.word(st.srcs[2]))) - 1);
            tbl.array.gridSet(row, col, env.val(st.srcs[3]));
        },
        .slab_moves => slabMoves(env, env.desc.rows[st.srcs[0].aux..][0..st.srcs[1].aux]),
    }
}

/// A row before ordering: whether it reads the slab decides its group.
fn readsSlab(s: RestoreSrc) bool {
    return s.place == .copy or s.place == .payload;
}

/// Doc 89 §6.17: whether the entries flagged in `preflush` (a host call's
/// `guard_native` entries, written to the slab while the trace runs on)
/// leave every later read of the slab reading what the body left. A value
/// no home holds is read from its slab slot, which is sound only while
/// nothing has written that slot since entry; an exit ends the run, a
/// preflush does not, so its second firing, or an exit after it, would
/// read the preflushed value for the entry one. Refused, then:
///   - a row of `rows` (the entries' own and the parallel moves') that
///     reads a slot a preflush entry writes;
///   - a preflush entry with a store (a parallel move reads what it
///     writes);
///   - a preflush entry that writes one of `untouched`, the slots the page
///     treats as never written (the allocator's invariant class: a record
///     naming one from its own load is skipped, on that ground);
///   - any sunk store in `stores`, whose operands may read the slab
///     (a host trace is precise and sinks none).
/// A slot the trace does write is carried and read from its home, so no
/// recorded host trace is refused.
pub fn preflushKeepsSlabReads(
    gpa: std.mem.Allocator,
    exits: []const RestoreExit,
    preflush: []const bool,
    rows: []const RestoreRow,
    stores: []const RestoreStore,
    untouched: []const u16,
) std.mem.Allocator.Error!bool {
    var slots: u32 = 0;
    var any = false;
    for (exits, preflush) |e, pre| {
        if (!pre) continue;
        any = true;
        if (e.stores_len != 0) return false;
        for (rows[e.rows_begin..][0..e.rows_len]) |w| slots = @max(slots, w.slot + 1);
    }
    if (!any) return true;
    for (stores) |st| if (st.op != .slab_moves) return false;
    if (slots == 0) return true;
    var written = try std.DynamicBitSetUnmanaged.initEmpty(gpa, slots);
    defer written.deinit(gpa);
    for (exits, preflush) |e, pre| {
        if (!pre) continue;
        for (rows[e.rows_begin..][0..e.rows_len]) |w| written.set(w.slot);
    }
    for (rows) |r| {
        if (readsSlab(r.src) and r.src.aux < slots and written.isSet(r.src.aux)) return false;
    }
    for (untouched) |slot| {
        if (slot < slots and written.isSet(slot)) return false;
    }
    return true;
}

const Builder = struct {
    gpa: std.mem.Allocator,
    t: *const Trace,
    kinds: []const Kind,
    alloc: *const Alloc,

    exits: std.ArrayListUnmanaged(RestoreExit) = .empty,
    rows: std.ArrayListUnmanaged(RestoreRow) = .empty,
    store_refs: std.ArrayListUnmanaged(u32) = .empty,
    stores: std.ArrayListUnmanaged(RestoreStore) = .empty,
    closures: std.ArrayListUnmanaged(RestoreSrc) = .empty,
    konst: std.ArrayListUnmanaged(u64) = .empty,

    /// The carried homes an exit may write (`ngalloc.carriedHomeRow` picks
    /// per exit), and per row the slot id whose home it reads.
    carried: std.ArrayListUnmanaged(RestoreRow) = .empty,
    carried_src: std.ArrayListUnmanaged(u32) = .empty,
    /// The flush-store instructions, and per instruction the `stores` index
    /// its descriptor got (`NO_STORE` until first used).
    flush_stores: exit_attach.OrdIndex = .{},
    store_of: []u32 = &.{},
    /// One exit's rows before ordering.
    pending: std.ArrayListUnmanaged(RestoreRow) = .empty,
    /// The slots the current exit's record names.
    named: std.ArrayListUnmanaged(u32) = .empty,
    /// The longest `RestoreStoreOp.slab_moves` so far: the scratch size.
    max_slab_moves: u32 = 0,

    const NO_STORE = std.math.maxInt(u32);

    fn deinitScratch(self: *Builder) void {
        self.carried.deinit(self.gpa);
        self.carried_src.deinit(self.gpa);
        self.flush_stores.deinit(self.gpa);
        if (self.store_of.len != 0) self.gpa.free(self.store_of);
        self.pending.deinit(self.gpa);
        self.named.deinit(self.gpa);
    }

    fn deinitOut(self: *Builder) void {
        self.exits.deinit(self.gpa);
        self.rows.deinit(self.gpa);
        self.store_refs.deinit(self.gpa);
        self.stores.deinit(self.gpa);
        self.closures.deinit(self.gpa);
        self.konst.deinit(self.gpa);
    }

    fn finish(self: *Builder) std.mem.Allocator.Error!*ExitRestoreDesc {
        // A list `toOwnedSlice` already emptied frees nothing, so after a
        // failure part way `d` and the lists each free their own half.
        errdefer self.deinitOut();
        const d = try self.gpa.create(ExitRestoreDesc);
        d.* = .{};
        errdefer d.destroy(self.gpa);
        d.exits = try self.exits.toOwnedSlice(self.gpa);
        d.rows = try self.rows.toOwnedSlice(self.gpa);
        d.store_refs = try self.store_refs.toOwnedSlice(self.gpa);
        d.stores = try self.stores.toOwnedSlice(self.gpa);
        d.closures = try self.closures.toOwnedSlice(self.gpa);
        d.konst = try self.konst.toOwnedSlice(self.gpa);
        d.fired = try self.gpa.alloc(u64, d.exits.len);
        @memset(d.fired, 0);
        d.scratch_tags = try self.gpa.alloc(u8, self.max_slab_moves);
        d.scratch_payloads = try self.gpa.alloc(u64, self.max_slab_moves);
        return d;
    }

    /// False when some exit cannot be restored natively.
    fn run(self: *Builder) std.mem.Allocator.Error!bool {
        const t = self.t;
        const n = t.instrs.len;
        if (!try self.collectCarried()) return false;
        self.flush_stores = try exit_attach.flushStores(self.gpa, t);
        self.store_of = try self.gpa.alloc(u32, n);
        @memset(self.store_of, NO_STORE);
        for (0..n) |gi| {
            if (!committedExit(t, self.kinds, self.alloc, gi)) continue;
            if (!try self.addExit(gi)) return false;
        }
        if (t.host_sites.len == 0) return true;
        // A host trace is precise and inlines no call. Its preflush check
        // below covers rows only, so a closure source fails closed.
        if (self.closures.items.len != 0) return false;
        // The body calls the preflush with each `guard_native`'s entry.
        const preflush = try self.gpa.alloc(bool, self.exits.items.len);
        defer self.gpa.free(preflush);
        for (self.exits.items, preflush) |e, *pre| pre.* = t.instrs[e.exit_instr].op == .guard_native;
        var untouched: std.ArrayListUnmanaged(u16) = .empty;
        defer untouched.deinit(self.gpa);
        for (self.alloc.slots) |s| {
            if (s.class == .invariant) try untouched.append(self.gpa, s.slot);
        }
        return preflushKeepsSlabReads(self.gpa, self.exits.items, preflush, self.rows.items, self.stores.items, untouched.items);
    }

    /// The carried writes the ordinary deopt flush performs
    /// (`boundary.forEachExitWrite(.carried)`, what `deopt_exit` emits).
    fn collectCarried(self: *Builder) std.mem.Allocator.Error!bool {
        const Sink = struct {
            b: *Builder,
            ok: *bool,
            pub fn write(s: @This(), w: boundary.Write) std.mem.Allocator.Error!void {
                if (!s.ok.*) return;
                if (w.kind == .boxed) {
                    s.ok.* = false;
                    return;
                }
                var src = (try s.b.placeSrc(w.place)) orelse {
                    s.ok.* = false;
                    return;
                };
                src.tag = boundary.flushTag(w.kind);
                try s.b.carried.append(s.b.gpa, .{ .slot = w.slot, .src = src });
            }
        };
        var ok = true;
        try boundary.forEachExitWrite(self.t, self.kinds, self.alloc, .carried, 0, Sink{ .b = self, .ok = &ok });
        if (!ok) return false;
        for (self.carried.items) |c| {
            const src = self.carriedSourceOf(@intCast(c.slot)) orelse unreachable; // `carriedWrites` wrote it
            try self.carried_src.append(self.gpa, @intCast(src));
        }
        return true;
    }

    /// The slot id whose home carried row `slot` reads (`ngalloc.carriedRowSource`).
    fn carriedSourceOf(self: *const Builder, slot: u16) ?usize {
        for (self.alloc.slots, 0..) |s, sid| {
            if (s.slot == slot) return ngalloc.carriedRowSource(self.alloc.slots, sid);
        }
        return null;
    }

    fn addExit(self: *Builder, gi: usize) std.mem.Allocator.Error!bool {
        const t = self.t;
        const ins = t.instrs[gi];
        const si = ins.snap;
        std.debug.assert(si != 0);
        const rec = t.exit_snapshots[si - 1];
        const snap_slots = t.exit_snapshot_slots[rec.slots_begin..][0..rec.slots_len];
        if (rec.coherent) {
            // Doc 63 §5.2: nothing to write (module doc).
            std.debug.assert(rec.slots_len == 0 and rec.frames_len == 0);
            try self.exits.append(self.gpa, .{
                .exit_instr = @intCast(gi),
                .snap = si,
                .rows_begin = @intCast(self.rows.items.len),
                .rows_len = 0,
                .stores_begin = @intCast(self.store_refs.items.len),
                .stores_len = 0,
            });
            return true;
        }

        // 0. The inlined frames' closures (doc 89 §6.18 D3a).
        const frames = t.exit_frames[rec.frames_begin..][0..rec.frames_len];
        const closures_begin: u32 = @intCast(self.closures.items.len);
        for (frames) |f| {
            const src = (try self.refSrc(f.closure, gi)) orelse return false;
            // A copy takes the slab's own tag; every other source states it.
            if (src.place != .copy and src.tag != layout.TAG_HEAP) return false;
            try self.closures.append(self.gpa, src);
        }

        // 1. The stores of earlier bytecodes (and of the exit's own at a
        //    `post` record, `appliesAtExit`), in stream order.
        const stores_begin: u32 = @intCast(self.store_refs.items.len);
        var applied = self.flush_stores.applied(t, gi, si);
        while (applied.next()) |e| {
            const idx = (try self.storeOf(e)) orelse return false;
            if (!self.storeHeldAt(e, gi)) return false;
            try self.store_refs.append(self.gpa, idx);
        }

        // 2. The record's slots, from the anchor base to the innermost
        //    window's end: the slab `guard_room` proved is there.
        self.pending.clearRetainingCapacity();
        self.named.clearRetainingCapacity();
        const extent = rec.slabExtent(t.exit_frames);
        for (snap_slots) |ss| {
            if (ss.slot >= extent) return false;
            const ref: usize = ss.ref;
            if (ref < gi and t.instrs[ref].op == .slot_load and self.carriedLoad(ss.slot) == @as(i32, @intCast(ref))) {
                // The entry load of the slot's own home (an alias's: its
                // index's): the carried row writes it.
                continue;
            }
            const src = (try self.refSrc(ref, gi)) orelse return false;
            try self.named.append(self.gpa, ss.slot);
            // An invariant slot restored from its own load is current.
            if (src.place == .copy and src.aux == ss.slot) continue;
            try self.pending.append(self.gpa, .{ .slot = ss.slot, .src = src });
        }
        // The carried homes the exit writes (§6.4 steps 2–3) come before its
        // own slots (with distinct slots the order only matters for the
        // slab-reading group below). A peeled trace's pre-roll exit writes
        // none (§6.14): every home still holds its entry value, which the
        // slab has, and the steady homes are not seeded yet.
        var carried_rows: usize = 0;
        const pre_roll = t.peeled and !t.isPeelBodyExit(gi);
        for (self.carried.items, self.carried_src.items) |c, src| {
            if (pre_roll) break;
            const s = self.alloc.slots[src];
            if (!ngalloc.carriedHomeRow(t, si, @intCast(c.slot), s.load_ref)) continue;
            std.debug.assert(std.mem.indexOfScalar(u32, self.named.items, c.slot) == null);
            // The allocator updates a home in place only after every exit
            // that reads it (`carriedHomeRow` gates the update too).
            if (s.coalesced and s.store_ref >= 0 and gi >= @as(usize, @intCast(s.store_ref))) {
                if (std.debug.runtime_safety) unreachable;
                return false;
            }
            try self.pending.insert(self.gpa, carried_rows, c);
            carried_rows += 1;
        }

        // Rows that read the slab first, so they see what the body left.
        var rows_begin: u32 = @intCast(self.rows.items.len);
        for (self.pending.items) |r| if (readsSlab(r.src)) try self.rows.append(self.gpa, r);
        const slab_rows = self.rows.items[rows_begin..];
        if (slabRowsCollide(slab_rows)) {
            // They become one parallel move, the last of the exit's
            // stores, and leave its row span.
            const n: u32 = @intCast(slab_rows.len);
            var st: RestoreStore = .{ .op = .slab_moves, .srcs = @splat(.{ .place = .konst, .aux = 0 }) };
            st.srcs[0].aux = rows_begin;
            st.srcs[1].aux = n;
            try self.stores.append(self.gpa, st);
            try self.store_refs.append(self.gpa, @intCast(self.stores.items.len - 1));
            self.max_slab_moves = @max(self.max_slab_moves, n);
            rows_begin += n;
        }
        for (self.pending.items) |r| if (!readsSlab(r.src)) try self.rows.append(self.gpa, r);

        try self.exits.append(self.gpa, .{
            .exit_instr = @intCast(gi),
            .snap = si,
            .rows_begin = rows_begin,
            .rows_len = @as(u32, @intCast(self.rows.items.len)) - rows_begin,
            .stores_begin = stores_begin,
            .stores_len = @as(u32, @intCast(self.store_refs.items.len)) - stores_begin,
            .closures_begin = closures_begin,
            .closures_len = rec.frames_len,
        });
        return true;
    }

    /// Where exit `gi` reads the whole value of `ref`, tag included: a
    /// record slot's or a frame closure's. Null when the body does not hold
    /// it there or no slot can box it.
    fn refSrc(self: *Builder, ref: usize, gi: usize) std.mem.Allocator.Error!?RestoreSrc {
        if (ref >= gi) return null; // `refsDefinedAt`: never for a valid record
        const t = self.t;
        const ins = t.instrs[ref];
        if (ins.op == .konst) return try self.konstSrc(t.consts[@intCast(ins.aux)]);
        if (ins.op == .slot_load) {
            const sid = self.alloc.slot_id_of_ref[ref];
            if (sid >= 0) {
                const s = self.alloc.slots[@intCast(sid)];
                // Nothing in the body writes an invariant slot, so its slab
                // holds the loaded value, tag and all.
                if (s.class == .invariant) return .{ .place = .copy, .aux = s.slot };
                // Doc 57: a home-less pinned slot. The prologue proved its
                // exact Value.
                if (s.pin_only) return try self.konstSrc(ngalloc.pinnedValue(s));
            }
        }
        // A proven nil has no place to read: the source is the value.
        if (self.kinds[ref] == .nil) return try self.konstSrc(Value.nil());
        const r = exitloc.valueRow(t, self.kinds, self.alloc, ref);
        if (!r.holdsAt(gi)) return null;
        const fk = flushKind(r.kind) orelse return null;
        var src = locSrc(r) orelse return null;
        src.tag = boundary.flushTag(fk);
        return src;
    }

    fn konstSrc(self: *Builder, v: Value) std.mem.Allocator.Error!RestoreSrc {
        return .{ .place = .konst, .tag = @intFromEnum(v.tag), .aux = try self.pushKonst(v.payload.bits) };
    }

    /// Whether running slab-reading `rows` in order would hand some row a
    /// slot an earlier row already wrote: the record permutes values the
    /// body left in the slab (`t, u = u, t` on a one-pass trace, where
    /// both are entry values no home holds). Such rows are one parallel
    /// move (`RestoreStoreOp.slab_moves`).
    fn slabRowsCollide(rows: []const RestoreRow) bool {
        for (rows, 0..) |w, i| {
            for (rows[i + 1 ..]) |r| if (r.src.aux == w.slot) return true;
        }
        return false;
    }

    /// The entry load of the home carried row `slot` reads, or -1 when
    /// `slot` writes no carried row.
    fn carriedLoad(self: *const Builder, slot: u16) i32 {
        for (self.carried.items, self.carried_src.items) |c, src| {
            if (c.slot == slot) return self.alloc.slots[src].load_ref;
        }
        return -1;
    }

    fn pushKonst(self: *Builder, bits: u64) std.mem.Allocator.Error!u32 {
        try self.konst.append(self.gpa, bits);
        return @intCast(self.konst.items.len - 1);
    }

    /// The `stores` index of flush store `e`'s descriptor, built on first
    /// use. Null when an operand has no place at all.
    fn storeOf(self: *Builder, e: usize) std.mem.Allocator.Error!?u32 {
        if (self.store_of[e] != NO_STORE) return self.store_of[e];
        const t = self.t;
        const ins = t.instrs[e];
        var st: RestoreStore = .{ .op = undefined, .srcs = undefined };
        for (&st.srcs) |*s| s.* = .{ .place = .konst, .aux = 0 };
        switch (ins.op) {
            .astore => {
                const ar = t.instrs[ins.a];
                st.op = .astore;
                st.srcs[0] = (try self.operandSrc(ar.a, false)) orelse return null;
                st.srcs[1] = (try self.operandSrc(ins.a, false)) orelse return null;
                st.srcs[2] = (try self.operandSrc(ins.b, true)) orelse return null;
            },
            .hstore, .ustore => {
                st.op = .cell;
                st.srcs[0] = (try self.operandSrc(ins.a, false)) orelse return null;
                st.srcs[1] = (try self.operandSrc(ins.b, true)) orelse return null;
            },
            .gstore => {
                const gcell = t.instrs[ins.a];
                const garow = t.instrs[gcell.a];
                st.op = .gstore;
                st.srcs[0] = (try self.operandSrc(garow.a, false)) orelse return null;
                st.srcs[1] = (try self.operandSrc(gcell.a, false)) orelse return null;
                st.srcs[2] = (try self.operandSrc(gcell.b, false)) orelse return null;
                st.srcs[3] = (try self.operandSrc(ins.b, true)) orelse return null;
            },
            else => unreachable, // `appliesAtExit` admits only the four flush stores
        }
        try self.stores.append(self.gpa, st);
        const idx: u32 = @intCast(self.stores.items.len - 1);
        self.store_of[e] = idx;
        return idx;
    }

    /// The operand refs of flush store `e`, as `storeOf` reads them.
    fn storeRefs(t: *const Trace, e: usize, out: *[4]usize) []const usize {
        const ins = t.instrs[e];
        switch (ins.op) {
            .astore => {
                out.* = .{ t.instrs[ins.a].a, ins.a, ins.b, 0 };
                return out[0..3];
            },
            .hstore, .ustore => {
                out.* = .{ ins.a, ins.b, 0, 0 };
                return out[0..2];
            },
            .gstore => {
                const gcell = t.instrs[ins.a];
                out.* = .{ t.instrs[gcell.a].a, gcell.a, gcell.b, ins.b };
                return out[0..4];
            },
            else => unreachable,
        }
    }

    /// Whether every operand flush store `e` reads is held at exit `gi`.
    fn storeHeldAt(self: *const Builder, e: usize, gi: usize) bool {
        var buf: [4]usize = undefined;
        for (storeRefs(self.t, e, &buf)) |ref| {
            if (self.rebuilt(ref)) continue;
            if (!exitloc.valueRow(self.t, self.kinds, self.alloc, ref).holdsAt(gi)) return false;
        }
        return true;
    }

    /// An operand the descriptor rebuilds rather than reads from the body:
    /// a constant, a `uref`'s seed slot, a const-key `aref`'s index.
    fn rebuilt(self: *const Builder, ref: usize) bool {
        const op = self.t.instrs[ref].op;
        return op == .konst or op == .uref or self.alloc.arefImm(ref) != null;
    }

    /// Where a store reads operand `ref`. A stored value (`is_value`) carries
    /// the tag its kind boxes with; addresses, indices and tables carry 0.
    fn operandSrc(self: *Builder, ref: usize, is_value: bool) std.mem.Allocator.Error!?RestoreSrc {
        const t = self.t;
        const ins = t.instrs[ref];
        switch (ins.op) {
            .konst => {
                const v = t.consts[@intCast(ins.aux)];
                const k = try self.pushKonst(v.payload.bits);
                return .{ .place = .konst, .tag = if (is_value) @intFromEnum(v.tag) else 0, .aux = k };
            },
            // The seed slot the entry wrote the cell pointer to; no body
            // code and no earlier restore step writes it.
            .uref => return .{ .place = .payload, .aux = @intCast(ins.aux) },
            else => {},
        }
        if (self.alloc.arefImm(ref)) |k| {
            return .{ .place = .konst, .aux = try self.pushKonst(k) };
        }
        const r = exitloc.valueRow(t, self.kinds, self.alloc, ref);
        var src = locSrc(r) orelse return null;
        if (is_value) {
            // The store emitters box by the IR value's own kind.
            const fk = flushKind(r.ir_kind) orelse return null;
            src.tag = boundary.flushTag(fk);
        }
        return src;
    }

    /// A carried home's `Place` as a source.
    fn placeSrc(self: *Builder, p: Place) std.mem.Allocator.Error!?RestoreSrc {
        return switch (p) {
            .reg => |r| gprSrc(@intFromEnum(r)),
            .xmm => |r| xmmSrc(@intFromEnum(r)),
            .mem => |m| memSrc(m),
            .imm => |v| .{ .place = .konst, .aux = try self.pushKonst(@bitCast(@as(i64, v))) },
            .fk => |bits| .{ .place = .konst, .aux = try self.pushKonst(bits) },
        };
    }
};

/// An exit-location-map row's place as a source (no tag yet).
fn locSrc(r: ExitLoc) ?RestoreSrc {
    return switch (r.tag) {
        .reg => gprSrc(r.payload),
        .xmm => xmmSrc(r.payload),
        .spill => .{ .place = .spill, .aux = r.payload / 8 },
        .slab => .{ .place = .payload, .aux = r.payload },
        // A row's `.konst` is the snapshot path's; it never reaches here.
        .konst, .none => null,
    };
}

fn gprSrc(reg: u32) ?RestoreSrc {
    if (reg >= 16 or (SAVED_GPRS >> @intCast(reg)) & 1 == 0) return null;
    return .{ .place = .reg, .aux = reg };
}

fn xmmSrc(reg: u32) ?RestoreSrc {
    if (reg < FIRST_SAVED_XMM or reg >= 16) return null;
    return .{ .place = .xmm, .aux = reg };
}

fn memSrc(m: Place.Mem) ?RestoreSrc {
    if (m.disp < 0 or @rem(m.disp, 8) != 0) return null;
    const cell: u32 = @intCast(@divExact(m.disp, 8));
    return switch (m.base) {
        .rsp => .{ .place = .spill, .aux = cell },
        .rsi => .{ .place = .payload, .aux = cell },
        else => null,
    };
}

/// The kind a slot flush boxes a value with, or null when it cannot (the
/// exit adapter's set: `.native` is a raw `*GcHeader` and boxes as a heap
/// ref).
fn flushKind(k: Kind) ?Kind {
    return switch (k) {
        .int, .bool, .float, .ptr, .heap, .func => k,
        .native => .heap,
        .none, .aref, .href, .boxed, .nil => null,
    };
}

test {
    _ = @import("nativegen_restore_test.zig");
}
