//! Register/slot allocation for tier-1b native codegen (split from
//! `nativegen.zig`, file-split pass): `analyze` — the forward linear
//! scan that classifies tier-0 slots, computes per-ref liveness and
//! assigns every value a `Loc` (GP/XMM register or frame spill slot) —
//! plus the pure `Place` mapping the emitter addresses homes through.

const std = @import("std");
const x64 = @import("x64.zig");
const trace_ir = @import("trace_ir.zig");
const trace = trace_ir;
const trace_code = @import("trace_code.zig");
const trace_snapshot = @import("trace_snapshot.zig");
const value = @import("value.zig");
const layout = @import("nativegen_layout.zig");
const prove = @import("nativegen_prove.zig");
const mcode = @import("nativegen_mcode.zig");
const exit_attach = @import("trace_exit_attach.zig");
const Reg = x64.Reg;
const Trace = trace_code.TraceCode;
const Kind = @import("nativegen_artifact.zig").Kind;
const SeedPlan = @import("nativegen_artifact.zig").SeedPlan;
const InPlace = @import("nativegen_artifact.zig").InPlace;
const InPlaceCensus = @import("nativegen_artifact.zig").InPlaceCensus;
const NativeSeedCtx = trace_code.NativeSeedCtx;
const isNumKind = prove.isNumKind;
const operandReads = prove.operandReads;
const laneKind = layout.laneKind;
const konstFitsLane = layout.konstFitsLane;
const VALUE_LANE = layout.VALUE_LANE;
const GRID_LANE = layout.GRID_LANE;
const BOOL_LANE = layout.BOOL_LANE;
const SPILL_MAX = mcode.SPILL_MAX;
const abi_stress = @import("build_options").abi_stress;

// ---------------------------------------------------------------------------
// cut-2: register allocation + single-snapshot deopt — the analysis half
//
// `analyze` is a forward linear-scan over the linear SSA that (a) classifies each
// tier-0 slot the trace touches, (b) computes per-ref liveness, and (c) assigns
// every value a `Loc` (a CPU register or a frame spill slot). It is *pure analysis*:
// `lower` consumes its output in later commits. Landed first as a measured no-op so
// the risky logic rides under the existing differential oracle.
// ---------------------------------------------------------------------------

/// Where a value lives during the loop body.
pub const Loc = union(enum) {
    reg: Reg, // a general-purpose register (int/bool/ptr/aref)
    xmm: Reg, // an XMM register (float) — same 0..15 index space, disjoint pool
    spill: u32, // frame slot index; byte displacement = index * 8 (kind-agnostic 8-B cell)
    /// A compare that lives only in the CPU flags, from its `cmp` to the
    /// `guard_true`/`guard_false` right after it, which branches on them
    /// (`isFlagsCompare`). It has no home, so nothing but that guard reads it.
    flags,
    /// An int or bool konst whose payload fits a sign-extended imm32
    /// (`konstImm`). It has no register or cell: each reader takes it as an
    /// immediate operand, or materializes it where it needs a register
    /// (LuaJIT's `asm_isk32` and `ra_rematk`). The konst itself emits nothing.
    imm: i32,
    /// A float konst (its raw f64 bits). Like `imm` it has no register or
    /// cell: each reader takes it straight from the trace's constant pool
    /// (`x64.Assembler.constF64`) as a `[rip + k]` memory operand, the way
    /// LuaJIT fuses a constant load (`asm_fuseload`). The konst emits nothing,
    /// and a loop that reads it pays no per-iteration materialization and
    /// spends no XMM register on it.
    fk: u64,
    /// The slot's own payload cell in the register file, `[rsi + slot*8]`:
    /// the home of a prologue-only invariant slot that gave up its register
    /// (doc 63 register pressure, item 2). Nothing in the trace writes an
    /// invariant slot, so the cell holds the value the prologue checked for
    /// the whole run, and the slot needs no frame cell or store of its own.
    /// Only the prologue and the exit code read such a home: a prologue-only
    /// slot has no reader in the body or the run-once region (`HomeReads`).
    /// Both see rsi as the slab, even in a trace that gives rsi to body
    /// values (`AbiEvict`): the prologue runs before `body_entry` parks it,
    /// and every exit stub reloads it first (`emitAbiRestore`).
    slab: u16,
};

/// How a slot participates in the loop, deciding its prologue/back-edge/EXIT handling.
pub const SlotClass = enum {
    /// slot_loaded AND in exit_stores: read+write loop-carried. Gets a home; flushed
    /// to regs[] on a side-exit; reassigned at the back-edge shuffle.
    carried,
    /// slot_loaded, NOT in exit_stores: read-only, loop-invariant. Loaded once into a
    /// home; never written back (untouched ⇒ coherent).
    invariant,
    /// in exit_stores, NOT slot_loaded (e.g. `flag = i<limit`). No home; committed to
    /// regs[] at the back-edge (cut-1 style); never touched at EXIT.
    write_only,
    /// A numeric `for`'s visible variable kept equal to its index
    /// (`TraceCode.for_alias`): it enters holding the index's value and the
    /// body writes it the index's update. No home and no back-edge commit;
    /// every exit writes it what it writes the index (`alias_of`).
    alias,

    /// A write-only or alias slot has no home and no entry load.
    pub fn homeless(c: SlotClass) bool {
        return c == .write_only or c == .alias;
    }
};

/// Compile-time facts about one tier-0 slot.
pub const SlotInfo = struct {
    slot: u16,
    class: SlotClass,
    kind: Kind, // box tag at commit/flush (int/ptr for carried/invariant; store_ref's for write_only)
    home: Loc, // valid for carried/invariant
    load_ref: i32, // the slot_load ref, or -1
    store_ref: i32, // the exit_store ref feeding it, or -1
    /// For a `.ptr` (table) invariant slot: the bool-lane ordinal its `guard_lane`
    /// pins, checked once in the prologue (or inline at `guard_lane` when
    /// `lane_in_body` is set on a one-shot trace). `-1` for non-`.ptr` slots.
    lane: i32,
    /// True on ordinary one-shot traces for non-grid `.ptr` slots: the lane check
    /// runs inline at `guard_lane` (zero extra instructions vs prologue, gives it
    /// a real `exit_instr` and `.sibling_handoff` slot for mixed-lane dispatch).
    lane_in_body: bool = false,
    /// For a `.ptr` (table) invariant slot the trace stores into: a covering
    /// `guard_table` carries `GUARD_TABLE_WRITABLE`, so the prologue also checks
    /// once that the table is not frozen (doc 76 §5).
    writable: bool = false,
    /// For a `.ptr` (table) invariant slot: every covering `guard_table`
    /// carries `GUARD_TABLE_ANY_META` (the tropt merge is AND, doc 77 §4.1),
    /// so the prologue skips its no-metatable check. False when no guard
    /// covers the slot: the check then stays, as before the bit existed.
    meta_ok: bool = false,
    /// For a `.ptr` (table) invariant slot: a covering `guard_table` carries
    /// `GUARD_TABLE_NO_GRID`, so the prologue also checks once that the table
    /// is marked `no_grid` (a fused store's container, doc 14).
    no_grid: bool = false,
    /// For a `.ptr` (table) invariant slot: at least one covering `guard_table`
    /// lacks `GUARD_TABLE_ALLOW_GRID`, so the prologue checks once that
    /// `array.lane != .grid`. False when no `guard_table` covers the slot (e.g.
    /// a `guard_grid`-only slot) or every covering guard carries `ALLOW_GRID`.
    not_grid: bool = false,
    /// For a `.func` (cross-frame callee snapshot) invariant slot: the recorded
    /// `Proto.id` its covering `guard_func` pins, checked once in the prologue
    /// (closure type + this id). Unused (0) for non-`.func` slots.
    func_id: u32 = 0,
    /// For a `.native` (pure-builtin callee snapshot) invariant slot: the recorded
    /// `RecordedBuiltin` ordinal its covering `guard_builtin` pins, checked once in the
    /// prologue (native type + this tag's payload byte + the non-null flag). `-1` for
    /// non-`.native` slots.
    recorded_tag: i32 = -1,
    /// For a `.ptr` table accessed as a GRID (doc 14): the `grid_elem` lane ordinal
    /// (an int lane) its covering `guard_grid` pins and the `stride` its
    /// `guard_stride` pins, both checked once in the prologue (`array.grid_elem ==
    /// grid_elem ∧ array.stride == grid_stride`; `s.lane` is set to `GRID_LANE` so
    /// the shared lane check verifies `array.lane == .grid`). `-1` when the slot is
    /// not a grid table. `grid_stride` is also the folded immediate `gcell` uses for
    /// its `row*stride` multiply — sound because the prologue proved it equals the
    /// runtime stride and no traced store grows it (the recorder aborts a grow).
    grid_elem: i32 = -1,
    grid_stride: i32 = -1,
    /// doc 24 c3: an invariant `.heap` slot pinned by a covering `guard_string`
    /// (an observed-string input to the snew ops / `slen`). The prologue verifies
    /// `header.type == string` once — the slot is read-only in the trace (a
    /// carried string bails in classification), so the pin holds for the whole
    /// native run. `false` for every other slot.
    is_string: bool = false,
    /// Doc 57: the payload a value pin (`guard_is_false/true` directly on this
    /// slot's `slot_load`) demands. An INVARIANT slot's prologue compares it
    /// once and the body pin emits nothing; a carried slot leaves it to the
    /// body pin (a real per-iteration compare). `null` when no bool pin.
    pin: ?bool = null,
    /// Doc 57 (review r1 finding 4): an invariant pinned slot (`.bool` with
    /// `pin`, or `.nil`) whose load has no reader except its own pin — every
    /// consumer got the recorder's konst. It gets NO home: the prologue checks
    /// tag (+ payload) in memory, and an exit that needs the value rebuilds it
    /// from the pin (`pinnedValue`).
    pin_only: bool = false,
    /// Doc 63 (register pressure, item 2): an invariant slot the per-iteration
    /// body never reads from its home. Every reader is in the run-once region,
    /// a guard the prologue hoisted, or an array op that reaches the table only
    /// through its hoisted bases (`HomeReads`; a table is marked only once
    /// Phase 2 has seated them all). It takes a register while one is free, and is the
    /// first to give it up when anything else would spill
    /// (`evictPrologueOnly`): its home then moves to its own payload cell
    /// (`Loc.slab`), or a frame cell the prologue fills when the trace gives
    /// rsi to body values.
    prologue_only: bool = false,
    /// Doc 89 §6.15: an invariant int, float or bool slot whose load nothing
    /// reads but its own entry checks, which the prologue runs in memory: the
    /// tag guards and a value pin (`gatherReaders`). A `.link` that
    /// carries its root's contract loads and type-guards slots the trace
    /// never touches, which is the common source. It takes no register and
    /// no load in any trace, looping or one-shot: its home is its own payload
    /// cell (`Loc.slab`), which nothing writes, so exits read it there.
    /// Never set together with `pin_only`, which covers a pinned bool or a nil.
    check_only: bool = false,
    /// win 2: the store_ref transient was allocated *into* home, so the op updates the
    /// home in place and the back-edge shuffle move for this slot self-elides. Only set
    /// for `carried` slots passing the safety predicate (see `analyzeInner`).
    coalesced: bool,
    /// Doc 89 §6.5: for a `carried` slot, `.in_place` when `coalesced`, else
    /// the first condition that kept its back-edge value out of the home.
    in_place: InPlace = .op,
    /// `.alias`: the slot id of the carried index whose writes it shares.
    alias_of: i32 = -1,
    /// Doc 39 (peeled trace): the ref of this slot's INTERNAL (steady-state) φ —
    /// the slot-bound φ's `a` association stamped by the recorder — or -1. When
    /// >= 0 the slot's post-run-once value lives in that φ's computed home, not in
    /// `home`: `home` holds the ENTRY value (iteration 1's class, used only by the
    /// run-once region), the back-edge shuffle skips the slot home entirely (the
    /// internal-φ move carries the value; the home's register class may not even
    /// match the steady kind), and every deopt flush re-boxes from the steady
    /// home with `steady_kind`. Only ever set for `t.peeled` traces.
    steady_phi: i32 = -1,
    /// Kind of the steady-state value (`kinds[steady_phi]`); equals `kind` for a
    /// type-stable carried slot, differs (int entry → float steady) for a widened
    /// one. `.none` when `steady_phi < 0`.
    steady_kind: Kind = .none,
    /// Phase 2 (invariant array-base hoisting): for a `.ptr` slot used as an
    /// `aref.a`, the loop-invariant array base pointers / length, materialized ONCE
    /// in the prologue into a dedicated register and reused across every iteration
    /// (instead of re-loading `[tbreg+field]` each time). `null` ⇒ not hoisted (no
    /// free register, or the field is unused) and the body keeps the per-iteration
    /// load — correctness never depends on seating. Valid for the whole native run
    /// by the B5 invariant: the read/write path never reallocates or lane-widens the
    /// array (`guard_fits` side-exits first). Pure invariant scratch — never written
    /// back to `regs[]` on exit.
    data_home: ?Reg = null, // [array_base + data]  (element pointer)
    present_home: ?Reg = null, // [array_base + present] (int-lane presence bitmap ptr)
    len_home: ?Reg = null, // [array_base + asize]   (slot count / bounds limit, for guard_bounds)
};

/// The allocator's output — the sole input `lower` needs (later commits).
pub const Alloc = struct {
    loc: []Loc, // [n] location of each ref's value (slot_load refs resolve to their home)
    last_use: []u32, // [n] index of the last instruction reading each ref
    slot_id_of_ref: []i32, // [n] slots[] index for a slot_load ref, else -1
    slots: []SlotInfo,
    spill_count: u32, // frame slots used (homes + transients); frame = spill_count*8
    used_callee_saved: u16, // bitmask of callee-saved GPRs used (must be push/pop'd)

    // --- callout save area (Phase 2, .value-lane href) ---
    // When a trace contains a .heap-rooted href (per-iteration hash-cell
    // resolution via `resolveHashCell`), the callout clobbers all SysV
    // caller-saved registers. Live homes in those registers must be saved
    // to the frame before the call and restored after. These fields describe
    // the save area appended to the spill region (slots callout_save_base ..
    // callout_save_base + callout_save_count - 1).
    callout_save_base: u32 = 0, // first spill-slot index of save area
    callout_save_count: u32 = 0, // number of 8-byte slots reserved
    // Which caller-saved allocatable registers the save area covers: every
    // r8–r11 / xmm2–xmm15 the allocation hands to any ref, slot home or
    // array-base home. A register no value is ever placed in holds nothing
    // a callout can clobber, so saving it is pure cost (a float-free trace
    // skipped none of its 14 XMM saves and restores).
    callout_gp_mask: u16 = 0,
    callout_xmm_mask: u16 = 0,

    // --- rdx park slot for the inline int mod/idiv lowering (doc 25 D1) ---
    // `idiv` clobbers rdx:rax unconditionally and rdx carries the live
    // `*NativeResult` all body long, so `emitIntDivMod` parks rdx here for
    // the duration of the instruction. An allocator-OWNED unique spill slot
    // (codex medium): consumed from `spill_count` wholly outside the callout
    // save region — never its alignment-padding slot — so it can't alias a
    // spilled operand or the callout's own saved rdx. Addressed `div_save*8`.
    div_save: ?u32 = null,

    // --- tnew out-param word (doc 45 D6) ---
    // The `table_runtime.tnew` callout writes its `**Table` result through a
    // pointer. A DEDICATED allocator-owned frame word (codex: never the
    // callout region's alignment-padding slot — that would alias the
    // callout's own `sub rsp, 8` bracket). One word serves every tnew in the
    // body: the out-param is strictly instruction-local. Addressed
    // `tnew_out*8`; null when the trace allocates no tables.
    tnew_out: ?u32 = null,

    // --- host-call epoch word (doc 63 §5.6) ---
    // `call_host` saves `heap.host_epoch` here before the shim runs, and the
    // following `guard_host_epoch` compares against it. A dedicated frame
    // word with `tnew_out`'s discipline; one serves every site, since a
    // site's guard immediately follows its call. Null without host calls.
    host_epoch_save: ?u32 = null,

    // --- given-up ABI registers (doc 63, register pressure item 3) ---
    // The frame cell each `AbiValue` lives in once its register went to body
    // values (`AbiEvict`), null while it stays in its register. `lower`
    // stores the register there at `body_entry`, and every exit stub reloads
    // it before anything else, so what runs after a stub sees the ABI as it
    // always did. Indexed by `@intFromEnum(AbiValue)`.
    abi_cell: [3]?u32 = .{ null, null, null },
    // The cell an exit stub saves a given-up register to before reloading
    // it, for a register a value some exit reads may be in. Exit code reads
    // such a value there (`exitView`).
    abi_shadow: [3]?u32 = .{ null, null, null },

    // --- const-key arefs (doc 63 §5.10.7 follow-up) ---
    // The trace this allocation describes, so `refBaseReg` can materialize a
    // const-key aref's index as an immediate (`prove.arefConstIdx`) — such an
    // aref has no `loc`. Null in an allocation that never names one.
    trace: ?*const Trace = null,

    // --- shared per-iteration array bases (doc 63 §5.10.7 follow-up) ---
    // Ranges in order of `first`; `base_of[i]` names the ranges body
    // instruction `i` reads its bases through (empty outside `analyze`).
    shared_bases: []const SharedBase = &.{},
    base_of: []const BaseOf = &.{},
    // Body `astore`s whose slot is already present, by instruction index;
    // empty when none is (and outside `analyze`, where every store sets its bit).
    presence_proven: std.DynamicBitSetUnmanaged = .{},

    /// Does the body `astore` at `idx` find its slot already present? True
    /// when an earlier `guard_present` checks the same `aref` (tropt's AREF
    /// CSE makes `t[k] = t[k] + x` share one): that guard ran earlier in the
    /// same pass, and presence is never cleared on trace (I5), so the store's
    /// presence-bit set is a no-op. Only for the store's own body position — a
    /// store emitted at an exit stub (sunk, or a loop-done snapshot) runs where
    /// a lower-indexed guard may not have, so those paths keep the bit set.
    pub fn astorePresenceProven(self: *const Alloc, idx: usize) bool {
        return idx < self.presence_proven.bit_length and self.presence_proven.isSet(idx);
    }

    /// The frame displacement of `v`'s cell when the trace gave its
    /// register up, null while `v` stays in its register.
    pub fn abiDisp(self: *const Alloc, v: AbiValue) ?i32 {
        const c = self.abi_cell[@intFromEnum(v)] orelse return null;
        return @as(i32, @intCast(c)) * 8;
    }

    /// The frame displacement of the cell an exit stub saves `v`'s register
    /// to, null when no value an exit reads is ever in it.
    pub fn shadowDisp(self: *const Alloc, v: AbiValue) ?i32 {
        const c = self.abi_shadow[@intFromEnum(v)] orelse return null;
        return @as(i32, @intCast(c)) * 8;
    }

    /// Where code after an exit stub's head finds a value the body keeps at
    /// `l`: a given-up ABI register with a shadow is its shadow cell.
    pub fn exitLoc(self: *const Alloc, l: Loc) Loc {
        switch (l) {
            .reg => |r| if (AbiValue.ofReg(r)) |v| {
                if (self.abi_shadow[@intFromEnum(v)]) |c| return .{ .spill = c };
            },
            else => {},
        }
        return l;
    }

    /// The allocation as code after an exit stub's head sees it: a value in
    /// a given-up ABI register is in that register's shadow cell, as the
    /// stub reloaded the register. Null when no register has a shadow (the
    /// allocation itself is the view). Only `loc` is the view's own: free it
    /// alone, never `deinit` the view.
    pub fn exitView(self: *const Alloc, gpa: std.mem.Allocator) !?Alloc {
        for (self.abi_shadow) |sh| {
            if (sh != null) break;
        } else return null;
        const loc = try gpa.dupe(Loc, self.loc);
        for (loc) |*l| l.* = self.exitLoc(l.*);
        var view = self.*;
        view.loc = loc;
        return view;
    }

    /// The immediate index of `ref` when it is a const-key aref here.
    pub fn arefImm(self: *const Alloc, ref: usize) ?u32 {
        const t = self.trace orelse return null;
        return prove.arefConstIdx(t, ref);
    }

    /// The register holding `field` of the table body instruction `at`
    /// addresses, shared with the other consumers of its range — null when
    /// `at` loads its own. `at` loads it when it is the range's first.
    pub fn sharedBase(self: *const Alloc, at: usize, field: ArrayBaseField) ?SharedBase {
        if (at >= self.base_of.len) return null;
        const bi = self.base_of[at].get(field);
        if (bi == NO_BASE) return null;
        const b = self.shared_bases[bi];
        // An eviction may have cut the range short of `at`.
        return if (b.reg != null and at >= b.first and at <= b.last) b else null;
    }

    /// Doc 89 §6.5: the in-place outcome of every carried slot.
    pub fn inPlaceCensus(self: *const Alloc) InPlaceCensus {
        var c = InPlaceCensus.initFill(0);
        for (self.slots) |s| {
            if (s.class == .carried) c.getPtr(s.in_place).* +|= 1;
        }
        return c;
    }

    pub fn deinit(self: *Alloc, gpa: std.mem.Allocator) void {
        gpa.free(self.loc);
        gpa.free(self.last_use);
        gpa.free(self.slot_id_of_ref);
        gpa.free(self.slots);
        gpa.free(self.shared_bases);
        gpa.free(self.base_of);
        self.presence_proven.deinit(gpa);
        self.* = undefined;
    }
};

/// An array base pointer a lowering reads off a table: its element data or
/// its presence bitmap. (`len` is a compare operand, never a base.)
pub const ArrayBaseField = enum(u1) { data, present };

/// One table's `field`, loaded once by body instruction `first` and read by
/// every consumer through `last` from `reg`. `reg` is null when the range
/// has one consumer, or when no register was free at `first`: each consumer
/// then loads its own, as it would without sharing.
pub const SharedBase = struct {
    root: u32,
    field: ArrayBaseField,
    first: u32,
    last: u32,
    uses: u32,
    reg: ?Reg = null,
};

pub const NO_BASE: u32 = std.math.maxInt(u32);

/// The shared-base ranges an instruction's two fields read through.
pub const BaseOf = struct {
    data: u32 = NO_BASE,
    present: u32 = NO_BASE,

    pub fn get(self: BaseOf, f: ArrayBaseField) u32 {
        return switch (f) {
            .data => self.data,
            .present => self.present,
        };
    }
};

/// The array bases instruction `i`'s lowering reads (`arrayFieldReg`), and
/// the table they belong to — null for an op that reads none. A scalar op
/// roots one hop away (`aref.a`), a grid cell op two (`gcell.a` = garow,
/// `garow.a`). The bool lane keeps presence in-band in its data bytes and
/// the `.value` lane has no bitmap, so neither reads `present`; nor does a
/// store whose slot is proven present (`store_proven`, see
/// `Alloc.astorePresenceProven`). The single table for the base-home
/// reservation, the shared bases and the lowering.
pub const ArrayBaseUse = struct { root: usize, data: bool = false, present: bool = false };
pub fn arrayBaseUse(t: *const Trace, i: usize, store_proven: bool) ?ArrayBaseUse {
    const ins = t.instrs[i];
    switch (ins.op) {
        .guard_present, .aload, .astore, .astore_append => {
            const aref_ins = t.instrs[ins.a];
            const in_band = aref_ins.aux == BOOL_LANE or aref_ins.aux == VALUE_LANE;
            return switch (ins.op) {
                .guard_present => if (aref_ins.aux == BOOL_LANE)
                    .{ .root = aref_ins.a, .data = true }
                else
                    .{ .root = aref_ins.a, .present = true },
                .aload => .{ .root = aref_ins.a, .data = true },
                else => .{
                    .root = aref_ins.a,
                    .data = true,
                    .present = !in_band and !(ins.op == .astore and store_proven),
                },
            };
        },
        .gload, .gstore, .guard_gpresent => {
            const garow_ins = t.instrs[t.instrs[ins.a].a];
            return switch (ins.op) {
                .gload => .{ .root = garow_ins.a, .data = true },
                .guard_gpresent => .{ .root = garow_ins.a, .present = true },
                else => .{ .root = garow_ins.a, .data = true, .present = true },
            };
        },
        else => return null,
    }
}

/// 1<<reg as a 16-bit register-set bit.
pub fn regBit(r: Reg) u16 {
    return @as(u16, 1) << @intFromEnum(r);
}

/// Allocatable GPRs, in preference order: caller-saved first (no prologue save), then
/// callee-saved (push/pop'd). Excludes rax/rcx (scratch), rbx (completed), rsp, rdi
/// (tags base), rsi (payloads base), and rdx (native result out-param).
pub const ALLOC_ORDER = [_]Reg{ .r8, .r9, .r10, .r11, .rbp, .r12, .r13, .r14, .r15 };
pub const CALLEE_SAVED_MASK: u16 = regBit(.rbp) | regBit(.r12) | regBit(.r13) | regBit(.r14) | regBit(.r15);

/// The three values the native trace ABI keeps in registers (`lower`): the
/// register file's tag lane and payload lane, and the `*NativeResult`
/// out-param. A `.loop` trace can give their registers to body values
/// (`AbiEvict`, doc 63 register pressure item 3).
pub const AbiValue = enum(u2) {
    tags,
    payloads,
    result,

    pub fn reg(v: AbiValue) Reg {
        return switch (v) {
            .tags => .rdi,
            .payloads => .rsi,
            .result => .rdx,
        };
    }

    pub fn ofReg(r: Reg) ?AbiValue {
        return switch (r) {
            .rdi => .tags,
            .rsi => .payloads,
            .rdx => .result,
            else => null,
        };
    }
};
pub const ABI_REG_MASK: u16 = regBit(.rdi) | regBit(.rsi) | regBit(.rdx);
/// The order `AbiEvict` gives the registers up in. Each costs the same (a
/// store per entry, a load per exit taken); rdx first, as the one a dividing
/// body gives up anyway.
const ABI_ORDER = [_]AbiValue{ .result, .payloads, .tags };

/// Preference order for Phase-2 invariant array-base homes: `ALLOC_ORDER` reversed,
/// so base pointers claim the callee-saved tail (r15…r12, rbp) the body's linear
/// scan only reaches under register pressure. A low-pressure trace (e.g. nsieve)
/// therefore hoists its array bases without displacing any hot transient into a
/// spill; a high-pressure one simply leaves a base un-hoisted (per-iter load).
pub const BASE_HOME_ORDER = [_]Reg{ .r15, .r14, .r13, .r12, .rbp, .r11, .r10, .r9, .r8 };

/// Allocatable XMM registers (Phase D float homes/transients). xmm0/xmm1 are the
/// float scratch pair (the SSE analogue of rax/rcx) — never allocated; xmm2..xmm15
/// are the pool. On the SysV/Linux ABI every XMM is *caller-saved*, so a float home
/// needs no prologue save (the `fn([*]Value) callconv(.c)` target owns them all) —
/// hence no XMM analogue of `CALLEE_SAVED_MASK`. The `Reg` indices are reused for
/// XMM (same 0..15 ModRM/REX bits); a `Loc.xmm`/`Place.xmm` tag keeps them disjoint
/// from the identically-indexed GP registers.
/// The caller-saved GPRs every body callout must preserve (rax/rcx are the
/// JIT's scratch pair and deliberately excluded — a callout result rides
/// through the restore in one of them).
pub const CALLOUT_SAVED_GP = [_]Reg{ .r8, .r9, .r10, .r11 };

pub const XMM_ALLOC_ORDER = [_]Reg{
    x64.xmm2,  x64.xmm3,  x64.xmm4,  x64.xmm5,  x64.xmm6,  x64.xmm7,
    x64.xmm8,  x64.xmm9,  x64.xmm10, x64.xmm11, x64.xmm12, x64.xmm13,
    x64.xmm14, x64.xmm15,
};
/// The float scratch pair (analogue of rax/rcx), reserved out of the pool above.
pub const XMM_SCRATCH0: Reg = x64.xmm0;
pub const XMM_SCRATCH1: Reg = x64.xmm1;

pub const AnalyzeError = std.mem.Allocator.Error || error{
    /// cut-2 cannot represent this trace (type-instability, etc.). The caller bails;
    /// the cut-1 stack-slot path (or tier-1a) handles it correctly.
    Bail,
};

/// True iff `op` produces a register-resident value that gets its own location (i.e. a
/// transient: konst / arithmetic / compare). slot_loads resolve to a slot home; guards
/// and the loop marker produce no value.
pub fn isTransient(op: trace_ir.IrOp) bool {
    return switch (op) {
        .konst, .add, .sub, .mul, .div, .band, .bor, .bxor, .shl, .shr, .sar, .neg, .bnot, .iabs, .fabs, .imin, .imax, .fmin, .fmax, .eq, .ne, .lt, .le, .ult => true,
        // doc 57: `not` materializes its 0/1 bool result.
        .not => true,
        // aref materializes idx0 in a register; aload materializes the decoded bool.
        .aref, .aload => true,
        // int_of_float materializes the converted int limit in a register; alen
        // the border int.
        .int_of_float, .ffloor, .fceil, .alen, .tlen => true,
        // fsqrt materializes the `@sqrt` result in a float home (XMM/spill);
        // fsin/fcos/pow materialize their `fmath` kernel callout's result
        // likewise.
        .fsqrt, .fsin, .fcos, .fexp, .flog, .flogb, .ftan, .fasin, .facos, .fatan2, .ftrunc, .fmodf_frac, .pow => true,
        // doc 25: int mod/idiv materialize the floor-adjusted idiv result in
        // a GP home; the float lane its fmath kernel callout result in a
        // float home.
        .mod, .idiv, .rem => true,
        // doc 24: tostr_* materialize the interned `*GcHeader` in a GP home;
        // slen the cp_len int. The snew class (c3) likewise materializes its
        // fresh-or-interned `*GcHeader` result in a GP home.
        .tostr_int, .tostr_num, .slen, .ssub, .srev, .schar1, .srep2, .sjpart, .sjoin, .sconcat, .tbounds, .tconcat, .sgsub, .sfmt => true,
        // doc 26: the case producers materialize their `*GcHeader` in a GP
        // home like the snew class; scp its scalar codepoint int.
        .supper, .slower, .sencode, .sdecode, .scp, .scodes_step => true,
        // doc 30: the match/parse class materialize their status / index /
        // scratch word / `*GcHeader` / parsed number in a home. sgm_setpos
        // and guard_sid are value-less effects/guards — NOT here.
        .sfindp, .smatch, .sgmatch, .scap_int, .scap_str, .str2num_i, .str2num_f => true,
        // href materializes the seeded cell pointer in a register (like aref); hload
        // materializes the decoded scalar field value. hstore/guard_hash are effects.
        // Doc 43 P5: uref/uload are their closed-upvalue-cell twins (uref the
        // seeded cell pointer, uload the decoded scalar); ustore is an effect.
        .href, .hload, .uref, .uload, .tnext, .kvload => true,
        // doc 77 §5.1: load_meta materializes the metatable's `*GcHeader`
        // in a GP home (kind `.heap`).
        .load_meta, .tis_frozen => true,
        // doc 77 §6.6: uvload materializes the cell's value.
        .uvload => true,
        // grid (doc 14): garow materializes the row base (row0, like aref), gcell the
        // flat cell index, gload the decoded int cell. gstore/the grid guards are
        // effects/value-less.
        .garow, .gcell, .gload => true,
        // doc 45 D6: tnew materializes the fresh `*Table`'s `*GcHeader` in a
        // GP home (kind `.heap`), like the snew producer class.
        .tnew, .tclone, .tremove => true,
        // doc 63: host_result materializes the result the shim wrote to the
        // slab, by its kind.
        .host_result => true,
        else => false,
    };
}

/// True iff the op's two operands may be swapped without changing the result. Used
/// both for operand coalescing (either operand's dying register may be reused) and to
/// let the ALU emitter avoid a staging move when the in-register operand is `b`.
pub fn isCommutative(op: trace_ir.IrOp) bool {
    return switch (op) {
        .add, .mul, .band, .bor, .bxor, .eq, .ne => true,
        else => false, // sub, lt, le are order-sensitive
    };
}

// operandReads lives in nativegen_prove.zig (file-split pass); aliased below.

/// Whether two `Loc`s name the same physical home (register or spill slot).
pub fn locEql(x: Loc, y: Loc) bool {
    // A flags compare or an immediate (int or pooled float) has no home, so it
    // shares one with nothing.
    if (x == .flags or y == .flags or x == .imm or y == .imm or x == .fk or y == .fk) return false;
    return Place.eql(locToPlace(x), locToPlace(y));
}

/// Whether a `guard_string` covers `ref` (a `slot_load`): the prologue then
/// pins it to a string.
fn stringPinned(t: *const Trace, ref: u16) bool {
    for (t.instrs) |g| {
        if (g.op == .guard_string and g.a == ref) return true;
    }
    return false;
}

fn tablePinned(t: *const Trace, ref: u16) bool {
    for (t.instrs) |g| {
        if (g.op == .guard_table and g.a == ref) return true;
    }
    return false;
}

/// [doc 30 c4b] Ops whose result is BY CONSTRUCTION an interned `*String` —
/// the `is_string[i] = true` PRODUCER arms of proveKinds Pass B (tostr/snew/
/// case/scap_str classes; NOT the guard-derived sources: a string-guarded
/// slot_load or string konst proves only its own value, not a writeback).
/// Used by the carried-string classification arm: a slot may carry a `.heap`
/// value across iterations only when the φ writeback is one of these. Keep
/// this list a SUBSET of proveKinds' producer set — a missing op merely bails
/// a compilable trace (fail closed); an op here that proveKinds does not
/// treat as a string would be type confusion in the body's static string
/// facts (`slen`, snew operands).
pub fn isStringProducerOp(op: trace_ir.IrOp) bool {
    return switch (op) {
        .tostr_int, .tostr_num, .ssub, .srev, .schar1, .srep2, .supper, .slower, .sencode, .sdecode, .scap_str, .sjpart, .sjoin, .sconcat, .tconcat, .sgsub, .sfmt => true,
        else => false,
    };
}

/// The home-less location konst `i` lowers to, or null when it needs a home:
/// an immediate (`konstImm`) or a float pool constant (`Loc.fk`).
pub fn konstLoc(t: *const Trace, kinds: []const Kind, i: usize) ?Loc {
    const ins = t.instrs[i];
    if (ins.op != .konst) return null;
    if (kinds[i] == .float) return .{ .fk = t.consts[@intCast(ins.aux)].payload.bits };
    return if (konstImm(t, kinds, i)) |v| .{ .imm = v } else null;
}

/// The immediate konst `i` lowers to (`Loc.imm`): an int, bool or nil konst
/// whose payload sign-extends from 32 bits. A heap konst (a 64-bit pointer)
/// and a `.none` one (no native value at all) keep a home; a float konst is
/// `Loc.fk` instead (`konstLoc`).
pub fn konstImm(t: *const Trace, kinds: []const Kind, i: usize) ?i32 {
    const ins = t.instrs[i];
    if (ins.op != .konst) return null;
    switch (kinds[i]) {
        .int, .bool, .nil => {},
        else => return null,
    }
    const bits: i64 = @bitCast(t.consts[@intCast(ins.aux)].payload.bits);
    return std.math.cast(i32, bits);
}

/// Int ops whose result can be computed *into* a destination home in place (win 2). A
/// compare result is Bool, never carried (type-stability bails), and konst has no
/// operand to anchor the home — so only arithmetic/bitwise + unary qualify.
pub fn isCoalescibleOp(op: trace_ir.IrOp) bool {
    return switch (op) {
        .add, .sub, .mul, .band, .bor, .bxor, .neg, .bnot => true,
        else => false,
    };
}

/// Win-2 condition (3), doc 89 §6.5's carried-home targeting (LuaJIT's PHI
/// register hint): can carried slot `s`'s back-edge producer `j` be computed
/// straight into the slot's home? Null when it can, else why not. The caller
/// has already proved the slot's old value is read at `j` at the latest.
///
/// - The producer must materialize its result (`isTransient`, not a konst,
///   which has no code) and not be a body callout, whose save/restore around
///   the call treats the home as a live value to preserve.
/// - When nothing reads the old value at `j`, the home is as free there as
///   any register the linear scan could hand out, so any such producer goes
///   in: a spilled home is a frame cell, which every transient may get.
/// - When the old value is read at `j`, the home is also an operand. Only
///   the shapes operand reuse (win 1) already gives every GP op are sound:
///   the result shares `a`'s register (`b` may be the same ref), or a
///   commutative op's `b`'s, and the op reads the home through nothing else
///   (no `aux` ref, no other ref of the slot). A float op must be two-address
///   (`emitFloatBinOp`), which computes in the home's XMM register (a spilled
///   home: xmm0, then one store). A GP op the lowering updates in place
///   (`isCoalescibleOp`) takes a spilled home too, except `imul`, which has
///   no `[mem], reg` form; any other op needs a register home, as win 1 does.
fn homeTarget(t: *const Trace, slot_id_of_ref: []const i32, last_use: []const u32, callouts: []const u32, s: SlotInfo, sid: usize, j: usize) ?InPlace {
    const def = t.instrs[j];
    if (!isTransient(def.op) or def.op == .konst) return .op;
    if (std.sort.binarySearch(u32, callouts, @as(u32, @intCast(j)), orderU32) != null) return .op;
    const rd = operandReads(def);
    var a_alias = false;
    var b_alias = false;
    for (slot_id_of_ref[0..j], 0..) |owner, r| {
        if (owner != @as(i32, @intCast(sid)) or last_use[r] != j) continue;
        // `x + x` (`b` the same ref as `a`) is win 1's shape too: it gives
        // a dying `a`'s register to the result whatever `b` is.
        if (rd.a and def.a == r and !a_alias) {
            a_alias = true;
        } else if (rd.b and def.b == r and isCommutative(def.op) and !b_alias) {
            b_alias = true;
        } else return .operand;
    }
    if (!a_alias and !b_alias) return null;
    if (a_alias and b_alias) return .operand;
    if (readsAuxRef(def.op)) return .operand;
    if (s.kind == .float) return if (isFloatTwoAddressOp(def.op)) null else .operand;
    if (isCoalescibleOp(def.op)) return if (def.op == .mul and s.home != .reg) .spilled_mul else null;
    return if (s.home == .reg) null else .operand;
}

fn orderU32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

/// A live XMM transient in the linear scan: its register and last use.
const XmmActive = struct { reg: Reg, last: u32 };

/// Operand reuse (win 1) for float op `ins` at `i`: the XMM register of an
/// operand that dies here (`last_use == i`) and is not a slot home — `a`, or
/// for a commutative op `b` — with its active entry taken over for the result's
/// range. Null when neither qualifies.
fn reuseDyingXmm(ins: trace_ir.IrInstr, i: usize, last_use: []const u32, loc: []const Loc, home_xmm_mask: u16, active_xmm: []XmmActive) ?Reg {
    const rd = operandReads(ins);
    const cands = [2]struct { ref: usize, ok: bool }{
        .{ .ref = ins.a, .ok = rd.a },
        .{ .ref = ins.b, .ok = rd.b and isCommutative(ins.op) },
    };
    for (cands) |c| {
        if (!c.ok or loc[c.ref] != .xmm or last_use[c.ref] != i) continue;
        const r = loc[c.ref].xmm;
        if (home_xmm_mask & regBit(r) != 0) continue;
        for (active_xmm) |*e| {
            if (e.reg == r) {
                e.last = last_use[i];
                return r;
            }
        }
    }
    return null;
}

/// Ops that read a third operand, the ref in `aux`, which `operandReads`'
/// two-field shape cannot express (ssub's end index, sfindp's pattern, ...).
pub fn readsAuxRef(op: trace_ir.IrOp) bool {
    return switch (op) {
        .ssub, .scp, .sfindp, .smatch, .tconcat, .sgsub, .tset, .tinsert, .tmove => true,
        else => false,
    };
}

/// Float ops lowered two-address by `emitFloatBinOp`: the result is computed in
/// its own XMM register with `pa` copied there first, so it may share `pa`'s
/// register (or, commutative, `pb`'s) — operand reuse (win 1) and in-place home
/// updates (win 2) both rest on this.
pub fn isFloatTwoAddressOp(op: trace_ir.IrOp) bool {
    return switch (op) {
        .add, .sub, .mul, .div => true,
        else => false,
    };
}

/// Find a slot in the list or append a fresh (unclassified) entry; returns its index.
pub fn findOrAddSlot(slots: *std.ArrayListUnmanaged(SlotInfo), gpa: std.mem.Allocator, slot: u16) !usize {
    for (slots.items, 0..) |s, id| {
        if (s.slot == slot) return id;
    }
    try slots.append(gpa, .{
        .slot = slot,
        .class = undefined,
        .kind = .none,
        .home = undefined,
        .load_ref = -1,
        .store_ref = -1,
        .lane = -1,
        .coalesced = false,
    });
    return slots.items.len - 1;
}

/// See module header. Returns `null` to bail (cut-2 cannot compile this trace); the
/// caller falls back. Runs only on a `proveKinds`-accepted trace, so every op is in the
/// supported subset and `kinds`/`slot_of` are filled.
/// Doc 56 Phase 4 (§4.6 "Register allocation", Q3): an exit adapter reads,
/// at an attachable exit `gi`, every exit-snapshot ref and what the stores it
/// applies read (`exit_attach.forEachStoreRead`) — reads `operandReads` cannot
/// see. Extend each such value computed before `gi` to `gi`, so its place
/// still holds it there; to `gi + 1` when `gi` itself reads it, so operand
/// reuse (win 1, which needs `last_use == gi`) cannot hand its register to
/// `gi`'s own result. Constants and `uref`s need nothing: the adapter
/// rebuilds them. Must run before any allocation decision (the win-2 home
/// coalescing reads `last_use`). Cost O(exits × (snapshot + stores)).
fn extendExitSideLiveness(gpa: std.mem.Allocator, t: *const Trace, last_use: []u32) std.mem.Allocator.Error!void {
    if (t.inline_effects or t.peeled or t.exit_snapshots.len == 0) return;
    const stores = try exit_attach.flushStores(gpa, t);
    defer stores.deinit(gpa);
    for (0..t.instrs.len) |gi| {
        if (!t.exitAttachable(gi)) continue;
        const ext: ExitNeedExtender = .{ .t = t, .gi = gi, .last_use = last_use };
        const si = t.exitSideSnapIdx(gi).?; // attachable implies a snapshot
        const s = t.exit_snapshots[si - 1];
        for (t.exit_snapshot_slots[s.slots_begin..][0..s.slots_len]) |ss| ext.need(ss.ref);
        for (t.exit_frames[s.frames_begin..][0..s.frames_len]) |f| ext.need(f.closure);
        exit_attach.forEachStoreRead(t, gi, si, stores, ext);
    }
}

/// Doc 89 §6.2: whether body exit `i` of `t` restores its own exit record
/// natively (`nativegen_restore`): the trace restores records (committed,
/// or precise, §6.17), the exit is one that does
/// (`exit_attach.exitRestoresRecord`), and lowering emits the exit in the
/// body. Every other exit is the ordinary deopt. The one predicate for
/// liveness, lowering and the restore descriptor; they must agree, or a
/// restore reads a recycled place.
pub fn committedExit(t: *const Trace, kinds: []const Kind, slots: []const SlotInfo, slot_id_of_ref: []const i32, i: usize) bool {
    if (!t.restoresRecords() or !exit_attach.exitRestoresRecord(t, i)) return false;
    return opMayExitInBody(t, kinds, slots, slot_id_of_ref, i);
}

/// Doc 89 §6.4 steps 2–3: whether the exit whose record is `si` (one-based)
/// writes `slot`, a carried slot or a `for` alias, from its source's home,
/// whose entry load is `load_ref`. A slot the record names from another
/// value is restored from that value (step 1). One the record names from
/// its own entry load, or does not name and that tier-0 may read at the
/// resume pc, still has its iteration-entry value: no bytecode before the
/// exit assigned it (the recorder names every `.def` slot live there), so
/// the home writes it (step 2). A slot the record leaves out because it is
/// dead at the resume pc is not written at all (step 3, doc 61's contract:
/// only on a maskable proto). The one predicate for the in-place update
/// gate (`analyzeInner`), the native restore (`nativegen_restore`) and a
/// committed page's adapters (`nativegen_adapter`); they must agree, or an
/// exit reads a home an in-place update already overwrote.
pub fn carriedHomeRow(t: *const Trace, si: trace_ir.SnapIdx, slot: u16, load_ref: i32) bool {
    std.debug.assert(si != 0);
    const rec = t.exit_snapshots[si - 1];
    // Doc 63 §5.2: a coherent record restores nothing. The host op's
    // preflush wrote every home, and no trace code ran since.
    if (rec.coherent) return false;
    for (t.exit_snapshot_slots[rec.slots_begin..][0..rec.slots_len]) |ss| {
        if (ss.slot == slot) return @as(i32, ss.ref) == load_ref;
    }
    // Doc 89 §6.18: at a record with inlined frames the anchor frame is
    // suspended, so its slots are live by its own frozen pc, not by the
    // innermost frame's `resume_pc`.
    const stack = t.exit_frames[rec.frames_begin..][0..rec.frames_len];
    return trace_snapshot.recordSlotLive(rec.survivor(t), stack, rec.resume_pc, slot);
}

/// The slot id whose home carried-row slot `sid` is written from: the
/// index of a `for` alias, else `sid` itself. Null when `sid` writes no
/// carried row (`boundary.carriedWrites`' set).
pub fn carriedRowSource(slots: []const SlotInfo, sid: usize) ?usize {
    const s = slots[sid];
    const src: usize = if (s.class == .alias) @intCast(s.alias_of) else sid;
    if (slots[src].class != .carried) return null;
    return src;
}

/// Doc 89 §6.2: keep every value a committed exit's restore reads live up to
/// that exit, exactly as `extendExitSideLiveness` does for an attachable
/// exit: the record's refs, its frames' closures (doc 89 §6.18 D3a) and the
/// applied stores' operands. Must run before
/// any allocation decision. Cost O(exits × (record + stores)).
fn extendCommittedLiveness(gpa: std.mem.Allocator, t: *const Trace, kinds: []const Kind, slots: []const SlotInfo, slot_id_of_ref: []const i32, last_use: []u32) std.mem.Allocator.Error!void {
    if (!t.restoresRecords()) return;
    const stores = try exit_attach.flushStores(gpa, t);
    defer stores.deinit(gpa);
    for (0..t.instrs.len) |gi| {
        if (!committedExit(t, kinds, slots, slot_id_of_ref, gi)) continue;
        const ext: ExitNeedExtender = .{ .t = t, .gi = gi, .last_use = last_use };
        const s = t.exit_snapshots[t.instrs[gi].snap - 1];
        for (t.exit_snapshot_slots[s.slots_begin..][0..s.slots_len]) |ss| ext.need(ss.ref);
        for (t.exit_frames[s.frames_begin..][0..s.frames_len]) |f| ext.need(f.closure);
        exit_attach.forEachStoreRead(t, gi, t.instrs[gi].snap, stores, ext);
    }
}

const ExitNeedExtender = struct {
    t: *const Trace,
    gi: usize,
    last_use: []u32,

    pub fn need(self: ExitNeedExtender, ref: usize) void {
        if (ref >= self.gi) return; // rebuilt by the adapter, or refused by it
        switch (self.t.instrs[ref].op) {
            .konst, .uref => return,
            else => {},
        }
        const rd = operandReads(self.t.instrs[self.gi]);
        const reads = (rd.a and self.t.instrs[self.gi].a == ref) or (rd.b and self.t.instrs[self.gi].b == ref);
        const until: u32 = @intCast(if (reads) self.gi + 1 else self.gi);
        if (self.last_use[ref] < until) self.last_use[ref] = until;
    }
};

pub fn analyze(gpa: std.mem.Allocator, t: *const Trace, kinds: []const Kind, slot_of: []const i32) ?Alloc {
    return analyzeWith(gpa, t, kinds, slot_of, .{});
}

/// Allocation options. The defaults reproduce `analyze` exactly.
pub const AnalyzeOpts = struct {
    /// Doc 56 Phase 4: keep every value an attachable exit's adapter reads
    /// live up to that exit (`extendExitSideLiveness`).
    exit_side: bool = false,
};

pub fn analyzeWith(gpa: std.mem.Allocator, t: *const Trace, kinds: []const Kind, slot_of: []const i32, opts: AnalyzeOpts) ?Alloc {
    return analyzeInner(gpa, t, kinds, slot_of, opts) catch |e| switch (e) {
        error.Bail, error.OutOfMemory => null,
    };
}

pub fn analyzeInner(gpa: std.mem.Allocator, t: *const Trace, kinds: []const Kind, slot_of: []const i32, opts: AnalyzeOpts) AnalyzeError!Alloc {
    const n = t.instrs.len;

    // Phase E1/E2: the preheader marker (if any) splits the trace into a run-once
    // region (index < marker) and the per-iteration body. Run-once value refs and
    // every internal φ get a *computed home* — a register/spill held across the whole
    // loop, written once in the prologue (an internal φ also updates at the back-edge),
    // and NEVER flushed at deopt (they back no tier-0 slot; tier-0 recomputes on replay).
    var marker_idx: ?usize = null;
    for (t.instrs, 0..) |ins, i| {
        if (ins.op == .preheader) {
            marker_idx = i;
            break;
        }
    }

    var slots: std.ArrayListUnmanaged(SlotInfo) = .empty;
    errdefer slots.deinit(gpa);

    const slot_id_of_ref = try gpa.alloc(i32, n);
    errdefer gpa.free(slot_id_of_ref);
    @memset(slot_id_of_ref, -1);

    // --- classification: gather slot_loads, then slot-bound φ writebacks ---
    for (t.instrs, 0..) |ins, i| {
        if (ins.op != .slot_load) continue;
        const slot: u16 = @intCast(slot_of[i]); // validated >= 0 in proveKinds
        const id = try findOrAddSlot(&slots, gpa, slot);
        slots.items[id].load_ref = @intCast(i);
        slot_id_of_ref[i] = @intCast(id);
    }
    // A slot-bound φ (aux >= 0) is the loop-carried writeback the old exit_store was:
    // `aux` is the tier-0 slot, `b` is the body value carried to the next iteration.
    // Internal φs (aux == PHI_INTERNAL) back no slot — they get a computed home in a
    // later phase, not a slot class here.
    for (t.instrs) |ins| {
        if (ins.op != .phi or ins.aux < 0) continue;
        const id = try findOrAddSlot(&slots, gpa, @intCast(ins.aux));
        slots.items[id].store_ref = ins.b;
    }
    for (slots.items) |*s| {
        const loaded = s.load_ref >= 0;
        const stored = s.store_ref >= 0;
        const one_shot = t.instrs[n - 1].op == .terminal or t.instrs[n - 1].op == .link;
        if (loaded and stored and one_shot) {
            // A one-shot trace (a `.terminal` head close, or a `.link`
            // hand-off to ANOTHER trace) never feeds its snapshot back into
            // its own prologue. Keep the entry home immutable, independently
            // of the outgoing value's kind: both closes flush every slot-bound
            // φ from its `store_ref` with the STORE kind, never from the home,
            // and failed guards leave entry regs intact. So the entry and the
            // writeback may be of any two classes — a doc 56 exit-side child
            // starting mid-statement routinely loads a table temp that the
            // body then reuses for an int (doc 58 B2 flip), and doc 34's
            // spectral `a` loads float and stores int 0.
            s.class = .invariant;
            s.kind = kinds[@intCast(s.load_ref)];
        } else if (loaded and stored) {
            s.class = .carried;
            // A carried slot is treated as ONE boxable scalar kind end-to-end: the
            // prologue tag-checks it, the body keeps it in a same-class home, and the
            // deopt flush re-boxes it with that tag. Phase D widens the admissible set
            // from int to {int, float}; bool/ptr/aref carried still bail.
            const lk = kinds[@intCast(s.load_ref)];
            const sk = kinds[@intCast(s.store_ref)];
            if ((lk == .ptr and (sk == .ptr or sk == .heap)) or
                (lk == .heap and (sk == .ptr or sk == .heap) and tablePinned(t, @intCast(s.load_ref))))
            {
                // [doc 22 §A.1] Carried-heap: a guard_table-covered table slot whose φ
                // writeback is itself a table (`bi = b[i]` — a VALUE_LANE aload result,
                // or another table slot_load). The slot's kind becomes `.heap`, NOT
                // `.ptr`: every `.ptr`-keyed analysis and prologue hoist (lane/grid
                // pinning, C2 type+metatable checks, array-base homes) then skips it by
                // kind mismatch, because those entry-time facts describe only the first
                // iteration's table. The home is a GP register/spill holding the current
                // `*GcHeader`, refreshed by the back-edge φ shuffle; in-body table facts
                // come from the DYNAMIC forms (per-iteration guard_table/guard_hash, the
                // resolveHashCell href callout) via `isCarriedHeapRoot`, and both the
                // entry tag-check and every flush use TAG_HEAP. Structural bails below
                // refuse anything this cut cannot check per-iteration (grid roots).
                s.kind = .heap;
            } else if (lk == .heap and sk == .heap) {
                // [doc 30 c4b] Carried STRING: a `guard_string`-covered slot whose φ
                // writeback is a STATIC string producer — the gmatch for-in's loop
                // variable, where each iteration's `w` is the fresh `scap_str`
                // result. Soundness is split across the iterations exactly like
                // carried-heap tables, but with a STRONGER entry pin and a STRONGER
                // writeback proof, because the body's string facts (`slen`, snew
                // operands) are static — there are no per-iteration dynamic guards
                // to fall back on:
                //   * iteration 1 (the entry value): `is_string` makes the prologue
                //     keep the FULL guard_string pin — the [RV-1] TAG_HEAP tag-lane
                //     check plus `header.type == string`;
                //   * iterations 2+ (the carried value): the writeback must be a
                //     producer whose result is a `*String` by construction
                //     (`isStringProducerOp`), so string-ness holds with no check,
                //     or another pinned slot_load (a loop that only moves its
                //     strings around, doc 63 §5.10.7). That load is a string at
                //     entry by its own pin and, carried, by this same rule, so
                //     string-ness holds by induction over the iterations. Or
                //     (doc 85) a heap value read out of a table under its own
                //     `guard_string`, which the body checks before the back
                //     edge on every iteration (`cur = obj.name`).
                // The home is a GP register/spill holding the current `*GcHeader`,
                // refreshed by the back-edge φ shuffle; every flush uses TAG_HEAP
                // (heap boxing is type-agnostic — the type lives in the header).
                // The [doc 22 §A.2] GC-admission sweep below already covers this
                // slot (keyed on kind `.heap`, any class), and the structural bails
                // refuse any table-shaped op rooted at it. An unpinned `.heap` load
                // or a non-producer writeback (e.g. a `.ptr` table masquerading
                // through kind `.heap`) fails closed.
                const lref: u16 = @intCast(s.load_ref);
                const sref: u16 = @intCast(s.store_ref);
                if (!stringPinned(t, lref)) return error.Bail;
                const sop = t.instrs[sref].op;
                const pinned_src = sop == .slot_load or prove.isLoadedHeapRef(t, kinds, sref);
                if (!isStringProducerOp(sop) and !(pinned_src and stringPinned(t, sref))) return error.Bail;
                s.kind = .heap;
                s.is_string = true;
            } else if (lk == .boxed and sk == .boxed) {
                // One-shot boxed pass-through: the payload home is raw bits and
                // terminal writeback copies the tag lane separately. It is never
                // inspected or loop-carried (proveKinds gates both properties).
                s.kind = .boxed;
            } else if (lk == .none) {
                // Doc 45 D6: WRITE-DOMINATED carried slot — the entry load is
                // snapshot-only (`.none`: the body never reads it, only an exit
                // record names it; until doc 89 §6.17 P3 a precise recording
                // force-loaded the whole window, so every such slot had one)
                // while the φ writeback re-defines the slot every iteration
                // (`local t = {}`). The home carries the STORE class, and the
                // prologue tag-check pins the ENTRY value to that same class,
                // which is what makes the pre-first-write snapshot flush
                // byte-exact: re-boxing payload bits under the checked tag
                // reproduces the entry Value verbatim (TAG_HEAP boxing is
                // type-agnostic, so any heap object — table, string —
                // round-trips; int/float likewise under their checked tag,
                // and bool too, whose 8 payload bytes are a canonical 0/1).
                // An entry value of a different class refuses in the prologue
                // → tier-1a, fail closed.
                if (sk == .int or sk == .float or sk == .heap or sk == .bool or sk == .nil) {
                    s.kind = sk;
                } else if (sk == .ptr or sk == .native or sk == .func) {
                    s.kind = .heap; // raw *GcHeader → TAG_HEAP boxing
                } else {
                    return error.Bail;
                }
            } else {
                // [RV-4 / review P0] The *load* class fixes the prologue tag-check and the
                // home's register class. Outside the carried-heap and carried-string
                // cases above, a `.ptr` load carried would skip the table/lane checks
                // and reinterpret an int/float payload as a `*GcHeader` → type
                // confusion; only a boxable scalar may be carried. Doc 57: a pinned
                // `.bool` is one (GP home, canonical 0/1; RV-3 below demands a
                // `.bool` update). A `.nil` never is.
                if (lk != .int and lk != .float and lk != .bool) return error.Bail;
                // [RV-3] type-stability: the store class must match the load class in a
                // `.loop` trace. A slot loaded int but stored float (or vice versa)
                // would pass the once-hoisted prologue guard forever while the oracle
                // re-checks every iteration and deopts — and the home's register class
                // (GP vs XMM) would be wrong. (Doc 34's `.link` exemption is gone
                // from here: one-shot traces never reach this branch — they are
                // `.invariant` above, which admits any load/store pair.)
                if (sk != lk) {
                    if (t.peeled and isNumKind(lk) and isNumKind(sk)) {
                        // Doc 39: a peeled trace's widened carried slot (int entry,
                        // float steady state). Accepted iff the peeled post-pass
                        // below finds the slot-bound φ's steady-φ association —
                        // the entry home keeps the load class (the prologue keeps
                        // demanding TAG_INT, which is what fresh instances
                        // present); the steady value lives in the internal φ's
                        // computed home and every flush re-boxes from there.
                    } else {
                        return error.Bail;
                    }
                }
                s.kind = lk;
            }
        } else if (loaded) {
            s.class = .invariant;
            // int OR ptr (a guard_table-covered table slot, read-only loop-invariant).
            s.kind = kinds[@intCast(s.load_ref)];
        } else {
            s.class = .write_only;
            s.kind = kinds[@intCast(s.store_ref)];
        }
    }
    // Doc 57: value pins on slot loads — record the pinned payload, and mark
    // an invariant pinned slot nothing else reads as home-less (`pin_only`).
    // Doc 89 §6.15: an invariant scalar slot read only by its own entry
    // checks is home-less too (`check_only`). One pass gathers every ref's
    // readers (`Readers`), so this is O(IR + slots), not a scan per slot.
    {
        const readers = try gpa.alloc(Readers, n);
        defer gpa.free(readers);
        gatherReaders(t, readers);
        for (slots.items) |*s| {
            if (s.load_ref < 0) continue;
            const r = readers[@intCast(s.load_ref)];
            s.pin = r.pin;
            if (s.class != .invariant) continue;
            if (s.kind == .nil or (s.kind == .bool and s.pin != null)) {
                s.pin_only = !r.value and !r.tag;
            } else if (s.kind == .int or s.kind == .float or s.kind == .bool) {
                s.check_only = !r.value;
            }
        }
    }
    // Doc 39: peeled-trace steady-φ association. For every carried slot of a
    // peeled trace, connect the slot to its internal (steady-state) φ via the
    // slot-bound φ's `a` field (stamped by the recorder at commit;
    // assertWellFormed pins that a nonzero `a` points at a PHI_INTERNAL φ).
    // Post-run-once, the slot's live value rides that φ's computed home — the
    // entry home is DEAD after iteration 1 (all slot_load uses are in the
    // run-once region), so the back-edge shuffle skips it and the deopt flush
    // reads the steady home instead. Fail-closed rules:
    //   * widened slot (store kind ≠ load kind) with NO steady φ → Bail: the
    //     back-edge move into the load-class home would be class-mismatched and
    //     the flush tag wrong. (`a == 0` means the body pass never read the
    //     slot before writing it — a shape v1 does not home.)
    //   * steady φ present but its kind ≠ the store kind → Bail (malformed).
    //   * scalar carried only: the carried-heap/carried-string classes keep
    //     their own machinery (their per-iteration facts are body-anchored) —
    //     v1 refuses them in a peeled trace rather than reasoning about their
    //     run-once/steady split.
    if (t.peeled) {
        for (slots.items) |*s| {
            if (s.class != .carried) continue;
            if (s.kind == .heap or s.kind == .ptr) return error.Bail;
            const sk = kinds[@intCast(s.store_ref)];
            // Find this slot's slot-bound φ and read its steady association.
            var steady: i32 = -1;
            for (t.instrs) |p| {
                if (p.op == .phi and p.aux >= 0 and @as(u16, @intCast(p.aux)) == s.slot) {
                    if (p.a != 0) steady = @intCast(p.a);
                    break;
                }
            }
            if (steady >= 0) {
                if (kinds[@intCast(steady)] != sk) return error.Bail;
                s.steady_phi = steady;
                s.steady_kind = sk;
            } else if (sk != s.kind) {
                return error.Bail; // widened but write-only-in-body: no steady home
            }
        }
    }
    // A numeric `for`'s visible variable entered bound to the index
    // (`for_alias`). When the body also writes it the index's update, the
    // two hold one value at every exit, so the visible slot needs neither a
    // home nor the write-only commit each back-edge: exits write it from the
    // index. Anything else (a body that reassigns `i`, a one-shot close)
    // leaves it write-only.
    if (t.for_alias) |fa| alias: {
        var vid: ?usize = null;
        var xid: ?usize = null;
        for (slots.items, 0..) |s, id| {
            if (s.slot == fa.visible) vid = id;
            if (s.slot == fa.index) xid = id;
        }
        const v = &slots.items[vid orelse break :alias];
        const x = slots.items[xid orelse break :alias];
        if (v.class != .write_only or x.class != .carried) break :alias;
        if (x.kind != .int and x.kind != .float) break :alias;
        if (v.store_ref != x.store_ref) break :alias;
        v.class = .alias;
        v.alias_of = @intCast(xid.?);
    }

    // [doc 22 §A.1, fail closed] Structural bails for carried-heap slots. The
    // `.ptr`-keyed lane/grid analyses below skip a carried-heap slot by kind
    // mismatch, so no entry-time fact is ever hoisted for one. Supported are the
    // ops whose dynamic in-body forms re-check the CURRENT table each iteration:
    // the hash path (href/guard_table/guard_hash) and — doc 63 §5.10.7 — the
    // scalar array path (guard_lane's inline lane-byte compare; aref consumers
    // reach data/present/asize through `arrayFieldReg`'s per-iteration load,
    // because the base-home reservation below skips non-`.ptr` slots exactly as
    // the prologue does). A grid root has no dynamic form (its lane/elem/stride
    // checks exist only in the prologue), so garow/guard_grid/guard_stride are
    // refused. And the dynamic forms are only per-iteration if they sit in the
    // body — a placement before the preheader marker would run once, checking
    // iteration 1's table only, so that too is refused. (An aref needs no row:
    // proveKinds admits one only behind a dominating guard_lane on its root.)
    for (slots.items) |s| {
        if (s.class != .carried or s.kind != .heap) continue;
        const lr: u16 = @intCast(s.load_ref);
        const ms: usize = marker_idx orelse 0;
        for (t.instrs, 0..) |g, gi| {
            switch (g.op) {
                // No entry-hoisted per-table fact may root at a per-iteration table.
                .garow, .guard_grid, .guard_stride => {
                    if (g.a == lr) return error.Bail;
                },
                .guard_table, .href, .guard_lane => if (g.a == lr and gi < ms) return error.Bail,
                .guard_hash => if (t.instrs[g.a].a == lr and gi < ms) return error.Bail,
                else => {},
            }
        }
    }
    // Every body callout, in index order. Slot classes and kinds are final
    // here, so this is the `bodyCalloutOf` answer for the rest of the
    // analysis: the GC audit below, the shared-base ranges and the callout
    // save area all read it rather than rescanning the trace.
    var callouts: std.ArrayList(u32) = .empty;
    defer callouts.deinit(gpa);
    for (0..n) |ci| {
        if (bodyCalloutOf(t, kinds, slots.items, slot_id_of_ref, ci) != null) try callouts.append(gpa, @intCast(ci));
    }
    // [doc 22 §A.2] Heap-φ GC admission: a `.heap`-kind slot (carried OR
    // write-only) keeps a raw `*GcHeader` unrooted in a register/spill across the
    // body, sound only while no body callout can trigger a collection. Check every
    // callout against the HelperCaps table; refuse the trace if any may GC.
    {
        var has_heap_phi = false;
        for (slots.items) |s| {
            if (s.kind == .heap) {
                has_heap_phi = true;
                break;
            }
        }
        if (has_heap_phi) {
            for (callouts.items) |ci| {
                const c = bodyCalloutOf(t, kinds, slots.items, slot_id_of_ref, ci).?;
                // Doc 63 §5.7: a host call may collect, but nothing reads
                // a pre-call value until its `guard_host_epoch` has
                // proven no collection ran (finalize's placement rule).
                if (c == .host_call) {
                    std.debug.assert(ci + 1 < n and t.instrs[ci + 1].op == .guard_host_epoch);
                    continue;
                }
                if (calloutMayCollect(c)) return error.Bail;
            }
        }
    }
    // A `.ptr` (table) invariant slot accessed as an ARRAY needs the lane its
    // `guard_lane` pins, so the prologue can check it once. Locate the guard_lane
    // covering the slot_load. A table accessed only via the HASH part (H1: `href`,
    // no `aref`) carries no array lane — the recorder emits `guard_table` but no
    // `guard_lane` — so `s.lane` stays -1 and the prologue skips the lane check (the
    // data/present/len array-base hoist is likewise keyed on aref usage, so a
    // hash-only slot gets none). A table used BOTH ways has the guard_lane and is
    // pinned normally. The table-type + metatable prologue checks cover the hash
    // path's validity regardless of lane.
    for (slots.items) |*s| {
        if (s.kind != .ptr) continue;
        if (s.class.homeless()) continue;
        const lr: u16 = @intCast(s.load_ref);
        // An aref on this slot REQUIRES a guard_lane (the recorder always emits both);
        // a malformed trace with array access but no lane would miscompile, so track it.
        var has_aref = false;
        var guards: u32 = 0;
        var any_meta_guards: u32 = 0;
        var allow_grid_guards: u32 = 0;
        for (t.instrs) |g| {
            if (g.op == .aref and g.a == lr) has_aref = true;
            if (g.op == .guard_lane and g.a == lr) {
                s.lane = g.aux;
                if (trace_code.isOneShotAnchor(t.anchor.pc) and !t.inline_effects)
                    s.lane_in_body = true;
            }
            if (g.op == .guard_table and g.a == lr) {
                guards += 1;
                if (g.aux & trace.GUARD_TABLE_ANY_META != 0) any_meta_guards += 1;
                if (g.aux & trace.GUARD_TABLE_ALLOW_GRID != 0) allow_grid_guards += 1;
                if (g.aux & trace.GUARD_TABLE_WRITABLE != 0) s.writable = true;
                if (g.aux & trace.GUARD_TABLE_NO_GRID != 0) s.no_grid = true;
            }
        }
        s.meta_ok = guards != 0 and any_meta_guards == guards;
        s.not_grid = guards != 0 and allow_grid_guards != guards;
        if (has_aref and s.lane < 0) return error.Bail; // array access without a pinned lane
    }
    // A `.ptr` table accessed as a GRID (doc 14) carries no `guard_lane`; instead a
    // `guard_grid` pins `lane == .grid ∧ grid_elem` and a `guard_stride` pins the row
    // width. Tag the slot with the meta-lane GRID_LANE plus the recorded grid_elem and
    // stride so the prologue can verify all three once per entry. A table is a grid OR
    // a scalar array at any instant — never both — so a slot already carrying a scalar
    // lane (set above) here is malformed; bail rather than miscompile.
    for (slots.items) |*s| {
        if (s.kind != .ptr) continue;
        if (s.class.homeless()) continue;
        const lr: u16 = @intCast(s.load_ref);
        var has_garow = false;
        var ge: i32 = -1;
        var gs: i32 = -1;
        for (t.instrs) |g| {
            if (g.op == .garow and g.a == lr) has_garow = true;
            if (g.op == .guard_grid and g.a == lr) ge = g.aux;
            if (g.op == .guard_stride and g.a == lr) gs = g.aux;
        }
        if (!has_garow) continue;
        if (s.lane >= 0 or ge < 0 or gs < 0) return error.Bail;
        s.lane = GRID_LANE;
        s.lane_in_body = false;
        s.grid_elem = ge;
        s.grid_stride = gs;
    }
    // A `.func` (cross-frame callee snapshot) invariant slot carries the recorded
    // `Proto.id` from its covering `guard_func`, checked once in the prologue (the
    // upvalue/global cell is re-resolved + re-seeded each entry, so it cannot change
    // within a native run). Locate the guard_func and stash its id on the slot.
    for (slots.items) |*s| {
        if (s.kind != .func) continue;
        // Doc 44: a WRITE-ONLY `.func` slot (a head trace's φ writeback of the
        // callee closure into the child frame) is never prologue-checked — the
        // guard_func covers the LOADED snapshot slot, and the flush re-boxes
        // the already-verified pointer. No id to stash.
        if (s.load_ref < 0) continue;
        const lr: u16 = @intCast(s.load_ref);
        var found = false;
        for (t.instrs) |g| {
            if (g.op == .guard_func and g.a == lr) {
                if (found and @as(u32, @bitCast(g.aux)) != s.func_id) {
                    // Two guard_funcs on one snapshot with *different* recorded ids:
                    // the prologue checks one id, but the oracle re-checks each and
                    // would side-exit on the second — a divergence. The recorder never
                    // emits this (dedup → one synthetic slot → one resolved closure →
                    // one id), so it can only arise malformed. Bail, don't miscompile.
                    return error.Bail;
                }
                s.func_id = @bitCast(g.aux);
                found = true;
            }
        }
        // proveKinds only set .func via a guard_func, so one always exists.
        // Defensive: bail rather than miscompile.
        if (!found) return error.Bail;
    }
    // A `.native` (pure-builtin callee snapshot) invariant slot carries the recorded
    // `RecordedBuiltin` ordinal from its covering `guard_builtin`, checked once in the
    // prologue (the upvalue/global cell is re-resolved + re-seeded each entry, so it
    // cannot change within a native run). Locate the guard_builtin and stash its tag.
    for (slots.items) |*s| {
        if (s.kind != .native) continue;
        // Same write-only guard as the `.func` loop above: no load → no
        // prologue identity check → nothing to stash.
        if (s.load_ref < 0) continue;
        const lr: u16 = @intCast(s.load_ref);
        var found = false;
        for (t.instrs) |g| {
            if (g.op == .guard_builtin and g.a == lr) {
                if (found and g.aux != s.recorded_tag) {
                    // Two guard_builtins on one snapshot with *different* recorded tags:
                    // the prologue checks one, but the oracle re-checks each and would
                    // side-exit on the second — a divergence. The recorder never emits
                    // this (one seeded callee → one tag), so it can only arise malformed.
                    return error.Bail;
                }
                s.recorded_tag = g.aux;
                found = true;
            }
        }
        // proveKinds only set .native via a guard_builtin, so one always exists.
        if (!found) return error.Bail;
    }
    // A `.heap` INVARIANT slot (doc 24 c3) can only arise via a covering
    // `guard_string` (proveKinds' sole path to an invariant `.heap` slot_load);
    // tag it so the prologue emits the once-per-entry `header.type == string`
    // check. Defensive: bail rather than miscompile if no guard is found — an
    // unpinned invariant heap slot would let a table payload flow into the snew
    // callouts as a `*String`. (A CARRIED `.heap` string slot got the same
    // `is_string` tag — plus the writeback-producer proof — in the doc 30 c4b
    // classification arm above; this block is the invariant half only.)
    // Doc 63: the other path is a `guard_native`-covered host callee, which
    // its body guard identity-checks against the native constant, so it needs
    // no type pin. A table has its own guard.
    for (slots.items) |*s| {
        if (s.class != .invariant or s.kind != .heap) continue;
        const lr: u16 = @intCast(s.load_ref);
        var string = false;
        var host = false;
        for (t.instrs) |g| {
            if (g.op == .guard_string and g.a == lr) string = true;
            if ((g.op == .guard_native or g.op == .guard_table) and g.a == lr) host = true;
        }
        if (!string and !host) return error.Bail;
        s.is_string = string;
    }

    // --- liveness: last_use, single backward pass; carried/write store_refs live to the marker ---
    const last_use = try gpa.alloc(u32, n);
    errdefer gpa.free(last_use);
    for (last_use, 0..) |*lu, i| lu.* = @intCast(i); // live at least at its own def
    // Doc 63 register pressure, item 2: which refs are read from their
    // homes, gathered along the liveness walks (`HomeReads`). A one-shot
    // trace runs its prologue as often as its body, so a slot the body never
    // reads saves it nothing there: only a looping trace asks.
    var home_reads: HomeReads = if (t.instrs[n - 1].op == .loop) try .init(gpa, n) else .{};
    defer home_reads.deinit(gpa);
    {
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            const ins = t.instrs[i];
            const rd = operandReads(ins);
            if (rd.a) {
                if (last_use[ins.a] < i) last_use[ins.a] = @intCast(i);
                home_reads.readA(t, kinds, slots.items, slot_id_of_ref, i);
            }
            // A const-key aref's key is an immediate (`prove.arefConstIdx`).
            if (rd.b and prove.arefConstIdx(t, i) == null) {
                if (last_use[ins.b] < i) last_use[ins.b] = @intCast(i);
                home_reads.read(ins.b);
            }
        }
    }
    // The value feeding ANY φ's back-edge update (slot-bound OR internal) must survive
    // to the shuffle/commit at the terminal `loop` (operandReads does not count φ.b, so
    // this explicit extension is its only liveness — exactly as the old exit_store had).
    for (t.instrs) |ins| {
        if (ins.op != .phi) continue;
        if (last_use[ins.b] < n - 1) last_use[ins.b] = @intCast(n - 1);
        home_reads.read(ins.b);
        if (ins.aux == trace.PHI_INTERNAL or ins.a != 0) home_reads.read(ins.a);
    }
    // A dynamically-rooted href reads ins.a (the per-iteration *GcHeader — a
    // VALUE_LANE aload result, or a carried-heap slot_load) but
    // `operandReads(.href)` returns {false, false} (the loop-invariant path reads
    // from the seeded slab slot, not from operand refs). Extend the root's
    // liveness here so it survives to the href and the guard_hash that follows it.
    // guard_hash also reads href_ins.a (the same root) to check hash population.
    // (For a carried-heap slot_load the extension is a no-op — its loc IS the
    // pinned slot home — but routing both roots through the one predicate keeps
    // analysis and lowering deciding identically.)
    for (t.instrs, 0..) |ins, i| {
        if (ins.op == .href and isDynHref(t, kinds, slots.items, slot_id_of_ref, i)) {
            if (last_use[ins.a] < i) last_use[ins.a] = @intCast(i);
            if (t.instrs[ins.b].op != .konst and last_use[ins.b] < i) last_use[ins.b] = @intCast(i);
        }
        if (ins.op == .href) {
            home_reads.read(ins.a);
            home_reads.read(ins.b);
        }
        if (ins.op == .guard_hash) {
            const href_ins = t.instrs[ins.a];
            if (isDynHref(t, kinds, slots.items, slot_id_of_ref, ins.a)) {
                if (last_use[href_ins.a] < i) last_use[href_ins.a] = @intCast(i);
            }
        }
        // doc 43 P3: aref consumers reach the TABLE lazily through `aref.a`
        // (arrayFieldReg / the guard_bounds asize fallback), but operandReads
        // counts only the aref token — sound for a `.ptr` root (the table
        // lives in a pinned slot home for the whole trace), unsound for a
        // dynamic root (an hload'd table field / VALUE_LANE element), whose
        // SSA range would otherwise end at its last DIRECT use and hand the
        // consumers a recycled register as the "table". Extend the root's
        // liveness to every reach-through consumer, the dyn-href precedent.
        switch (ins.op) {
            .guard_bounds, .guard_present, .guard_append, .aload, .astore, .astore_append => {
                const aref_ins = t.instrs[ins.a];
                if (aref_ins.op == .aref and isDynTableRoot(kinds, slots.items, slot_id_of_ref, aref_ins.a)) {
                    if (last_use[aref_ins.a] < i) last_use[aref_ins.a] = @intCast(i);
                }
            },
            else => {},
        }
        // A grid gstore raises its row's logical length as `gridSet` does
        // (`row_len[row0] = max(row_len[row0], col)`), so it reads the garow
        // token (row0) and the column ref through its gcell, neither of which
        // `operandReads` sees. Keep both live to the store.
        if (ins.op == .gstore) {
            const gcell_ins = t.instrs[ins.a];
            if (last_use[gcell_ins.a] < i) last_use[gcell_ins.a] = @intCast(i);
            if (last_use[gcell_ins.b] < i) last_use[gcell_ins.b] = @intCast(i);
        }
        // ssub (doc 24 c3) and scp (doc 26) read a THIRD operand — the
        // end-index ref in `aux` — which `operandReads`' two-field shape
        // cannot express. Extend its liveness here, exactly as the dyn-href
        // root above, so the end index survives to the callout's staging
        // (ssub → rcx, scp → rdx).
        if (readsAuxRef(ins.op)) {
            // Doc 30: sfindp/smatch join the ternary club — their PATTERN
            // ref rides `aux` and must survive to the callout staging.
            const ar: usize = @intCast(ins.aux);
            if (last_use[ar] < i) last_use[ar] = @intCast(i);
            home_reads.read(@intCast(ar));
        }
    }
    // A table is prologue-only only once Phase 2 has seated every base it
    // needs; until then it must not give up its register, or a base that
    // then fails to seat would leave the body reloading it from a cell.
    var pending_table: std.DynamicBitSetUnmanaged = .{};
    defer pending_table.deinit(gpa);
    // The `prologue_only` slots that hold a register (`evictPrologueOnly`),
    // each listed once its home is assigned.
    var evictable: std.ArrayList(u16) = .empty;
    defer evictable.deinit(gpa);
    if (home_reads.on()) {
        pending_table = try .initEmpty(gpa, slots.items.len);
        for (slots.items, 0..) |*s, sid| {
            if (s.class != .invariant or s.kind == .none or s.pin_only or s.check_only or s.load_ref < 0) continue;
            if (!home_reads.prologueOnly(@intCast(s.load_ref))) continue;
            if (s.kind == .ptr) pending_table.set(sid) else s.prologue_only = true;
        }
    }
    if (opts.exit_side) try extendExitSideLiveness(gpa, t, last_use);
    // Doc 89 §6.2: an exit's restore reads its record's refs and its
    // applied stores' operands where the body left them. Exactly the
    // instructions whose lowering can take an exit extend (`committedExit`
    // asks `opMayExitInBody`, the closed inventory of body exits): the
    // record an exit-free op names is never restored, so extending for it
    // would only waste registers. A host call's preflush (doc 63 §5.5)
    // restores its `guard_native`'s record, at that guard.
    try extendCommittedLiveness(gpa, t, kinds, slots.items, slot_id_of_ref, last_use);

    // --- allocation: pin slot homes, then linear-scan the transients ---
    const loc = try gpa.alloc(Loc, n);
    errdefer gpa.free(loc);
    for (loc) |*l| l.* = .{ .spill = 0 }; // placeholder for value-less refs (guards/loop)

    var free: u16 = comptime blk: {
        var m: u16 = 0;
        for (ALLOC_ORDER) |r| m |= regBit(r);
        break :blk m;
    };
    // The disjoint XMM pool (Phase D). Bits are the same 0..15 index space; a float
    // home/transient draws from here, an int/bool/ptr from `free`.
    var free_xmm: u16 = comptime blk: {
        var m: u16 = 0;
        for (XMM_ALLOC_ORDER) |r| m |= regBit(r);
        break :blk m;
    };
    var spill_count: u32 = 0;
    var used_callee: u16 = 0;
    var home_reg_mask: u16 = 0;
    var home_xmm_mask: u16 = 0;

    for (slots.items, 0..) |*s, sid| {
        if (s.class.homeless()) continue;
        // Doc 45 D6: a snapshot-only load (kind `.none` — a load only an exit
        // record names) gets NO home: the
        // body never reads it, no exit record's restore writes it (its slab
        // slot is untouched, so the slab is already current), and pinning a
        // home would burn a register per dead slot.
        if (s.kind == .none) continue;
        if (s.pin_only) continue; // doc 57: checked in memory, never read
        if (s.check_only) {
            // Doc 89 §6.15: checked in memory, read only by exits.
            s.home = .{ .slab = s.slot };
            continue;
        }
        if (s.kind == .float) {
            // Float home: draw from the XMM pool, else a shared 8-byte spill cell.
            if (pickRegFrom(&free_xmm, &XMM_ALLOC_ORDER) orelse
                if (s.prologue_only) null else evictPrologueOnly(&evictable, slots.items, loc, &home_xmm_mask, .xmm)) |r|
            {
                s.home = .{ .xmm = r };
                home_xmm_mask |= regBit(r);
            } else if (s.prologue_only) {
                s.home = .{ .slab = s.slot };
            } else {
                s.home = .{ .spill = spill_count };
                spill_count += 1;
            }
        } else if (pickReg(&free) orelse
            if (s.prologue_only) null else evictPrologueOnly(&evictable, slots.items, loc, &home_reg_mask, .gp)) |r|
        {
            s.home = .{ .reg = r };
            home_reg_mask |= regBit(r);
            used_callee |= regBit(r) & CALLEE_SAVED_MASK;
        } else if (s.prologue_only) {
            s.home = .{ .slab = s.slot };
        } else {
            s.home = .{ .spill = spill_count };
            spill_count += 1;
        }
        if (s.prologue_only and (s.home == .reg or s.home == .xmm)) try evictable.append(gpa, @intCast(sid));
    }
    // Resolve slot_load refs to their slot home. A `.none` (snapshot-only)
    // slot has no home — its loc stays the value-less placeholder, and every
    // consumer (there are none in the body; no exit's restore writes it)
    // must never read it.
    for (t.instrs, 0..) |ins, i| {
        if (ins.op != .slot_load) continue;
        const s = slots.items[@intCast(slot_id_of_ref[i])];
        if (s.kind == .none or s.pin_only) continue;
        loc[i] = s.home;
    }

    // --- computed homes (Phase E1/E2) ---
    // Pin a persistent home for every run-once value (preheader transient) and every
    // internal φ, drawing from the same pools as slot homes (so their registers are
    // reserved out of the body linear scan). The scan then skips these refs. A φ's home
    // is updated at the back-edge; a preheader value's is written once in the prologue.
    const is_computed = try gpa.alloc(bool, n);
    defer gpa.free(is_computed);
    @memset(is_computed, false);
    // The konsts a float op reads: an int one promotes to a double at each
    // use, which from a home is one `cvtsi2sd` but from an immediate is a
    // `mov` as well, so these keep their homes rather than take `Loc.imm`.
    var float_read = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
    defer float_read.deinit(gpa);
    for (t.instrs, 0..) |ins, j| {
        if (kinds[j] != .float) continue;
        const rd = operandReads(ins);
        if (rd.a and t.instrs[ins.a].op == .konst) float_read.set(ins.a);
        if (rd.b and t.instrs[ins.b].op == .konst) float_read.set(ins.b);
    }
    const imm = struct {
        fn f(tr: *const Trace, ks: []const Kind, fr: *const std.DynamicBitSetUnmanaged, i: usize) ?Loc {
            if (ks[i] != .float and fr.isSet(i)) return null;
            return konstLoc(tr, ks, i);
        }
    }.f;
    {
        const ms = marker_idx orelse 0;
        for (t.instrs, 0..) |ins, i| {
            const is_pre_val = marker_idx != null and i < ms and isTransient(ins.op);
            const is_int_phi = ins.op == .phi and ins.aux == trace.PHI_INTERNAL;
            if (!is_pre_val and !is_int_phi) continue;
            // A `.none`-kind konst (an href's interned key, doc 77 §5.5 hoists
            // those too) carries no native value: the body scan gives it the
            // dead Loc it gives one in the body.
            if (kinds[i] == .none) continue;
            // An immediate or pool konst needs no home, run-once or not.
            if (imm(t, kinds, &float_read, i)) |l| {
                loc[i] = l;
                continue;
            }
            if (is_int_phi) {
                // The init must be a run-once value (a < marker), so the prologue
                // init-move reads a home already materialized before `loop_top`.
                if (marker_idx == null or ins.a >= ms) return error.Bail;
                // ... and one with a PERSISTENT location the seed move can read:
                // a run-once transient (computed home, this same block) or a
                // slot_load (slot home). LICM inits are always transients; a
                // peeled trace's init is an arbitrary iteration-1 ref, so
                // anything else (a scan-allocated non-transient producer whose
                // register may be reused) fails closed.
                const init_op = t.instrs[ins.a].op;
                if (!isTransient(init_op) and init_op != .slot_load) return error.Bail;
            }
            switch (kinds[i]) {
                .float => {
                    if (pickRegFrom(&free_xmm, &XMM_ALLOC_ORDER) orelse
                        evictPrologueOnly(&evictable, slots.items, loc, &home_xmm_mask, .xmm)) |r|
                    {
                        loc[i] = .{ .xmm = r };
                        home_xmm_mask |= regBit(r);
                    } else {
                        loc[i] = .{ .spill = spill_count };
                        spill_count += 1;
                    }
                },
                // Doc 77 §5.5: a hoisted table read's `*GcHeader` (`.heap`)
                // or hash-cell pointer (`.href`) is a GP word like an int.
                // Neither backs a tier-0 slot, so a deopt never flushes it;
                // tropt hoists one only while what it points at stays put
                // for the run (`tropt.hoistableRead`).
                .int, .bool, .heap, .href => {
                    if (is_int_phi and (kinds[i] == .heap or kinds[i] == .href)) return error.Bail;
                    if (pickReg(&free) orelse
                        evictPrologueOnly(&evictable, slots.items, loc, &home_reg_mask, .gp)) |r|
                    {
                        loc[i] = .{ .reg = r };
                        home_reg_mask |= regBit(r);
                        used_callee |= regBit(r) & CALLEE_SAVED_MASK;
                    } else {
                        loc[i] = .{ .spill = spill_count };
                        spill_count += 1;
                    }
                },
                // A computed home must carry a GP word or a float; anything else
                // (a `.ptr`/`.aref` hoisted into the preheader, or a mis-typed φ)
                // cannot be homed.
                else => return error.Bail,
            }
            is_computed[i] = true;
        }
    }

    // Filled by the Phase 2 walk: `Alloc.astorePresenceProven`'s stores, and
    // every op that reads an array base, in index order (the shared-base
    // ranges are built from these alone).
    var presence_proven: std.DynamicBitSetUnmanaged = .{};
    errdefer presence_proven.deinit(gpa);
    var base_consumers: std.ArrayList(struct { at: u32, use: ArrayBaseUse }) = .empty;
    defer base_consumers.deinit(gpa);

    // --- Phase 2: reserve invariant array-base homes ---------------------------------
    // For each `.ptr` slot used as an `aref.a`, the array `data`/`present` pointers and
    // `len` are loop-invariant across a native run (B5: the path never reallocates or
    // lane-widens — `guard_fits` side-exits first). Materialize each *once* in the
    // prologue into a dedicated register instead of re-loading `[tbreg+field]` every
    // iteration. Only the fields the body actually reads are reserved, drawn from the
    // callee-saved tail (`BASE_HOME_ORDER`) so a low-pressure trace hoists for free
    // while a high-pressure one falls back to the per-iteration load (a `null` home).
    // Reserved here — after computed homes, before coalescing + the body linear scan —
    // so neither reuses these registers; folded into `home_reg_mask`/`used_callee` so
    // the disjointness assertions and prologue push/pop already cover them.
    {
        const ns = slots.items.len;
        const need_data = try gpa.alloc(bool, ns);
        defer gpa.free(need_data);
        const need_present = try gpa.alloc(bool, ns);
        defer gpa.free(need_present);
        const need_len = try gpa.alloc(bool, ns);
        defer gpa.free(need_len);
        @memset(need_data, false);
        @memset(need_present, false);
        @memset(need_len, false);

        // Which array base each consuming op needs (`arrayBaseUse`), attributed to
        // the `.ptr` slot its address operand roots at, plus `len` for guard_bounds.
        // astore_append also bumps len in memory, but via a re-fetched table pointer
        // in rax (no len_home for an append trace), so it needs no len reservation.
        // A grid guard_bounds is on the GAROW, whose `.a` is already the table
        // slot_load, so it roots one hop away like a scalar one.
        //
        // An astore_append bumps `len` in memory only (no len_home writeback — see the
        // lowering), so a `len` register hoisted by a sibling guard_bounds on the same
        // table would go stale the moment the append commits. Don't hoist `len` for any
        // trace that contains an astore_append; guard_bounds then reloads `len` from the
        // table each iteration (always the committed value). A pure append fill has no
        // guard_bounds, so this costs it nothing.
        var has_append = false;
        // The arefs a `guard_present` has checked so far (allocated at the first).
        var checked: std.DynamicBitSetUnmanaged = .{};
        defer checked.deinit(gpa);
        for (t.instrs, 0..) |ins, ii| {
            var store_proven = false;
            switch (ins.op) {
                .guard_bounds => {
                    const sid = slot_id_of_ref[t.instrs[ins.a].a];
                    if (sid >= 0) need_len[@intCast(sid)] = true;
                    continue;
                },
                .guard_present => {
                    if (checked.bit_length == 0) checked = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
                    checked.set(ins.a);
                },
                .astore => if (checked.bit_length != 0 and checked.isSet(ins.a)) {
                    if (presence_proven.bit_length == 0) presence_proven = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
                    presence_proven.set(ii);
                    store_proven = true;
                },
                .astore_append => has_append = true,
                else => {},
            }
            const u = arrayBaseUse(t, ii, store_proven) orelse continue;
            try base_consumers.append(gpa, .{ .at = @intCast(ii), .use = u });
            const sid = slot_id_of_ref[u.root];
            if (sid < 0) continue; // table operand isn't a slot home — leave per-iter
            if (u.data) need_data[@intCast(sid)] = true;
            if (u.present) need_present[@intCast(sid)] = true;
        }
        // Only an invariant `.ptr` table gets base homes — the predicate the
        // prologue's base loads use. A carried-heap slot (`.heap`) holds a
        // different table each iteration, so a hoisted base would describe
        // iteration 1's table only (and the prologue never fills it); leaving
        // its homes null keeps every consumer on the per-iteration load.
        for (slots.items, 0..) |*s, sid| {
            if (s.class.homeless() or s.kind != .ptr) continue;
            if (need_data[sid]) {
                if (pickRegFrom(&free, &BASE_HOME_ORDER) orelse
                    evictPrologueOnly(&evictable, slots.items, loc, &home_reg_mask, .gp)) |r|
                {
                    s.data_home = r;
                    home_reg_mask |= regBit(r);
                    used_callee |= regBit(r) & CALLEE_SAVED_MASK;
                }
            }
            if (need_present[sid]) {
                if (pickRegFrom(&free, &BASE_HOME_ORDER) orelse
                    evictPrologueOnly(&evictable, slots.items, loc, &home_reg_mask, .gp)) |r|
                {
                    s.present_home = r;
                    home_reg_mask |= regBit(r);
                    used_callee |= regBit(r) & CALLEE_SAVED_MASK;
                }
            }
            if (need_len[sid] and !has_append) {
                if (pickRegFrom(&free, &BASE_HOME_ORDER) orelse
                    evictPrologueOnly(&evictable, slots.items, loc, &home_reg_mask, .gp)) |r|
                {
                    s.len_home = r;
                    home_reg_mask |= regBit(r);
                    used_callee |= regBit(r) & CALLEE_SAVED_MASK;
                }
            }
            // Doc 63 register pressure, item 2: with every base it needs
            // seated, the body never reads the table itself.
            if (pending_table.bit_length != 0 and pending_table.isSet(sid) and
                (!need_data[sid] or s.data_home != null) and
                (!need_present[sid] or s.present_home != null) and
                (!need_len[sid] or s.len_home != null))
            {
                s.prologue_only = true;
                try evictable.append(gpa, @intCast(sid));
            }
        }
    }

    // --- home coalescing (win 2): allocate a carried slot's store_ref transient INTO
    // the slot's home, so the op updates the home in place AND the back-edge shuffle
    // self-elides. Gated by a safety predicate (cuts-2's single-snapshot model assumes
    // homes are written only at the back-edge; an in-place update breaks that unless no
    // side-exit follows it). Must run BEFORE the linear scan so it sees loc[j] fixed.
    const is_coalesced_home = try gpa.alloc(bool, n);
    defer gpa.free(is_coalesced_home);
    @memset(is_coalesced_home, false);
    {
        // The last entry-replay side exit. An in-place home update that PRECEDES
        // such an exit would be committed by the deopt flush even though the
        // iteration aborted — so home coalescing must be blocked past the last
        // of them. `opMayExitInBody` is the closed inventory of every exit the body
        // emitter can produce (the hoisted guards — guard_int/guard_lane and the
        // `.ptr` forms of guard_table/guard_hash — never exit mid-body; their
        // dynamic per-iteration forms and the href callout DO). Trace order is
        // straight-line, so index order == dominance: "after" == strictly greater
        // index.
        //
        // Doc 89 §6.5: a committed exit (`committedExit`) restores from its own
        // record and replays nothing, so an update may precede it, unless its
        // restore writes the slot from the home (`carriedHomeRow`): then the home
        // must still hold the iteration-entry value there. `home_read[sid]` is
        // the last committed exit that reads carried slot `sid`'s home; an exit
        // AT the update reads it too (the op may exit after writing it).
        var last_replay_exit: i64 = -1;
        const home_read = try gpa.alloc(i64, slots.items.len);
        defer gpa.free(home_read);
        @memset(home_read, -1);
        for (0..n) |idx| {
            if (!opMayExitInBody(t, kinds, slots.items, slot_id_of_ref, idx)) continue;
            if (!committedExit(t, kinds, slots.items, slot_id_of_ref, idx)) {
                last_replay_exit = @intCast(idx);
                continue;
            }
            for (slots.items, 0..) |x, xid| {
                const src = carriedRowSource(slots.items, xid) orelse continue;
                if (carriedHomeRow(t, t.instrs[idx].snap, x.slot, slots.items[src].load_ref))
                    home_read[src] = @intCast(idx);
            }
        }
        for (slots.items, 0..) |*s, sid| {
            if (s.class != .carried) continue;
            // Doc 39: never coalesce in a peeled trace. A steady-φ slot's entry
            // home is DEAD after the run-once region — pinning a body transient
            // into it would resurrect it with (potentially) the wrong register
            // class, and the back-edge shuffle deliberately skips these homes.
            if (s.steady_phi >= 0) {
                s.in_place = .peeled;
                continue;
            }
            // A carried slot whose store kind differs from its home's (load)
            // kind cannot coalesce: a float-kind store_ref into an int-kind GP
            // home is unreachable in the float lowering. Classification admits
            // no such slot today (one-shot traces are `.invariant`; a peeled
            // widened slot rides its steady φ, skipped above), so this is the
            // fail-safe for any future admission.
            if (kinds[@intCast(s.store_ref)] != s.kind) {
                s.in_place = .kind;
                continue;
            }
            const j: usize = @intCast(s.store_ref);
            // The conditions on the exits and the old value come before the
            // ones on the producer, so the census's `op`/`operand` reasons
            // count slots nothing but their producer keeps out of the home.
            // (1) no entry-replay exit follows the in-place update, and no
            // committed exit at or after it restores the slot from its home.
            if (@as(i64, @intCast(j)) <= last_replay_exit) {
                s.in_place = .replay_exit;
                continue;
            }
            if (@as(i64, @intCast(j)) <= home_read[sid]) {
                s.in_place = .home_read;
                continue;
            }
            // (2) S's OLD value is fully dead by j: no slot_load(S) ref is read after j.
            // (The operand read at j itself has last_use == j ≤ j, which is fine.)
            var old_live = false;
            for (0..n) |r2| {
                if (slot_id_of_ref[r2] == @as(i32, @intCast(sid)) and last_use[r2] > j) {
                    old_live = true;
                    break;
                }
            }
            if (old_live) {
                s.in_place = .old_live;
                continue;
            }
            // A ref that updates two slots (a generic for's control slot
            // and its visible copy) lives in one home: the first slot to
            // claim it. The other copies it at the back edge.
            if (is_coalesced_home[j]) {
                s.in_place = .shared;
                continue;
            }
            // (3) the producer can be computed into the home (`homeTarget`).
            if (homeTarget(t, slot_id_of_ref, last_use, callouts.items, s.*, sid, j)) |why| {
                s.in_place = why;
                continue;
            }
            // Coalesce: pin the transient into the home, mark the slot, and extend the
            // transient's live range to the loop marker so the scan never frees the home
            // [RV: the coalesced value IS snapshot state from j onward].
            loc[j] = s.home;
            s.coalesced = true;
            s.in_place = .in_place;
            is_coalesced_home[j] = true;
            if (last_use[j] < n - 1) last_use[j] = @intCast(n - 1);
        }
    }

    // --- shared per-iteration array bases (doc 63 §5.10.7 follow-up) ---
    // A table with no hoisted base home (a carried table, one read out of
    // another table, or a slot whose home lost out to register pressure) has
    // its `data`/`present` loaded by every consumer (`arrayFieldReg`). The
    // consumers of one (table, field) share one load instead: the first loads
    // it into a register that stays live through the last. Nothing on the
    // trace moves those pointers (an append never reallocates: guard_append
    // exits instead), so only out-of-line code could, and a range never spans
    // a body callout. Nor does it span the preheader marker, as the run-once
    // region does not repeat. A trace body is straight-line with side exits,
    // so the first consumer dominates the rest. A lone consumer keeps its own
    // load. Exit stubs and adapters, which run at other points, never share.
    var bases: std.ArrayList(SharedBase) = .empty;
    defer bases.deinit(gpa);
    // The ABI registers the body may take, for shared bases and transients
    // (doc 63, register pressure item 3).
    var abi = try AbiEvict.init(gpa, t, kinds, slots.items, slot_id_of_ref, callouts.items, marker_idx, &spill_count);
    defer abi.deinit(gpa);
    // A base the lowering loads itself: no hoisted home holds it.
    const unhomed = struct {
        fn f(sl: []const SlotInfo, sid_of: []const i32, root: usize, field: ArrayBaseField) bool {
            const sid = sid_of[root];
            if (sid < 0) return true;
            const s = sl[@intCast(sid)];
            return (if (field == .data) s.data_home else s.present_home) == null;
        }
    }.f;
    // Both tables are allocated at the first unhomed consumer: most traces
    // have none.
    var base_of: []BaseOf = &.{};
    errdefer gpa.free(base_of);
    {
        // (root, field) → its open range in `bases`.
        var open: []u32 = &.{};
        defer gpa.free(open);
        var open_keys: std.ArrayList(u32) = .empty;
        defer open_keys.deinit(gpa);
        var next_callout: usize = 0;
        // Consumers past this index have not yet been checked for a split.
        var from: usize = 0;
        for (base_consumers.items) |c| {
            const i: usize = c.at;
            const u = c.use;
            // A callout or the marker in `from..i` (one at `i` itself
            // included: it runs before `i`'s own access) closes every range.
            var split = false;
            while (next_callout < callouts.items.len and callouts.items[next_callout] <= i) : (next_callout += 1) split = true;
            if (marker_idx) |m| {
                if (m >= from and m <= i) split = true;
            }
            from = i + 1;
            if (split and open_keys.items.len != 0) {
                for (open_keys.items) |k| open[k] = NO_BASE;
                open_keys.clearRetainingCapacity();
            }
            for ([_]ArrayBaseField{ .data, .present }) |f| {
                if (!(if (f == .data) u.data else u.present)) continue;
                if (!unhomed(slots.items, slot_id_of_ref, u.root, f)) continue;
                if (base_of.len == 0) {
                    base_of = try gpa.alloc(BaseOf, n);
                    @memset(base_of, .{});
                    open = try gpa.alloc(u32, 2 * n);
                    @memset(open, NO_BASE);
                }
                const key: u32 = @intCast(2 * u.root + @intFromEnum(f));
                if (open[key] == NO_BASE) {
                    open[key] = @intCast(bases.items.len);
                    try bases.append(gpa, .{ .root = @intCast(u.root), .field = f, .first = @intCast(i), .last = @intCast(i), .uses = 0 });
                    try open_keys.append(gpa, key);
                }
                const bi = open[key];
                bases.items[bi].last = @intCast(i);
                bases.items[bi].uses += 1;
                switch (f) {
                    .data => base_of[i].data = bi,
                    .present => base_of[i].present = bi,
                }
            }
        }
    }
    var next_base: usize = 0;

    // Linear scan over transient defs in index order; active set ≤ pool size. A
    // second, parallel active set tracks the XMM pool (float transients) — the two
    // register files expire independently into `free` / `free_xmm`.
    // `base` names the shared base an entry holds (NO_BASE for a transient).
    var active: [ALLOC_ORDER.len + ABI_ORDER.len]struct { reg: Reg, last: u32, base: u32 = NO_BASE } = undefined;
    var active_len: usize = 0;
    var active_xmm: [XMM_ALLOC_ORDER.len]XmmActive = undefined;
    var active_xmm_len: usize = 0;
    // The refs some snapshot captures, for `isFlagsCompare`: an exit that
    // materializes a value needs it in a home.
    const named = try gpa.alloc(bool, n);
    defer gpa.free(named);
    @memset(named, false);
    for (t.exit_snapshot_slots) |ss| named[ss.ref] = true;
    for (t.instrs, 0..) |ins, i| {
        // A shared base is defined at its first consumer, ahead of that
        // consumer's own result, and lives like a transient through its last.
        while (next_base < bases.items.len and bases.items[next_base].first == i) : (next_base += 1) {
            const b = &bases.items[next_base];
            if (b.uses < 2) continue;
            var wb: usize = 0;
            for (active[0..active_len]) |e| {
                if (e.last < i) {
                    abi.release(&free, e.reg);
                } else {
                    active[wb] = e;
                    wb += 1;
                }
            }
            active_len = wb;
            if ((if (abi_stress) abi.take(b.first, b.last, &spill_count) else null) orelse
                pickReg(&free) orelse
                evictPrologueOnly(&evictable, slots.items, loc, &home_reg_mask, .gp) orelse
                abi.take(b.first, b.last, &spill_count)) |r|
            {
                b.reg = r;
                used_callee |= regBit(r) & CALLEE_SAVED_MASK;
                active[active_len] = .{ .reg = r, .last = b.last, .base = @intCast(next_base) };
                active_len += 1;
            }
        }
        if (!isTransient(ins.op)) continue;
        // A `.none` value (a konst only an href key or an exit snapshot
        // names — proveKinds) carries no native value: `lower` emits nothing
        // and nothing reads its loc, so it takes no register. Handing it one,
        // even for a single instruction, would shift every later pick.
        if (kinds[i] == .none) continue;
        // A const-key aref is an immediate wherever it is read (`refBaseReg`
        // via `Alloc.trace`), so it takes no register either.
        if (prove.arefConstIdx(t, i) != null) continue;
        // Nor does an immediate or pool konst: each reader takes it as an operand.
        if (imm(t, kinds, &float_read, i)) |l| {
            loc[i] = l;
            continue;
        }
        // expire GP transients whose last use precedes i
        var w: usize = 0;
        for (active[0..active_len]) |e| {
            if (e.last < i) {
                abi.release(&free, e.reg);
            } else {
                active[w] = e;
                w += 1;
            }
        }
        active_len = w;
        // expire XMM transients likewise
        var wx: usize = 0;
        for (active_xmm[0..active_xmm_len]) |e| {
            if (e.last < i) {
                free_xmm |= regBit(e.reg);
            } else {
                active_xmm[wx] = e;
                wx += 1;
            }
        }
        active_xmm_len = wx;

        // A win-2 transient is already pinned to its slot home — never reallocate it.
        if (is_coalesced_home[i]) continue;
        // A run-once preheader value already has a computed home (pinned above, its
        // register reserved out of the pool) — never reallocate or expire it.
        if (is_computed[i]) continue;
        if (isFlagsCompare(t, kinds, last_use, named, i)) {
            loc[i] = .flags;
            continue;
        }

        // [Phase D] A float transient draws from the XMM pool. A two-address op
        // takes a dying operand's XMM register (win 1, the rules below); anything
        // else gets a fresh XMM or a spill cell.
        if (kinds[i] == .float) {
            if (isFloatTwoAddressOp(ins.op)) {
                if (reuseDyingXmm(ins, i, last_use, loc, home_xmm_mask, active_xmm[0..active_xmm_len])) |r| {
                    loc[i] = .{ .xmm = r };
                    continue;
                }
            }
            if (pickRegFrom(&free_xmm, &XMM_ALLOC_ORDER) orelse
                evictPrologueOnly(&evictable, slots.items, loc, &home_xmm_mask, .xmm)) |r|
            {
                loc[i] = .{ .xmm = r };
                active_xmm[active_xmm_len] = .{ .reg = r, .last = last_use[i] };
                active_xmm_len += 1;
            } else {
                loc[i] = .{ .spill = spill_count };
                spill_count += 1;
            }
            continue;
        }

        // --- operand coalescing (win 1): reuse a *dying* operand's register for the
        // result, emitting an in-place `op dst, b` instead of staging through rax.
        // The operand must (a) live in a register, (b) NOT be a slot home — reusing a
        // home would clobber a loop-carried value mid-iteration [RV: location-based,
        // not slot_id<0, so it stays correct once win-2 puts transients in homes] —
        // and (c) die exactly here (last_use == i). For commutative ops either operand
        // qualifies; otherwise only `a` (the destructive-write target).
        const rd = operandReads(ins);
        var coalesced: ?Reg = null;
        const cands = [2]struct { ref: usize, ok: bool }{
            .{ .ref = ins.a, .ok = rd.a },
            .{ .ref = ins.b, .ok = rd.b and isCommutative(ins.op) },
        };
        for (cands) |c| {
            if (!c.ok) continue;
            if (loc[c.ref] != .reg) continue;
            const r = loc[c.ref].reg;
            if (home_reg_mask & regBit(r) != 0) continue;
            if (last_use[c.ref] != i) continue;
            // A given-up ABI register passes on only to a result it may hold.
            if (regBit(r) & ABI_REG_MASK != 0 and abi.allowed(i, last_use[i]) & regBit(r) == 0) continue;
            // Repurpose the operand's active entry for the result's live range.
            for (active[0..active_len]) |*e| {
                if (e.reg == r) {
                    e.last = last_use[i];
                    coalesced = r;
                    break;
                }
            }
            if (coalesced != null) break;
        }
        if (coalesced) |r| {
            loc[i] = .{ .reg = r };
        } else if ((if (abi_stress) abi.take(i, last_use[i], &spill_count) else null) orelse
            pickReg(&free) orelse
            evictPrologueOnly(&evictable, slots.items, loc, &home_reg_mask, .gp) orelse
            abi.take(i, last_use[i], &spill_count)) |r|
        {
            // A prologue-only slot gives up its register before a shared
            // base does: it costs one store per entry, the base a load per
            // consumer per iteration. An ABI register costs the same store,
            // and a load per exit taken.
            loc[i] = .{ .reg = r };
            used_callee |= regBit(r) & CALLEE_SAVED_MASK;
            active[active_len] = .{ .reg = r, .last = last_use[i] };
            active_len += 1;
        } else if (evictSharedBase(active[0..active_len], bases.items, i, if (i < base_of.len) base_of[i] else .{}, abi.allowed(i, last_use[i]))) |e| {
            // A shared base is rematerializable (each consumer can reload it
            // from its table), so it gives up its register before any value
            // spills: its range now ends before `i`, and the consumers from
            // `i` on load their own.
            loc[i] = .{ .reg = e.reg };
            e.* = .{ .reg = e.reg, .last = last_use[i] };
        } else {
            loc[i] = .{ .spill = spill_count };
            spill_count += 1;
        }
        if (loc[i] == .reg) abi.note(i, loc[i].reg);
    }
    const abi_shadow = abi.shadows(&spill_count);

    // --- invariant assertions (compiled out in release; the structural guardrail) ---
    if (std.debug.runtime_safety) {
        // homes are register-disjoint, tracked per register file (a GP reg and the
        // XMM of the same 0..15 index are physically distinct → never alias).
        var seen: u16 = 0;
        var seen_xmm: u16 = 0;
        for (slots.items) |s| {
            // A `.none` (snapshot-only) slot has no home: its `home` is
            // undefined, exactly as the allocation loop above leaves it.
            if (s.class.homeless() or s.pin_only or s.kind == .none) continue;
            switch (s.home) {
                .reg => |r| {
                    const b = regBit(r);
                    std.debug.assert(seen & b == 0);
                    seen |= b;
                },
                .xmm => |r| {
                    const b = regBit(r);
                    std.debug.assert(seen_xmm & b == 0);
                    seen_xmm |= b;
                },
                .spill, .slab => {},
                .flags, .imm, .fk => unreachable, // a slot home is a register or a cell
            }
        }
        // Computed homes (preheader values + internal φs) are also register-disjoint
        // from slot homes and from each other (drawn from the same pools after slots).
        for (0..n) |i| {
            if (!is_computed[i]) continue;
            switch (loc[i]) {
                .reg => |r| {
                    const b = regBit(r);
                    std.debug.assert(seen & b == 0);
                    seen |= b;
                },
                .xmm => |r| {
                    const b = regBit(r);
                    std.debug.assert(seen_xmm & b == 0);
                    seen_xmm |= b;
                },
                .spill => {},
                .flags, .imm, .fk, .slab => unreachable, // a computed home is a register or a frame cell
            }
        }
        // [Phase 2] Invariant array-base homes are register-disjoint from slot homes,
        // computed homes, and each other (drawn from `free` after both, each pick
        // clearing its bit). They are GP-only and folded into `home_reg_mask`.
        for (slots.items) |s| {
            for ([_]?Reg{ s.data_home, s.present_home, s.len_home }) |maybe| {
                if (maybe) |r| {
                    const b = regBit(r);
                    std.debug.assert(seen & b == 0);
                    seen |= b;
                    std.debug.assert(home_reg_mask & b != 0); // must be reserved out of the body
                }
            }
        }
        // no transient register aliases a home register (per file) — except a win-2
        // transient (pinned INTO its slot's home) or a computed home (pinned above).
        for (t.instrs, 0..) |ins, i| {
            if (!isTransient(ins.op)) continue;
            if (is_coalesced_home[i] or is_computed[i]) continue;
            switch (loc[i]) {
                .reg => |r| std.debug.assert(home_reg_mask & regBit(r) == 0),
                .xmm => |r| std.debug.assert(home_xmm_mask & regBit(r) == 0),
                .spill, .flags, .imm, .fk => {},
                .slab => unreachable, // only a slot home is a slab cell
            }
        }
        // every slot-bound φ's back-edge update ref has a concrete location (always does)
        for (t.instrs) |ins| {
            if (ins.op != .phi or ins.aux < 0) continue;
            const l = loc[ins.b];
            std.debug.assert(l == .reg or l == .xmm or l == .spill or l == .imm or l == .fk);
        }
    }

    // --- callout save area (any BodyCallout in the body) ---
    // If any instruction in this trace lowers to a mid-body callout (a
    // dynamically-rooted href's `resolveHashCell`, an fsin/fcos `fmath` kernel
    // call, …), the callout clobbers all SysV caller-saved registers. Reserve
    // frame slots to save/restore live homes. The predicate is `bodyCalloutOf`
    // itself (via `callouts`) — the SAME mapping the lowering and the heap-φ GC
    // audit dispatch on — so a new callout can never silently miss its save area.
    var callout_save_base: u32 = 0;
    var callout_save_count: u32 = 0;
    var callout_gp_mask: u16 = 0;
    var callout_xmm_mask: u16 = 0;
    {
        if (callouts.items.len != 0) {
            callout_save_base = spill_count;
            // The callout clobbers ALL SysV caller-saved registers. We must save
            // not just slot homes but also transient registers that may be live
            // across the callout (e.g. a float hload result from a prior field
            // access in the same iteration, still alive at the second href).
            // We save every caller-saved allocatable register the allocation
            // placed ANY value in (no per-callout liveness: a register holding
            // a value somewhere is saved at every callout), plus rdi/rsi (SoA
            // bases) and rdx (*NativeResult out-param, used at side-exits).
            var gp_used: u16 = 0;
            var xmm_used: u16 = 0;
            const noteLoc = struct {
                fn f(l: Loc, gp: *u16, xmm: *u16) void {
                    switch (l) {
                        .reg => |r| gp.* |= regBit(r),
                        .xmm => |r| xmm.* |= regBit(r),
                        .spill, .flags, .imm, .fk, .slab => {},
                    }
                }
            }.f;
            for (loc) |l| noteLoc(l, &gp_used, &xmm_used);
            for (slots.items) |s| {
                if (!s.class.homeless()) noteLoc(s.home, &gp_used, &xmm_used);
                for ([_]?Reg{ s.data_home, s.present_home, s.len_home }) |maybe| {
                    if (maybe) |r| gp_used |= regBit(r);
                }
            }
            for (CALLOUT_SAVED_GP) |r| callout_gp_mask |= regBit(r) & gp_used;
            for (XMM_ALLOC_ORDER) |r| callout_xmm_mask |= regBit(r) & xmm_used;
            var count: u32 = 3; // rdi + rsi + rdx
            count += @popCount(callout_gp_mask);
            count += @popCount(callout_xmm_mask);
            callout_save_count = count;
            // +1 for the alignment padding slot: the JIT body runs with
            // rsp % 16 == 8 (correct for the JIT's own return convention but
            // wrong for an outgoing SysV call). `emitHrefCallout` does
            // `sub rsp, 8` before the call and `add rsp, 8` after — the
            // extra slot ensures this doesn't underflow the frame.
            spill_count += count + 1;
        }
    }

    // --- rdx park slot for inline int mod/idiv (doc 25 D1) ---
    // Reserved AFTER the callout region so it can never alias it (codex
    // medium). One slot serves every int mod/idiv in the body — the park is
    // strictly instruction-local, never live across two of them. A trace
    // whose rdx went to the body (`AbiEvict`) parks nothing: no value in rdx
    // spans a division, and the exit stubs reload `*NativeResult`.
    var div_save: ?u32 = null;
    if (abi.cell[@intFromEnum(AbiValue.result)] == null) for (t.instrs) |ins| {
        if ((ins.op == .mod or ins.op == .idiv or ins.op == .rem) and ins.ty == .int) {
            div_save = spill_count;
            spill_count += 1;
            break;
        }
    };

    // --- tnew out-param word (doc 45 D6) ---
    // Same discipline as div_save: reserved after the callout region, one
    // dedicated word, never the padding slot (see the field doc on `Alloc`).
    var tnew_out: ?u32 = null;
    for (t.instrs) |ins| {
        if (ins.op == .tnew or ins.op == .tclone) {
            tnew_out = spill_count;
            spill_count += 1;
            break;
        }
    }

    // --- host-call epoch word (doc 63 §5.6) ---
    var host_epoch_save: ?u32 = null;
    for (t.instrs) |ins| {
        if (ins.op == .call_host) {
            host_epoch_save = spill_count;
            spill_count += 1;
            break;
        }
    }

    const shared_bases = try bases.toOwnedSlice(gpa);
    errdefer gpa.free(shared_bases);
    return .{
        .loc = loc,
        .last_use = last_use,
        .slot_id_of_ref = slot_id_of_ref,
        .slots = try slots.toOwnedSlice(gpa),
        .spill_count = spill_count,
        .used_callee_saved = used_callee,
        .callout_save_base = callout_save_base,
        .callout_save_count = callout_save_count,
        .callout_gp_mask = callout_gp_mask,
        .callout_xmm_mask = callout_xmm_mask,
        .div_save = div_save,
        .tnew_out = tnew_out,
        .host_epoch_save = host_epoch_save,
        .abi_cell = abi.cell,
        .abi_shadow = abi_shadow,
        .trace = t,
        .shared_bases = shared_bases,
        .base_of = base_of,
        .presence_proven = presence_proven,
    };
}

/// The active shared base with the furthest last consumer, its range cut to
/// end before `i` so `i` can take its register; null when none is active
/// (none whose register `i` may hold, for an ABI one). A
/// base `i` itself reads (`now`) goes last: evicting it costs a load at `i`
/// as well as later, where any other base's next load is still to come.
fn evictSharedBase(active: anytype, bases: []SharedBase, i: usize, now: BaseOf, abi_ok: u16) ?*std.meta.Elem(@TypeOf(active)) {
    var pick: ?*std.meta.Elem(@TypeOf(active)) = null;
    var pick_now = false;
    for (active) |*e| {
        if (e.base == NO_BASE) continue;
        // A base in a given-up ABI register passes it only to a value
        // `AbiEvict.allowed` admits (`abi_ok`).
        if (regBit(e.reg) & ABI_REG_MASK & ~abi_ok != 0) continue;
        const is_now = e.base == now.data or e.base == now.present;
        const better = if (pick == null)
            true
        else if (is_now != pick_now)
            !is_now
        else
            e.last > pick.?.last;
        if (better) {
            pick = e;
            pick_now = is_now;
        }
    }
    const e = pick orelse return null;
    const b = &bases[e.base];
    // Taken at its own first consumer, it was never used: no range at all.
    if (i <= b.first) b.reg = null else b.last = @intCast(i - 1);
    return e;
}

/// Pop the first free register in `ALLOC_ORDER` preference, clearing its bit. Null if none.
pub fn pickReg(free: *u16) ?Reg {
    return pickRegFrom(free, &ALLOC_ORDER);
}

/// Pop the first free register in the given preference order, clearing its bit. Null
/// if none. Shared by the GP pool (`ALLOC_ORDER`) and the XMM pool (`XMM_ALLOC_ORDER`).
pub fn pickRegFrom(free: *u16, order: []const Reg) ?Reg {
    for (order) |r| {
        const b = regBit(r);
        if (free.* & b != 0) {
            free.* &= ~b;
            return r;
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// cut-2: lowering helpers — a `Place` is where a value sits (a register or a frame
// slot at an rsp displacement). The body keeps slot homes in registers and transients
// in frame slots (commit B); commit C moves transients to registers too.
// ---------------------------------------------------------------------------

pub const Place = union(enum) {
    reg: Reg, // a general-purpose register
    xmm: Reg, // an XMM register (float). Distinct tag → a GP reg and the XMM of the
    // same 0..15 index never compare equal (they are physically distinct registers).
    mem: Mem, // an 8-byte cell (kind-agnostic)
    imm: i32, // a constant operand, sign-extended to 64 bits (`Loc.imm`)
    fk: u64, // a float konst's bits, read from the constant pool (`Loc.fk`)

    /// A cell at `[base + disp]`: a frame cell off rsp (`Loc.spill`), or a
    /// slot's payload cell off rsi (`Loc.slab`), which only reads take.
    pub const Mem = struct {
        base: Reg,
        disp: i32,

        /// The frame cell at byte displacement `disp`.
        pub fn frame(disp: i32) Mem {
            return .{ .base = .rsp, .disp = disp };
        }

        pub fn eql(x: Mem, y: Mem) bool {
            return x.base == y.base and x.disp == y.disp;
        }

        /// The displacement of a cell code writes: always a frame cell, as
        /// no instruction writes an invariant slot.
        pub fn frameDisp(m: Mem) i32 {
            std.debug.assert(m.base == .rsp);
            return m.disp;
        }
    };

    // pub for nativegen.zig's emitters (file-split pass).
    pub fn eql(x: Place, y: Place) bool {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        return switch (x) {
            .reg => x.reg == y.reg,
            .xmm => x.xmm == y.xmm,
            .mem => x.mem.eql(y.mem),
            .imm => x.imm == y.imm,
            .fk => x.fk == y.fk,
        };
    }
};

/// Map an allocation `Loc` to a `Place`: a register stays a register; a spill slot
/// becomes a frame cell `[rsp + idx*8]`, a slab home the slot's cell `[rsi + slot*8]`.
pub inline fn locToPlace(l: Loc) Place {
    return switch (l) {
        .reg => |r| .{ .reg = r },
        .xmm => |r| .{ .xmm = r },
        .spill => |idx| .{ .mem = .frame(@as(i32, @intCast(idx)) * 8) },
        .slab => |slot| .{ .mem = .{ .base = .rsi, .disp = @as(i32, slot) * 8 } },
        // Only its guard reads a flags compare, and that guard branches on
        // the flags without asking for a place.
        .flags => unreachable,
        .imm => |v| .{ .imm = v },
        .fk => |bits| .{ .fk = bits },
    };
}

/// True iff compare `i` can live in the flags (`Loc.flags`): its one reader is
/// the `guard_true`/`guard_false` right after it, and no snapshot names it, so
/// the guard lowers to one `jcc` and the bool never needs a register,
/// `setcc`/`movzx` or a re-test. LuaJIT's comparisons are guards outright
/// (`lj_asm_x86.h` `asm_comp`); this is the same lowering for a compare the
/// recorder emitted next to its guard. Not a float `==`/`~=`: its NaN rule
/// reads two flags (ZF and PF), which no single `jcc` tests. `last_use`
/// must be final (every reader and liveness extension applied); `named`
/// marks the refs a snapshot captures.
fn isFlagsCompare(t: *const Trace, kinds: []const Kind, last_use: []const u32, named: []const bool, i: usize) bool {
    const ins = t.instrs[i];
    switch (ins.op) {
        .eq, .ne, .lt, .le, .ult => {},
        else => return false,
    }
    if (kinds[i] != .bool) return false;
    if ((ins.op == .eq or ins.op == .ne) and (kinds[ins.a] == .float or kinds[ins.b] == .float)) return false;
    if (i + 1 >= t.instrs.len) return false;
    const g = t.instrs[i + 1];
    if ((g.op != .guard_true and g.op != .guard_false) or g.a != i) return false;
    return last_use[i] == i + 1 and !named[i];
}

/// Who reads one ref, by the checks an invariant slot's prologue can run in
/// memory (`gatherReaders`).
const Readers = struct {
    /// The payload the last value pin (`guard_is_false`/`guard_is_true`)
    /// on the ref demands, or null.
    pin: ?bool = null,
    /// A tag guard reads it (`guard_int`, `guard_float`, `guard_bool`).
    tag: bool = false,
    /// Anything else reads it: an operand read other than a value pin or a
    /// tag guard, a φ naming it, an href's operands, or a ternary op's `aux`
    /// ref (the `markBodyReads` reader set). `guard_is_nil` counts as a pin.
    value: bool = false,
};

/// Fill `out` (one entry per instruction) in one pass over the IR. Decides
/// the doc 57 pin (`pin_only`: no `value` or `tag` reader) and doc 89
/// §6.15's `check_only` (no `value` reader).
fn gatherReaders(t: *const Trace, out: []Readers) void {
    std.debug.assert(out.len == t.instrs.len);
    @memset(out, .{});
    const n = out.len;
    for (t.instrs) |ins| {
        const reads = operandReads(ins);
        if (reads.a and ins.a < n) {
            const r = &out[ins.a];
            switch (ins.op) {
                .guard_is_false => r.pin = false,
                .guard_is_true => r.pin = true,
                .guard_is_nil => {},
                .guard_int, .guard_float, .guard_bool => r.tag = true,
                else => r.value = true,
            }
        }
        if (reads.b and ins.b < n) out[ins.b].value = true;
        // A slot-bound φ's `a` is metadata (0 = no steady association), so
        // only its writeback `b` reads; an internal φ also reads its init `a`.
        if (ins.op == .phi) {
            if (ins.b < n) out[ins.b].value = true;
            if (ins.aux == trace.PHI_INTERNAL and ins.a < n) out[ins.a].value = true;
        }
        if (ins.op == .href) {
            if (ins.a < n) out[ins.a].value = true;
            if (ins.b < n) out[ins.b].value = true;
        }
        switch (ins.op) {
            .ssub, .scp, .sfindp, .smatch, .tconcat, .sgsub, .tset, .tinsert, .tmove => {
                const x = std.math.cast(usize, ins.aux) orelse continue;
                if (x < n) out[x].value = true;
            },
            else => {},
        }
    }
}

/// Doc 63 (register pressure, item 2): the refs some instruction reads from
/// their homes, gathered along `analyzeInner`'s liveness walks, so it costs
/// no walk of its own. An invariant slot whose load is never read this way is
/// `prologue_only`. A read in the run-once region counts: that region runs
/// once per entry, as often as the prologue, and a trace entered often for a
/// few iterations would pay a cell reload there for every register the body
/// gained. A read does not count when it is
///   - a guard the prologue hoisted for an invariant slot (the tag guards,
///     the table/lane/grid/func/builtin/string identity guards, value pins),
///     all of which lower to nothing in the body;
///   - an `aref` on the table: it materializes only the index;
///   - an array op reaching the table through an `aref` and needing only its
///     `data`/`present`/`len` bases, which Phase 2 hoists. Whether they all
///     seat is known only in Phase 2, which holds the table's mark until then.
/// Any other reader, or an unknown one, keeps the register home: a spilled
/// home is correct for every reader, so this decides speed only. Empty (and
/// every method a no-op) when the trace does not loop.
const HomeReads = struct {
    hot: std.DynamicBitSetUnmanaged = .{},
    /// The aref tokens a guard_bounds reads `len` through, and (once the walk
    /// passes their aref) those tokens' tables.
    len: std.DynamicBitSetUnmanaged = .{},
    /// Phase 2 never hoists `len` in a trace that appends, so a guard_bounds
    /// there loads it from the table.
    has_append: bool = false,

    fn init(gpa: std.mem.Allocator, n: usize) !HomeReads {
        var hot = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
        errdefer hot.deinit(gpa);
        return .{ .hot = hot, .len = try .initEmpty(gpa, n) };
    }

    fn deinit(self: *HomeReads, gpa: std.mem.Allocator) void {
        self.hot.deinit(gpa);
        self.len.deinit(gpa);
    }

    fn on(self: *const HomeReads) bool {
        return self.hot.bit_length != 0;
    }

    /// Some instruction reads `r` from its home.
    fn read(self: *HomeReads, r: u16) void {
        if (self.on()) self.hot.set(r);
    }

    /// Instruction `i` reads its `a` operand. The walk is backward, so an
    /// aref is reached after every consumer of its token.
    fn readA(self: *HomeReads, t: *const Trace, kinds: []const Kind, slots: []const SlotInfo, slot_id_of_ref: []const i32, i: usize) void {
        if (!self.on()) return;
        const ins = t.instrs[i];
        const r = ins.a;
        switch (ins.op) {
            // Its consumers' verdicts pass to the table.
            .aref => {
                if (self.hot.isSet(i)) self.hot.set(r);
                if (self.len.isSet(i)) self.len.set(r);
            },
            // A token these read reaches the table only for a base.
            .guard_present, .aload, .astore => {},
            .guard_bounds => self.len.set(r),
            .astore_append => {
                self.has_append = true;
                self.hot.set(r);
            },
            .guard_int, .guard_float, .guard_grid, .guard_stride, .guard_is_nil, .guard_bool => {},
            // Doc 85: the body forms read the loaded value.
            .guard_builtin => if (kinds[r] == .heap) self.hot.set(r),
            .guard_string => if (prove.isLoadedHeapRef(t, kinds, r)) self.hot.set(r),
            .guard_is_false, .guard_is_true => if (!pinHoisted(t, slots, slot_id_of_ref, r)) self.hot.set(r),
            .guard_table => if (isDynTableRoot(kinds, slots, slot_id_of_ref, r)) self.hot.set(r),
            .guard_lane => if (isInlineGuardLane(kinds, slots, slot_id_of_ref, r)) self.hot.set(r),
            .guard_func => if (kinds[r] == .heap) self.hot.set(r),
            else => self.hot.set(r),
        }
    }

    /// The verdict for slot load `lr`, once every walk is done.
    fn prologueOnly(self: *const HomeReads, lr: u16) bool {
        return !self.hot.isSet(lr) and !(self.has_append and self.len.isSet(lr));
    }
};

/// Doc 63 (register pressure, item 3): the ABI registers (`AbiValue`) a
/// `.loop` trace gives to body values. A given-up value lives in a frame cell
/// from `body_entry` on (one store per entry), and every exit stub reloads it
/// first (one load per exit taken), so everything after the stubs (flushes,
/// the ledger, adapters, linked handoffs, the trampoline) sees the ABI it
/// always did. When a value an exit reads where the body left it (a snapshot
/// ref or sunk-store operand, `markExitReads`, or a φ's back-edge value,
/// which the loop-done and bridge snapshots write) may be in the register,
/// the stub first saves the register to a shadow cell, and exit code reads
/// the value there (`Alloc.exitView`): one more store per exit taken. Two
/// things keep a value out of a given-up register:
///   - a body callout in its range: argument staging writes rdi, rsi and
///     rdx in a fixed order, which could overwrite a value before reading
///     it as an argument;
///   - for rdx, an int `mod`/`idiv` in its range: `idiv` clobbers it.
/// A register goes on demand, like a prologue-only home: when a value would
/// otherwise take a shared base's register or spill. rdx goes as soon as the
/// body divides, as that drops the park around each division (two moves per
/// iteration) for the same per-entry store and per-exit load. rdi/rsi stay
/// when the back-edge flushes a write-only slot (it writes through both).
/// rsi stays when a body `href`/`uref` loads a seeded cell from the slab, or
/// a body `uvload` or `guard_uvslot` checks its cell against the window:
/// it could load rsi's
/// cell first (`emit.abiBase`, which a run-once one does), but that is a
/// load per iteration. Precise traces
/// flush mid-iteration snapshots at their exits and keep all three. Empty
/// (and every method a no-op) when nothing may go.
const AbiEvict = struct {
    /// The registers this trace may give up, as `regBit`s.
    ok: u16 = 0,
    /// Given up, and holding no body value now.
    free: u16 = 0,
    /// Given up, and held a value some exit reads.
    shadow: u16 = 0,
    cell: [3]?u32 = .{ null, null, null },
    exit_read: []bool = &.{},
    /// How many body callouts / int divisions have an index below `k`.
    callouts_below: []u32 = &.{},
    divs_below: []u32 = &.{},

    fn init(gpa: std.mem.Allocator, t: *const Trace, kinds: []const Kind, slots: []const SlotInfo, slot_id_of_ref: []const i32, callouts: []const u32, marker_idx: ?usize, spill_count: *u32) !AbiEvict {
        const n = t.instrs.len;
        if (n == 0 or t.instrs[n - 1].op != .loop or t.inline_effects) return .{};
        var ok: u16 = ABI_REG_MASK;
        for (slots) |s| {
            if (s.class == .write_only) ok &= ~(regBit(.rdi) | regBit(.rsi));
        }
        const body_from = if (marker_idx) |m| m + 1 else 0;
        var divides = false;
        for (t.instrs[body_from..], body_from..) |ins, idx| switch (ins.op) {
            .href => if (!isDynHref(t, kinds, slots, slot_id_of_ref, idx)) {
                ok &= ~regBit(.rsi);
            },
            // Doc 77 §6.6: a body uvload compares its cell against rsi.
            .uref, .uvload, .guard_uvslot => ok &= ~regBit(.rsi),
            .mod, .idiv, .rem => if (ins.ty == .int) {
                divides = true;
            },
            else => {},
        };
        if (ok == 0) return .{};

        var self: AbiEvict = .{ .ok = ok };
        errdefer self.deinit(gpa);
        self.exit_read = try gpa.alloc(bool, n);
        @memset(self.exit_read, false);
        const fe = firstExit(t);
        const lld = firstLinkedLoopDoneExit(t);
        if (fe) |f| markExitReads(t, f, self.exit_read);
        if (lld) |l| {
            // Even when exit snapshots were dropped (SnapshotLimit /
            // refused=no_snapshot) or start later in the body, an emitted
            // linked_loop_done stub runs after `emitAbiRestore` and executes
            // every sunk store below `l`.
            if (fe == null or l < fe.?) markSunkStoresFrom(t, l, self.exit_read);
        }
        for (t.instrs) |ins| {
            if (ins.op == .phi) {
                self.exit_read[ins.b] = true;
                if (t.peeled and ins.a != 0 and ins.a < n) self.exit_read[ins.a] = true;
            }
        }
        self.callouts_below = try gpa.alloc(u32, n + 1);
        self.divs_below = try gpa.alloc(u32, n + 1);
        var nc: u32 = 0;
        var nd: u32 = 0;
        var next: usize = 0;
        for (t.instrs, 0..) |ins, i| {
            self.callouts_below[i] = nc;
            self.divs_below[i] = nd;
            if (next < callouts.len and callouts[next] == i) {
                nc += 1;
                next += 1;
            }
            if ((ins.op == .mod or ins.op == .idiv or ins.op == .rem) and ins.ty == .int) nd += 1;
        }
        self.callouts_below[n] = nc;
        self.divs_below[n] = nd;

        if (divides and ok & regBit(.rdx) != 0) self.giveUp(.result, spill_count);
        if (abi_stress) for (ABI_ORDER) |v| {
            if (ok & regBit(v.reg()) != 0 and self.cell[@intFromEnum(v)] == null) self.giveUp(v, spill_count);
        };
        return self;
    }

    fn deinit(self: *AbiEvict, gpa: std.mem.Allocator) void {
        gpa.free(self.exit_read);
        gpa.free(self.callouts_below);
        gpa.free(self.divs_below);
    }

    fn giveUp(self: *AbiEvict, v: AbiValue, spill_count: *u32) void {
        self.cell[@intFromEnum(v)] = spill_count.*;
        spill_count.* += 1;
        self.free |= regBit(v.reg());
    }

    /// The registers a value live from instruction `def` through `last` may
    /// take.
    fn allowed(self: *const AbiEvict, def: usize, last: usize) u16 {
        if (self.ok == 0) return 0;
        const end = @max(def, last) + 1;
        if (self.callouts_below[end] != self.callouts_below[def]) return 0;
        var m = self.ok;
        if (self.divs_below[end] != self.divs_below[def]) m &= ~regBit(.rdx);
        return m;
    }

    /// A register for a value live from `def` through `last`: a given-up one
    /// that is free, else the next one to give up. Null when none qualifies,
    /// which is every trace with nothing to give up: the check is inline.
    inline fn take(self: *AbiEvict, def: usize, last: usize, spill_count: *u32) ?Reg {
        if (self.ok == 0) return null;
        return self.takeFrom(self.allowed(def, last), spill_count);
    }

    /// Value `ref` is in register `r`: an exit reading it needs `r`'s shadow.
    inline fn note(self: *AbiEvict, ref: usize, r: Reg) void {
        if (regBit(r) & ABI_REG_MASK != 0 and self.exit_read[ref]) self.shadow |= regBit(r);
    }

    /// The shadow cells, once every value is placed.
    fn shadows(self: *const AbiEvict, spill_count: *u32) [3]?u32 {
        var out: [3]?u32 = .{ null, null, null };
        for (ABI_ORDER) |v| {
            if (self.shadow & regBit(v.reg()) == 0) continue;
            out[@intFromEnum(v)] = spill_count.*;
            spill_count.* += 1;
        }
        return out;
    }

    fn takeFrom(self: *AbiEvict, m: u16, spill_count: *u32) ?Reg {
        for (ABI_ORDER) |v| {
            const b = regBit(v.reg());
            if (self.free & m & b != 0) {
                self.free &= ~b;
                return v.reg();
            }
        }
        for (ABI_ORDER) |v| {
            const b = regBit(v.reg());
            if (m & b != 0 and self.cell[@intFromEnum(v)] == null) {
                self.giveUp(v, spill_count);
                self.free &= ~b;
                return v.reg();
            }
        }
        return null;
    }

    /// Return an expired value's register: an ABI one to `self.free`, any
    /// other to the pool.
    inline fn release(self: *AbiEvict, free: *u16, r: Reg) void {
        if (regBit(r) & ABI_REG_MASK != 0) self.free |= regBit(r) else free.* |= regBit(r);
    }
};

/// The first instruction that can exit through an exit snapshot, if any: an
/// attachable exit's boundary record, or (doc 89) a committed trace's exit
/// naming its own record.
pub fn firstExit(t: *const Trace) ?usize {
    const own = t.restoresRecords();
    for (0..t.instrs.len) |i| {
        if (t.exitSnapIdx(i) != null) return i;
        if (own and t.instrs[i].snap != 0 and trace_ir.isExitSiteOp(t.instrs[i].op)) return i;
    }
    return null;
}

/// First guard in the trace that emits a native `linked_loop_done` stub.
/// Such a stub runs after `emitAbiRestore` even if the trace retains zero
/// exit snapshots (`firstExit` is null).
fn firstLinkedLoopDoneExit(t: *const Trace) ?usize {
    if (t.deopt_mode == .committed) return null;
    for (0..t.instrs.len) |i| {
        if (t.nativeLinkedLoopDone(i)) return i;
    }
    return null;
}

/// Mark every operand (and address-token chain) read by sunk stores below
/// `from`, which execute in exit stubs after `emitAbiRestore`.
fn markSunkStoresFrom(t: *const Trace, from: usize, needed: []bool) void {
    for (from + 1..t.instrs.len) |i| {
        const ins = t.instrs[i];
        if (!isSunkStoreOp(ins.op)) continue;
        markStoreRead(t, needed, ins.a, i);
        markStoreRead(t, needed, ins.b, i);
    }
}

/// The values an exit reads where the body left them (doc 56 §4.2): every
/// ref an exit snapshot restores, every closure its inlined frames name
/// (doc 89 §6.18 D3a), and every value a sunk store below the
/// first exit `fe` reads, through its address token down to the table,
/// index and value. `finalize` appends the sunk stores after every guard, so
/// any of them may belong to an earlier bytecode than some exit above it.
/// The exit location map describes these (and the carried homes), and one in
/// a given-up ABI register gets that register's shadow cell (`AbiEvict`).
pub fn markExitReads(t: *const Trace, fe: usize, needed: []bool) void {
    const n = t.instrs.len;
    // The store holds only snapshots some body exit uses (`tropt` zeroes
    // the rest and finalize compacts them away).
    for (t.exit_snapshot_slots) |ss| {
        if (ss.ref < n) needed[ss.ref] = true;
    }
    for (t.exit_frames) |f| {
        if (f.closure < n) needed[f.closure] = true;
    }
    markSunkStoresFrom(t, fe, needed);
}

/// The deferred store ops `finalize` sinks below every guard (the
/// `loopDoneSnapshotSupported` inventory plus `sgm_setpos`).
fn isSunkStoreOp(op: trace_ir.IrOp) bool {
    return switch (op) {
        .astore, .hstore, .ustore, .gstore, .sgm_setpos => true,
        else => false,
    };
}

/// Mark `ref`, read by instruction `reader`, and — when it is an address
/// token — what the store reaches through it: an `aref`'s table and index,
/// an `href`'s table root and key, a `gcell`'s row token and column, a
/// `garow`'s table and row. Refs strictly decrease, so this terminates; the
/// deepest real chain is `gstore → gcell → garow → table`.
fn markStoreRead(t: *const Trace, needed: []bool, ref: usize, reader: usize) void {
    if (ref >= reader) return;
    needed[ref] = true;
    const tok = t.instrs[ref];
    switch (tok.op) {
        .aref, .href, .garow, .gcell => {
            markStoreRead(t, needed, tok.a, ref);
            markStoreRead(t, needed, tok.b, ref);
        },
        else => {},
    }
}

/// Doc 63 (register pressure, item 2): hand a value that would otherwise
/// spill the register of a `prologue_only` slot (`file` picks GP or XMM). The
/// slot's home moves to its own payload cell (`Loc.slab`) for the whole
/// trace — the body never reads it, and nothing writes it, so it costs
/// nothing — and leaves `home_mask`, which the caller sets again if the
/// taker is a home. A trace that gives rsi to the body moves such homes to
/// frame cells once allocation is done (`analyzeInner`).
/// `loc` of the slot's load follows the home. `evictable` lists the
/// candidates (an evicted one leaves it). null when there is none to take,
/// which is most traces: the check is inline at every failed register pick.
inline fn evictPrologueOnly(evictable: *std.ArrayList(u16), slots: []SlotInfo, loc: []Loc, home_mask: *u16, file: RegFile) ?Reg {
    if (evictable.items.len == 0) return null;
    return evictFrom(evictable, slots, loc, home_mask, file);
}

const RegFile = enum { gp, xmm };

fn evictFrom(evictable: *std.ArrayList(u16), slots: []SlotInfo, loc: []Loc, home_mask: *u16, file: RegFile) ?Reg {
    for (evictable.items, 0..) |sid, k| {
        const s = &slots[sid];
        const r = switch (s.home) {
            .reg => |r| if (file == .gp) r else continue,
            .xmm => |r| if (file == .xmm) r else continue,
            else => continue,
        };
        s.home = .{ .slab = s.slot };
        loc[@intCast(s.load_ref)] = s.home;
        home_mask.* &= ~regBit(r);
        _ = evictable.swapRemove(k);
        return r;
    }
    return null;
}

/// Doc 57: true iff a value pin on `ref` is checked once in the prologue and
/// lowers to nothing in the body — `ref` is the `slot_load` of an INVARIANT
/// slot (the prologue compared its tag and pinned payload). A pin on a
/// carried slot or an internal φ is a real per-iteration body compare.
pub fn pinHoisted(t: *const Trace, slots: []const SlotInfo, slot_id_of_ref: []const i32, ref: u16) bool {
    if (t.instrs[ref].op != .slot_load) return false;
    const sid = slot_id_of_ref[ref];
    if (sid < 0) return false;
    return slots[@intCast(sid)].class == .invariant;
}

/// Doc 57: the exact Value a `pin_only` slot holds for the whole native run
/// (its prologue checked it), so an exit can rebuild it without a home.
pub fn pinnedValue(s: SlotInfo) value.Value {
    std.debug.assert(s.pin_only);
    return if (s.kind == .nil) value.Value.nil() else value.Value.boolean(s.pin.?);
}

/// The home of a carried/invariant slot: its assigned register or spill slot.
pub fn slotHomePlace(s: SlotInfo) Place {
    return locToPlace(s.home);
}

/// Where ref `r`'s value lives — its linear-scan-assigned register or frame slot.
/// A `slot_load` ref resolves to its slot home (its `loc` was set to that home).
pub inline fn placeOfRef(alloc: *const Alloc, r: usize) Place {
    // A const-key aref has no loc; its readers go through `refBaseReg`.
    std.debug.assert(alloc.arefImm(r) == null);
    return locToPlace(alloc.loc[r]);
}

// ---------------------------------------------------------------------------
// doc 22 §A.1b: carried-heap roots and per-iteration table facts
//
// A *carried-heap* slot (class == .carried, kind == .heap) holds a table whose
// identity changes at every back-edge (`bi = b[i]`-shaped φ writeback). Any
// entry-time fact about that table — the seeded hash cell, the prologue's
// type/metatable/lane checks, a hoisted array base — describes only the FIRST
// iteration's table, so every table-rooted op on such a slot must use its
// dynamic in-body form (exactly the forms the `.heap`-kind aload roots already
// use). These predicates are the single decision point, shared by analysis
// (liveness, coalescing safety, save-area sizing) and lowering.

/// True iff `ref` is the slot_load of a carried-heap slot.
pub fn isCarriedHeapRoot(slots: []const SlotInfo, slot_id_of_ref: []const i32, ref: u16) bool {
    const sid = slot_id_of_ref[ref];
    if (sid < 0) return false;
    const s = slots[@intCast(sid)];
    return s.class == .carried and s.kind == .heap;
}

/// True iff a table-rooted op at `ref` cannot rely on entry-time facts: the root
/// is a per-iteration `.heap` value (VALUE_LANE aload result) or a carried-heap
/// slot. An href on such a root needs the `resolveHashCell` callout; its
/// guard_table/guard_hash need their dynamic in-body forms.
pub fn isDynTableRoot(kinds: []const Kind, slots: []const SlotInfo, slot_id_of_ref: []const i32, ref: u16) bool {
    return kinds[ref] == .heap or isCarriedHeapRoot(slots, slot_id_of_ref, ref);
}

/// True iff `guard_lane` on `ref` runs inline in the body (with its own exit
/// slot) rather than hoisted into the entry prologue.
pub fn isInlineGuardLane(kinds: []const Kind, slots: []const SlotInfo, slot_id_of_ref: []const i32, ref: u16) bool {
    if (isDynTableRoot(kinds, slots, slot_id_of_ref, ref)) return true;
    const sid = slot_id_of_ref[ref];
    return sid >= 0 and slots[@intCast(sid)].lane_in_body;
}

/// Doc 49 P5: the aux an href at `idx` actually lowers with. A SEEDED href
/// (`aux >= 0`) whose root turns out dynamic at emission (carried-heap — the
/// recorder saw a `slot_load`, the body's φ rewrites the slot each iteration)
/// cannot read its slab slot: `computeSeedPlan` deactivates the seed. If the
/// recorder stamped a valid hrefk `(slot, mask)` hint into that seed
/// (`InputSeed.hrefk_aux`), lower to hrefk inline guards instead of the
/// `resolveHashCell` callout; `-1` (no hint) keeps today's callout. Every aux
/// consumer that dispatches a dyn-rooted href's lowering — the save-frame
/// reservation (`bodyCalloutOf`) and the emit dispatch — MUST route through
/// this one helper so they decide identically (a mismatch is either a missing
/// save frame under a callout, or a dead reserved frame).
/// Is `href` resolved dynamically per iteration rather than seeded once at
/// entry? True when either its table root is dynamic (`isDynTableRoot`) or its
/// key operand `ins.b` is a runtime string (not a `.konst`).
pub fn isDynHref(
    t: *const Trace,
    kinds: []const Kind,
    slots: []const SlotInfo,
    slot_id_of_ref: []const i32,
    href_idx: usize,
) bool {
    const ins = t.instrs[href_idx];
    std.debug.assert(ins.op == .href);
    return isDynTableRoot(kinds, slots, slot_id_of_ref, ins.a) or t.instrs[ins.b].op != .konst or ins.aux < 0;
}

pub fn effectiveHrefAux(
    t: *const Trace,
    kinds: []const Kind,
    slots: []const SlotInfo,
    slot_id_of_ref: []const i32,
    idx: usize,
) i32 {
    const ins = t.instrs[idx];
    std.debug.assert(ins.op == .href);
    if (ins.aux < 0) return ins.aux; // hrefk or callout: already emission-final
    if (!isDynTableRoot(kinds, slots, slot_id_of_ref, ins.a)) return ins.aux; // live seed
    for (t.inputs) |seed| {
        if (seed.kind == .hash_cell and @as(i32, seed.slot) == ins.aux)
            return seed.hrefk_aux;
    }
    // A seed slot with no matching seed is malformed; fail closed to the
    // callout, whose runtime resolution needs no recorded facts.
    return -1;
}

/// Does lowering emit a mid-body side-exit for instruction `idx`? Home
/// coalescing must not order an in-place carried-home update before ANY of
/// these — the single-snapshot deopt flush would commit a partial iteration
/// (see the coalescing block in `analyzeInner`). This is the closed inventory
/// of every `jccNativeExit`/`jmpNativeExit` the body emitter can produce; when
/// adding a new side-exiting lowering, extend this switch in the same change.
///
/// [Rule #0.5] This replaces a hand-kept op list that had gone stale: it was
/// blind to the href-callout miss exit, the dynamic guard_table/guard_hash
/// forms, the VALUE_LANE aload heap-tag check, and the grid guards
/// guard_gcol/guard_gpresent — any of which, ordered after the last inventoried
/// guard, would have let a coalesced in-place update commit early.
pub fn opMayExitInBody(
    t: *const Trace,
    kinds: []const Kind,
    slots: []const SlotInfo,
    slot_id_of_ref: []const i32,
    idx: usize,
) bool {
    const ins = t.instrs[idx];
    return switch (bodyExitShape(ins.op)) {
        .never => false,
        .always => true,
        .int_lane => ins.ty == .int,
        .value_lane => ins.aux == VALUE_LANE,
        .narrow_lane => layout.fitsGuardExits(ins.aux),
        .room => !trace_ir.RoomAux.decode(ins.aux).fits(0, 0),
        .truth_true => kinds[ins.a] == .nil or kinds[ins.a] == .bool,
        .truth_false => kinds[ins.a] != .nil,
        .dyn_table => isDynTableRoot(kinds, slots, slot_id_of_ref, ins.a),
        .inline_lane => isInlineGuardLane(kinds, slots, slot_id_of_ref, ins.a),
        .heap_operand => kinds[ins.a] == .heap,
        .loaded_heap_string => prove.isLoadedHeapRef(t, kinds, ins.a),
        .carried_pin => !pinHoisted(t, slots, slot_id_of_ref, ins.a),
        .dyn_href => isDynHref(t, kinds, slots, slot_id_of_ref, idx),
        .dyn_href_operand => isDynHref(t, kinds, slots, slot_id_of_ref, ins.a),
    };
}

/// When lowering emits a body exit for an op (`opMayExitInBody`'s
/// inventory): never, always, or only for the operand shape named. Split out
/// so the op-level inventory can be checked against the IR's exit sites
/// (doc 89: every op that can exit natively is a `trace_ir.isExitSiteOp`).
pub const BodyExit = enum { never, always, int_lane, value_lane, narrow_lane, room, truth_true, truth_false, dyn_table, inline_lane, heap_operand, loaded_heap_string, carried_pin, dyn_href, dyn_href_operand };

/// The op-level half of `opMayExitInBody`; see there.
pub fn bodyExitShape(op: trace_ir.IrOp) BodyExit {
    return switch (op) {
        .guard_bounds,
        .guard_present,
        .guard_absent,
        .guard_append,
        .int_of_float,
        .guard_step_up,
        .guard_step_down,
        .guard_for_nov,
        .ffloor,
        .fceil,
        .hload,
        .tnext,
        .kvload,
        // Doc 43 P5: uload tag-checks the cell per iteration and side-exits on
        // a type drift between entries — a body exit, exactly like hload.
        // (`uref` and `ustore` are exit-free: the cell is entry-proven and a
        // scalar overwrite cannot fail.)
        .uload,
        // Doc 77 §5.1: the fused no-metatable exit.
        .load_meta,
        // Doc 77 §6.6: the fused tag and anchor-window exits, and the
        // anchor-slot guard.
        .uvload,
        .guard_uvslot,
        .guard_gcol,
        .guard_gpresent,
        .alen,
        // Doc 24: the budget guard exits when headroom is gone; the tostr and
        // snew callouts exit on a null return (OOM, or — snew — the collapsed
        // tier-0 raise: invalid codepoint / negative count).
        .guard_gc,
        .tostr_int,
        .tostr_num,
        .ssub,
        .srev,
        .schar1,
        .srep2,
        // Doc 82: the template join exits on a failure word (OOM or decline).
        .sjpart,
        .sjoin,
        .sconcat,
        // Doc 26: the case producers exit on a null return (OOM); scp exits
        // on the −1 sentinel (empty range — tier-0 replays to nil).
        .supper,
        .slower,
        .sencode,
        .sdecode,
        .scp,
        .scodes_step,
        .tconcat,
        .sgsub,
        .sfmt,
        // Doc 30: the match callouts exit on a negative status (sfindp also
        // on 0 — matched index is ≥ 1); scap_str on null (OOM); str2num_* on
        // a kind mismatch / non-number; sgm_setpos on bad_layout; guard_sid
        // is a body identity guard. scap_int is the one exit-FREE member
        // (a baked scratch load) and is deliberately absent.
        .sfindp,
        .smatch,
        .sgmatch,
        .scap_str,
        .str2num_i,
        .str2num_f,
        .sgm_setpos,
        .guard_sid,
        // Doc 45 D6: tnew exits on a non-.ok Status (OOM → `.raise`).
        .tnew,
        .tset,
        .tclone,
        .tinsert,
        .tremove,
        .tmove,
        .tsort,
        // Doc 63 §5.1: guard_native exits through S_B; call_host on a
        // failed call; guard_host_epoch when the epoch moved or the budget
        // is spent; host_result on a tag mismatch.
        .guard_native,
        .call_host,
        .guard_host_epoch,
        .host_result,
        => .always,
        // Doc 25: only the INT lane exits (a zero divisor side-exits so
        // tier-0 raises DivisionByZero; the (minInt, -1) pair is computed
        // inline, NO exit). The float lane's fmath kernel is total.
        .mod, .idiv, .rem => .int_lane,
        // A VALUE_LANE aload tag-checks TAG_HEAP and side-exits on mismatch;
        // scalar-lane aloads are exit-free (guard_present/guard_bounds dominate).
        .aload => .value_lane,
        // Only a narrow int lane's range check exits; i64, f64 and bool
        // lanes' `guard_fits` emits nothing (`layout.fitsGuardExits`).
        .guard_fits => .narrow_lane,
        // A push into space freed by earlier logical returns may need
        // neither frame nor register headroom. Lowering emits no branch.
        .guard_room => .room,
        // A truth test on a proven kind folds: a non-bool, non-nil value is
        // always truthy, nil always falsy. Lowering's `.guard_true`/
        // `.guard_false` arms emit an exit exactly where these say.
        .guard_true => .truth_true,
        .guard_false => .truth_false,
        // The dynamic (per-iteration) table checks side-exit; the `.ptr` forms
        // are prologue-hoisted / seed-validated and emit nothing in the body.
        .guard_table => .dyn_table,
        // doc 43 P3: a guard_lane on a `.heap`-kinded root (hload'd table
        // field) compares the lane byte per-iteration and side-exits on
        // mismatch; the `.ptr` form is prologue-hoisted and exit-free.
        .guard_lane => .inline_lane,
        // doc 43 P2: a guard_func on a `.heap`-kinded hload (function field)
        // side-exits in the body; the `.func` callee-snapshot form is
        // prologue-hoisted and exit-free. Without this row, carried-home
        // coalescing could commit a resumable home before the identity check
        // and a failed method guard would deopt a partial iteration.
        .guard_func => .heap_operand,
        // Doc 85: a guard_builtin or guard_string on a heap value read out
        // of a table checks it in the body; the slot_load forms are the
        // prologue's and a proven-string producer's guard emits nothing.
        .guard_builtin => .heap_operand,
        .guard_string => .loaded_heap_string,
        // Doc 57: a bool pin on a carried slot or an internal φ compares the
        // value per iteration and side-exits; on an invariant slot it is the
        // prologue check and emits nothing. `guard_is_nil` is always the
        // prologue check (a `.nil` slot is never carried).
        .guard_is_false, .guard_is_true => .carried_pin,
        // A dynamically-resolved href side-exits on callout miss (cell == 0).
        .href => .dyn_href,
        .guard_hash => .dyn_href_operand,
        else => .never,
    };
}


// doc 22 §A.2 (HelperCaps), doc 24 D5 (the may_allocate/may_collect split): a
// heap φ keeps a raw `*GcHeader` in a register or spill cell across the whole
// body with no GC root. That is sound only while nothing in the body can
// trigger a COLLECTION — so every runtime helper the body may call out to is
// enumerated here with an explicit may-collect capability, and heap-φ
// admission refuses the trace if any callout could collect. Mere ALLOCATION
// (`tostr_*`) does not invalidate a φ-carried pointer: the GC is non-moving
// and allocation never collects in place (the single collect site is tier-0's
// dispatch prologue); its determinism cost is accounted by the `guard_gc`
// budget instead. A new callout MUST add a row (the exhaustive switch enforces
// it at compile time); claiming may_collect=false for a helper that can reach
// `Vm.collect` would be a soundness bug.

/// Every runtime helper a native body can call MID-ITERATION. The enum exists
/// solely to feed `calloutMayCollect`, i.e. to answer "can a heap φ be
/// invalidated across this call site", so membership is exactly "reachable from
/// `bodyCalloutOf`" — a variant no mapping ever returns is dead weight that
/// makes the GC audit look broader than it is.
///
/// Deliberately EXCLUDED, and why it needs no row: `NativeSeedCtx.seed_fn`
/// (doc 22 §B.2), the entry-prologue seeding callout that resolves
/// upvalue/global/hash-cell inputs into the trace's slab slots. It runs ONCE at
/// entry, before any heap φ is live, so it is outside this enum's question by
/// construction — not merely a `can_gc = false` answer to it. (For the record
/// it also allocates nothing: resolution and validation only — upvalue reads,
/// global-table lookups, hash-chain walks.)
pub const BodyCallout = enum {
    /// `resolveHashCell`: pure hash-chain walk over an existing table — reads
    /// the key, hashes, follows cells; allocates nothing.
    resolve_hash_cell,
    /// Full raw lookup, no mutation/allocation/collection.
    table_absent,
    /// `fmath.sinRuntime`: the shared noinline `math.sin` kernel (doc 23 D4) —
    /// a pure f64 → f64 function; allocates nothing.
    fsin,
    /// `fmath.cosRuntime`: likewise for `math.cos`.
    fcos,
    /// `fmath.floorRuntime` (doc 35): `@floor` + convert to i64; returns
    /// `FLOOR_CEIL_SENTINEL` on out-of-range/NaN/inf. Pure f64 → i64.
    ffloor,
    /// `fmath.ceilRuntime` (doc 35): likewise for `math.ceil`.
    fceil,
    /// `fmath.powRuntime`: the shared `^` kernel — pure (f64, f64) → f64;
    /// allocates nothing.
    fpow,
    /// `fmath.fmodRuntime` (doc 25): the shared float-`%` kernel
    /// (`x - floor(x/y)*y`) — pure (f64, f64) → f64, total (y == 0 → NaN);
    /// allocates nothing.
    fmod,
    /// `fmath.floordivRuntime` (doc 25): the shared float-`//` kernel
    /// (`floor(x/y)`) — pure (f64, f64) → f64, total; allocates nothing.
    ffloordiv,
    /// Shared `fmath.*Runtime` kernels for the remaining pure `math.*` builtins.
    fexp,
    flog,
    flogb,
    ftan,
    fasin,
    facos,
    fatan2,
    frem,
    ftrunc,
    fmodf_frac,
    /// `stralloc.tostrIntRuntime` (doc 24): renders + interns an int's decimal
    /// string. **may_allocate = true** (at most ONE `Heap.link` per call — the
    /// D5 audit rule; an intern hit links zero), **may_collect = false**
    /// (allocation never collects in place — the ONLY collect site is the
    /// tier-0 dispatch prologue).
    tostr_int,
    /// `stralloc.tostrNumRuntime`: likewise for a float. Same
    /// may_allocate/may_collect split as `tostr_int`.
    tostr_num,
    /// `stralloc.ssubRuntime` (doc 24 c3): codepoint-range substring via the
    /// shared `subCore`. **may_allocate = true** (host scratch first, then at
    /// most ONE `Heap.link` at the final intern — the D5 audit rule; an intern
    /// hit links zero), **may_collect = false** (single collect site: tier-0's
    /// dispatch prologue).
    ssub,
    /// `stralloc.srevRuntime`: codepoint reversal via `reverseCore`. Same
    /// may_allocate/may_collect split as `ssub`.
    srev,
    /// `stralloc.schar1Runtime`: one-codepoint `string.char` via `char1Core`.
    /// Same split; an invalid codepoint returns null BEFORE any link.
    schar1,
    /// `stralloc.srep2Runtime`: separator-less `string.rep` via `rep2Core`.
    /// Same split; a negative/zero count resolves inside the core.
    srep2,
    /// `stralloc.sjpartRuntime` (doc 82): keeps a template part in the heap's
    /// join scratch and returns it. Allocates and collects nothing.
    sjpart,
    /// `stralloc.sjoinRuntime` (doc 82): interns the kept parts through
    /// `Heap.internJoin`. may_allocate = true (≤1 link), may_collect = false.
    sjoin,
    /// `stralloc.sconcatStrRuntime` / `stralloc.sconcatRuntime`: `a .. b` (≤1 link).
    sconcat,
    /// `stralloc.scodesStepRuntime`: non-allocating UTF-8 step for `@codes_iter`.
    scodes_step,
    /// `stralloc.tconcatRuntime`: `table.concat` into `str_scratch` + single intern (≤1 link).
    tconcat,
    /// `stralloc.sgsubRuntime`: `string.gsub` (string/table repl) into `str_scratch` + single intern (≤1 link).
    sgsub,
    /// `stralloc.sfmtRuntime`: `string.format` into `str_scratch` + single intern (≤1 link).
    sfmt,
    /// `stralloc.sencodeRuntime`: precise-only `string.encode` table allocation (1 link).
    sencode,
    /// `stralloc.sdecodeRuntime`: `string.decode` byte validation + intern (≤1 link).
    sdecode,
    /// `table_runtime.tnextRuntime`: non-allocating `next(t, ctrl)` fallback.
    tnext,
    /// `stralloc.supperRuntime` (doc 26): full-Unicode `string.upper` via the
    /// shared `caseCore`. **may_allocate = true** (host scratch first, then at
    /// most ONE `Heap.link` at the final intern — the D5 audit rule; an intern
    /// hit links zero), **may_collect = false** (single collect site: tier-0's
    /// dispatch prologue).
    supper,
    /// `stralloc.slowerRuntime`: likewise for `string.lower`. Same split.
    slower,
    /// `stralloc.scpRuntime` (doc 26): `string.codepoint` single-result read
    /// via the shared `codepointCore` — a pure (s, i, j) → i64 reader.
    /// Allocates NOTHING (the one non-allocating stralloc shim); −1 sentinel
    /// for the empty range (never a real codepoint — scalars are 0…0x10FFFF).
    scp,
    /// `stralloc.sfindpRuntime` (doc 30): plain-substring find — a pure
    /// (s, init, pat) → i64 reader. Allocates nothing, heap-free.
    sfindp,
    /// `stralloc.smatchRuntime` (doc 30): locate + scratch fill for
    /// find/match. Writes only the heap's `match_scratch` (host scratch,
    /// never GC state) — **may_allocate = false, may_collect = false**.
    smatch,
    /// `stralloc.sgmatchRuntime` (doc 30 §6): one composite gmatch-iterator
    /// step — READ-ONLY on the state table plus a `match_scratch` fill.
    /// Same non-allocating profile as `smatch`.
    sgmatch,
    /// `stralloc.scapStrRuntime` (doc 30): interns the span in a scratch
    /// slot. **may_allocate = true** (at most ONE `Heap.link` — the D5 audit
    /// rule; an intern hit links zero), **may_collect = false** (single
    /// collect site: tier-0's dispatch prologue).
    scap_str,
    /// `stralloc.str2numRuntime` (doc 30): `tonumber` on a string via the
    /// ONE `arith.toNumber` core — pure `*String` → {status, bits};
    /// allocates nothing.
    str2num,
    /// `stralloc.sgmSetposRuntime` (doc 30 §6): the deferred gmatch-cursor
    /// commit — one in-lane int-over-int cell write (no GC barrier needed);
    /// allocates nothing.
    sgm_setpos,
    /// `table_runtime.tnew` (doc 45 D6): the precise-only table allocation.
    /// **may_allocate = true** (exactly ONE `Heap.newTable` link per call —
    /// budgeted by the body's `guard_gc`), **may_collect = false** (allocation
    /// never collects in place; the single collect site stays tier-0's
    /// dispatch prologue, and the heap is non-moving). Failure is NOT a
    /// side-exit deopt: the emitter routes a non-`.ok` Status through the
    /// precise-error stub (`.raise`, execute-once — never retried).
    tnew,
    /// `table_runtime.tset` (doc 45 D3/D5): precise-only general table store.
    tset,
    /// `table_runtime.tclone`: precise-only shallow table clone.
    tclone,
    /// `table_runtime.tinsertAppend` / `tinsertAt`: precise-only array insert.
    tinsert,
    /// `table_runtime.tremove`: precise-only array remove.
    tremove,
    /// `table_runtime.tmove`: precise-only range move.
    tmove,
    /// `table_runtime.tsort`: precise-only default heapsort.
    tsort,
    /// `nativegen_layout.tableLengthRuntime`: pure general `#t` border search.
    tlen,
    /// `Vm.traceHostCallNative` (doc 63 §5.8): the traced host call.
    /// **may_collect = true**: the host's callbacks run guest code and may
    /// collect. Heap-φ admission accepts it anyway, by the epoch proof
    /// (§5.7): every collection moves `heap.host_epoch`, and the site's
    /// `guard_host_epoch` follows the call before anything reads a pre-call
    /// value. A failed call exits through the precise-error stub.
    host_call,
};

/// The doc-22 capability, renamed for the doc-24 may_allocate/may_collect
/// split: can this callout trigger a COLLECTION mid-body? That is the only
/// capability heap-φ admission cares about — the GC is non-moving and
/// allocation never collects in place (single collect site: tier-0's dispatch
/// prologue), so a callout that merely ALLOCATES (`tostr_*`) leaves every
/// φ-carried raw `*GcHeader` valid. Allocation capability is documented
/// per-row above and accounted by the `guard_gc` budget instead.
pub fn calloutMayCollect(c: BodyCallout) bool {
    return switch (c) {
        .resolve_hash_cell, .table_absent => false,
        .fsin, .fcos, .fexp, .flog, .flogb, .ftan, .fasin, .facos, .fatan2, .frem, .ftrunc, .fmodf_frac, .ffloor, .fceil, .fpow, .fmod, .ffloordiv => false,
        .tostr_int, .tostr_num => false,
        .ssub, .srev, .schar1, .srep2, .sjpart, .sjoin, .sconcat => false,
        .supper, .slower, .sencode, .sdecode, .scp, .scodes_step, .tconcat, .sgsub, .sfmt, .tnext => false,
        // Doc 30: the matchers/projection/parse/commit shims never reach
        // `Vm.collect` — scapStr's intern merely ALLOCATES (≤1 link, budgeted
        // by guard_gc); the rest touch only host scratch / one table cell.
        .sfindp, .smatch, .sgmatch, .scap_str, .str2num, .sgm_setpos => false,
        // Doc 45 D6: tnew allocates (≤1 link, guard_gc-budgeted) but never
        // collects — see the enum row.
        .tnew, .tset, .tclone, .tinsert, .tremove, .tmove, .tsort, .tlen => false,
        .host_call => true,
    };
}

/// Which helper (if any) does instruction `idx` call out to in the body?
pub fn bodyCalloutOf(
    t: *const Trace,
    kinds: []const Kind,
    slots: []const SlotInfo,
    slot_id_of_ref: []const i32,
    idx: usize,
) ?BodyCallout {
    const ins = t.instrs[idx];
    return switch (ins.op) {
        // A dynamic-root href calls resolveHashCell — UNLESS it carries an
        // hrefk aux (doc 49): that lowers to inline guards + a `lea`, no call,
        // so it must NOT reserve the (large) callout save frame. Doc 49 P5:
        // the EFFECTIVE aux — a deactivated seed's stamped hrefk hint counts
        // as hrefk here, exactly as the emit dispatch will lower it.
        .href => if (isDynHref(t, kinds, slots, slot_id_of_ref, idx) and
            trace_ir.HrefAux.decode(effectiveHrefAux(t, kinds, slots, slot_id_of_ref, idx)) == null) .resolve_hash_cell else null,
        .guard_absent => .table_absent,
        .fsin => .fsin,
        .fcos => .fcos,
        .fexp => .fexp,
        .flog => .flog,
        .flogb => .flogb,
        .ftan => .ftan,
        .fasin => .fasin,
        .facos => .facos,
        .fatan2 => .fatan2,
        .ffloor => .ffloor,
        .fceil => .fceil,
        .ftrunc => .ftrunc,
        .fmodf_frac => .fmodf_frac,
        .pow => .fpow,
        // doc 25: ONLY the float lane is a callout; the int lane lowers to
        // inline cqo/idiv (`emitIntDivMod`) with no callout save area.
        .mod => if (ins.ty == .float) .fmod else null,
        .idiv => if (ins.ty == .float) .ffloordiv else null,
        .rem => if (ins.ty == .float) .frem else null,
        .tostr_int => .tostr_int,
        .tostr_num => .tostr_num,
        .ssub => .ssub,
        .srev => .srev,
        .schar1 => .schar1,
        .supper => .supper,
        .slower => .slower,
        .sencode => .sencode,
        .sdecode => .sdecode,
        .scp => .scp,
        .scodes_step => .scodes_step,
        .tconcat => .tconcat,
        .sgsub => .sgsub,
        .sfmt => .sfmt,
        .tnext => .tnext,
        .tlen => .tlen,
        .srep2 => .srep2,
        .sjpart => .sjpart,
        .sjoin => .sjoin,
        .sconcat => .sconcat,
        // Doc 30. scap_int is NOT here: it lowers to a baked absolute load,
        // no call, so it needs no save area and invalidates nothing.
        .sfindp => .sfindp,
        .smatch => .smatch,
        .sgmatch => .sgmatch,
        .scap_str => .scap_str,
        .str2num_i, .str2num_f => .str2num,
        .sgm_setpos => .sgm_setpos,
        // Doc 45 D6: precise-only table allocation callout.
        .tnew => .tnew,
        .tset => .tset,
        .tclone => .tclone,
        .tinsert => .tinsert,
        .tremove => .tremove,
        .tmove => .tmove,
        .tsort => .tsort,
        // Doc 63 §5.8: the traced host call.
        .call_host => .host_call,
        else => null,
    };
}

/// Doc 22 §A.1b: compute the page's `SeedPlan` — which of `t.inputs` the
/// emitted body actually consumes at entry.
///
/// - `.upvalue` / `.global` seeds are always active: their slab slots are read
///   by ordinary `slot_load`s in the body.
/// - A `.hash_cell` seed is active iff some `href` names its slot (`aux ==
///   seed.slot`) AND that href's table root is *not* dynamic (`isDynTableRoot`
///   false). A dynamic-rooted href lowers to the per-iteration
///   `resolveHashCell` callout (aux forced to -1) and never reads the seeded
///   slab slot — seeding it would be dead work whose entry validation could
///   spuriously hash-decline the whole entry.
/// - `null` ⇒ compile bail (fail closed): more inputs than the 64-bit plan can
///   name. Real traces carry a handful; this is a structural bound, not a
///   tuning knob.
pub fn computeSeedPlan(
    t: *const Trace,
    kinds: []const Kind,
    slots: []const SlotInfo,
    slot_id_of_ref: []const i32,
) ?SeedPlan {
    if (t.inputs.len > 64) return null;
    var plan = SeedPlan{};
    for (t.inputs, 0..) |seed, i| {
        switch (seed.kind) {
            // Doc 43 P5: every `upvalue_cell` seed stays active — WRITER paths
            // feed `uref`'s slab load, and VERIFIER paths re-prove the alias
            // class at entry (deactivating one would skip that proof). A class
            // whose uref was DCE'd still validates (conservative: a failed
            // resolve declines an entry nothing would have read — matching
            // tier-1a's full-set resolution, and fail-closed).
            // Doc 53: `upvalue_slot_alias` likewise always active — it IS the
            // cross-entry soundness proof for a canonicalized slot read
            // (deactivating it would let a same-proto alien-activation closure
            // run the trace against the wrong frame), and keeping the whole
            // non-hash_cell family active preserves seed-order dependencies
            // (this seed reads `slots[callee_slot]`, which an earlier
            // upvalue/global seed may populate).
            .upvalue, .global, .callee_upvalue, .callee_global, .upvalue_cell, .upvalue_slot_alias, .globals, .caller_upvalue, .lib_native, .string_metatable, .entry_closure => plan.activate(i),
            .hash_cell => {
                for (t.instrs) |ins| {
                    if (ins.op != .href) continue;
                    if (ins.aux < 0) continue;
                    if (@as(u32, @intCast(ins.aux)) != seed.slot) continue;
                    if (!isDynTableRoot(kinds, slots, slot_id_of_ref, ins.a)) {
                        plan.activate(i);
                        break;
                    }
                }
            },
        }
    }
    return plan;
}

test "doc 89 F2: a room guard without either wall has no native exit stub" {
    var instrs = [_]trace_ir.IrInstr{.{ .op = .guard_room }};
    var t: Trace = undefined;
    t.instrs = &instrs;
    for ([_]trace_ir.RoomAux{ .{ .frames = 0, .extent = 0 }, .{ .frames = 1, .extent = 0 }, .{ .frames = 0, .extent = 1 } }, 0..) |room, i| {
        instrs[0].aux = room.encode();
        try std.testing.expect(opMayExitInBody(&t, &.{}, &.{}, &.{}, 0) == (i != 0));
    }
}
