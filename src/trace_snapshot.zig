//! Exit records (doc 45 D2, doc 56 §4.2, doc 89) — executor-independent
//! types, ownership, admission budgets, validation and pure ref remapping.
//!
//! A `Snapshot` describes the register state of the trace anchor's CURRENT
//! physical activation at one guest-bytecode boundary: `resume_pc` is the
//! guest PC to resume at, and `slots_begin/slots_len` name a vector of
//! `SnapshotSlot`s in the trace's flat `exit_snapshot_slots` array. The
//! vector is SPARSE: the slots the recording had written at the boundary
//! (and that tier-0 may still read from the resume pc), ascending. Every
//! other slot is where its executor left it: in the slab, or in a carried
//! home the native restore writes (doc 89 §6.4).
//!
//! Ownership: `TraceCode` owns both arrays (`exit_snapshots`,
//! `exit_snapshot_slots`), freed in its deinit and every candidate error
//! path. The recorder builds them through `Builder` — allocator-injected
//! reusable scratch (Z-4), reset between recordings, NO per-iteration
//! allocation, and deterministic admission budgets that depend only on the
//! recorded maps (never available memory or addresses). Exceeding a budget
//! is `error.SnapshotLimit`: an ordinary recording then leaves the exit
//! without a record, a precise one aborts with its `snapshot_limit` reason
//! (doc 89 §6.17: its records are mandatory).
//!
//! `IrInstr.snap` uses 0 for an entry-state exit; POSITIVE values are
//! one-based indexes into `TraceCode.exit_snapshots`.
//!
//! Doc 63 §5.2 adds a second form, COHERENT: an empty vector that means
//! "the slab is already the truth". A host call's exits use it after the
//! call, when the callback may have changed the window; restoring the
//! pre-call values would overwrite those changes. Executors write nothing
//! for a coherent record (not even carried homes: the preflush before the
//! call wrote them), and finalize confines it to the host-call ops.

const std = @import("std");
const trace_ir = @import("trace_ir.zig");
const bytecode = @import("bytecode.zig");
const code = @import("trace_code.zig");

pub const Ref = trace_ir.Ref;
pub const SnapIdx = trace_ir.SnapIdx;

/// How a trace's guard failures restore guest state (doc 45 D2).
/// `entry_replay` is the legacy contract: re-run the iteration from the
/// trace-entry keyframe (sound only while every recorded effect is
/// replay-idempotent).
/// `committed` (doc 89 §6.1) is LuaJIT's contract:
/// every body exit names its own sparse exit snapshot (`IrInstr.snap`, one-
/// based into `TraceCode.exit_snapshots`) and resumes at that snapshot's
/// `resume_pc` with the state tier-0 has there; nothing is replayed. An
/// exit with `snap == 0` on a committed trace is an entry-state exit (the
/// prologue, a guard `tropt` hoisted into the preheader, or an exit merged
/// to the iteration start): nothing of the iteration ran, so resuming at
/// the anchor is exact. A trace recorded with its effects in guest order
/// (doc 45's precise recording: table allocation, general stores, host
/// calls, which must EXECUTE ONCE) is a committed trace with
/// `TraceCode.inline_effects` (doc 89 §6.17 P2).
/// 1 was doc 45's `precise` mode, retired at wire v9 and not reused.
pub const DeoptMode = enum(u8) { entry_replay = 0, committed = 2 };

/// Tier-0 push image at an inlined bytecode boundary (doc 89 §6.18).
/// Serialize only stable proto ids and IR refs. The borrowed proto lives
/// with the chunk, like the anchor, and is used for liveness, never identity.
pub const FrameRecord = struct {
    proto_id: u32,
    proto: ?*const bytecode.Proto = null,
    base_off: u32,
    caller_pc: u32,
    closure: Ref,
    ret_dest: u16,
    ret_count: u16,
    protect: enum(u8) { none, pcall, xpcall } = .none,
    cont: enum(u8) { none, finish_op } = .none,
    phase: u1 = 0,
};

pub const max_frames = @import("trace_types.zig").MAX_INLINE_DEPTH;

/// Doc 89 §6.19 E1: the state a side trace that starts inside inlined frames
/// is entered in: the leaf resume pc and the frames open there, outermost
/// first. Everything that tells two entry states apart, and nothing else: a
/// frame's `closure` belongs to one run and is 0 here. Empty for a trace that
/// starts in its root's own frame.
pub const EntryFrames = struct {
    /// The pc of the innermost frame's proto the trace starts at.
    leaf_pc: u32 = 0,
    len: u8 = 0,
    buf: [max_frames]FrameRecord = undefined,

    /// The entry state of an exit that restores record `rec`.
    pub fn ofRecord(rec: Snapshot, frames: []const FrameRecord) EntryFrames {
        std.debug.assert(rec.frames_len != 0 and rec.frames_len <= max_frames);
        var out: EntryFrames = .{ .leaf_pc = rec.resume_pc, .len = rec.frames_len };
        for (frames[rec.frames_begin..][0..rec.frames_len], out.buf[0..rec.frames_len]) |f, *o| {
            o.* = f;
            o.closure = 0;
        }
        return out;
    }

    pub inline fn items(self: *const EntryFrames) []const FrameRecord {
        return self.buf[0..self.len];
    }

    pub inline fn isEmpty(self: *const EntryFrames) bool {
        return self.len == 0;
    }

    pub inline fn leaf(self: *const EntryFrames) *const FrameRecord {
        std.debug.assert(self.len != 0);
        return &self.buf[self.len - 1];
    }

    /// The place of the entry in the ROOT proto: where the root's frame goes
    /// on once every inlined frame has returned.
    pub inline fn rootPc(self: *const EntryFrames) u32 {
        std.debug.assert(self.len != 0);
        return self.buf[0].caller_pc;
    }

    /// Slots from the root's base to the end of the leaf's window: the part
    /// of the slab that is coherent at the entry.
    pub inline fn window(self: *const EntryFrames) u32 {
        const l = self.leaf();
        return l.base_off + l.proto.?.num_registers;
    }

    /// Whether a recording can start in these frames: it gives each one's
    /// closure an input slot above the window
    /// (`RecordingSession.openEntryFrames`), and slots are `u16`.
    pub fn fitsSlots(self: *const EntryFrames) bool {
        return self.window() + self.len <= std.math.maxInt(u16);
    }

    pub fn eql(a: *const EntryFrames, b: *const EntryFrames) bool {
        if (a.leaf_pc != b.leaf_pc or a.len != b.len) return false;
        for (a.items(), b.items()) |x, y| {
            if (x.proto_id != y.proto_id or x.base_off != y.base_off or x.caller_pc != y.caller_pc or
                x.ret_dest != y.ret_dest or x.ret_count != y.ret_count or
                x.protect != y.protect or x.cont != y.cont or x.phase != y.phase) return false;
        }
        return true;
    }

    /// Field-wise, over the same fields as `eql`: a pure function of stable
    /// ids, never of an address or of padding.
    pub fn hashInto(self: *const EntryFrames, h: *std.hash.Wyhash) void {
        h.update(std.mem.asBytes(&self.leaf_pc));
        for (self.items()) |f| {
            const words = [_]u32{
                f.proto_id,
                f.base_off,
                f.caller_pc,
                @as(u32, f.ret_dest) << 16 | f.ret_count,
                @as(u32, @intFromEnum(f.protect)) << 16 | @as(u32, @intFromEnum(f.cont)) << 8 | f.phase,
            };
            h.update(std.mem.asBytes(&words));
        }
    }
};

/// The real frame surviving a prefix of glue returns.
pub const Survivor = struct {
    proto: *const bytecode.Proto,
    base: u32,

    /// The window origin stays fixed. Only real returns advance the prefix;
    /// pushed callees are described by the separate captured image stack.
    pub fn resolve(anchor: *const bytecode.Proto, shift: u16, prefix: []const code.GluePop) Survivor {
        var root = Survivor{ .proto = anchor, .base = shift };
        for (prefix) |pop| {
            root.base -= pop.shift;
            root.proto = pop.parent_proto;
        }
        return root;
    }

    pub fn leaf(self: Survivor, stack: []const FrameRecord) Survivor {
        if (stack.len == 0) return self;
        const f = stack[stack.len - 1];
        return .{ .proto = f.proto.?, .base = f.base_off };
    }
};

/// One exit record. Two PCs may share a slot vector while remaining distinct.
pub const Snapshot = struct {
    /// Guest PC to resume at: the CURRENT instruction for a failing
    /// precondition (never a branch target, no sub-bytecode resume).
    resume_pc: u32,
    /// First `SnapshotSlot` of this record's vector in the flat array.
    slots_begin: u32,
    /// Vector length. u32 deliberately (Opus r5): the per-candidate slot
    /// budget is 65536, which overflows u16.
    slots_len: u32,
    /// Innermost window width. Slots remain relative to the anchor.
    register_count: u16,
    /// One plus the exclusive end of a pending multret span, relative to
    /// the innermost frame. Zero means absent (not an empty result set).
    top: u16 = 0,
    frames_begin: u32 = 0,
    frames_len: u8 = 0,
    /// Returns from frames real at glue entry, before the inlined stack.
    pops: u8 = 0,
    /// Doc 63 §5.2: the slab already holds the state to resume with, so the
    /// record has no vector (`slots_len == 0`) and executors write nothing.
    /// `register_count` is still the window width.
    coherent: bool = false,
    /// Doc 89 §6.7: the record resumes PAST the bytecode whose exit carries
    /// it (a branch's not-taken successor, a numeric `for`'s loop exit or
    /// body re-entry), so that bytecode counts toward the exit's `work`.
    /// False for a boundary record, which re-executes its bytecode. A host
    /// call's `C_B+1` (coherent, resuming past the call) has it set.
    post: bool = false,

    pub inline fn hasMotion(self: Snapshot) bool {
        return self.pops != 0 or self.frames_len != 0 or self.top != 0;
    }

    pub fn survivor(self: Snapshot, t: *const code.TraceCode) Survivor {
        const gm = &(t.glue orelse return .{ .proto = t.anchor.proto, .base = 0 });
        return .resolve(t.anchor.proto, gm.total_pop_shift, gm.pops[0..self.pops]);
    }

    pub fn leaf(self: Snapshot, t: *const code.TraceCode) Survivor {
        return self.survivor(t).leaf(t.exit_frames[self.frames_begin..][0..self.frames_len]);
    }

    pub fn validTop(self: Snapshot, ins: bytecode.Instr) bool {
        if (!bytecode.isMultretConsumer(ins)) return self.top == 0;
        const start = @as(u32, ins.a) + @intFromBool(ins.op == .call);
        return !self.coherent and !self.post and self.top > start;
    }

    /// Slab writes may extend past the fixed frame; the VM's stack_top may not.
    pub fn slabExtent(self: Snapshot, t: *const code.TraceCode) u32 {
        // A pushed leaf's base is already relative to the slab origin.
        // validateFramed checked register_count against its proto, and the
        // push's guard_room proved base + that width fits before entering
        // the callee. The glue entry wall also covers any top extension.
        // Only a pop-only exit needs to derive the survivor's base.
        const base = if (self.frames_len != 0)
            t.exit_frames[self.frames_begin + self.frames_len - 1].base_off
        else if (t.glue != null)
            self.survivor(t).base
        else
            0;
        return self.extentFrom(base);
    }

    fn extentFrom(self: Snapshot, base: u32) u32 {
        return base + @max(self.register_count, self.top -| 1);
    }
};

/// Collector-equivalent liveness for an anchor-relative slot. A protected
/// call keeps its prefix even above the suspended caller's mask. A shifted
/// __call argument can land in the gap between two windows.
pub fn recordSlotLive(root: Survivor, stack: []const FrameRecord, pc: u32, slot: u16) bool {
    if (slot < root.base) return false;
    var proto = root.proto;
    var base = root.base;
    for (stack) |child| {
        if (slot < child.base_off) {
            const local: u16 = @intCast(slot - base);
            if (!proto.maskable or local >= proto.num_registers) return true;
            if (child.cont == .none) {
                const a = child.ret_dest - @as(u16, @intFromBool(child.protect != .none));
                if (local >= a) return child.protect != .none;
            }
            return proto.reg_live.liveIn(child.caller_pc, local);
        }
        base = child.base_off;
        proto = child.proto.?;
    }
    if (!proto.maskable) return true;
    if (pc >= proto.code.len) return false;
    const local: u16 = @intCast(slot - base);
    return local >= proto.num_registers or proto.reg_live.liveIn(pc, local);
}

/// One captured register: physical `slot` (activation-relative) → the IR ref
/// holding its value at the snapshot boundary.
pub const SnapshotSlot = struct {
    slot: u16,
    ref: Ref,
};

/// Deterministic admission budgets (doc 45 D2). Defaults are the contract
/// values; tests inject smaller ones to exercise exact-boundary and one-over
/// refusal without building 65k-slot fixtures.
pub const Budget = struct {
    /// `Snapshot` records per candidate.
    max_records: u32 = 2000,
    /// Flat `SnapshotSlot` entries per candidate, including scratch.
    max_slots: u32 = 65536,
    /// Maximum inline depth a record may capture.
    max_depth: u8 = max_frames,
};

fn slotVecEql(a: []const SnapshotSlot, b: []const SnapshotSlot) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.slot != y.slot or x.ref != y.ref) return false;
    }
    return true;
}

pub const Error = error{
    /// A deterministic admission budget was exceeded — the recorder must
    /// abort this candidate with its `snapshot_limit` reason.
    SnapshotLimit,
} || std.mem.Allocator.Error;

/// Recorder-side snapshot accumulator. Reusable across recordings via
/// `reset()`; owns nothing after `finalize` hands the arrays to the trace.
pub const Builder = struct {
    gpa: std.mem.Allocator,
    budget: Budget,
    frames: std.ArrayListUnmanaged(FrameRecord) = .empty,
    records: std.ArrayListUnmanaged(Snapshot) = .empty,
    slots: std.ArrayListUnmanaged(SnapshotSlot) = .empty,
    /// One entry per vector copied into `slots`: its (begin, len).
    /// `addSparse` shares only the most recent one.
    vectors: std.ArrayListUnmanaged(struct { begin: u32, len: u32 }) = .empty,

    pub fn init(gpa: std.mem.Allocator, budget: Budget) Builder {
        return .{ .gpa = gpa, .budget = budget };
    }

    pub fn deinit(self: *Builder) void {
        self.frames.deinit(self.gpa);
        self.records.deinit(self.gpa);
        self.slots.deinit(self.gpa);
        self.vectors.deinit(self.gpa);
    }

    /// Drop all accumulated state, keeping capacity (the "reusable lists" of
    /// D2 — a discarded candidate costs no reallocation on the next one).
    pub fn reset(self: *Builder) void {
        self.frames.clearRetainingCapacity();
        self.records.clearRetainingCapacity();
        self.slots.clearRetainingCapacity();
        self.vectors.clearRetainingCapacity();
    }

    /// Doc 63 §5.2: append one COHERENT record. It has no vector, so it
    /// counts only against `max_records`. `post` as on any record (doc 89
    /// §6.7). Returns the one-based index.
    pub fn addCoherent(self: *Builder, resume_pc: u32, register_count: u16, post: bool) Error!SnapIdx {
        if (self.records.items.len >= self.budget.max_records) return error.SnapshotLimit;
        try self.records.append(self.gpa, .{
            .resume_pc = resume_pc,
            .slots_begin = 0,
            .slots_len = 0,
            .register_count = register_count,
            .coherent = true,
            .post = post,
        });
        return @intCast(self.records.items.len); // one-based
    }

    /// Doc 56 §4.2: append one SPARSE exit snapshot (only the slots the
    /// recording has written, ascending). Interning compares against the
    /// MOST RECENT vector only: consecutive guard-bearing bytecodes that
    /// wrote nothing in between share a vector, and the cost is O(len) per
    /// call rather than O(vectors × len) — a trace can carry hundreds of
    /// exit snapshots, and recording cost must not grow quadratically with
    /// trace length (Rule #20). `max_records`/`max_slots` are checked before
    /// any allocation. Returns the one-based record index.
    pub fn addSparse(self: *Builder, resume_pc: u32, register_count: u16, vec: []const SnapshotSlot) Error!SnapIdx {
        return self.addSparseExt(resume_pc, register_count, vec, false);
    }

    /// `addSparse` with the record's `post` flag (doc 89 §6.7).
    pub fn addSparseExt(self: *Builder, resume_pc: u32, register_count: u16, vec: []const SnapshotSlot, post: bool) Error!SnapIdx {
        if (self.records.items.len >= self.budget.max_records) return error.SnapshotLimit;
        const begin_len: struct { u32, u32 } = blk: {
            if (self.vectors.items.len != 0) {
                const v = self.vectors.items[self.vectors.items.len - 1];
                if (v.len == vec.len and slotVecEql(self.slots.items[v.begin..][0..v.len], vec))
                    break :blk .{ v.begin, v.len };
            }
            if (self.slots.items.len + vec.len > self.budget.max_slots) return error.SnapshotLimit;
            const begin: u32 = @intCast(self.slots.items.len);
            try self.slots.appendSlice(self.gpa, vec);
            try self.vectors.append(self.gpa, .{ .begin = begin, .len = @intCast(vec.len) });
            break :blk .{ begin, @as(u32, @intCast(vec.len)) };
        };
        try self.records.append(self.gpa, .{
            .resume_pc = resume_pc,
            .slots_begin = begin_len[0],
            .slots_len = begin_len[1],
            .register_count = register_count,
            .post = post,
        });
        return @intCast(self.records.items.len); // one-based
    }

    /// Depth is bounded independently of the number of guest calls. Share
    /// consecutive equal stacks, even when the slot vector changed.
    pub fn addFramed(self: *Builder, pc: u32, nreg: u16, vec: []const SnapshotSlot, post: bool, stack: []const FrameRecord) Error!SnapIdx {
        return self.addBoundary(pc, nreg, vec, post, stack, 0);
    }

    /// The dynamic end belongs to the boundary, not to the interned vector
    /// or frame stack: either can be shared by records with different tops.
    pub fn addBoundary(self: *Builder, pc: u32, nreg: u16, vec: []const SnapshotSlot, post: bool, stack: []const FrameRecord, top: u16) Error!SnapIdx {
        if (stack.len > max_frames or stack.len > self.budget.max_depth) return error.SnapshotLimit;
        const si = try self.addSparseExt(pc, nreg, vec, post);
        self.records.items[si - 1].top = top;
        if (stack.len == 0) return si;
        const rec = &self.records.items[si - 1];
        rec.frames_len = @intCast(stack.len);
        if (si > 1) {
            const prev = self.records.items[si - 2];
            if (prev.frames_len == stack.len) {
                const last = self.frames.items[prev.frames_begin..][0..stack.len];
                for (stack, last) |a, b| {
                    if (!std.meta.eql(a, b)) break;
                } else {
                    rec.frames_begin = prev.frames_begin;
                    return si;
                }
            }
        }
        rec.frames_begin = @intCast(self.frames.items.len);
        try self.frames.appendSlice(self.gpa, stack);
        return si;
    }

    /// Doc 89 §6.6: append a record that shares record `si`'s vector (one-
    /// based) but resumes at `resume_pc` — a branch exit's not-taken
    /// successor, whose state is its bytecode's boundary state. Costs one
    /// record, no slots. Returns the one-based index.
    pub fn addShared(self: *Builder, si: SnapIdx, resume_pc: u32, post: bool) Error!SnapIdx {
        std.debug.assert(si != 0 and si <= self.records.items.len);
        if (self.records.items.len >= self.budget.max_records) return error.SnapshotLimit;
        var r = self.records.items[si - 1];
        if (r.top != 0) return error.SnapshotLimit;
        r.resume_pc = resume_pc;
        r.post = post;
        try self.records.append(self.gpa, r);
        return @intCast(self.records.items.len); // one-based
    }

    /// Hand the accumulated arrays to the trace as owned slices (the builder
    /// stays reusable — `reset()` for the next candidate). The caller frees
    /// both via the same allocator (TraceCode.deinit / candidate error paths).
    pub fn finalize(self: *Builder, gpa: std.mem.Allocator) std.mem.Allocator.Error!Owned {
        const snaps = try gpa.dupe(Snapshot, self.records.items);
        errdefer gpa.free(snaps);
        const slots = try gpa.dupe(SnapshotSlot, self.slots.items);
        errdefer gpa.free(slots);
        return .{ .snapshots = snaps, .snapshot_slots = slots, .frames = try gpa.dupe(FrameRecord, self.frames.items) };
    }

    pub const Owned = struct {
        snapshots: []Snapshot,
        snapshot_slots: []SnapshotSlot,
        frames: []FrameRecord = &.{},

        pub fn definedAt(self: Owned, si: SnapIdx, i: usize) bool {
            if (!refsDefinedAt(si, i, self.snapshots, self.snapshot_slots)) return false;
            if (si == 0) return true;
            const s = self.snapshots[si - 1];
            for (self.frames[s.frames_begin..][0..s.frames_len]) |f| if (f.closure >= i) return false;
            return true;
        }

        pub fn deinit(self: Owned, gpa: std.mem.Allocator) void {
            gpa.free(self.snapshots);
            gpa.free(self.snapshot_slots);
            gpa.free(self.frames);
        }
    };
};

/// Doc 56 §4.2: structural validation of exit snapshots. Each record's
/// vector lies inside the flat array, names strictly ascending slots below
/// the slab extent (each at most once), and resumes inside the leaf
/// proto's code; a coherent record (doc 63 §5.2) has no vector at all, and
/// where one may be used is finalize's placement rule. Returns false rather
/// than an error: the finalizer drops an ordinary trace's exit snapshots
/// (fail-soft metadata for it) and fails a precise candidate, whose records
/// are mandatory (doc 89 §6.17). Ref-definedness at each USE site needs the
/// instruction index and is checked separately by `refsDefinedAt`.
pub fn validateSparse(
    snapshots: []const Snapshot,
    snapshot_slots: []const SnapshotSlot,
    code_len: u32,
) bool {
    return validateFramed(snapshots, snapshot_slots, &.{}, code_len, null);
}

pub fn validateFramed(snapshots: []const Snapshot, snapshot_slots: []const SnapshotSlot, frames: []const FrameRecord, code_len: u32, glue: ?*const code.GlueMeta) bool {
    for (snapshots) |s| {
        if (s.frames_begin > frames.len or s.frames_len > frames.len - s.frames_begin or s.frames_len > max_frames) return false;
        var limit = code_len;
        var start: u32 = 0;
        if (glue) |gm| {
            if (s.coherent or s.pops > gm.pop_count or gm.pop_count > gm.pops.len) return false;
            start = gm.total_pop_shift;
            for (gm.pops[0..s.pops]) |pop| {
                if (pop.shift > start) return false;
                start -= pop.shift;
                limit = @intCast(pop.parent_proto.code.len);
            }
        } else if (s.pops != 0) return false;
        var base = start;
        var width: u32 = if (s.pops == 0) 0 else glue.?.pops[s.pops - 1].parent_proto.num_registers;
        for (frames[s.frames_begin..][0..s.frames_len]) |f| {
            if (f.base_off < base + width) return false;
            const proto = f.proto orelse return false;
            if (s.coherent or f.proto_id != proto.id or f.caller_pc >= limit) return false;
            if (f.base_off <= base or f.base_off +| @as(u32, proto.num_registers) > 65535) return false;
            if (f.protect != .none and (f.ret_dest == 0 or f.cont != .none)) return false;
            if (f.cont == .none and (f.phase != 0 or f.caller_pc == 0)) return false;
            base = f.base_off;
            width = proto.num_registers;
            limit = @intCast(proto.code.len);
        }
        if (s.frames_len != 0 and frames[s.frames_begin + s.frames_len - 1].proto.?.num_registers != s.register_count) return false;
        if (s.resume_pc >= limit) return false;
        const extent = s.extentFrom(base);
        if (extent > 65535 or (s.top != 0 and (s.coherent or s.post))) return false;
        // A coherent record's offset is bounded too: its (empty) vector is
        // sliced like any other.
        if (s.slots_begin > snapshot_slots.len) return false;
        if (s.coherent) {
            if (s.slots_len != 0) return false;
            continue;
        }
        if (snapshot_slots.len - s.slots_begin < s.slots_len) return false;
        const vec = snapshot_slots[s.slots_begin..][0..s.slots_len];
        // The producer wrote every result outside the fixed window. None
        // of that transient scratch can be inherited from an earlier lap.
        var next = base + s.register_count;
        for (vec, 0..) |slot, k| {
            if (slot.slot == next) next += 1;
            if (slot.slot < start or slot.slot >= extent) return false;
            if (k != 0 and vec[k - 1].slot >= slot.slot) return false;
        }
        if (next != extent) return false;
    }
    return true;
}

/// Doc 56 §4.2 / doc 89 §6.6: keep only the records `keep` marks (one flag
/// per record, in record order), and fill `remap` (length `snapshots.len +
/// 1`) with each old one-based index's new one, 0 for a dropped record and
/// at index 0. The caller rewrites every reference (`by_ord`, the committed
/// exits' `IrInstr.snap`) through it. A vector shared by several kept
/// records stays shared, wherever those records sit (a branch exit's record
/// shares an older vector, `Builder.addShared`). Returns null, touching
/// nothing but `remap`, when a kept record's vector lies outside
/// `snapshot_slots` (the caller drops the exit snapshots — fail-soft
/// metadata). Nothing kept → empty slices, no allocation. O(records +
/// slots); one scratch array of `snapshot_slots.len` words.
pub fn compactKept(
    gpa: std.mem.Allocator,
    snapshots: []const Snapshot,
    snapshot_slots: []const SnapshotSlot,
    frames: []const FrameRecord,
    keep: []const bool,
    remap: []SnapIdx,
) std.mem.Allocator.Error!?Builder.Owned {
    std.debug.assert(keep.len == snapshots.len and remap.len == snapshots.len + 1);
    @memset(remap, 0);
    var n_recs: usize = 0;
    for (snapshots, keep) |r, k| {
        if (!k) continue;
        if (r.slots_begin > snapshot_slots.len or snapshot_slots.len - r.slots_begin < r.slots_len) return null;
        if (r.frames_begin > frames.len or frames.len - r.frames_begin < r.frames_len) return null;
        n_recs += 1;
    }
    if (n_recs == 0) return .{ .snapshots = &.{}, .snapshot_slots = &.{} };
    // Old vector start → its new start (maxInt: not copied yet). Vectors are
    // identified by their start: the builder never overlaps two vectors.
    const moved = try gpa.alloc(u32, snapshot_slots.len);
    defer gpa.free(moved);
    @memset(moved, std.math.maxInt(u32));
    var n_slots: usize = 0;
    for (snapshots, keep) |r, k| {
        if (!k or r.slots_len == 0 or moved[r.slots_begin] != std.math.maxInt(u32)) continue;
        moved[r.slots_begin] = 0; // counted
        n_slots += r.slots_len;
    }
    @memset(moved, std.math.maxInt(u32));
    // Frame stacks share independently of slot vectors, including when a
    // branch refers back across unrelated records. Never copy a stack twice.
    const frame_map = try gpa.alloc(u32, frames.len);
    defer gpa.free(frame_map);
    @memset(frame_map, std.math.maxInt(u32));
    var n_frames: usize = 0;
    for (snapshots, keep) |r, k| {
        if (!k or r.frames_len == 0 or frame_map[r.frames_begin] != std.math.maxInt(u32)) continue;
        frame_map[r.frames_begin] = 0;
        n_frames += r.frames_len;
    }
    @memset(frame_map, std.math.maxInt(u32));
    const out_frames = try gpa.alloc(FrameRecord, n_frames);
    errdefer gpa.free(out_frames);
    var frame_pos: u32 = 0;
    const out_snaps = try gpa.alloc(Snapshot, n_recs);
    errdefer gpa.free(out_snaps);
    const out_slots = try gpa.alloc(SnapshotSlot, n_slots);
    var k: usize = 0;
    var pos: u32 = 0;
    for (snapshots, keep, 0..) |r, kept, old| {
        if (!kept) continue;
        var out = r;
        if (r.slots_len == 0) {
            out.slots_begin = 0;
        } else if (moved[r.slots_begin] != std.math.maxInt(u32)) {
            out.slots_begin = moved[r.slots_begin];
        } else {
            @memcpy(out_slots[pos..][0..r.slots_len], snapshot_slots[r.slots_begin..][0..r.slots_len]);
            moved[r.slots_begin] = pos;
            out.slots_begin = pos;
            pos += r.slots_len;
        }
        if (r.frames_len != 0) {
            const dest = &frame_map[r.frames_begin];
            if (dest.* == std.math.maxInt(u32)) {
                @memcpy(out_frames[frame_pos..][0..r.frames_len], frames[r.frames_begin..][0..r.frames_len]);
                dest.* = frame_pos;
                frame_pos += r.frames_len;
            }
            out.frames_begin = dest.*;
        }
        out_snaps[k] = out;
        k += 1;
        remap[old + 1] = @intCast(k);
    }
    std.debug.assert(pos == n_slots);
    return .{ .snapshots = out_snaps, .snapshot_slots = out_slots, .frames = out_frames };
}

/// Every ref a snapshot captures must already be defined when the op that
/// carries it can fail: `ref < use_index` (a forward ref would read an
/// undefined value at the exit — doc 45 D8 rejects it). `snap` is the
/// one-based `IrInstr.snap` value; 0 (entry replay) is trivially valid.
pub fn refsDefinedAt(
    snap: SnapIdx,
    use_index: usize,
    snapshots: []const Snapshot,
    snapshot_slots: []const SnapshotSlot,
) bool {
    if (snap == 0) return true;
    if (snap > snapshots.len) return false;
    const s = snapshots[snap - 1];
    const vec = snapshot_slots[s.slots_begin..][0..s.slots_len];
    for (vec) |slot| {
        if (slot.ref >= use_index) return false;
    }
    return true;
}

/// Pure ref remapping for the optimizer (doc 45 D2/D8: serialized snapshot
/// refs are committed IR refs, never pointers): after tropt renumbers the
/// instruction stream, every captured ref is rewritten through `new_index`
/// (indexed by the CANONICAL old ref, matching tropt's operand remap). The
/// slot structure is untouched.
pub fn remapRefs(snapshot_slots: []SnapshotSlot, canon: []const Ref, new_index: []const Ref) void {
    for (snapshot_slots) |*slot| {
        slot.ref = new_index[canon[slot.ref]];
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn fullVec(buf: []SnapshotSlot, refs: []const Ref) []SnapshotSlot {
    for (refs, 0..) |r, k| buf[k] = .{ .slot = @intCast(k), .ref = r };
    return buf[0..refs.len];
}

test "reset clears the records and keeps the builder usable" {
    var b = Builder.init(testing.allocator, .{ .max_records = 1 });
    defer b.deinit();
    var buf: [4]SnapshotSlot = undefined;
    _ = try b.addSparse(0, 2, fullVec(&buf, &.{ 1, 2 }));
    try testing.expectError(error.SnapshotLimit, b.addSparse(1, 2, fullVec(&buf, &.{ 3, 4 })));
    b.reset();
    // After reset the record budget is available again.
    _ = try b.addSparse(0, 2, fullVec(&buf, &.{ 3, 4 }));
    try testing.expectEqual(@as(usize, 1), b.records.items.len);
    try testing.expectEqual(@as(usize, 2), b.slots.items.len);
}

test "finalize hands owned copies; builder remains reusable" {
    var b = Builder.init(testing.allocator, .{});
    defer b.deinit();
    var buf: [4]SnapshotSlot = undefined;
    _ = try b.addSparse(4, 2, fullVec(&buf, &.{ 9, 10 }));
    const owned = try b.finalize(testing.allocator);
    defer owned.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), owned.snapshots.len);
    try testing.expectEqual(@as(usize, 2), owned.snapshot_slots.len);
    b.reset();
    _ = try b.addSparse(5, 1, fullVec(&buf, &.{0}));
    // The owned copy is unaffected by later builder use.
    try testing.expectEqual(@as(u32, 4), owned.snapshots[0].resume_pc);
}

test "doc 63: a coherent record has no vector, keeps its window width and its post bit" {
    var b = Builder.init(testing.allocator, .{ .max_records = 3 });
    defer b.deinit();
    const vec = [_]SnapshotSlot{ .{ .slot = 0, .ref = 3 }, .{ .slot = 1, .ref = 4 } };
    try testing.expectEqual(@as(SnapIdx, 1), try b.addSparse(5, 2, &vec));
    try testing.expectEqual(@as(SnapIdx, 2), try b.addCoherent(5, 2, false));
    try testing.expectEqual(@as(SnapIdx, 3), try b.addCoherent(6, 2, true));
    // It counts against max_records like any record, and adds no slots.
    try testing.expectError(error.SnapshotLimit, b.addCoherent(7, 2, false));
    try testing.expectEqual(@as(usize, 2), b.slots.items.len);
    const c = b.records.items[1];
    try testing.expect(c.coherent and !c.post and c.slots_len == 0 and c.register_count == 2 and c.resume_pc == 5);
    try testing.expect(b.records.items[2].coherent and b.records.items[2].post);
    // Doc 89 §6.17: coherent records live among the sparse ones.
    try testing.expect(validateSparse(b.records.items, b.slots.items, 10));
    // A coherent record that carries a vector is malformed.
    const with_vec = [_]Snapshot{.{ .resume_pc = 5, .slots_begin = 0, .slots_len = 2, .register_count = 2, .coherent = true }};
    try testing.expect(!validateSparse(&with_vec, &vec, 10));
    // Its offset is bounded like any record's, though it names no slot.
    const bad_begin = [_]Snapshot{.{ .resume_pc = 5, .slots_begin = 3, .slots_len = 0, .register_count = 2, .coherent = true }};
    try testing.expect(!validateSparse(&bad_begin, &vec, 10));
    // Its resume pc is checked as for any record.
    const bad_pc = [_]Snapshot{.{ .resume_pc = 10, .slots_begin = 0, .slots_len = 0, .register_count = 2, .coherent = true }};
    try testing.expect(!validateSparse(&bad_pc, &vec, 10));
    // refsDefinedAt has nothing to check.
    try testing.expect(refsDefinedAt(2, 0, b.records.items, b.slots.items));
    // A sparse record after a coherent one still shares the last vector.
    b.budget.max_records = 4;
    _ = try b.addSparse(7, 2, &vec);
    try testing.expectEqual(@as(usize, 2), b.slots.items.len);
}

test "refsDefinedAt rejects forward refs and out-of-range snap indexes" {
    const slots = [_]SnapshotSlot{
        .{ .slot = 0, .ref = 3 },
        .{ .slot = 1, .ref = 7 },
    };
    const snaps = [_]Snapshot{.{ .resume_pc = 0, .slots_begin = 0, .slots_len = 2, .register_count = 2 }};
    try testing.expect(refsDefinedAt(0, 0, &snaps, &slots)); // entry replay: always
    try testing.expect(refsDefinedAt(1, 8, &snaps, &slots)); // 3,7 < 8
    try testing.expect(!refsDefinedAt(1, 7, &snaps, &slots)); // ref 7 not yet defined
    try testing.expect(!refsDefinedAt(2, 100, &snaps, &slots)); // no such record
}

test "doc 89 §6.19: entry frames need a slot for each closure above their window" {
    const proto: bytecode.Proto = .{ .code = &.{}, .name = "f", .num_registers = 10 };
    var frames: EntryFrames = .{ .len = 2 };
    const frame: FrameRecord = .{ .proto_id = 1, .proto = &proto, .base_off = 0, .caller_pc = 1, .closure = 0, .ret_dest = 0, .ret_count = 1 };
    frames.buf[0] = frame;
    frames.buf[1] = frame;
    // Two closures: the window may end at 65,533 at most.
    frames.buf[1].base_off = 65_523;
    try testing.expect(frames.fitsSlots());
    frames.buf[1].base_off = 65_524;
    try testing.expect(!frames.fitsSlots());
}

test "remapRefs rewrites through canon + new_index, structure untouched" {
    var slots = [_]SnapshotSlot{
        .{ .slot = 0, .ref = 2 },
        .{ .slot = 1, .ref = 3 },
    };
    // canon: 3 aliases 1 (CSE); new_index: 1→0, 2→1.
    const canon = [_]Ref{ 0, 1, 2, 1 };
    const new_index = [_]Ref{ 0, 0, 1, 0 };
    remapRefs(&slots, &canon, &new_index);
    try testing.expectEqual(@as(Ref, 1), slots[0].ref); // 2 → canon 2 → new 1
    try testing.expectEqual(@as(Ref, 0), slots[1].ref); // 3 → canon 1 → new 0
    try testing.expectEqual(@as(u16, 0), slots[0].slot);
    try testing.expectEqual(@as(u16, 1), slots[1].slot);
}

test "addSparse shares only an identical PREVIOUS vector and keeps records distinct" {
    var b = Builder.init(testing.allocator, .{});
    defer b.deinit();
    const v1 = [_]SnapshotSlot{ .{ .slot = 2, .ref = 5 }, .{ .slot = 7, .ref = 9 } };
    const v2 = [_]SnapshotSlot{.{ .slot = 2, .ref = 6 }};
    const empty = [_]SnapshotSlot{};

    try testing.expectEqual(@as(SnapIdx, 1), try b.addSparse(3, 8, &v1));
    try testing.expectEqual(@as(SnapIdx, 2), try b.addSparse(4, 8, &v1)); // shares
    try testing.expectEqual(@as(usize, 2), b.slots.items.len);
    try testing.expectEqual(b.records.items[0].slots_begin, b.records.items[1].slots_begin);

    _ = try b.addSparse(5, 8, &v2); // novel
    try testing.expectEqual(@as(usize, 3), b.slots.items.len);
    // v1 again is NOT interned against the older copy (last-vector-only).
    _ = try b.addSparse(6, 8, &v1);
    try testing.expectEqual(@as(usize, 5), b.slots.items.len);

    // An empty vector (nothing written yet) is a legal record.
    _ = try b.addSparse(0, 8, &empty);
    try testing.expectEqual(@as(u32, 0), b.records.items[4].slots_len);
    try testing.expectEqual(@as(usize, 5), b.records.items.len);
    try testing.expectEqual(@as(u32, 6), b.records.items[3].resume_pc);

    const owned = try b.finalize(testing.allocator);
    defer owned.deinit(testing.allocator);
    try testing.expect(validateSparse(owned.snapshots, owned.snapshot_slots, 10));
}

test "addSparse refuses at max_records / max_slots before any copy" {
    const a = [_]SnapshotSlot{ .{ .slot = 0, .ref = 1 }, .{ .slot = 1, .ref = 2 } };
    const c = [_]SnapshotSlot{ .{ .slot = 0, .ref = 3 }, .{ .slot = 1, .ref = 4 } };
    {
        var b = Builder.init(testing.allocator, .{ .max_records = 2 });
        defer b.deinit();
        _ = try b.addSparse(0, 2, &a);
        _ = try b.addSparse(1, 2, &a);
        try testing.expectError(error.SnapshotLimit, b.addSparse(2, 2, &a));
    }
    {
        var b = Builder.init(testing.allocator, .{ .max_slots = 4 });
        defer b.deinit();
        _ = try b.addSparse(0, 2, &a);
        _ = try b.addSparse(1, 2, &c); // exactly 4
        _ = try b.addSparse(2, 2, &c); // shared with previous → no slot charge
        try testing.expectError(error.SnapshotLimit, b.addSparse(3, 2, &a));
        try testing.expectEqual(@as(usize, 4), b.slots.items.len);
        try testing.expectEqual(@as(usize, 3), b.records.items.len);
    }
}

test "validateSparse accepts ascending subsets, rejects disorder, dups, range and pc" {
    const slots = [_]SnapshotSlot{
        .{ .slot = 1, .ref = 3 },
        .{ .slot = 4, .ref = 4 },
    };
    const good = [_]Snapshot{
        .{ .resume_pc = 5, .slots_begin = 0, .slots_len = 2, .register_count = 5 },
        .{ .resume_pc = 6, .slots_begin = 1, .slots_len = 1, .register_count = 5 },
        .{ .resume_pc = 7, .slots_begin = 2, .slots_len = 0, .register_count = 5 },
    };
    try testing.expect(validateSparse(&good, &slots, 10));
    // Slot 4 is outside a 4-register window.
    const narrow = [_]Snapshot{.{ .resume_pc = 5, .slots_begin = 0, .slots_len = 2, .register_count = 4 }};
    try testing.expect(!validateSparse(&narrow, &slots, 10));
    // resume_pc out of code.
    const bad_pc = [_]Snapshot{.{ .resume_pc = 10, .slots_begin = 0, .slots_len = 2, .register_count = 5 }};
    try testing.expect(!validateSparse(&bad_pc, &slots, 10));
    // Vector escapes the flat array.
    const bad_range = [_]Snapshot{.{ .resume_pc = 0, .slots_begin = 1, .slots_len = 2, .register_count = 5 }};
    try testing.expect(!validateSparse(&bad_range, &slots, 10));
    const bad_begin = [_]Snapshot{.{ .resume_pc = 0, .slots_begin = 3, .slots_len = 0, .register_count = 5 }};
    try testing.expect(!validateSparse(&bad_begin, &slots, 10));
    // Descending and duplicated slots.
    const desc_slots = [_]SnapshotSlot{ .{ .slot = 4, .ref = 3 }, .{ .slot = 1, .ref = 4 } };
    const dup_slots = [_]SnapshotSlot{ .{ .slot = 1, .ref = 3 }, .{ .slot = 1, .ref = 4 } };
    const two = [_]Snapshot{.{ .resume_pc = 0, .slots_begin = 0, .slots_len = 2, .register_count = 5 }};
    try testing.expect(!validateSparse(&two, &desc_slots, 10));
    try testing.expect(!validateSparse(&two, &dup_slots, 10));
}

test "compactKept keeps the marked records in order, shares vectors, fills remap" {
    const gpa = testing.allocator;
    // Records 1 and 2 share vector [0,2); record 3 owns [2,3); record 4
    // shares record 1's vector out of order (a branch record).
    const snaps = [_]Snapshot{
        .{ .resume_pc = 4, .slots_begin = 0, .slots_len = 2, .register_count = 8 },
        .{ .resume_pc = 5, .slots_begin = 0, .slots_len = 2, .register_count = 8 },
        .{ .resume_pc = 6, .slots_begin = 2, .slots_len = 1, .register_count = 8 },
        .{ .resume_pc = 7, .slots_begin = 0, .slots_len = 2, .register_count = 8, .post = true },
    };
    const slots = [_]SnapshotSlot{ .{ .slot = 0, .ref = 7 }, .{ .slot = 3, .ref = 8 }, .{ .slot = 5, .ref = 9 } };
    var remap: [5]SnapIdx = undefined;

    // Drop the FIRST of the shared run: its partners still own the vector.
    const o = (try compactKept(gpa, &snaps, &slots, &.{}, &.{ false, true, true, true }, &remap)).?;
    defer o.deinit(gpa);
    try testing.expectEqualSlices(SnapIdx, &.{ 0, 0, 1, 2, 3 }, &remap);
    try testing.expectEqual(@as(usize, 3), o.snapshots.len);
    try testing.expectEqualSlices(SnapshotSlot, &slots, o.snapshot_slots);
    try testing.expectEqual(@as(u32, 5), o.snapshots[0].resume_pc);
    try testing.expectEqual(@as(u32, 0), o.snapshots[0].slots_begin);
    try testing.expectEqual(@as(u32, 2), o.snapshots[1].slots_begin);
    try testing.expectEqual(@as(u32, 0), o.snapshots[2].slots_begin);
    try testing.expect(o.snapshots[2].post);

    // Keep only records 3 and 4: record 4's vector is copied once, after 3's.
    const o2 = (try compactKept(gpa, &snaps, &slots, &.{}, &.{ false, false, true, true }, &remap)).?;
    defer o2.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), o2.snapshot_slots.len);
    try testing.expectEqual(@as(u32, 1), o2.snapshots[1].slots_begin);
    try testing.expectEqual(@as(Ref, 7), o2.snapshot_slots[1].ref);

    // Nothing kept → empty, no allocation; an out-of-range vector → null.
    const o3 = (try compactKept(gpa, &snaps, &slots, &.{}, &.{ false, false, false, false }, &remap)).?;
    try testing.expectEqual(@as(usize, 0), o3.snapshots.len);
    const bad = [_]Snapshot{.{ .resume_pc = 4, .slots_begin = 2, .slots_len = 2, .register_count = 8 }};
    var remap1: [2]SnapIdx = undefined;
    try testing.expect((try compactKept(gpa, &bad, &slots, &.{}, &.{true}, &remap1)) == null);
}

test "addShared reuses a record's vector at another resume pc" {
    var b = Builder.init(testing.allocator, .{ .max_records = 2 });
    defer b.deinit();
    const v = [_]SnapshotSlot{.{ .slot = 1, .ref = 3 }};
    const s1 = try b.addSparse(4, 3, &v);
    const s2 = try b.addShared(s1, 9, true);
    try testing.expectEqual(@as(SnapIdx, 2), s2);
    try testing.expectEqual(@as(usize, 1), b.slots.items.len);
    try testing.expectEqual(@as(u32, 9), b.records.items[1].resume_pc);
    try testing.expect(b.records.items[1].post and !b.records.items[0].post);
    try testing.expectError(error.SnapshotLimit, b.addShared(s1, 5, false));
}
test "F1 frame stacks share independently of slots and survive compaction" {
    try std.testing.expect(@sizeOf(Snapshot) <= 24);
    const a = std.testing.allocator;
    var b = Builder.init(a, .{});
    defer b.deinit();
    var stack = [_]FrameRecord{.{ .proto_id = 7, .closure = 2, .base_off = 10, .caller_pc = 4, .ret_dest = 1, .ret_count = 1 }};
    _ = try b.addFramed(0, 3, &.{}, false, &stack);
    stack[0].closure = 5;
    const si = try b.addFramed(1, 3, &.{}, false, &stack);
    _ = try b.addFramed(2, 3, &.{.{ .slot = 12, .ref = 4 }}, false, &stack);
    _ = try b.addShared(si, 3, true);
    const o = try b.finalize(a);
    defer o.deinit(a);
    b.reset();
    try std.testing.expect(o.frames.len == 2 and b.frames.items.len == 0);
    var remap: [5]SnapIdx = undefined;
    const c = (try compactKept(a, o.snapshots, o.snapshot_slots, o.frames, &.{ false, true, true, true }, &remap)).?;
    defer c.deinit(a);
    try std.testing.expect(c.frames.len == 1 and c.frames[0].closure == 5);
    for (c.snapshots) |s| try std.testing.expect(s.frames_begin == 0 and s.extentFrom(c.frames[s.frames_begin].base_off) == 13);
    try std.testing.expectError(error.SnapshotLimit, b.addFramed(0, 3, &.{}, false, &.{ stack[0], stack[0], stack[0], stack[0] }));
}

test "F3 top: the extension is dense and the fixed frame stays fixed" {
    var s = Snapshot{ .resume_pc = 0, .slots_begin = 0, .slots_len = 2, .register_count = 3, .top = 6 };
    const slots = [_]SnapshotSlot{ .{ .slot = 3, .ref = 0 }, .{ .slot = 4, .ref = 1 } };
    try testing.expect(validateSparse(&.{s}, &slots, 1));
    s.post = true;
    try testing.expect(!validateSparse(&.{s}, &slots, 1));
    s.post = false;
    s.slots_len = 1;
    try testing.expect(!validateSparse(&.{s}, &slots, 1));
    s.slots_begin = 1;
    try testing.expect(!validateSparse(&.{s}, &slots, 1));
    s.slots_len = 0;
    s.top = 1;
    try testing.expect(s.extentFrom(0) == 3 and s.hasMotion());
    try testing.expect(validateSparse(&.{s}, &slots, 1));
    s.coherent = true;
    try testing.expect(!validateSparse(&.{s}, &slots, 1));
}
