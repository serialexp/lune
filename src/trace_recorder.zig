//! Independent recording scratch and lifecycle. Publication is coordinator-owned.
const std = @import("std");
const bytecode = @import("bytecode.zig");
const value = @import("value.zig");
const regwindow = @import("regwindow.zig");
const RegWindow = regwindow.RegWindow;
const io = @import("io.zig");
const arr = @import("array.zig");
const function = @import("function.zig");
const string_mod = @import("string.zig");
const Bytes = @import("bytes_obj.zig").Bytes;
const pattern_mod = @import("stdlib/pattern.zig");
const string_stdlib = @import("stdlib/string.zig");
const stdbase = @import("stdlib/base.zig");
const table_mod = @import("table.zig");
const table_runtime = @import("table_runtime.zig");
const arith = @import("arith.zig");
const gc = @import("gc.zig");
const object = @import("object.zig");
const jitdbg = @import("jitdbg.zig");
const Value = value.Value;
const Proto = bytecode.Proto;
const Instr = bytecode.Instr;
const OpCode = bytecode.OpCode;

const AnchorKey = @import("trace_types.zig").AnchorKey;
const ChargeKind = @import("trace_ir.zig").ChargeKind;
const IrOp = @import("trace_ir.zig").IrOp;
const IrInstr = @import("trace_ir.zig").IrInstr;
const trace_ir = @import("trace_ir.zig");
const Ref = @import("trace_ir.zig").Ref;
const ObsType = @import("trace_ir.zig").ObsType;
const PHI_INTERNAL = @import("trace_ir.zig").PHI_INTERNAL;
const GUARD_TABLE_WRITABLE = @import("trace_ir.zig").GUARD_TABLE_WRITABLE;
const GUARD_TABLE_ANY_META = @import("trace_ir.zig").GUARD_TABLE_ANY_META;
const GUARD_TABLE_NO_GRID = @import("trace_ir.zig").GUARD_TABLE_NO_GRID;
const GUARD_TABLE_ALLOW_GRID = @import("trace_ir.zig").GUARD_TABLE_ALLOW_GRID;
const guardExitPc = @import("trace_ir.zig").guardExitPc;
const guardSourcePc = @import("trace_ir.zig").guardSourcePc;
const isSideExitGuardOp = @import("trace_ir.zig").isSideExitGuardOp;
const GuardRole = @import("trace_types.zig").GuardRole;
const OperandDesig = @import("trace_types.zig").OperandDesig;
const Polarity = @import("trace_types.zig").Polarity;
const trace_code = @import("trace_code.zig");
const InputKind = trace_code.InputKind;
const UPVALUE_CELL_ANCHOR = trace_code.UPVALUE_CELL_ANCHOR;
const MAX_INLINE_DEPTH = @import("trace_types.zig").MAX_INLINE_DEPTH;
const CallEdge = @import("trace_types.zig").CallEdge;
const SlotStore = @import("trace_ir.zig").SlotStore;
const trace_snapshot = @import("trace_snapshot.zig");
const trace_exit_attach = @import("trace_exit_attach.zig");
const bc_liveness = @import("bc_liveness.zig");
pub const AbortReason = enum {
    /// An opcode the recorder does not yet model (tables, globals, concat, …).
    nyi_opcode,
    /// A `call`/`ret`/`halt` — cross-frame tracing is deferred.
    cross_frame,
    /// A host (`native`) call — always a trace barrier (`02-determinism.md`).
    host_barrier,
    /// The trace exceeded `maxrecord` instructions.
    too_long,
    /// An operand had a type the recorder cannot guard/model here.
    bad_type,
    /// Store-forwarding ambiguity: a pending-store load-forwarding pass
    /// (`forwardPendingArrayLoad` / `forwardPendingHashLoad`) could not
    /// prove non-aliasing between a pending store and a load — either the
    /// pending store's op is unclassified, the table SSA refs are distinct
    /// (same key, different table — `may`-alias), or the key alias class
    /// was `.may`. Fail-closed: tier-0 owns the iteration.
    store_fwd_ambiguity,
    /// Deopt-replay unsoundness: a store (array, grid, or hash) follows a
    /// prior heap read in the same trace, making the iteration
    /// non-idempotent under coarse side-exit replay — a side-exit after
    /// the store re-runs the whole iteration against the mutated heap and
    /// double-applies (C1 rule, doc 08 §store-sinking). For arrays the
    /// sinking machinery handles this; for appends and grids the recorder
    /// aborts instead.
    store_after_load,
    /// The access would call a metamethod the recorder does not model yet:
    /// a handler that is not a Lua function (a native, a callable table), a
    /// non-table `__index`/`__newindex` value that is not a function, a
    /// store into a grid hop target, or a metamethod name the heap has not
    /// interned. Raw paths, table chains (doc 77 Phases 1 and 3) and Lua
    /// function handlers (Phase 4) record.
    has_metatable,
    /// A store's table is frozen (`table.freeze`, doc 76 §5): tier-0 raises.
    readonly_table,
    /// Allocation failed while building the trace.
    alloc,
    /// Cross-frame inlining exceeded `MAX_INLINE_DEPTH`. (Deep/unbounded
    /// recursion is Phase 3.) Exactly the call-nesting meaning the name says —
    /// the reservation-overflow and input-budget conditions that used to share
    /// this tag have their own reasons below (`frame_bounds`, `input_cap`), so
    /// an abort table names WHICH limit fired (the LATEST-94 misdiagnosis came
    /// from having to guess).
    too_deep,
    /// An inlined callee window (`recCall`) or a dynamic return write
    /// (`recReturn`, multret shapes) would overflow the recorder's grown
    /// `reg_map` reservation. Abort rather than panic on an OOB slab access;
    /// tier-0 owns the loop.
    frame_bounds,
    /// The synthetic entry-input machinery refused: the trace already carries
    /// `MAX_TRACE_INPUTS` upvalue/global/hash-cell snapshots (a pure-policy
    /// backstop — see the constant's comment), or the synthetic slot index
    /// would wrap its `u16`. The trace's actual usage is visible as
    /// `inputs=N/cap` in `--dump-traces`/`--dump-native`.
    input_cap,
    /// Doc 38 / LuaJIT `LJ_TRERR_LLEAVE` ("leaving loop in root trace"): a ROOT
    /// recording anchored at a `while`/`repeat` header observed its own loop's
    /// exit direction on the condition branch. A root must loop back to form a
    /// root trace — recording onward would wander into the enclosing loop and
    /// commit a rotated outer trace at the inner anchor (frequently
    /// type-unstable across the enclosing back-edge, e.g. `local k = 64` int
    /// vs the loop body's float — the analyze RV-3 bail), clogging the anchor
    /// the nested-loop continuation machinery needs for the loop-BODY root.
    /// Repeated `loop_leave` strikes at an anchor mark a low-trip-count loop;
    /// `recWhileLink` then lets an outer root unroll it (LuaJIT's
    /// `innerloopleft` fallback).
    loop_leave,
    /// Doc 39: a type-stabilizing peel (int-entry/float-body carried slots)
    /// recorded its second pass and the carried kinds STILL mismatched — a
    /// genuine per-iteration flip-flop, or a forbidden effect surfaced on the
    /// body pass (a path iteration 1 didn't take). Ordinary strike semantics:
    /// such a shape was uncompilable before the peel existed and stays so.
    type_instability,
    /// Doc 43 §3.1 (P0a): an inlined callee (or anchor-frame) `get_upval` read
    /// an upvalue whose cell is **open over a register the trace can write** —
    /// the cell's `loc.open` slab index falls at or above the anchor frame's
    /// absolute base, i.e. inside the anchor window or an inlined-callee window,
    /// every one of which the trace's φ writeback / body writes mutate. The
    /// per-entry input snapshot (`InputKind.upvalue` / `.callee_upvalue`) is a
    /// COPY, so an on-trace write to that slot leaves the snapshot stale for the
    /// rest of the episode and tier-1a reads the entry value forever (confirmed
    /// miscompile, repro `a01_callee_upval_open.lua`). Fail closed: a closed
    /// cell (or one open over a frame *below* the anchor base — an outer scope
    /// the trace never writes, the common `local cfg` idiom) is unaffected and
    /// keeps recording.
    aliased_input,
    /// An error unwound through the dispatch loop while this recording was
    /// active (doc 26 D1a). The raise itself is not part of the recorded IR, so
    /// letting the recording survive the unwind would stitch post-catch
    /// instructions (an enclosing `pcall`'s continuation) onto the partial
    /// iteration — a Franken-path that could commit if control re-reached the
    /// anchor. Reachable today via `schar1` (records under `guard_int`, then
    /// tier-0's `string.char` raises on an out-of-range value under an
    /// enclosing pcall); `Vm.execWith`'s errdefer kills the recording at the
    /// innermost unwind instead.
    raised,
    /// Doc 43 P5: a `set_upval` targeted a closed cell whose value this same
    /// recording already baked into the per-entry SNAPSHOT (a
    /// `.upvalue`/`.callee_upvalue` seed) — recording is linear, so the read
    /// is already frozen and would go stale the moment the store lands. The
    /// abort MEMOIZES the anchor (`TraceState.upvalue_mutable_memo`): the
    /// gated retry arms with `route_upvalue_reads`, routing scalar closed-cell
    /// reads through per-iteration `uload`s from the start, and the store then
    /// records (the LuaJIT-flavoured penalty/retry answer to doc 43 §8's read-
    /// routing question — read-only loops keep their free snapshot hoist).
    upvalue_mutable,
    /// Doc 81 §7, the global twin of `.upvalue_mutable`: a `set_global` named
    /// a global this recording already baked into a per-entry snapshot (a
    /// `.global`/`.callee_global` seed). The abort memoizes the anchor
    /// (`TraceState.global_mutable_memo`); the retry arms with
    /// `route_global_reads`, so scalar global reads load from the globals
    /// table per iteration from the start, and the store then records.
    global_mutable,
    /// A `.loop` close found a per-entry seed (`.callee_upvalue`,
    /// `.upvalue_slot_alias`, or non-anchor `.upvalue_cell`) whose `callee_slot`
    /// is transitively loop-carried (written after the call by a back-edge φ).
    /// Memoizes the carried callee slot(s) for this anchor
    /// (`TraceState.carried_callee_memo`) and retries without penalty so
    /// read-only and slot-alias upvalues of those callees route through
    /// per-iteration `uvload` / `guard_uvslot` (and mutable closed cells refuse
    /// cleanly via `.cross_frame`), while invariant callees at the same anchor
    /// keep their entry seeds.
    carried_callee,
    /// Doc 44 D12b: a `.cont` (continuation-anchor) recording met a loop
    /// back-edge — at the tier-0 back-edge funnel (`onBackEdge`), or at the
    /// recorder's own link sites (`recForPrepLink` running-loop path,
    /// `recWhileLink` backward jmp). v1 keeps cont shapes
    /// straight-line-to-terminal: loops have their own anchor machinery, so
    /// a continuation that runs into one yields the loop to it, fail-closed.
    cont_backedge,
    /// Doc 45 D2: a NON-precise recording met `new_table` (later: any general
    /// store requiring per-bytecode precision). The candidate is discarded
    /// without a gate strike; the hub memoizes the anchor
    /// (`TraceState.precise_anchor_memo`) and re-arms its deterministic
    /// hotness counter to threshold-saturating-minus-one (the `loop_leave`
    /// fast-retry precedent), so the retry arms at the next back-edge /
    /// call / return event in PRECISE mode (`RecordingSession.precise`), with
    /// records from the first instruction. Deterministic re-recording, never
    /// retroactive promotion: no loads or snapshots are inserted into an
    /// already-running candidate.
    needs_precise,
    /// Doc 47 increment A: the recording aborted (for any reason) while it
    /// was peeling one iteration of the inner loop it links into. The
    /// candidate is discarded without a gate strike, as `needs_precise` is;
    /// the hub memoizes the anchor (`TraceState.link_peel_memo`) and the
    /// retry records with `RecordingSession.no_link_peel`, closing the plain
    /// `.link` at the `for_prep`. Deterministic re-recording from a clean
    /// session: a peel is never unwound in place (that once left deferred
    /// stores, the allocation guard and interned refs of the discarded body
    /// behind in the session).
    link_peel,
    /// Doc 45 D2: the recording's precise-deopt snapshot demand exceeded a
    /// deterministic admission budget (`trace_snapshot.Budget`: 256 interned
    /// slot vectors / 2000 records / 65536 slots per candidate, checked
    /// BEFORE allocation). Deliberate admission refusal — a full-map body
    /// that churns one slot per bytecode can exhaust vectors long before
    /// `maxrecord`. Ordinary strike semantics: the shape is honestly
    /// uncompilable under the budget, no partial candidate publishes.
    snapshot_limit,
    /// Doc 44: a one-shot (`.head`/`.cont`) recording reached its terminal
    /// at its own entry pc: the entry instruction is the `ret` itself. The
    /// terminal resumes tier-0 at that pc, which is the patched entry, so
    /// the trace would re-enter itself forever without running a bytecode.
    /// The anchor counters refuse such pcs up front (`onCallEntry`,
    /// `onRetResume`); this is the backstop for every other arming path.
    self_terminal,
    /// Doc 56 G6-Q1(d), LuaJIT `LJ_TRERR_LUNROLL` (`rec_loop_interp`): a
    /// side or continuation recording went round a loop it could not link
    /// to (no root at its header, a peeled root, an entry-contract mismatch)
    /// more than `Options.loopunroll` times. Without the bound it would grow
    /// to `maxrecord` with one particular trip count baked in. Ordinary
    /// strike semantics; the loop warms its own root meanwhile, and a later
    /// recording links to it.
    loop_unroll,
    /// Doc 61 §7.1 (Phase Q): a collection is about to sweep a heap constant
    /// in the recording's pool (`rec.consts`). The pool is not a root, so the
    /// recording is cancelled (`RecordingSession.cancel`) before the sweep
    /// frees it. Ordinary strike semantics.
    const_swept,
    /// Doc 66 P1: an `itern` whose iterator is the `next` builtin, which
    /// tier-0 steps inline. Recording the step is LuaJIT's `rec_itern`, not
    /// built yet; until doc 66 P1 the same loop aborted at the `next` call
    /// (`.host_barrier`), so coverage is unchanged.
    itern_next,
    /// Doc 77 §6.2: an `__index`/`__newindex` table chain longer than
    /// `MAX_INDEX_CHAIN` hops (Q2: 100, as LuaJIT). Tier 0 follows up to
    /// 2000 and then raises.
    index_chain,
};
const ExitProvenance = @import("trace_types.zig").ExitProvenance;
const ProgramPoint = @import("trace_types.zig").ProgramPoint;
const ExitKey = @import("trace_types.zig").ExitKey;
const InputSeed = @import("trace_code.zig").InputSeed;
const GuardProvenance = @import("trace_types.zig").GuardProvenance;

/// Doc 58 §4.6: a `while` loop's header is the instruction right after its
/// `loop` marker, so the anchor is plain-`while`-shaped exactly when
/// `code[anchor − 1]` is a marker of kind `while`. Keeps the peel's scope as
/// it was: only `while` loops peel — `repeat` markers and `for` back-edges
/// answer false.
pub fn isPlainWhileAnchor(proto: *const Proto, pc: u32) bool {
    return bytecode.isWhileHeader(proto, pc);
}

/// Result type of a recorded arithmetic op given its observed operands. Mirrors
/// `arith.zig`: `/` and `^` are always float; otherwise int iff both operands are
/// int (matching tier-0's int/float promotion).
pub fn arithResultType(op: IrOp, vb: Value, vc: Value) ObsType {
    if (trace_ir.opSpec(op).result == .float) return .float;
    return if (vb.isInt() and vc.isInt()) .int else .float;
}

pub fn obsTypeOf(v: Value) ObsType {
    return switch (v.tag) {
        .nil => .nil,
        .boolean => .boolean,
        .int => .int,
        .float => .float,
        .heap_ref => .heap,
        // A raw `row_view` must never enter a trace value or register: every
        // array/table read path rejects `.grid` before calling `Table.getInt`
        // or `Table.get` (grids are read on-trace only by fused `gload`).
        .row_view => unreachable,
    };
}

/// Doc 47 increment A: check whether all entry guards match the current regs.
/// This mirrors `TraceCode.matchesFingerprint` but operates on the borrowed
/// `entry_guards` slice without needing a full `TraceCode`.
/// `regs` is a `RegWindow` or a `ForEntryView`.
pub fn entryGuardsMatch(guards: []const trace_code.EntryGuard, regs: anytype) bool {
    for (guards) |g| {
        if (g.slot >= regs.len()) return false;
        if (!g.ty.accepts(regs.get(g.slot))) return false;
    }
    return true;
}

/// The registers a loop body's root sees at entry, read at a numeric-`for`
/// hand-off tier-0 has not executed yet (`for_loop`, or `for_prep` plus its
/// first `for_loop`): `regs`, except that the index `R[a]` and the visible
/// variable `R[a+3]` both hold `next`, the value that `for_loop` publishes.
/// `R[a+3]` is write-only there, so its current contents are dead and not
/// program state: doc 61's collector scrubs such a slot to nil, and any
/// other tier may leave it stale.
pub const ForEntryView = struct {
    regs: RegWindow,
    a: usize,
    next: Value,

    pub fn get(self: ForEntryView, slot: usize) Value {
        return if (slot == self.a or slot == self.a + 3) self.next else self.regs.get(slot);
    }

    pub fn len(self: ForEntryView) usize {
        return self.regs.len();
    }
};

/// Doc 47 increment A: check whether every mismatching entry guard is a `.float`
/// guard on a slot currently holding int. Only such mismatches can be resolved
/// by peeling one inner iteration (arithmetic promotes int→float). Any other
/// kind of mismatch (float→int, table mismatch, etc.) is not fixable by peeling.
pub fn entryGuardsMismatchPromotable(guards: []const trace_code.EntryGuard, regs: anytype) bool {
    var has_mismatch = false;
    for (guards) |g| {
        if (g.slot >= regs.len()) return false;
        const v = regs.get(g.slot);
        if (!g.ty.accepts(v)) {
            // Only int→float is fixable by peeling; a primitive pin (doc 57)
            // or any other mismatch is not.
            if (g.ty != .float or !v.isInt()) return false;
            has_mismatch = true;
        }
    }
    return has_mismatch;
}

/// State of a tier-0 register within the recording: `undef` (never touched →
/// next read emits a `slot_load`), `input` (holds a `slot_load` ref — read but
/// not written, loop-invariant), or `def` (holds a computed ref — a loop-carried
/// write that surfaces in the exit snapshot).
pub const SlotState = enum { undef, input, def };

/// Doc 39 Phase 0: the numeric kind a type proof established for a slot's
/// ENTRY value (the `slot_load`), or `.none` when no int/float proof covered
/// it. Stamped centrally by `noteEntryKind` on every proof route (`guardNum`,
/// `guardInt`/`keyRefNarrowed`, bitop guards, lane-implied `guard_fits`) and
/// preserved across every whole-`RegSlot` write (`defineSlotAbs`), so the
/// peel-eligibility sweep can compare "entered int" against "carries float".
pub const EntryKind = enum { none, int, float };

/// The SSA ref currently held by a tier-0 register, with how it got there.
/// `entry_kind` records the proven numeric kind of the slot's entry value
/// (doc 39) — a property of the recording's entry snapshot, so it survives
/// redefinition (`.def`) of the slot.
pub const RegSlot = struct { ref: Ref = 0, state: SlotState = .undef, entry_kind: EntryKind = .none };

/// Doc 39: one anchor-window slot's snapshot at the peel marker (the first
/// anchor-return of a type-unstable plain-while root).
pub const PeelSlot = struct {
    /// The slot's iteration-1 final ref at the marker.
    ref: Ref = 0,
    /// The slot's state at the marker: `.def` = iteration 1 defined it (a body
    /// read lazily creates an internal φ); `.input`/`.undef` = invariant or
    /// untouched (referenced directly, no φ).
    state: SlotState = .undef,
    /// The body pass wrote this slot, or its internal φ was already created —
    /// either way, later body reads use `reg_map` directly (no new φ). A body
    /// WRITE before any read deliberately leaves `phi_ref` null: the slot has
    /// no cross-iteration dataflow of its own (redefined from other φ'd inputs
    /// every iteration) and falls to the existing write-only slot class.
    rebound: bool = false,
    /// The internal φ (aux == PHI_INTERNAL) carrying this slot's steady state,
    /// created lazily at the first body read. Its `b` is patched at close.
    phi_ref: ?Ref = null,
    /// Doc 89 §6.14: a body-pass exit record named this slot's iteration-1
    /// binding (`ref`), having no φ to name (`peelRecordRef`). Exact only
    /// if the body leaves the slot alone; `finishPeel` checks it.
    record_named: bool = false,
    /// A body READ consumed `phi_ref`. A φ only a record created (no read)
    /// whose carried type flips is dropped with the records rather than
    /// aborting the peel (`finishPeel`).
    phi_read: bool = false,
};

/// Doc 47 increment A: deferred link close state for continuation-scoped peeling.
/// When a `.continuation`/`.side` recording reaches an inner `for_prep` and the
/// inner root's entry guards mismatch the current register types, the recording
/// continues through the inner body to promote accumulator types before closing
/// `.link`. `for_prep` has already recorded the entry test (the peel is only
/// set up when the loop runs), so the peel starts `.peeling`: one body
/// iteration is being recorded, and the next `for_loop` continue-direction
/// visit closes `.link` if compatible, else aborts.
/// Why a pending link peel was dropped (`clearPendingLinkClose`'s argument).
pub const LinkPeelEnd = enum {
    /// Types matched after one body iteration: `.link` closes.
    linked,
    /// The body ran once and the loop ended.
    one_trip,
    /// Types still mismatched after one iteration: the recording aborts.
    type_mismatch,
    /// The body aborted: the recording is cancelled (`AbortReason.link_peel`)
    /// and re-recorded without the peel.
    aborted,
    /// `cancel` (a collection swept one of the recording's constants).
    cancelled,
    /// `reset` armed a new recording over a stale peel.
    reset,
    /// The session was torn down.
    deinit,
};

pub const PendingLinkClose = struct {
    inner_anchor_pc: u32,
    for_loop_pc: u32,
    /// Copy of the inner root's numeric entry guards, owned by the session
    /// and freed through `clearPendingLinkClose`. It is not borrowed from
    /// the inner root's `Trace.code.entry_guards`: a collection between the
    /// peel's instructions can retire that trace (doc 61 §7.1 item 4).
    contract: []const trace_code.EntryGuard,
    /// The id of the root `contract` was copied from: the `.link` close it
    /// validates records it (`RecordingSession.link_root`).
    root_id: u32,
};

/// Doc 39: in-flight type-stabilizing peel. Entered at the first anchor-return
/// of an eligible unstable recording (`maybeEnterPeel`); cleared by `reset`.
pub const PeelState = struct {
    /// `instrs.len` immediately after the `preheader` marker was emitted. A
    /// close-path call arriving with the stream still at this length is the
    /// SAME logical anchor-return that entered the peel (`onBackEdge` and
    /// `maybeCloseAtAnchor` both fire on one arrival — the shared-generation
    /// rule, codex round-2 finding 1) and must not close; the next arrival
    /// (stream grown by the body pass) is the real second return.
    mark_len: usize,
    /// Per-slot marker snapshot, length `anchor_num_registers` (gpa-owned;
    /// freed by `Recorder.reset`/`deinit`).
    slots: []PeelSlot,
    /// Doc 89 §6.14: every body-pass exit record is exact on every trip
    /// (cleared by `finishPeel` when one names an iteration-1 binding the
    /// body later replaces). False keeps the trace's exits on entry replay:
    /// `finalize` then commits it with no exit records.
    records_ok: bool = true,
};

/// Key for interning constants in the recorder's const pool. Built from the tag
/// plus the meaningful payload bits. Moved to `trace_ir.zig` (doc 51 Fix B —
/// the optimizer keys its konst canonicalization on the same identity, and
/// tropt must not depend on this module); re-exported so recorder-side call
/// sites and tests keep their spelling.
pub const KonstKey = trace_ir.KonstKey;
pub const konstKey = trace_ir.konstKey;

/// A heap object's identity for the recorder's dedup maps and observed-truth
/// fields, taken when the entry is recorded and never by dereferencing a
/// header later. The address alone is not enough: a collection between
/// recorded instructions can free an object and hand its address to a new one
/// (doc 61 §7.1 item 4). The new object gets a fresh `GcHeader.id`, so the pair
/// differs. The id alone is not enough either: raw test-created objects all
/// carry id 0, and they differ only by address.
pub const ObjIdentity = struct { id: u32, addr: usize };

pub fn objIdentity(h: *const object.GcHeader) ObjIdentity {
    return .{ .id = h.id, .addr = @intFromPtr(h) };
}

/// A constant-string-key store through table ref `tab` that no guard yet
/// separates from the globals table (`RecordingSession.alias_stores`).
pub const AliasStore = struct { key: ObjIdentity, tab: Ref };

/// `konst_map`'s key: the pool identity plus, for a heap constant, its
/// `GcHeader.id` (same reasoning as `ObjIdentity`). The optimizer keeps the
/// plain `konstKey`: tropt runs with no collection inside it.
pub const RecKonstKey = struct { key: KonstKey, id: u32 };

pub fn recKonstKey(v: Value) RecKonstKey {
    return .{ .key = konstKey(v), .id = if (v.isHeap()) v.asHeap().id else 0 };
}

/// The in-progress recording buffer. `TraceState` owns it and drives every
/// mutation through its own methods (`emit`/`refOf`/`recordInstr`/…); this struct
/// is just storage + cleanup. While `active` is false the interpreter never calls
/// into it.
/// A deferred read-modify-write store (`op` = `.astore` for an in-bounds array
/// slot, `.hstore` for a present hash cell), sunk below every guard at trace
/// close. `aref`/`value` are IR refs already emitted inline (the address node —
/// `aref`/`href` — and the value to store); `lane_ord` is the packed-array
/// `Lane` ordinal (the `astore`'s `aux`; 0 and unused for `.hstore`). See
/// `Recorder.pending_stores`.
pub const PendingStore = struct {
    aref: Ref,
    value: Ref,
    lane_ord: i32,
    op: IrOp = .astore,
    /// Record-time identity of the stored-to table (doc 51 Fix A): the
    /// observed truth that decides which DIRECTION the alias-disambiguation
    /// guard specializes to. An `ObjIdentity`, captured at store time: the
    /// address alone could be reused by a new table after a collection
    /// between the store and a later load. The id alone would make raw test
    /// tables (all id 0) compare equal. The identity never enters the trace
    /// IR; it only picks between two guard emissions, and that choice is
    /// deterministic because object identity is replay-stable. Null for
    /// `ustore`, which never reaches the identity arms. A `sgm_setpos`
    /// carries its state table's (the cursor is that table's cell 3).
    tab_obj: ?ObjIdentity = null,
    /// Record-time integer index of an `astore` (doc 51 Fix A) — the
    /// observed truth for the loop-varying (`.may`) key arm. Unused for
    /// other store ops.
    key_idx: i64 = 0,
    /// Doc 56 §4.2: the BOUNDARY ORDINAL of the bytecode that deferred this
    /// store (`RecordingSession.cur_ord`), stamped onto the sunk IR store at
    /// `finalize`. Deliberately no default: every deferral site must say
    /// which bytecode the store belongs to, or a resume-coherent exit would
    /// apply it at the wrong program point.
    ord: u16,

    fn storedTo(self: PendingStore, tab: *const object.GcHeader) bool {
        const id = self.tab_obj orelse return false;
        return std.meta.eql(id, objIdentity(tab));
    }
};

pub const AliasClass = enum { must, no, may };
pub const AffineIntKey = struct { base: Ref, offset: i64 };

/// Per-inlined-frame register reservation in the recorder's grown `reg_map`. The
/// map is sized `anchor.num_registers + MAX_INLINE_DEPTH × MAX_CALLEE_REGS`; a
/// callee whose `num_registers` exceeds this reservation (or that would overflow
/// the map at depth) aborts cleanly rather than reading the slab out of bounds.
/// 256 covers every realistic leaf body the compiler emits.
pub const MAX_CALLEE_REGS = 256;

/// Maximum number of synthetic entry inputs (upvalue/global/hash-cell
/// snapshots) a single trace may carry. Each is one slab slot the dispatch loop
/// re-seeds + widens the executor window by; a trace wanting more aborts
/// cleanly (`.input_cap`), and the widened window is still capacity-checked
/// dynamically at every entry (`seedTraceInputs` declines on overflow), so this
/// constant is pure policy — a backstop against a pathological loop growing the
/// entry snapshot without bound — not a layout invariant.
///
/// Measured 2026-08-28 (input-cap sweep, CURRENT_TASK LATEST-94): the machinery
/// is free at every width tried. Synthetic N-upvalue-callee loops at N =
/// 2..64, steady-state AND entry-heavy shapes, show a flat jit cost curve
/// (~45× over tier-0 throughout), and the direct control — the same N callees
/// as anchor-frame locals (zero inputs) vs upvalues (N inputs) — is identical
/// within noise at N = 8/16/32/64. The old value (8) was set on the guess "a
/// handful of callees covers every realistic loop"; str_manip's main path
/// already needs 7, and one more cached builtin in any user loop would have
/// silently killed its trace. 64 keeps the backstop role (maxrecord bounds the
/// IR anyway — each input costs ≥2 ops) without realistically binding.
///
/// `pub` for the diagnostic dumps only (`writeTrace`, `dumpNative` in main.zig
/// render `inputs=N/{this}`); nothing outside this file may make policy off it.
pub const MAX_TRACE_INPUTS = 64;

/// One saved caller context for an inlined `.call`, popped at the matching
/// `.ret`. `base_off` is the caller frame's absolute slot offset (relative to the
/// anchor frame's base); `ret_dest`/`ret_count` mirror the call's `instr.a`/
/// `instr.c` (where results land in the caller, and how many it wants).
pub const InlineFrame = struct {
    base_off: u32,
    ret_dest: u16,
    ret_count: u16,
    /// The inline call *edge* that opened this frame (doc 17, A-i.2 / H-1a): the
    /// caller proto's globally-unique id and the `.call` opcode's PC. Together with
    /// the sibling frames on `Recorder.frames[0..inline_depth]` these form a guard's
    /// ordered inline-path prefix (`currentPath`), so the two guards from `f(a);
    /// f(b)` inlined at distinct call sites get distinct `GuardProvenance`. Set in
    /// `recCall`'s push; read by `currentPath`. Behaviour-neutral (recorder-only).
    caller_proto_id: u32,
    call_pc: u32,
    /// A `__tostring` handler's frame (doc 82 `recTostrHandler`): its return
    /// is converted as `tostringAnswer` does, before it lands in `ret_dest`.
    tostr_answer: bool = false,
    /// The ref of the closure running in this frame, which the callee's
    /// upvalue reads go through (doc 77 §6.1: explicit, not derived from
    /// `ret_dest`, which names the destination register). A `.call` sets it
    /// to the callee its `guard_func` pins, and a metamethod frame (a
    /// `__tostring` handler's included) to the handler its metatable load
    /// and `guard_func` pin. Null when the trace holds no such ref: its
    /// upvalue reads abort `.cross_frame`.
    callee: ?Ref = null,
    /// What the instruction that called this frame's metamethod handler
    /// does with its first result (doc 77 §6.3; `finishOp` in tier 0).
    /// `.result` is the `ret_dest`/`ret_count` landing every other frame
    /// uses. One byte, so the frame keeps its size (the recorder's frames
    /// sit inside `Vm`, whose offsets `src/asm/offsets_x64.inc` pins).
    /// With `ret_dest`, `ret_count` and `tostr_answer`, `returnWiring`'s.
    finish: MetaFinish = .result,
};

/// Doc 77 §6.3: how a metamethod handler's return finishes the instruction
/// that called it (`InlineFrame.call_pc`), as `finishOp` does. `.result`
/// stores the results like a call's (`ret_dest`/`ret_count`). `.truthy`
/// stores the first result's truthiness in the calling frame's `ret_dest`
/// (`ret_count` is 0), negated for `~=` (`.truthy_not`). `.branch` takes a
/// compare-and-branch's branch on it (`cmpBranchTail`).
/// `.index2_mid` is the first lookup of a fused `get_index2` (tier 0's
/// phase 0): the result is the table the second lookup reads.
/// `.index2_set_mid` is the first lookup of a fused `set_index2` (tier 0's
/// phase 0): the result is the table the store writes, by the second key.
/// `.close` is one `__close` of a `close` or `ret_close` (doc 77 §8,
/// `closeStep`): the result is dropped, and the variables below
/// `ret_dest` are closed next, then a `ret_close` returns. `.protect_ok`
/// is a `pcall`'s or `xpcall`'s callee: its results land like a call's, and
/// `true` one register below them.
pub const MetaFinish = enum(u8) { result, truthy, truthy_not, branch, index2_mid, index2_set_mid, close, protect_ok };

pub const FrameRecord = trace_snapshot.FrameRecord;
pub const FrameProtect = @FieldType(FrameRecord, "protect");
pub const FrameCont = @FieldType(FrameRecord, "cont");

/// Doc 89 §6.18 D1: what tier 0's push stores for one inlined frame. The
/// recorder fills one at every push (`RecordingSession.frame_images`), from
/// the push site itself, never from `InlineFrame` (whose `ret_dest`,
/// `ret_count` and `finish` say what the recording does at the return).
/// The image is the record itself (`proto` is the frame's own proto, set by
/// every push).
pub const FrameImage = FrameRecord;

/// Doc 89 §6.18 D1: which tier 0 push an inlined frame stands for, with
/// the payload that push stores.
pub const FramePush = union(enum) {
    /// `enterCallee`: a `.call` (`protect = .none`, shift 0), a `__call`
    /// handler after its span shift (also shift 0), or a protected call
    /// (`.pcall` shift 1, `.xpcall` shift 2). `a` and `c` are the calling
    /// instruction's operands as tier 0's `callA`/`instr.c` read them.
    call: struct { a: u16, c: u16, protect: FrameProtect = .none },
    /// `pushMetaFrame`: a `.finish_op` frame, its caller in flight at the
    /// pending instruction.
    finish_op: MetaCont,
};

/// Doc 89 §6.18 D1: `pushMetaFrame`'s `phase`, `cursor` and `span`. Every
/// site but a `close` passes zero cursor and span (`metaCall`); a `close`
/// passes the variable's register and the return span (`closeStep`). The
/// phase is 1 only for a fused `get_index2`/`set_index2`'s second call, and
/// comes from the site, never from `MetaFinish` (both second calls finish
/// `.result`).
pub const MetaCont = struct { phase: u1 = 0, cursor: u16 = 0, span: u16 = 0 };

/// Doc 89 §6.18 D1: tier 0's image of the frame push `push` makes for the
/// instruction at `pending_pc`, running closure `closure` (a trace ref) of
/// proto `cp` in a window `base_off` slots above the anchor base.
/// The formulas are `enterCallee`'s and `pushMetaFrame`'s:
/// - a call freezes its caller one past the call (`st.frame.pc = pc`),
///   lands at `call_a + min(shift, 1)` and wants `c` (or `c - 1`, saturated,
///   past a protected call's `true`, unless `c` is `all_results`);
/// - a `.finish_op` frame leaves its caller in flight AT the pending pc
///   (`finishOp` reads the instruction there), and its return wiring holds
///   the continuation's cursor and span.
pub fn frameImage(push: FramePush, pending_pc: u32, cp: *const Proto, closure: Ref, base_off: u32) FrameImage {
    return switch (push) {
        .call => |c| blk: {
            const shifted = c.protect != .none;
            break :blk .{
                .proto = cp,
                .proto_id = cp.id,
                .base_off = base_off,
                .caller_pc = pending_pc + 1,
                .closure = closure,
                .ret_dest = c.a + @intFromBool(shifted),
                .ret_count = if (!shifted or c.c == bytecode.all_results) c.c else c.c -| 1,
                .protect = c.protect,
            };
        },
        .finish_op => |m| .{
            .proto = cp,
            .proto_id = cp.id,
            .base_off = base_off,
            .caller_pc = pending_pc,
            .closure = closure,
            .ret_dest = m.cursor,
            .ret_count = m.span,
            .cont = .finish_op,
            .phase = m.phase,
        },
    };
}

/// The instruction frame `image` is waited for by, in its caller's code.
/// Tier 0 leaves a call's caller one past the call, and a `.finish_op`
/// frame's at the pending instruction itself (`frameImage`).
pub fn pendingPc(image: FrameImage) u32 {
    return if (image.cont == .none) image.caller_pc - 1 else image.caller_pc;
}

/// What the recording does at the `ret` of a frame (`InlineFrame`'s fields
/// of these names).
pub const ReturnWiring = struct {
    ret_dest: u16,
    ret_count: u16,
    finish: MetaFinish = .result,
    tostr_answer: bool = false,
};

/// Doc 89 §6.19 F4b: how the frame with push image `image`, called from a
/// frame of `caller`, returns. The one source for it: a frame the recording
/// pushes and a frame it starts in (`openEntryFrames`) both come here, and
/// like tier 0 (`doReturn`, `finishOp`) it has only the image and the pending
/// instruction to go on. Pure, O(1).
pub fn returnWiring(caller: *const Proto, image: FrameImage) ReturnWiring {
    if (image.cont == .none) return .{
        .ret_dest = image.ret_dest,
        .ret_count = image.ret_count,
        .finish = if (image.protect == .none) .result else .protect_ok,
    };
    const ins = caller.code[pendingPc(image)];
    const value_result: ReturnWiring = .{ .ret_dest = ins.a, .ret_count = 1 };
    const dropped: ReturnWiring = .{ .ret_dest = 0, .ret_count = 0 };
    return switch (ins.op) {
        .neg, .bnot, .len, .concat, .get_index, .get_field => value_result,
        .tostr => .{ .ret_dest = ins.a, .ret_count = 1, .tostr_answer = true },
        .eq, .lt, .le, .gt, .ge => .{ .ret_dest = ins.a, .ret_count = 0, .finish = .truthy },
        .ne => .{ .ret_dest = ins.a, .ret_count = 0, .finish = .truthy_not },
        .set_index, .set_field => dropped,
        .get_index2 => if (image.phase == 1) value_result else .{ .ret_dest = ins.a, .ret_count = 0, .finish = .index2_mid },
        .set_index2 => if (image.phase == 1) dropped else .{ .ret_dest = ins.a, .ret_count = 0, .finish = .index2_set_mid },
        // The image's cursor: the variable this handler closes.
        .close, .ret_close => .{ .ret_dest = image.ret_dest, .ret_count = 0, .finish = .close },
        else => if (bytecode.arithFormOf(ins.op) != null)
            value_result
        else if (bytecode.cmpBranchOf(ins.op) != null)
            .{ .ret_dest = 0, .ret_count = 0, .finish = .branch }
        else
            unreachable, // `Vm.finishesOp`
    };
}

/// The recorder's frame for push image `image`, called from a frame of
/// `caller` whose window starts at `caller_off`.
fn inlineFrameOf(caller: *const Proto, caller_off: u32, image: FrameImage) InlineFrame {
    const w = returnWiring(caller, image);
    return .{
        .base_off = caller_off,
        .ret_dest = w.ret_dest,
        .ret_count = w.ret_count,
        .caller_proto_id = caller.id,
        .call_pc = pendingPc(image),
        .tostr_answer = w.tostr_answer,
        .callee = image.closure,
        .finish = w.finish,
    };
}

/// Doc 89 §6.18 D2: the slot a `__call` span shift moves past the caller's
/// window, frame-relative, or null when the shifted span stays inside it.
/// Tier 0 moves `[obj, args...]` from `a` up one slot, so the span's last
/// value lands at `a + 1 + nargs`; it is no caller register when that is the
/// window end `nreg` (a fixed span ends at or below the window's end, so it
/// is never further). It sits below the handler's window (laid above the
/// span) and below `stack_top` once the frames are pushed, so an exit record
/// must hold it.
pub fn callMetaGapSlot(a: u32, nargs: u32, nreg: u32) ?u32 {
    const last = a + 1 + nargs;
    std.debug.assert(last <= nreg);
    return if (last == nreg) last else null;
}

/// Build a guard's ordered inline-path prefix (doc 17, A-i.2) from the recorder's
/// live inline-frame stack: `path[i]` is the call edge that opened frame `i`.
/// `depth` (= `Recorder.inline_depth`, ≤ `MAX_INLINE_DEPTH`) is the meaningful
/// length; entries `[depth, MAX_INLINE_DEPTH)` are left undefined (a
/// `GuardProvenance` carries its own `inline_depth`, so consumers only read the
/// prefix). Pure — the identity substrate `stampProv` (A-i.3) reads.
pub fn pathFromFrames(frames: []const InlineFrame, depth: u8) [MAX_INLINE_DEPTH]CallEdge {
    var path: [MAX_INLINE_DEPTH]CallEdge = undefined;
    for (0..depth) |i| path[i] = .{
        .caller_proto_id = frames[i].caller_proto_id,
        .call_pc = frames[i].call_pc,
    };
    return path;
}

/// Disposition of an in-flight recording, deciding whether it may close with a
/// `.link` terminator (doc 16). Only the *anchor* — where the recording started
/// and what already lives there — differs between the three; the link-permission
/// rule is "a `root` never links; a `side` or `continuation` may".
///
/// - `.root`      — the ordinary case. Armed by `arm` (hot-count or
///                  `wants_side_trace`) at an anchor that has no trace yet (or is
///                  a fresh root). A root that reaches an inner `for_prep` aborts
///                  LINNER (LuaJIT's model) so it never anchors a link trace on a
///                  real back-edge target.
/// - `.side`      — an outer-header prime side-trace (doc 16, Phase 2), armed by
///                  `maybeStartReplaySide` at the failed trace's own coherent
///                  anchor to record the *current* (e.g. prime) iteration's path.
///                  May close with a `.link` into an existing inner root.
/// - `.continuation` — a nested-loop continuation (doc 15), armed by
///                  `maybeStartContinuation` at a non-header exit pc after an
///                  inner loop's loop-done exit. May close with a `.link`.
/// - `.head`      — a FUNCTION-HEAD root (doc 44): armed by `maybeStartHead`
///                  at a hot callee's pc 0 (anchor pc = `FUNC_HEAD_PC`
///                  sentinel). Root-like in every root-only policy (LINNER,
///                  peel refusal, no `.link` close); closes ONLY via the
///                  one-shot `.terminal` — at a depth-0 `ret`
///                  (return_interp) or a depth-0 direct self-call
///                  (self_call_interp) — never via `.loop`.
/// - `.cont`      — a CONTINUATION-ANCHOR root (doc 44 D12b): armed by
///                  `maybeStartCont` at a hot post-call resume pc (anchor
///                  pc = `CONT_PC_BIT | resume_pc`). Inherits `.head`'s
///                  one-shot close grammar verbatim (depth-0 `ret` →
///                  return_interp; depth-0 direct self-call of the anchor
///                  proto → self_call_interp) and every root-only policy —
///                  stricter on loops: ANY back-edge met while recording
///                  aborts `.cont_backedge` (straight-line-to-terminal v1;
///                  distinct from the legacy `.continuation` loop-exit kind,
///                  which may `.link`).
pub const TraceKind = enum { root, side, continuation, head, cont, glue };

/// Doc 44 D12b: the ONE-SHOT recording family — head + cont share the
/// terminal close grammar and every root-only policy. A behavior class,
/// never an identity equivalence (per-anchor state stays exact-key).
pub inline fn isOneShotKind(kind: TraceKind) bool {
    return kind == .head or kind == .cont;
}

/// `RecordingSession.entry_state`.
pub const EntryState = enum(u8) {
    /// `bindEntry` has not run yet.
    unbound,
    /// It ran, binding nothing `TraceCode.for_alias` names.
    bound,
    /// It bound the anchor `for`'s visible variable to its index.
    for_alias,
};

pub const RecordingSession = struct {
    /// Doc 63 §5.3: see `pending_host`.
    pub const PendingHost = struct {
        site: u32,
        /// Callee register; results land at `a ..`.
        a: u16,
        nwanted: u16,
        /// `heap.host_epoch` before the call.
        epoch: u64,
        /// C_B1: the coherent snapshot every result check exits through.
        c_b1: trace_ir.SnapIdx,
    };

    pub const Options = struct {
        maxrecord: usize = 4096,
        peel: bool = true,
        /// Doc 57 P3: `Config.instunroll` (extra source iterations a
        /// pin-defeated close may record before aborting).
        instunroll: u8 = 4,
        /// Doc 56 G6-Q1(d): LuaJIT's `loopunroll` (15) — loop iterations a
        /// side or continuation recording may unroll before `.loop_unroll`.
        loopunroll: u8 = 15,
        /// LuaJIT's `minstitch`: the fewest recorded IR instructions a
        /// trace needs before it may END at a host call or a loop back-edge
        /// (`call_interp`, `backedge_interp`). Every stitched half costs a
        /// tier-0 → trace entry; a shorter one is slower than tier-0 would
        /// have been, so the recording aborts as it did before stitching.
        minstitch: u32 = 0,
        /// Test instrument: the recording aborts `.nyi_opcode` at this
        /// opcode, as at one it does not model. Tests that need a loop which
        /// cannot trace set it instead of relying on a construct that does
        /// not record yet, which stops being one when coverage grows.
        refuse_op: ?bytecode.OpCode = null,
        /// Doc 63 §5.3: record host calls in precise loop roots (`guard_native`,
        /// `call_host`, `guard_host_epoch`, `host_result`) instead of
        /// stitching around them. `Config.trace_host_calls`.
        host_calls: bool = false,
        optimize: bool = true,
        /// Doc 45 D2: deterministic snapshot admission budgets for PRECISE
        /// recordings. Defaults are the contract values; tests inject smaller
        /// ones to exercise exact-boundary and one-over refusal.
        snapshot_budget: trace_snapshot.Budget = .{},
        /// Doc 89: `Config.committed_exits`. An ordinary recording then gives
        /// every exit-site op its own exit snapshot (`IrInstr.snap`), and
        /// finalize converts the trace when every exit is eligible.
        committed_exits: bool = true,
    };
    /// `upval_open`: for a `get_upval` whose resolved cell is OPEN, its `loc.open`
    /// absolute slab index; null for `get_global`, a closed cell, or any other
    /// op. Supplied per-instruction by the dispatch loop (doc 43 §3.1, P0a) so
    /// `recInputGet` can reject a snapshot that aliases the trace-writable window.
    /// `globals_header`: the VM globals table's `GcHeader` address (doc 43 §3.2,
    /// P0b), so `hashSetShape`/`arraySetShape` can recognise a recorded store into
    /// `_G` and fail closed when the trace also snapshots a `get_global`. Stable
    /// per VM; supplied per-instruction alongside `heap`.
    /// `upval_cell` (doc 43 P5): for a `get_upval`/`set_upval`, the resolved
    /// `*Upvalue` cell (`st.closure.upvalues[instr.b]` — correct at any inline
    /// depth, since tier-0 is really executing the callee); null for other ops.
    /// The recorder keys alias classes and the snapshot-read set on its address
    /// and inspects `loc` for the open/closed split.
    pub const InstructionContext = struct {
        heap: ?*const gc.Heap = null,
        /// The `.loop` roots at the loop header this instruction leads into
        /// (a `for_prep` or `loop` marker: its own loop; a `for_loop` or
        /// `tfor_loop`: its back-edge target), most hits first, at most
        /// `max_inner_roots` of them. Resolved per instruction by
        /// `TraceState.recordInstr`; each guard slice is borrowed from the
        /// live `Trace.code.entry_guards` (stable while the trace is cached —
        /// no eviction runs during recording). Doc 47 increment A reads them
        /// to decide whether a peel is needed and to verify post-peel
        /// compatibility; every link close reads them through
        /// `linkableInnerRoot`.
        ///
        /// An anchor can hold several sibling roots (an int and a float
        /// specialisation of one loop). A `.link` runs whichever root the
        /// live types fit (`TraceState.findFittingLoopTrace`) and arms its
        /// slot to the root its close validated (`link_root`,
        /// `TraceState.linkArmRoot`). So a link may close into any root
        /// that fits, not only the most-hit one (doc 89 §6.15 item 8: a
        /// float continuation of an int-first loop otherwise unrolled to
        /// `loop_unroll`, and its exit gave up).
        inner_roots: [max_inner_roots]InnerRoot = undefined,
        inner_root_count: u8 = 0,
        /// Set per `.call` instruction: the anchor proto already has a head
        /// trace that closes with a native self-call push (`self_call_interp`)
        /// — i.e. it recurses natively, so a trace ending at a host call can
        /// sit in its frame-link chains (`call_interp` gate in `recCall`).
        anchor_recurses: bool = false,
        /// Set per `for_loop` instruction: the loop it closes already has a
        /// trace at its header (`.loop` root or a stitched one) — a `.cont`
        /// recording may end here (`backedge_interp`).
        loop_traced: bool = false,
        unroll_while: bool = false,
        /// Doc 87 Phase 1: true on a `.ret` when the returning frame has open
        /// upvalues (`open_upvalue_ceiling > frame.base`), which v1 glue declines.
        ret_has_open_upvals: bool = false,
        upval_open: ?usize = null,
        globals_header: ?*const object.GcHeader = null,
        upval_cell: ?*function.Upvalue = null,

        pub fn hasInnerRoot(self: *const InstructionContext) bool {
            return self.inner_root_count != 0;
        }

        pub fn innerRoots(self: *const InstructionContext) []const InnerRoot {
            return self.inner_roots[0..self.inner_root_count];
        }
    };
    /// One loop root an `InstructionContext` names (`inner_roots`).
    pub const InnerRoot = struct {
        /// The root's trace id: a `.link` this root validates records it
        /// (`RecordingSession.link_root`).
        id: u32,
        guards: []const trace_code.EntryGuard,
        /// Doc 56 Phase 3: a link close at a back-edge refuses a PEELED root:
        /// its entry guards are its run-once iteration's types (doc 56 review
        /// finding 5).
        peeled: bool,
    };
    /// How many of an anchor's roots `InstructionContext.inner_roots` keeps.
    /// More is no error: the rest are the least-hit ones, and a link they
    /// alone would fit falls back to unrolling, as with no root.
    pub const max_inner_roots = 8;

    /// Per-anchor set of register slots whose inlined callee closures are
    /// loop-carried (written after the call by a back-edge φ). Slots 0..63 are
    /// tracked individually so invariant callees at the same anchor keep fast
    /// entry seeds; any slot >= 64 sets `overflow` and routes all depth->0
    /// `slot_load` callees at that anchor.
    pub const CarriedCalleeSet = struct {
        low: u64 = 0,
        overflow: bool = false,

        pub fn isEmpty(self: CarriedCalleeSet) bool {
            return self.low == 0 and !self.overflow;
        }

        pub fn contains(self: CarriedCalleeSet, slot: u16) bool {
            if (self.overflow) return true;
            if (slot >= 64) return false;
            return (self.low & (@as(u64, 1) << @intCast(slot))) != 0;
        }

        pub fn add(self: *CarriedCalleeSet, slot: u16) void {
            if (slot < 64) {
                self.low |= @as(u64, 1) << @intCast(slot);
            } else {
                self.overflow = true;
            }
        }

        pub fn merge(self: *CarriedCalleeSet, other: CarriedCalleeSet) void {
            self.low |= other.low;
            self.overflow = self.overflow or other.overflow;
        }

        pub fn hasNewBitsOver(self: CarriedCalleeSet, prev: CarriedCalleeSet) bool {
            return (self.low & ~prev.low) != 0 or (self.overflow and !prev.overflow);
        }
    };

    pub const AbortNotice = struct {
        reason: AbortReason,
        anchor: AnchorKey,
        kind: TraceKind,
        unrolled_while: bool,
        pc: u32,
        op: OpCode,
        ir_len: u32,
        force_ordinary: bool,
        glue_waiting_target: ?AnchorKey = null,
        /// Set when the recording was requested by a wanted exit
        /// (`trace_link.maybeArmExitSide`): the exit a continuation names
        /// as its source.
        exit_src: ?ExitKey = null,
        /// Carried callee slot(s) discovered at loop close when `reason == .carried_callee`.
        carried_callees: CarriedCalleeSet = .{},
    };

    /// The notice for aborting the recording in flight with `reason`. Reads
    /// `side_src`, so it is taken before the abort clears it.
    fn abortNotice(self: *const RecordingSession, reason: AbortReason) AbortNotice {
        return .{
            .reason = reason,
            .anchor = self.anchor,
            .kind = self.kind,
            .unrolled_while = self.unrolled_while,
            .pc = self.cur_pc,
            .op = self.cur_op,
            .ir_len = @intCast(self.instrs.items.len),
            .force_ordinary = self.force_ordinary,
            .glue_waiting_target = self.glue_untraced_for,
            .exit_src = if (self.kind == .continuation) self.side_src else null,
            .carried_callees = if (reason == .carried_callee) self.pending_carried_callees else .{},
        };
    }
    pub const PeelNotice = union(enum) { enter: struct { anchor_pc: u32, marker: usize }, close: struct { anchor_pc: u32, begin: usize, end: usize } };
    pub fn takePeelNotice(self: *RecordingSession) ?PeelNotice {
        const notice = self.peel_notice;
        self.peel_notice = null;
        return notice;
    }
    gpa: std.mem.Allocator = undefined,
    options: Options = .{},
    context: InstructionContext = .{},
    close_requested: bool = false,
    abort_notice: ?AbortNotice = null,
    peel_notice: ?PeelNotice = null,
    active: bool = false,
    anchor: AnchorKey = .{ .proto = undefined, .pc = 0, .proto_id = 0 },
    abort_reason: ?AbortReason = null,
    /// Doc 39: in-flight type-stabilizing peel, or null (the common case — no
    /// peel entered). Set by `maybeEnterPeel` at the first anchor-return of an
    /// int-entry/float-body plain-while root; consulted by the close paths
    /// (same-arrival suppression + second-return close), `refOf` (lazy internal
    /// φ) and `defineSlotAbs` (rebound tracking); consumed by `finishPeel` +
    /// `commit`. Cleared (slice freed) by `reset`/`deinit`.
    peel: ?PeelState = null,
    /// Doc 57 P3 (LuaJIT `instunroll`): extra source iterations this
    /// recording has added to its loop body because a close found a
    /// value-pinned carried slot holding another value. Bounded by
    /// `options.instunroll`; becomes `TraceCode.instunrolled`.
    unroll_used: u8 = 0,
    /// Doc 57 P3: `instrs.len` at the latest unroll decision. A second close
    /// call at the same arrival (`onBackEdge` then `maybeCloseAtAnchor`, the
    /// doc 39 shared-arrival rule) sees the stream unchanged and is ignored.
    unroll_mark_len: usize = 0,
    /// Doc 56 G6-Q1(d) (LuaJIT `loopunroll`): loop iterations this side or
    /// continuation recording has unrolled — `noteLoopIteration`.
    loop_iterations: u8 = 0,
    /// Doc 38 unroll-first policy: this ROOT recording followed at least one
    /// inner-while back-edge inline (unrolled it) instead of aborting LINNER.
    /// Read at abort (an unrolling root that dies bumps the outer anchor's
    /// `unroll_fail` evidence) and carried onto the committed `Trace` so
    /// runtime thrash of an unrolled root counts as the same evidence.
    unrolled_while: bool = false,
    instrs: std.ArrayListUnmanaged(IrInstr) = .empty,
    consts: std.ArrayListUnmanaged(Value) = .empty,
    entry_slots: std.ArrayListUnmanaged(u16) = .empty,
    /// Exit provenance (doc 17, A-i / 9-B), grown in **lockstep with every `emit`**:
    /// `emit` appends one `null` per IR append, and guard / fused-producer sites
    /// overwrite their slot via `stampProv` (A-i.3). So `exit_prov.items[ref]` is the
    /// provenance (if any) of the instruction at emission index `ref`, for every
    /// `emit`-appended instr. The φ writeback block and the `.link`/`.loop` terminal
    /// are appended to `instrs` *directly at commit* (after recording), NOT via
    /// `emit`, so they have no lockstep slot — the array covers exactly the
    /// `emit`-appended prefix, which is where all guards and fused producers live.
    /// The `.link` terminal's provenance rides `pending_link_provenance` instead
    /// (A-i.4). At commit the whole table is remapped through `tropt`'s compaction
    /// map into the committed, compact `Trace.exit_prov`. Recorder scratch —
    /// cleared/retained like `instrs`.
    exit_prov: std.ArrayListUnmanaged(?ExitProvenance) = .empty,
    /// Ordered recorded guest program-points (doc 17 §A8-ii, A-ii.3): one
    /// `{proto_id, source_pc}` per `recordInstr`, the membership-set basis A-ii.4
    /// unions per region. Recorder scratch — dup'd into `Trace.rec_path` at commit,
    /// cleared/retained like `instrs`. **Fail-soft:** if an append OOMs, `rec_path_ok`
    /// flips false and the recording continues (membership becomes *unavailable* for
    /// this trace, `Trace.rec_path` commits empty) — it must NEVER abort the trace.
    rec_path: std.ArrayListUnmanaged(ProgramPoint) = .empty,
    rec_path_ok: bool = true,
    /// Refs already covered by a type guard, so we emit each at most once.
    /// The value is the guard INSTRUCTION's index.
    guarded_refs: std.AutoHashMapUnmanaged(Ref, u32) = .empty,
    /// Doc 48: record-time table identity per emitted `guard_lane`
    /// (recorder-index keyed; finalization remaps through tropt's compaction
    /// map). Eviction metadata only — an OOM here silently skips the pin,
    /// which can only ever SUPPRESS a widen-eviction, never corrupt output.
    lane_pins: std.ArrayListUnmanaged(trace_code.LanePin) = .empty,
    /// Interns constants: a recurring literal reuses its `konst` instruction's
    /// ref (and pool slot) instead of emitting a fresh one, so identical
    /// subexpressions get identical operand refs and the optimizer's CSE can
    /// merge them. See `TraceState.konst`.
    konst_map: std.AutoHashMapUnmanaged(RecKonstKey, Ref) = .empty,
    /// Current SSA ref + state for each tier-0 register, sized to the recording
    /// frame's `num_registers`.
    reg_map: []RegSlot = &.{},
    /// Nested-loop trace linking (doc 15, Phase 2): when set, this recording is a
    /// *continuation* that re-reached an inner numeric-`for`'s `for_prep` whose loop
    /// header already has a root trace. The value is the inner root's anchor pc (a
    /// bytecode pc in this same proto). `commit()` then closes the trace with a
    /// `.link{aux=link_target}` terminator *instead of* `.loop`, and caches it
    /// unoptimized (link traces skip `tropt`). `null` for every ordinary
    /// root/continuation trace (closes with `.loop`). Reset to `null` by `reset`.
    link_target: ?u32 = null,
    /// Doc 56 Phase 3: the `.link` terminal's `LinkKind` tag (commit writes it
    /// into `link.a`). `.enclosing_iteration` only when the close crossed the
    /// back-edge of a loop containing the anchor (`linkKindAt`). Meaningless
    /// while `link_target == null`; reset alongside it.
    link_kind: trace_ir.LinkKind = .inner_root,
    /// The root a `.link` close validated its state against
    /// (`InstructionContext.inner_roots`), by trace id; commit writes it to
    /// `TraceCode.link_root`, which the `.link`'s arm targets while that root
    /// lives (LuaJIT's `T->link`). Null when the close validated against no
    /// root (a `for_prep` close whose state fits none and promotes toward
    /// none, or one recorded with `no_link_peel`). Meaningless while
    /// `link_target == null`; reset alongside it.
    link_root: ?u32 = null,
    /// Doc 87 Phase 1: Shape A cross-frame glue recording state. Seeded by
    /// `startGlueRecording` before instruction 0; `returned_to_caller` flips at
    /// the depth-0 `ret`; `glue_meta` is stamped at the `.link` close for
    /// `trace_finalize`. All cleared by `reset`.
    glue_avail_pops: [trace_code.MAX_GLUE_POPS]trace_code.GluePop = undefined,
    glue_avail_pop_count: u8 = 0,
    glue_reserved_shift: u16 = 0,
    glue_pops_used: u8 = 0,
    glue_unused_shift: u16 = 0,
    glue_meta: ?trace_code.GlueMeta = null,
    glue_untraced_for: ?AnchorKey = null,
    /// Doc 87 Phase 5b: highest open-upvalue slab index snapshotted while
    /// recording a `.glue` trace. Because `anchor_abs_base` reserves up to
    /// `MAX_GLUE_POPS` ancestor frames up front, open upvalues living in an
    /// unpopped ancestor (`open_idx < writableAbsBase()`) are read-only and
    /// safe to snapshot — UNLESS a later `recGlueReturn` pops into that
    /// ancestor, lowering `writableAbsBase()` to `<= open_idx`, which aborts
    /// `.aliased_input`.
    glue_max_open_upval_slot: ?usize = null,
    /// Transport for the `.link` terminal's exit provenance (doc 17, A-i.4 / edge 2):
    /// the `.link` op is synthesized at COMMIT (not at `recForPrepLink`, and link
    /// traces bypass `tropt.optimize`), so `recForPrepLink` stashes the terminal's
    /// `.link_terminal` provenance here and `commit` consumes it when it appends the
    /// `.link`. Release invariant: `link_target != null ⇔ pending_link_provenance !=
    /// null`. Reset to `null` by `reset` (every abort/re-arm) alongside `link_target`.
    pending_link_provenance: ?ExitProvenance = null,
    /// Doc 47 increment A: deferred link close for continuation-scoped peeling.
    /// When a `.continuation`/`.side` recording reaches an inner `for_prep` whose
    /// inner root's entry guards don't match the current register types (e.g. the
    /// inner root wants float on `sum` but the continuation has int), the
    /// recording takes the record-through path instead of immediately closing
    /// `.link`. The recording continues through `for_prep`, the initial `for_loop`
    /// entry, and one inner body iteration — which naturally promotes `sum` from
    /// int to float. At the post-body `for_loop` (phase `.peeling`), compatibility
    /// is rechecked; if the entry guards now match, `.link` is closed with the
    /// promoted state. Set by `recForPrepLink`; consumed by `recForLoop`.
    /// Cleared in `reset()` and `abort()`; asserted null in `finalize()`.
    /// An abort while it is set ends the recording with
    /// `AbortReason.link_peel`.
    pending_link_close: ?PendingLinkClose = null,
    /// Doc 47 increment A: this anchor's earlier recording aborted inside a
    /// link peel (`TraceState.link_peel_memo`), so `recForPrepLink` opens
    /// none and closes the plain `.link`. Seeded by `startRecording` after
    /// `reset`.
    no_link_peel: bool = false,
    /// Link peels set up, and how each one ended, over the session's whole
    /// life (`reset` keeps them). Diagnostics and tests.
    link_peel_setups: u64 = 0,
    link_peel_ends: std.EnumArray(LinkPeelEnd, u64) = .initFill(0),
    /// Doc 89 §6.15 "The link carries its root's contract": closes that
    /// validated a root but whose contract no guard can carry (an unproven
    /// computed value in one of its slots), over the session's whole life.
    link_contract_refusals: u64 = 0,
    /// `transferLinkContract`'s per-close scratch (reused, never shrunk).
    contract_scratch: std.ArrayListUnmanaged(ContractGuard) = .empty,
    /// `pinOperandRun`'s refs, one per operand of a `set_list` or a
    /// `table.pack` (reused, never shrunk).
    pin_scratch: std.ArrayListUnmanaged(Ref) = .empty,
    /// Doc 44 P0: a `.head` recording's one-shot close. Set by the depth-0
    /// `ret` arm (`.return_interp`) or `recCall`'s depth-0 self-call arm
    /// (`.self_call_interp`) — always BEFORE tier-0 executes that
    /// instruction, so `resume_pc` (the instruction's own pc) is where
    /// tier-0 resumes after a successful terminal exit and executes it
    /// exactly once. `finalize` appends `.terminal{a=kind, aux=resume_pc}`
    /// instead of `.loop`/`.link`, keeps EVERY defined depth-0 register in
    /// the writeback φ rows (a ret/call may read temporaries the dead-φ
    /// filter would drop), and caches the trace unoptimized (the link-trace
    /// precedent. `top` is the pending `all_results` window's end + 1 in
    /// anchor-frame registers (0 = the terminal instruction reads no dynamic
    /// window): a `ret`/self-call whose window the multret shadow resolved at
    /// record time, which tier-0 must find in `reg_top` when it executes the
    /// instruction (`.terminal.b`, published by the terminal consumers).
    /// Reset to `null` by `reset`.
    terminal_close: ?struct { kind: trace_ir.TerminalKind, resume_pc: u32, top: u16 = 0 } = null,
    /// Nested-loop trace linking (doc 15, Phase 2): true iff this recording is a
    /// *continuation* — armed at a non-header exit pc by `maybeStartContinuation`,
    /// recording the outer body after an inner loop's loop-done exit. Only a
    /// continuation may close with a `.link` when it re-reaches an inner `for_prep`
    /// (LuaJIT's model: a *root* recording that hits an inner loop aborts LINNER and
    /// lets the inner spawn the side trace, so the root never links). Crucially this
    /// keeps link anchors off real back-edge targets — a root at the outer header
    /// would anchor a link trace at the outer body start (a genuine loop header the
    /// dispatch loop *enters*), which Phase 2 cannot execute. Set by
    /// `maybeStartContinuation` (`.continuation`) or `maybeStartReplaySide`
    /// (`.side`); reset to `.root` by `reset` (every `arm`). `recForPrepLink`
    /// permits a `.link` close for `.side`/`.continuation` but never `.root`.
    kind: TraceKind = .root,
    /// Hotexit provenance: the parent `(trace id, exit index)` whose hot exit
    /// triggered this recording (`noteTakenExit` → want → arm). Non-null only
    /// for hotexit-sourced recordings; on successful commit the parent's exit
    /// counter is latched `EXIT_COUNT_DONE` (Pall's `SNAPCOUNT_DONE` at
    /// lj_trace.c:535). Cleared by `reset` and consumed by `commit`; an abort
    /// simply drops it (Pall retries the exit — `snap->count` stays hot). An
    /// exit-side recording's abort strikes no gate: the exit's `tryside`
    /// attempts bound it (`AbortNotice.exit_src`). Any other recording's
    /// abort strikes the record gate, our `penalty_pc` analog.
    side_src: ?ExitKey = null,
    /// **Post-increment resume/exit PC** of the instruction currently being
    /// recorded (= its source-opcode PC + 1; the tier-0 fetch advances one
    /// fixed-width `Instr` before the recording mirror). Set by `recordInstr`
    /// before `recordOne`; `emit` stores it in the `aux` field of guard
    /// instructions so the executor can report *which* guard failed and chain to
    /// the exit PC. NOT the source-opcode index — `guardSourcePc` recovers that.
    cur_pc: u32 = 0,
    /// Tier-0 opcode of the instruction currently being recorded. Set alongside
    /// `cur_pc` in `recordInstr`; read by `logAbort` (when `config.record_aborts`)
    /// to name the opcode that triggered an abort. `.halt` is a harmless initial
    /// placeholder — overwritten before any abort can reference it.
    cur_op: OpCode = .halt,
    /// Globally-unique id of the proto whose opcode is currently being recorded —
    /// the *leaf* proto (the anchor proto, or an inlined callee's proto once
    /// `recCall` descends). Set alongside `cur_pc`/`cur_op` in `recordInstr`. Read by
    /// `stampProv` (A-i.3) as a guard's `source_proto_id`, so a guard from an inlined
    /// callee is attributed to the callee, not the anchor. Default 0 (harmless before
    /// the first `recordInstr`).
    cur_proto_id: u32 = 0,
    /// Deferred (sunk) stores: in-bounds `astore`s that follow an `aload` and
    /// present-cell `hstore`s that follow an `hload` (read-modify-writes). Rather
    /// than abort the trace (the old C1 rule), `recArraySet`/`recHashSet` record
    /// each store's address + guards inline but stash the store node itself here;
    /// `commit()` flushes them — *front-to-back, in the
    /// recorded (tier-0 bytecode) order* — *after* every guard (incl. the `for_loop`
    /// continuation guard), just before the `.loop` terminator. Sinking them below
    /// all side-exits makes deopt-replay idempotent: any guard failure leaves *all*
    /// of them un-executed, so tier-0 re-runs the iteration along the original source
    /// path and applies exactly that path's stores once each. Flushing in recorded
    /// order keeps last-writer-wins identical between the trace and tier-0 even if two
    /// stores alias. See `docs/design/08-multi-store-sinking.md` (Gap C); doc 07 is
    /// the single-store original (Gap B).
    ///
    /// A later array or hash read consults this virtual store buffer
    /// newest-to-oldest (`forwardPendingArrayLoad`/`forwardPendingHashLoad`):
    /// must-alias loads forward the pending value, proven-non-alias loads read the
    /// heap behind guards, and ambiguous table identity aborts fail-closed. Appends
    /// still abort because they mutate array shape. The list is naturally bounded
    /// by `maxrecord`; native register pressure spills or rejects the completed trace.
    pending_stores: std.ArrayListUnmanaged(PendingStore) = .empty,

    // --- deterministic on-trace allocation (doc 24 D3/D4) -------------------
    /// Count of `.alloc`-kind ops emitted so far — the allocation bound `A`.
    /// `commit()` stamps it into the entry `guard_gc`'s `aux` and the committed
    /// `Trace.alloc_bound`. Each `.alloc` op's helper performs at most one
    /// `Heap.link` (the D5 audit rule), so `A` bounds the burst's worst-case
    /// id consumption per iteration.
    alloc_count: u32 = 0,
    /// Emission ref of the single entry `guard_gc`, emitted by `emitAlloc`
    /// immediately before the FIRST `.alloc` op (which places it before every
    /// `.alloc` op — the only ordering the D3 argument needs: effects that
    /// precede it are already header-replay-idempotent under the C1 discipline,
    /// and a failing `guard_gc` means zero allocations were performed this
    /// iteration, so the D2 clean-replay premise holds). Null for a
    /// non-allocating recording (no `guard_gc` at all — arc-A traces unchanged).
    guard_gc_ref: ?Ref = null,

    // --- cross-frame tracing (inlined Lua calls) ---------------------------
    /// The anchor (outermost) frame's register count. The grown `reg_map` may be
    /// wider (it reserves space for inlined callee frames), so the executor's real
    /// register window is `[0, anchor_num_registers)`. `assertWellFormed` pins
    /// every `slot_load`/`phi` slot below this bound (S3), and `commit()` caps φ
    /// writeback to it (S2): callee slots are pure internal SSA temporaries, dead
    /// at the loop boundary, never loop-carried.
    anchor_num_registers: u16 = 0,
    /// Doc 89 §6.19 E3: the anchor proto's own register count. A framed
    /// recording is entered with whole callee windows coherent above the
    /// root's, so its entry window (`anchor_num_registers`) is wider; for
    /// every other recording the two are equal. What the ROOT frame holds
    /// (its records, its φ writebacks) stops here.
    root_num_registers: u16 = 0,
    /// Doc 89 §6.19 E1: the frames this recording was started in
    /// (`openEntryFrames`); empty for any but a framed one.
    entry_frames: trace_snapshot.EntryFrames = .{},
    /// Doc 43 §3.1 (P0a): the anchor frame's ABSOLUTE slab base index at record
    /// time, captured when the recording is armed (`arm` ← the back-edge's
    /// `st.base`). The trace's writable region is `[anchor_abs_base, …)` — the
    /// anchor window plus every inlined-callee window above it. An open upvalue
    /// cell whose `loc.open` falls in that region aliases a register the trace
    /// writes, so its per-entry snapshot would go stale (`aliased_input` abort).
    /// The absolute base differs per episode (a loop entered at varying call
    /// depth), but the aliasing *relationship* it decides is lexically invariant,
    /// so a record-time verdict generalises. Record-time only; never serialised.
    anchor_abs_base: usize = 0,
    /// Doc 43 §3.2 (P0b): the `_G` snapshot-vs-store coherence flags. A
    /// `get_global` snapshots the globals cell once per entry; a recorded
    /// `hstore`/`astore` into the globals table (reached via a `_G` handle)
    /// mutates that same cell every iteration, staling the snapshot (confirmed
    /// tier-1a AND native miscompile, repro `a02_global_hstore.lua`). Recording
    /// is linear, so either order is caught by remembering both: a global seed
    /// aborts if a globals store was already recorded, and vice-versa. Coarse by
    /// design (any store to the globals table vs any global seed) — a key-level
    /// refinement (only abort on a colliding name) is a documented follow-up
    /// (doc 43 open Q4). Reset per recording.
    recorded_global_seed: bool = false,
    recorded_global_store: bool = false,
    /// Absolute slot offset of the frame currently being recorded, relative to the
    /// anchor frame's base. 0 for the anchor frame; `caller_base_off +
    /// caller_proto.num_registers` for an inlined callee. `refOf`/`setReg` add it
    /// to translate a frame-relative slot into a `reg_map` index, exactly as the
    /// interpreter's `callee_base = base + caller.num_registers` lays out windows.
    base_off: u32 = 0,
    /// Saved caller contexts for the currently-open inlined calls, indexed by
    /// `inline_depth - 1`. Pushed at an inlined `.call`, popped at the `.ret`.
    frames: [MAX_INLINE_DEPTH]InlineFrame = undefined,
    /// Doc 89 §6.18 D1: tier 0's push image (`frameImage`) of each open
    /// inlined frame, at the frame's index in `frames`, filled at the push
    /// (`pushInlineFrame`). Live entries are `[0, inline_depth)`
    /// (`liveFrameImages`); a pop leaves its entry stale, as `frames` does.
    /// A separate array, so `InlineFrame` keeps its size.
    frame_images: [MAX_INLINE_DEPTH]FrameImage = undefined,
    /// Number of inlined calls currently open (frame-stack depth). 0 at the anchor
    /// frame; a `.call` beyond `MAX_INLINE_DEPTH` aborts `.too_deep`.
    inline_depth: u8 = 0,
    /// Doc 27: frame-relative one-past-the-end of the values the immediately-
    /// preceding recorded instruction produced under `c == all_results` — the
    /// recorder's shadow of tier-0's `reg_top`/`reg_top_pending` handshake.
    /// Set only by a successfully recorded producer; valid for exactly one
    /// instruction (`recordOne` stashes and clears it before dispatch, mirroring
    /// tier-0's `reg_top_pending` scope); expressed in the frame-space of the
    /// instruction that will consume it. `null` = no pending producer — every
    /// `all_results` consumer fails closed on it. `u32`, not `u16`: a valid
    /// one-past top can be 65,536 (the slab size), and a resolved count must be
    /// checked below the `all_results` sentinel before it becomes a fixed arity
    /// (doc 27 §3a). Cleared on `reset` (the soundness boundary — a `maxrecord`
    /// abort fires before the `recordOne` stash, so a stale shadow could
    /// otherwise leak into the NEXT recording) and on `abort` (defense-in-depth).
    multret_top: ?u32 = null,

    // --- cluster sub-lever 1: upvalue/global-reached callee snapshots ---------
    /// Synthetic entry inputs accumulated this recording: each loop-invariant
    /// upvalue/global the dispatch loop must re-seed before entry (see `InputSeed`).
    /// Becomes the committed trace's `inputs`.
    input_seeds: std.ArrayListUnmanaged(InputSeed) = .empty,
    /// Dedup: maps `(kind, source)` (packed `u64`) → the synthetic `slot_load`'s
    /// SSA ref, so a repeated `get_upval`/`get_global` of the same source reuses one
    /// input slot + one `guard_func` instead of emitting another.
    input_dedup: std.AutoHashMapUnmanaged(u64, Ref) = .empty,
    /// Dedup for H1 `hash_cell` seeds: maps `(table_reg, key_const)` (packed `u64`)
    /// → the synthetic slab slot, so an RMW's read+write `href`s (and repeated reads
    /// of the same field) share one seeded cell pointer instead of consuming two of
    /// the `MAX_TRACE_INPUTS` budget. Separate from `input_dedup` because the value
    /// is a raw slot (no `slot_load` ref — `href` is the consumer via its `aux`).
    hash_cell_dedup: std.AutoHashMapUnmanaged(u64, u16) = .empty,
    /// Dedup for `callee_global` seeds (doc 43 P4): interned name identity →
    /// the seeding `slot_load` ref. Interned strings are VM-deduped, so two
    /// callee protos naming one global share the identity (and the seed).
    callee_global_dedup: std.AutoHashMapUnmanaged(ObjIdentity, Ref) = .empty,
    /// Dedup for doc 77 §6.6 `uvload`s: `(callee ref << 16) | upvalue index`
    /// → the load's ref. Keyed on IR refs, not addresses, so no identity
    /// question arises.
    uvload_dedup: std.AutoHashMapUnmanaged(u64, Ref) = .empty,
    /// Next synthetic input slab slot to hand out. Initialised to
    /// `anchor_num_registers` in `reset` (inputs live *above* the anchor window);
    /// bumped once per unique input. The slot is only ever a `slot_load` `aux` and
    /// an executor `RegWindow` index — never a `reg_map` index — so it does not
    /// collide with the inlined-callee scratch the `reg_map` tail reserves.
    next_input_slot: u16 = 0,

    // --- closed-cell upvalue stores (doc 43 P5) -----------------------------
    /// Alias classes keyed on the OBSERVED `*Upvalue` cell's identity at record
    /// time (`objIdentity`): aliasing is a property of the physical cell, not
    /// of the `(callee_slot, upvalue_index)` access path — different slots,
    /// closures and indices can reach one shared cell. Value = the class's
    /// `uref` token; two paths resolving to the same cell share it
    /// (MUST-alias), distinct observed cells are distinct classes (NO-alias),
    /// and the entry seeder re-proves the whole relation (verifier seeds).
    upvalue_cell_classes: std.AutoHashMapUnmanaged(ObjIdentity, Ref) = .empty,
    /// Per-class access-path dedup: `(callee_slot_or_anchor_sentinel << 16 |
    /// upvalue_index)` → seen. A path already seeded (as writer or verifier)
    /// appends no further seed.
    upvalue_path_dedup: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Cells whose value was baked into the per-entry SNAPSHOT (a
    /// `.upvalue`/`.callee_upvalue` seed) this recording. A later `set_upval`
    /// to such a cell would leave the baked read stale for the rest of the
    /// episode — abort `.upvalue_mutable`, which memoizes the anchor so the
    /// retry routes its scalar reads through `uload` from the start.
    snapshot_read_cells: std.AutoHashMapUnmanaged(ObjIdentity, void) = .empty,
    /// Doc 43 P5 read routing (the abort-once-and-memo retry): set at arm time
    /// from the anchor's `upvalue_mutable_memo`. When true, SCALAR-observed
    /// closed-cell upvalue reads route through per-iteration `uload`s instead
    /// of the per-entry snapshot, so a later `set_upval` in the same recording
    /// can join the class. Function/table-valued reads always stay snapshots
    /// (they cannot be stored — v1 is scalar-only — and the callee-loading
    /// machinery depends on their `slot_load` shape).
    route_upvalue_reads: bool = false,
    /// Carried callee slots memoized for this anchor (`TraceState.carried_callee_memo`).
    /// Seeded at arm time; `recCalleeUpval` and `upvalAccessPathSlot` treat
    /// these slots as computed callees so upvalues read per iteration.
    carried_callee_slots: CarriedCalleeSet = .{},
    pending_carried_callees: CarriedCalleeSet = .{},
    /// Doc 81 §7: the names (interned strings) whose global value this
    /// recording baked into a per-entry snapshot. A later `set_global` to one
    /// aborts `.global_mutable`. A store to any other name leaves every
    /// snapshot good: it overwrites a present cell in place (`hstore`), which
    /// moves no other cell.
    global_seed_keys: std.AutoHashMapUnmanaged(ObjIdentity, void) = .empty,
    /// Doc 81 §7: the names a recorded `set_global` stored to. A later read
    /// of one loads from the globals table (`recGlobalLoad`), so it sees the
    /// stored value.
    global_store_keys: std.AutoHashMapUnmanaged(ObjIdentity, void) = .empty,
    /// Constant string keys this recording stored through a table that was
    /// not the globals table when recorded, with no guard that it is not
    /// (`storeClearOfGlobalSeeds`), each with the table's ref. A table
    /// handle can be `_G` on a later run, so a `get_global` of such a name
    /// recorded afterwards guards those tables before it snapshots
    /// (`guardAliasStoresOf`). Reset per recording.
    alias_stores: std.ArrayListUnmanaged(AliasStore) = .empty,
    /// The `.globals` seed's `slot_load`, once a `set_global` or a routed read
    /// needed the globals table on trace.
    globals_ref: ?Ref = null,
    string_mt_ref: ?Ref = null,
    /// Doc 81 §7 read routing: set at arm time from the anchor's
    /// `global_mutable_memo`. When true, SCALAR-observed global reads load
    /// from the globals table per iteration instead of a per-entry snapshot,
    /// so a later `set_global` to the same name can record. Function- and
    /// table-valued reads stay snapshots (a `set_global` stores scalars only).
    route_global_reads: bool = false,
    /// Doc 45 D2 deterministic re-recording: set at arm time from the
    /// anchor's `precise_anchor_memo`. When false, the first bytecode that
    /// needs per-instruction deopt precision (`new_table` today) cancels the
    /// candidate with `.needs_precise` — non-penalizing, memoizes the anchor,
    /// re-arms the hotness counter — so the retry records this whole episode
    /// in precise mode from the first instruction. Per-anchor policy, never
    /// a retroactive mid-candidate promotion.
    precise: bool = false,
    /// The owning VM's `Config.debug_log`, stamped by every `start`: the
    /// runtime gate for the recorder's jitdbg probes (`dbg`). Without it a
    /// `-Djit-debug` build prints recorder probes for EVERY VM, and the test
    /// runner then shows that stray stderr on a passing gate.
    debug_log: bool = false,
    /// A1' (doc 45 / task 27): this recording is an ORDINARY PROBE at a
    /// precise-occupied one-shot anchor — the `precise_anchor_memo` seed is
    /// suppressed (arm() leaves `precise` false) and `.needs_precise` aborts
    /// take a normal gate strike instead of the cancel-and-retry path (the
    /// abort consumer reads this off the AbortNotice). The probe commits
    /// only when recording lands on a construction-free path (e.g. the
    /// recursive-descent side of a body whose leaf side allocates), giving
    /// the anchor a native-runnable ordinary sibling next to its precise
    /// incumbent.
    force_ordinary: bool = false,
    /// The exit records' capture state (doc 56 §4.2, doc 89 §6.17).
    /// `snap_builder` is the allocator-injected reusable accumulator (reset
    /// between recordings, no per-iteration allocation); `snap_scratch` is
    /// the bounded vector buffer `commitExitSnap` fills for one record.
    snap_builder: trace_snapshot.Builder = undefined,
    snap_builder_init: bool = false,
    snap_scratch: []trace_snapshot.SnapshotSlot = &.{},
    /// Doc 63 §5.2: the coherent record the host ops being emitted exit
    /// through (`C_B` for `call_host`, `C_B+1` for `guard_host_epoch` and the
    /// `host_result`s), stamped by `emit` in place of the bytecode's boundary
    /// record. 0 everywhere else. Set and cleared by `recHostCall` and
    /// `recHostResults`.
    host_snap: trace_ir.SnapIdx = 0,
    /// Doc 63 §5.1: the precise recording's host call sites, indexed by the
    /// host ops' `a`. Nothing appends to it until Phase 2c; finalize copies
    /// it into `TraceCode.host_sites`.
    host_sites: std.ArrayListUnmanaged(trace_ir.HostCallSite) = .empty,
    /// Doc 63 §5.3: the host call just emitted, whose results are typed at the
    /// NEXT instruction's prologue, from the registers tier-0 wrote. Held in the
    /// session so a cancelled recording discards it.
    pending_host: ?PendingHost = null,
    /// `&heap.host_epoch`, stamped by every `start`. Null in tests that record
    /// without a heap; a host call then records no epoch comparison and aborts.
    host_epoch_probe: ?*const u64 = null,
    /// Whether the entry bindings (`bindEntry`) have been made this recording,
    /// and whether they bound a `for`'s visible variable to its index (for
    /// `TraceCode.for_alias`). Deferred to the first body `recordInstr`, so an
    /// armed recording stays empty until it records (`maybeCloseAtAnchor`
    /// skips the arming iteration's close on an empty body); cleared in
    /// `reset`.
    entry_state: EntryState = .unbound,
    /// Doc 56 §4.2 (ORDINARY recordings): the current guest bytecode's
    /// boundary ordinal — one-based, bumped once per `recordInstr`; 0 before
    /// the first body bytecode (arm-time ops). `emit` stamps it on every op
    /// and every deferral stamps it on its `PendingStore`, so guards and sunk
    /// stores share one program-order coordinate that survives `tropt`.
    /// Precise recordings stamp it too (doc 89 §6.17: their records are
    /// keyed the same way).
    cur_ord: u16 = 0,
    /// The ordinal space saturated (> 65535 bytecodes): later bytecodes get
    /// no ordinal and `finalize` drops every exit snapshot (fail closed —
    /// the exits stay anchor-coherent, never attachable).
    exit_ord_overflow: bool = false,
    /// The current bytecode opened an eligible boundary (resume pc
    /// `exit_resume_pc`) whose snapshot is not committed yet. It is built
    /// and committed at the bytecode's first side-exit guard, so bytecodes
    /// that cannot exit cost no snapshot at all (LuaJIT likewise snapshots
    /// only where a guard needs one).
    exit_snap_pending: bool = false,
    exit_resume_pc: u32 = 0,
    // A return may pop or replace a frame before its first failing op.
    exit_depth: u8 = 0,
    exit_pops: u8 = 0,
    exit_top: u16 = 0,
    exit_frames: [MAX_INLINE_DEPTH]FrameImage = undefined,
    /// Lazy capture's undo state, one entry per anchor-window slot: when
    /// `exit_undo_stamp[slot] == exit_seq`, the CURRENT bytecode rebound the
    /// slot while its snapshot was pending and `exit_undo_prev[slot]` is the
    /// binding it had at the boundary (saved on the first write only). The
    /// commit reads `reg_map` through it, so the snapshot is exactly the
    /// boundary state even when the bytecode writes a slot before its first
    /// guard. `exit_seq` bumps per boundary; the stamps are cleared per
    /// recording.
    exit_undo_prev: []RegSlot = &.{},
    exit_undo_stamp: []u32 = &.{},
    exit_seq: u32 = 0,
    /// Bit `s` set ⇔ anchor-window slot `s` is `.def` in `reg_map` (slots
    /// only ever become `.def` during a recording). ANDed with the resume pc's liveness row, it
    /// makes a commit O(words + captured slots) instead of O(registers) —
    /// a 60k-register proto would otherwise scan its whole window per
    /// guarded bytecode (Rule #20).
    exit_def_bits: []u64 = &.{},
    /// The snapshot budget refused a commit: every LATER boundary of this
    /// recording skips capture entirely (its exits stay non-attachable), so
    /// a budget-exhausted recording stops paying O(registers) per guarded
    /// bytecode for vectors the builder would refuse anyway.
    exit_snap_exhausted: bool = false,
    /// ordinal → one-based exit snapshot index into `snap_builder` (0 = the
    /// bytecode has no snapshot: it emitted no side-exit guard, ran inside an
    /// inlined frame, or hit the snapshot budget). Index 0 is the "no
    /// ordinal" entry and is always 0.
    exit_snap_by_ord: std.ArrayListUnmanaged(trace_ir.SnapIdx) = .empty,
    /// ordinal → the guest bytecode `{proto_id, source_pc}` that opened it, in
    /// lockstep with `exit_snap_by_ord` (index 0 is the "no ordinal" entry).
    /// Every IR instruction's `ord` resolves through it to a source position
    /// for the visualiser. Fail-soft
    /// like `rec_path`: an OOM clears `src_by_ord_ok` and the trace commits
    /// without the map — it must never abort the recording.
    src_by_ord: std.ArrayListUnmanaged(ProgramPoint) = .empty,
    src_by_ord_ok: bool = true,

    /// A jitdbg probe line, behind both gates: compiled in only with
    /// `-Djit-debug`, printed only when this VM set `Config.debug_log`.
    pub inline fn dbg(self: *const RecordingSession, comptime fmt: []const u8, args: anytype) void {
        if (comptime jitdbg.enabled) {
            if (self.debug_log) jitdbg.log(fmt, args);
        }
    }

    pub fn abort(self: *RecordingSession, reason: AbortReason) void {
        if (!self.active) return;
        if (reason == .bad_type or reason == .store_fwd_ambiguity or reason == .store_after_load)
            self.dbg("ABORT {s}: pc={d} op={d} ir_len={d} ret={x}", .{ @tagName(reason), self.cur_pc, @intFromEnum(self.cur_op), self.instrs.items.len, @returnAddress() });
        // Doc 47 increment A: an abort while a link peel is open is the
        // peel's failure, whatever raised it (without the peel the recording
        // had closed `.link` at the `for_prep` and never reached this
        // bytecode). The recording ends with `.link_peel`: the hub memoizes
        // the anchor and the retry records without the peel.
        var why = reason;
        if (self.pending_link_close != null) {
            self.clearPendingLinkClose(.aborted);
            why = .link_peel;
        }
        self.kill(why);
    }

    /// The single release point for `pending_link_close` and the `contract`
    /// copy it owns. Every path that drops a pending peel comes through here.
    fn clearPendingLinkClose(self: *RecordingSession, end: LinkPeelEnd) void {
        const plc = self.pending_link_close orelse return;
        self.gpa.free(plc.contract);
        self.pending_link_close = null;
        self.link_peel_ends.getPtr(end).* +|= 1;
        self.dbg("link-peel end: {s} inner pc={d}", .{ @tagName(end), plc.inner_anchor_pc });
    }

    /// End the recording for a cause outside it: a collection about to
    /// sweep one of its constants (doc 61 §7.1 item 2). Unlike `abort`, an
    /// open link peel is not blamed (`reason` stands, and the anchor is not
    /// memoized as one that cannot peel).
    pub fn cancel(self: *RecordingSession, reason: AbortReason) void {
        if (!self.active) return;
        self.clearPendingLinkClose(.cancelled);
        self.kill(reason);
    }

    /// End the recording with `reason` and leave the notice for the hub.
    fn kill(self: *RecordingSession, reason: AbortReason) void {
        self.abort_notice = self.abortNotice(reason);
        self.abort_reason = reason;
        self.active = false;
        self.multret_top = null;
        self.side_src = null;
        self.close_requested = false;
    }

    pub fn takeAbortNotice(self: *RecordingSession) ?AbortNotice {
        const notice = self.abort_notice;
        self.abort_notice = null;
        return notice;
    }
    pub fn close(self: *RecordingSession, regs: RegWindow) bool {
        if (!self.active) return false;
        self.close_requested = false;
        // Doc 44: a terminal (one-shot head) close has no back-edge — no peel
        // machinery, no loop-close fingerprint check. `finalize` appends the
        // `.terminal` and the full writeback rows.
        if (self.terminal_close != null) return true;
        // Doc 57 P3: the second close call of the arrival that just decided
        // to unroll (nothing was recorded in between).
        if (self.unroll_used != 0 and self.link_target == null and
            self.instrs.items.len == self.unroll_mark_len) return false;
        if (self.link_target == null) {
            self.anchorArrivalBoundary() catch {
                self.abort(.alloc);
                return false;
            };
        }
        if (self.peel) |*p| {
            if (self.instrs.items.len == p.mark_len) return false; // same arrival
            if (!self.finishPeel(p)) {
                self.abort(.type_instability);
                return false;
            }
        } else if (self.unroll_used == 0 and self.maybeEnterPeel(regs)) {
            // (Never once unrolled: the peel's prefix would swallow the
            // unrolled iterations, and each mode owns the back-edge.)
            return false; // peel entered (keep recording iteration 2) or aborted
        }
        // Doc 40 Phase 1: refuse a self-defeating `.loop` close (entry
        // fingerprint contradicts a carried φ's numeric kind) for EVERY
        // recording kind — root, side, continuation — the glue channels are
        // precisely where the reset-to-int shape records (codex finding 1).
        // Peeled closes are legitimately entry≠steady by design; `.link`
        // closes carry no back-edge.
        if (self.peel == null and self.link_target == null) {
            self.typeCarriedLoads(regs) catch {
                self.abort(.alloc);
                return false;
            };
            switch (self.loopCloseDefeat(regs)) {
                .none => {},
                // Doc 57 P3 (LuaJIT `lj_opt_loop` TYPEINS/GFAIL → keep
                // recording): only value pins are contradicted, so another
                // iteration may bring every carried value back to its pin.
                .pins => {
                    if (self.enterUnroll()) return false;
                    self.abort(.type_instability);
                    return false;
                },
                // An int/float contradiction: another iteration cannot fix it
                // (a float stays a float); that is doc 39's peel territory.
                .numeric => {
                    self.abort(.type_instability);
                    return false;
                },
            }
        }
        // Post-body carried-callee seed check (once the loop body is complete):
        // a per-entry seed keyed on `callee_slot` assumes the closure in that
        // slot is invariant across iterations, which is false once a back-edge
        // φ overwrites it (or a transitive parent callee slot).
        if (self.link_target == null) {
            const carried_callees = self.findCarriedCalleeSeeds();
            if (!carried_callees.isEmpty()) {
                if (carried_callees.hasNewBitsOver(self.carried_callee_slots)) {
                    self.pending_carried_callees = carried_callees;
                    self.abort(.carried_callee);
                } else {
                    self.abort(.cross_frame);
                }
                return false;
            }
        }
        return true;
    }

    /// Inspect the completed `.loop` body and return the set of carried anchor
    /// callee slots that any `.callee_upvalue`, `.upvalue_slot_alias`, or
    /// non-anchor `.upvalue_cell` seed transitively depends on. Zero heap
    /// allocation.
    fn findCarriedCalleeSeeds(self: *const RecordingSession) CarriedCalleeSet {
        if (self.input_seeds.items.len == 0) return .{};
        const finalizer = @import("trace_finalize.zig");
        var live_buf: [finalizer.PHI_LIVE_WORDS]u64 = undefined;
        const live = finalizer.phiLiveRow(self, &live_buf);
        const instrs = self.instrs.items;

        var hit: CarriedCalleeSet = .{};
        var tainted_syn: [MAX_TRACE_INPUTS]u16 = undefined;
        var tainted_root: [MAX_TRACE_INPUTS]u16 = undefined;
        var tainted_len: usize = 0;

        for (self.input_seeds.items) |seed| {
            const dep_slot: ?u16 = switch (seed.kind) {
                .callee_upvalue, .upvalue_slot_alias => seed.callee_slot,
                .upvalue_cell => if (seed.callee_slot != UPVALUE_CELL_ANCHOR) seed.callee_slot else null,
                else => null,
            };
            const dep = dep_slot orelse continue;
            const root_slot: ?u16 = blk: {
                if (dep < self.root_num_registers) {
                    const reg = self.reg_map[dep];
                    if (reg.state != .def) break :blk null;
                    if (!finalizer.phiWritebackKept(self, dep, live)) break :blk null;
                    const wb = instrs[reg.ref];
                    if (wb.op == .slot_load and wb.aux == @as(i32, dep)) break :blk null;
                    break :blk dep;
                }
                for (tainted_syn[0..tainted_len], 0..) |syn, k| {
                    if (syn == dep) break :blk tainted_root[k];
                }
                break :blk null;
            };
            const rslot = root_slot orelse continue;
            hit.add(rslot);
            if (seed.kind == .callee_upvalue and tainted_len < MAX_TRACE_INPUTS) {
                tainted_syn[tainted_len] = seed.slot;
                tainted_root[tainted_len] = rslot;
                tainted_len += 1;
            }
        }
        return hit;
    }

    /// Doc 89 §6.8: the guards a loop close emits (the carried loads' types,
    /// a peel's) check the state at the anchor, after the last body
    /// bytecode. Arriving by the loop's own back-edge they join that
    /// bytecode's boundary, which has no effect of its own. Arriving by
    /// forward flow (a continuation anchored at the loop's `for_loop`, whose
    /// body ends in `v[n] = i`) the open boundary is the last body
    /// bytecode's, and its effect would precede them: guards after an
    /// effect of their own bytecode, which no committed trace may have.
    /// Open the anchor bytecode's boundary for them instead: their exits
    /// resume at the anchor with the body applied. No-op when the open
    /// boundary holds no effect, which is every back-edge arrival and the
    /// second close call of one arrival.
    fn anchorArrivalBoundary(self: *RecordingSession) std.mem.Allocator.Error!void {
        if (self.precise or self.inline_depth != 0 or self.cur_ord == 0) return;
        var i = self.instrs.items.len;
        const effect = while (i > 0) {
            i -= 1;
            const ins = self.instrs.items[i];
            if (ins.ord != self.cur_ord) break false;
            if (trace_exit_attach.isGuestEffect(ins.op)) break true;
        } else false;
        if (!effect) return;
        try self.exitBoundary(self.anchor.proto, self.anchor.pc + 1);
    }

    /// Doc 57 P3: keep recording one more source iteration as more loop body
    /// instead of aborting a pin-defeated close. Returns false (the caller
    /// aborts, as before P3) when the budget is spent or the recording has a
    /// shape whose back-edge another mechanism owns.
    fn enterUnroll(self: *RecordingSession) bool {
        if (self.unroll_used >= self.options.instunroll) return false;
        // Doc 45 D3 precedent (the peel is refused too): a precise recording
        // keeps its one-iteration snapshot contract.
        if (self.precise) return false;
        if (self.inline_depth != 0) return false;
        if (self.pending_link_close != null) return false;
        // A numeric `for` arrives through its own `for_loop`, whose continue
        // test `recForLoop` just stamped `.loop_done`. It now sits mid-trip:
        // re-mark it so no loop-done classifier takes it (`isLoopTestCopy`).
        // (A `while` copy is marked where it is emitted, in `recBranch`.)
        if (self.cur_op == .for_loop) self.markForLoopTestCopy(self.cur_pc -| 1);
        self.unroll_used += 1;
        self.unroll_mark_len = self.instrs.items.len;
        self.dbg("unroll: anchor pc={d} iteration={d} ir={d}", .{ self.anchor.pc, @as(u32, self.unroll_used) + 1, self.instrs.items.len });
        return true;
    }

    /// Doc 57 P3: re-mark the anchor-frame `.loop_done` guard that the
    /// `for_loop` at `for_pc` emitted on this arrival as a mid-trip copy.
    /// Scans back from the stream end (the guard is among the last few
    /// instructions) and stops at the first match.
    fn markForLoopTestCopy(self: *RecordingSession, for_pc: u32) void {
        var i = self.instrs.items.len;
        while (i > 0) {
            i -= 1;
            if (self.instrs.items[i].op != .guard_true) continue;
            if (self.exit_prov.items[i]) |*prov| switch (prov.*) {
                .guard => |*gp| {
                    if (gp.role != .loop_done or gp.inline_depth != 0) continue;
                    if (gp.source_proto_id != self.anchor.proto.id or gp.source_pc != for_pc) continue;
                    gp.role = .loop_test_copy;
                    return;
                },
                .link_terminal => {},
            };
        }
    }
    pub fn finalize(self: *RecordingSession) !@import("trace_candidate.zig").RecordingCandidate {
        if (!self.active) return error.InactiveRecording;
        // Doc 47 increment A: a pending link peel must be consumed (closed into
        // link_target) or cancelled (abort/reset) before finalization. Reaching
        // finalize with the peel still live means the recording was committed
        // without completing the peel — a state machine error.
        std.debug.assert(self.pending_link_close == null);
        defer {
            self.active = false;
            self.side_src = null;
            self.multret_top = null;
        }
        return @import("trace_finalize.zig").finalize(self.gpa, self, .{ .optimize = self.options.optimize, .committed_exits = self.options.committed_exits });
    }
    // --- per-instruction recording ----------------------------------------

    /// Mirror one executed tier-0 instruction into the trace IR, reading
    /// *pre-execution* operand values from `regs` to choose type guards. Tier-0
    /// still executes the instruction itself (next, in the dispatch loop) — this
    /// only records. Unsupported opcodes / types abort the recording.
    /// `pc` is the *post-increment* program counter (already advanced past
    /// `instr`), matching what `applyJump(pc, aux)` expects — `recForLoop` uses it
    /// to resolve the `for_loop` back-edge target against the trace anchor.
    /// `resolved` carries the live value of an upvalue/global read for the two
    /// arms that need it (`get_upval`/`get_global`) — the executor cannot resolve
    /// those (no `*Vm`, no closure), so the dispatch loop pre-resolves and passes
    /// it here. `Value.nil()` (and ignored) for every other opcode.
    pub fn recordInstr(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, pc: u32, resolved: Value) void {
        if (!self.active) return;
        if (self.instrs.items.len >= self.options.maxrecord) return self.abort(.too_long);
        self.cur_pc = pc;
        self.cur_op = instr.op;
        self.cur_proto_id = proto.id; // leaf proto for GuardProvenance (A-i.3)
        if (self.options.refuse_op == instr.op) return self.abort(.nyi_opcode);
        // A-ii.3: capture the recorded program-point for region membership. Fail-soft
        // — an OOM here marks membership unavailable and continues; it must NEVER
        // abort the trace (that would change trace selection → non-byte-identical).
        if (self.rec_path_ok) {
            self.rec_path.append(self.gpa, .{ .proto_id = proto.id, .source_pc = pc -| 1 }) catch {
                self.rec_path_ok = false;
            };
        }
        // Doc 89 §6.17: every recording opens each guest bytecode with
        // `exitBoundary`; a failing body op resumes at this pc with the state
        // after the last COMPLETED instruction. A precise recording loads its
        // slots lazily, as every recording does (P3 dropped the forced load of
        // every anchor register: a sparse record names only what is live).
        if (self.entry_state == .unbound) {
            self.entry_state = .bound;
            self.bindEntry() catch return self.abort(.alloc);
        }
        if (self.precise) {
            // Doc 63 §5.3: the previous instruction was a traced host call; type
            // its results from the registers tier-0 just wrote, before this
            // boundary's snapshot captures them.
            if (self.pending_host) |ph| {
                self.pending_host = null;
                self.recHostResults(ph, regs) catch |e| switch (e) {
                    error.SnapshotLimit => return self.abort(.snapshot_limit),
                    error.OutOfMemory => return self.abort(.alloc),
                    error.EpochMoved => return self.abort(.host_barrier),
                };
                if (!self.active) return;
            }
        }
        self.exitBoundary(proto, pc) catch return self.abort(.alloc);
        // Doc 89 §6.17: a precise trace has no other way to exit than its
        // records, so a bytecode that cannot have one (the ordinal space or
        // the snapshot budget is spent) refuses the recording.
        if (self.precise and !self.exit_snap_pending) return self.abort(.snapshot_limit);
        self.recordOne(instr, regs, proto, pc, resolved) catch self.abort(.alloc);
        if (self.precise and self.active and self.exit_snap_exhausted) return self.abort(.snapshot_limit);
    }

    /// Size the reusable snapshot builder + scratch for this recording (Z-4:
    /// reset between recordings, no per-iteration allocation). The budget is
    /// re-read per recording so tests can inject a smaller one. Shared by the
    /// precise and the ordinary exit-record capture (doc 56, doc 89 §6.17).
    fn prepareSnapBuilder(self: *RecordingSession) std.mem.Allocator.Error!void {
        if (!self.snap_builder_init) {
            self.snap_builder = trace_snapshot.Builder.init(self.gpa, self.options.snapshot_budget);
            self.snap_builder_init = true;
        } else {
            self.snap_builder.budget = self.options.snapshot_budget;
            self.snap_builder.reset();
        }
        const n = self.reg_map.len;
        if (self.snap_scratch.len != n) {
            const replacement = try self.gpa.alloc(trace_snapshot.SnapshotSlot, n);
            if (self.snap_scratch.len != 0) self.gpa.free(self.snap_scratch);
            self.snap_scratch = replacement;
        }
    }

    /// Append the source point of the ordinal just opened (`src_by_ord`).
    /// Fail-soft: an OOM drops the map for this recording, never the trace.
    fn noteOrdSource(self: *RecordingSession, point: ProgramPoint) void {
        if (!self.src_by_ord_ok) return;
        self.src_by_ord.append(self.gpa, point) catch {
            self.src_by_ord_ok = false;
        };
    }

    /// Doc 56 §4.2: open an ORDINARY recording's guest-bytecode boundary —
    /// bump the ordinal and, when the boundary is eligible, mark its
    /// snapshot pending. O(1): nothing is copied here. The snapshot is built
    /// only if the bytecode reaches a side-exit guard (`commitExitSnap`),
    /// from `reg_map` read through the undo log that `noteSlotWrite` fills
    /// if the bytecode rebinds a slot first. Check the real survivor and
    /// every pushed window for liveness before freezing the boundary.
    fn exitBoundary(self: *RecordingSession, proto: *const Proto, pc: u32) std.mem.Allocator.Error!void {
        self.exit_snap_pending = false;
        if (self.exit_ord_overflow) return;
        if (self.cur_ord == std.math.maxInt(u16)) {
            self.exit_ord_overflow = true;
            return;
        }
        if (self.cur_ord == 0) {
            try self.prepareSnapBuilder();
            try self.prepareExitCapture();
            try self.exit_snap_by_ord.append(self.gpa, 0); // ordinal 0: "none"
            self.noteOrdSource(.{ .proto_id = 0, .source_pc = 0 });
        }
        self.cur_ord += 1;
        try self.exit_snap_by_ord.append(self.gpa, 0);
        self.noteOrdSource(.{ .proto_id = proto.id, .source_pc = pc -| 1 });
        if (self.exit_snap_exhausted) return;
        if (self.precise) {
            // Doc 89 §6.17: a precise recording never inlines and is never
            // glue, so the frame and the window are the anchor's; and its
            // boundary needs no liveness table (a proto too large for one is
            // not maskable, and `commitExitSnap` then names every `.def`
            // slot).
            std.debug.assert(self.inline_depth == 0 and self.kind != .glue and pc != 0);
            std.debug.assert(proto == self.anchor.proto and self.base_off == 0);
            std.debug.assert(self.anchor_num_registers == proto.num_registers and pc - 1 < proto.code.len);
        } else {
            if (self.kind == .glue and !self.options.committed_exits) return;
            // `pc` is post-increment; 0 names no bytecode (synthetic recorder
            // drives in unit tests), so there is no resume point to snapshot —
            // the bytecode's exits simply stay non-attachable.
            if (pc == 0) return;
            if (self.root_num_registers != @as(u32, self.anchor.proto.num_registers) + self.glue_reserved_shift) return;
            const root = self.exitRoot(self.glue_pops_used);
            if (self.inline_depth == 0) {
                if (proto != root.proto or self.base_off != root.base) return;
            } else {
                if (!self.options.committed_exits or self.base_off == 0 or self.base_off + proto.num_registers > 65535) return;
                var caller = root.proto;
                for (self.liveFrameImages()) |image| {
                    if (!caller.reg_live.available() or image.caller_pc >= caller.code.len) return;
                    caller = image.proto orelse return;
                }
                if (caller != proto) return;
            }
            if (!proto.reg_live.available() or pc - 1 >= proto.code.len) return;
        }
        // Freeze the producer's shadow NOW: recordOne consumes it, and
        // the same bytecode may publish a different shadow for its caller.
        self.exit_top = 0;
        if (self.multret_top) |end| {
            if (end >= 65535 or self.base_off + end > 65535 or self.base_off + end > self.reg_map.len) return;
            self.exit_top = @intCast(end + 1);
        }
        self.exit_pops = self.glue_pops_used;
        self.exit_depth = self.inline_depth;
        @memcpy(self.exit_frames[0..self.exit_depth], self.liveFrameImages());
        self.exit_resume_pc = pc - 1; // resume at the CURRENT bytecode
        self.exit_seq +%= 1;
        if (self.exit_seq == 0) {
            // Wrapped (after 2^32 boundaries): restart the stamp space.
            @memset(self.exit_undo_stamp, 0);
            self.exit_seq = 1;
        }
        self.exit_snap_pending = true;
    }

    /// Size and clear the lazy capture's per-slot stamps for this recording
    /// (Z-4: reused across recordings; O(registers) once per recording).
    fn prepareExitCapture(self: *RecordingSession) std.mem.Allocator.Error!void {
        const n = self.reg_map.len;
        if (self.exit_undo_stamp.len != n) {
            const stamps = try self.gpa.alloc(u32, n);
            errdefer self.gpa.free(stamps);
            const prevs = try self.gpa.alloc(RegSlot, n);
            errdefer self.gpa.free(prevs);
            const defs = try self.gpa.alloc(u64, (n + 63) / 64);
            if (self.exit_undo_stamp.len != 0) self.gpa.free(self.exit_undo_stamp);
            if (self.exit_undo_prev.len != 0) self.gpa.free(self.exit_undo_prev);
            if (self.exit_def_bits.len != 0) self.gpa.free(self.exit_def_bits);
            self.exit_undo_stamp = stamps;
            self.exit_undo_prev = prevs;
            self.exit_def_bits = defs;
        }
        @memset(self.exit_undo_stamp, 0);
        self.exit_seq = 0;
        self.recomputeExitDefBits();
    }

    /// Rebuild `exit_def_bits` from `reg_map` (once per recording).
    /// O(registers).
    fn recomputeExitDefBits(self: *RecordingSession) void {
        @memset(self.exit_def_bits, 0);
        for (self.reg_map[0..self.exit_undo_stamp.len], 0..) |s, slot| {
            if (s.state == .def) self.exit_def_bits[slot / 64] |= @as(u64, 1) << @intCast(slot % 64);
        }
    }

    /// Doc 56 §4.2: the current bytecode is about to rebind anchor-window
    /// slot `abs`. While its boundary snapshot is pending, save the slot's
    /// boundary binding (first write per slot only) so the lazy commit still
    /// sees the state before this bytecode. O(1), no allocation.
    fn noteSlotWrite(self: *RecordingSession, abs: usize) void {
        // The capture state is (re)built at this recording's first boundary
        // (`prepareExitCapture` recomputes the def bits from `reg_map`), so
        // Before the first boundary there is nothing to do.
        if (self.cur_ord == 0 or abs >= self.exit_undo_stamp.len) return;
        self.exit_def_bits[abs / 64] |= @as(u64, 1) << @intCast(abs % 64);
        if (!self.exit_snap_pending) return;
        if (self.exit_undo_stamp[abs] == self.exit_seq) return;
        self.exit_undo_stamp[abs] = self.exit_seq;
        self.exit_undo_prev[abs] = self.reg_map[abs];
    }

    /// Doc 56 §4.2: build and commit the current bytecode's boundary
    /// snapshot (idempotent; no-op when nothing is pending): the `.def`
    /// anchor-window slots at the boundary that tier-0 may still READ from
    /// the resume pc (`Proto.reg_live`, the `snap_usedef` analogue).
    /// `.undef`/`.input` slots are still coherent in the slab; dead `.def`
    /// slots are left stale on purpose — a snapshot ref is a `tropt`
    /// liveness root, so capturing a dead local would cost DCE in every
    /// trace. O(registers) per committed snapshot, as LuaJIT's
    /// `snapshot_slots`. The snapshot budget is fail-soft: over it, this and
    /// later exits simply have no snapshot and stay non-attachable — never
    /// an abort (doc 56 §4.2 "Budgets").
    fn commitExitSnap(self: *RecordingSession) std.mem.Allocator.Error!void {
        if (!self.exit_snap_pending) return;
        self.exit_snap_pending = false;
        const rpc = self.exit_resume_pc;
        if (self.kind == .glue or self.exit_depth != 0 or self.exit_top != 0) {
            self.exit_snap_by_ord.items[self.cur_ord] = try self.captureFrameRecord(rpc, false, null);
            return;
        }
        const n = self.root_num_registers;
        // Doc 61 §5 (site 3): only a maskable proto may leave dead slots
        // stale, since only its frames are masked by the collector. Any
        // other proto records every `.def` slot.
        const proto = self.anchor.proto;
        const live_row: ?[]const u64 = if (proto.maskable) proto.reg_live.row(rpc) else null;
        // Candidates: slots `.def` NOW and live at the resume pc, ascending.
        // A slot this bytecode rebound reads its saved BOUNDARY binding; one
        // that was not `.def` at the boundary is skipped (writes only ever
        // make a slot `.def`, so every boundary-`.def` slot is `.def` now).
        var len: u16 = 0;
        for (self.exit_def_bits[0..(@as(usize, n) + 63) / 64], 0..) |d, wi| {
            var m = d & if (live_row) |row| row[wi] else ~@as(u64, 0);
            while (m != 0) : (m &= m - 1) {
                const slot: usize = wi * 64 + @ctz(m);
                if (slot >= n) break;
                const s = if (self.exit_undo_stamp[slot] == self.exit_seq) self.exit_undo_prev[slot] else self.reg_map[slot];
                if (s.state != .def) continue;
                self.snap_scratch[len] = .{ .slot = @intCast(slot), .ref = try self.peelRecordRef(slot, s.ref, true) };
                len += 1;
            }
        }
        const idx = self.snap_builder.addSparse(rpc, n, self.snap_scratch[0..len]) catch |e| switch (e) {
            error.SnapshotLimit => {
                self.exit_snap_exhausted = true;
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.exit_snap_by_ord.items[self.cur_ord] = idx;
    }

    fn exitRoot(self: *const RecordingSession, pops: u8) trace_snapshot.Survivor {
        return .resolve(self.anchor.proto, self.glue_reserved_shift, self.glue_avail_pops[0..pops]);
    }

    /// F1: sparse writes across the frozen stack. Iterate the definition
    /// bitmap, not every register; only the innermost numeric-for can have
    /// a post-state override, relative to that frame's window.
    fn captureFrameRecord(self: *RecordingSession, pc: u32, post: bool, extra: ?trace_snapshot.SnapshotSlot) std.mem.Allocator.Error!trace_ir.SnapIdx {
        const stack = self.exit_frames[0..self.exit_depth];
        const root = self.exitRoot(self.exit_pops);
        const leaf = root.leaf(stack);
        const base = leaf.base;
        const nreg = leaf.proto.num_registers;
        if (pc >= leaf.proto.code.len) return 0;
        const top = if (post) 0 else self.exit_top;
        const end = base + @max(nreg, top -| 1);
        var len: usize = 0;
        const first = root.base / 64;
        for (self.exit_def_bits[first..(end + 63) / 64], first..) |bits, wi| {
            var mask = bits;
            if (extra) |x| {
                const abs = base + x.slot;
                if (abs / 64 == wi) mask |= @as(u64, 1) << @intCast(abs % 64);
            }
            while (mask != 0) : (mask &= mask - 1) {
                const abs = wi * 64 + @ctz(mask);
                if (abs >= end) break;
                const slot: u16 = @intCast(abs);
                if (!trace_snapshot.recordSlotLive(root, stack, pc, slot)) continue;
                const ref = if (extra != null and abs == base + extra.?.slot) extra.?.ref else blk: {
                    const binding = if (!post and self.exit_undo_stamp[abs] == self.exit_seq) self.exit_undo_prev[abs] else self.reg_map[abs];
                    if (binding.state != .def) continue;
                    break :blk try self.peelRecordRef(abs, binding.ref, !post);
                };
                self.snap_scratch[len] = .{ .slot = slot, .ref = ref };
                len += 1;
            }
        }
        const si = self.snap_builder.addBoundary(pc, nreg, self.snap_scratch[0..len], post, stack, top) catch |e| switch (e) {
            error.SnapshotLimit => {
                self.exit_snap_exhausted = true;
                return 0;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.snap_builder.records.items[si - 1].pops = self.exit_pops;
        return si;
    }

    /// Doc 89 §6.6: commit a POST record for the exit just emitted — the state
    /// after the current bytecode's register writes so far, resuming at
    /// `rpc`: the `.def` anchor-window slots NOW (not through the undo log),
    /// live at `rpc` under the same doc 61 rule as `commitExitSnap`, with
    /// `extra` naming one more slot's value (a write tier-0 makes on that
    /// path that the recording has not bound yet). Returns the one-based
    /// record, or 0 when the budget refuses it (the exit then has no record
    /// and the trace is not commit-eligible). O(words + captured slots).
    fn addPostExitSnap(self: *RecordingSession, rpc: u32, extra: ?trace_snapshot.SnapshotSlot) std.mem.Allocator.Error!trace_ir.SnapIdx {
        if (self.kind == .glue or self.exit_depth != 0) return self.captureFrameRecord(rpc, true, extra);
        const n = self.root_num_registers;
        const proto = self.anchor.proto;
        const live_row: ?[]const u64 = if (proto.maskable) proto.reg_live.row(rpc) else null;
        const extra_live = if (extra) |x| live_row == null or (live_row.?[x.slot / 64] >> @intCast(x.slot % 64)) & 1 != 0 else false;
        var len: u16 = 0;
        for (self.exit_def_bits[0..(@as(usize, n) + 63) / 64], 0..) |d, wi| {
            var m = d & if (live_row) |row| row[wi] else ~@as(u64, 0);
            if (extra_live) {
                const x = extra.?;
                if (x.slot / 64 == wi) m |= @as(u64, 1) << @intCast(x.slot % 64);
            }
            while (m != 0) : (m &= m - 1) {
                const slot: usize = wi * 64 + @ctz(m);
                if (slot >= n) break;
                if (extra_live and slot == extra.?.slot) {
                    self.snap_scratch[len] = extra.?;
                    len += 1;
                    continue;
                }
                const s = self.reg_map[slot];
                if (s.state != .def) continue;
                // The exit is already in the stream: a φ created now would
                // follow it (`peelRecordRef`).
                self.snap_scratch[len] = .{ .slot = @intCast(slot), .ref = try self.peelRecordRef(slot, s.ref, false) };
                len += 1;
            }
        }
        return self.snap_builder.addSparseExt(rpc, n, self.snap_scratch[0..len], true) catch |e| switch (e) {
            error.SnapshotLimit => 0,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    /// Doc 89 §6.14: the ref an exit record names for anchor-window slot
    /// `slot`, whose boundary binding is `ref`. Outside a peel's body pass
    /// that is `ref`. Inside it, a slot still bound to its iteration-1 value
    /// holds that value only on the second trip: from the third on it holds
    /// the previous trip's. That is the slot's internal φ, so the record
    /// names it, creating it as a body read would (`refOfAbs`) when the
    /// body has not touched the slot yet. This is LuaJIT's discipline: a
    /// snapshot taken in the loop body names the PHI, never the pre-roll
    /// ref.
    ///
    /// The φ must precede the exit: tier-1a gives an internal φ its init
    /// when the first body pass reaches it (`irinterp`'s `completed == 0`
    /// arm), so a φ after the exit would be unset when that exit restores.
    /// `commitExitSnap` runs inside `emit`, before the exit is appended,
    /// and passes `may_create`. A post record (`addPostExitSnap`) is built
    /// after its exit, and a slot this bytecode already wrote (`rebound`
    /// with no φ) has no φ to name: both keep the iteration-1 binding,
    /// which is exact while the body leaves the slot alone (then the slot
    /// is constant from iteration 1 on), and `finishPeel` checks that.
    fn peelRecordRef(self: *RecordingSession, slot: usize, ref: Ref, may_create: bool) std.mem.Allocator.Error!Ref {
        const p = &(self.peel orelse return ref);
        if (slot >= p.slots.len) return ref;
        const ps = &p.slots[slot];
        if (ps.state != .def or ps.ref != ref) return ref;
        if (ps.rebound or !may_create) {
            ps.record_named = true;
            return ref;
        }
        return self.peelPhi(slot, ps);
    }

    /// Doc 39: create anchor-window slot `abs`'s internal φ (`a` = its
    /// iteration-1 ref, `b` patched by `finishPeel`) and rebind the slot to
    /// it. Not a write (no `noteSlotWrite`): no body bytecode has written
    /// the slot yet (`!rebound`), so the φ IS its value at the current
    /// bytecode's boundary on every trip. The slot is `.def` already, so
    /// its def bit is set.
    fn peelPhi(self: *RecordingSession, abs: usize, ps: *PeelSlot) std.mem.Allocator.Error!Ref {
        std.debug.assert(!ps.rebound and ps.state == .def);
        const phi_ref = try self.emit(.{
            .op = .phi,
            .a = ps.ref,
            .b = 0, // patched by finishPeel
            .aux = PHI_INTERNAL,
            .ty = self.instrs.items[@intCast(ps.ref)].ty,
        });
        ps.rebound = true;
        ps.phi_ref = phi_ref;
        const s = &self.reg_map[abs];
        s.* = .{ .ref = phi_ref, .state = .def, .entry_kind = s.entry_kind };
        return phi_ref;
    }

    /// LuaJIT's `rec_for_loop` entry binding: a root anchored at a numeric
    /// `for` body starts with the visible variable `R[a+3]` equal to the index
    /// `R[a]` whenever the body never writes either (`forBodyKeepsAlias`):
    /// `for_prep` and the loop's own `for_loop` copy one into the other, and
    /// any other arrival (a loop whose header is the body's first
    /// instruction) comes from inside the body. So the visible variable's
    /// entry value is
    /// the index's ref, carrying the type proof the index gets, instead of a
    /// slot_load of its own. `.input`, not `.def`: the binding is not a
    /// write, so it adds no φ and no back-edge store. The trace records the
    /// pair (`TraceCode.for_alias`, from `entry_state`), so native code can
    /// keep the two in one home.
    fn bindEntry(self: *RecordingSession) !void {
        if (self.kind != .root or self.inline_depth != 0) return;
        const pc = self.anchor.pc;
        const code = self.anchor.proto.code;
        if (pc == 0 or pc > code.len) return;
        const prep = code[pc - 1];
        if (prep.op != .for_prep) return;
        const vis: usize = @as(usize, prep.a) + 3;
        if (vis >= self.anchor_num_registers) return;
        if (!forBodyKeepsAlias(code, pc - 1)) return;
        std.debug.assert(self.reg_map[vis].state == .undef);
        const idx = try self.refOf(prep.a);
        self.reg_map[vis] = .{ .ref = idx, .state = .input };
        self.entry_state = .for_alias;
    }

    /// Whether no instruction in the body of the numeric `for` whose
    /// `for_prep` is at `prep_pc` may write its index or its visible
    /// variable (`bc_liveness.mayWrite`, which over-approximates). Then the
    /// two are equal at every pc of the body's first instruction: the `for`
    /// sets them equal on both its own arrivals, and nothing outside a block
    /// jumps into it (Lua's `goto` cannot either). The source cannot assign
    /// them (doc 76 D6), so this refuses only bytecode the compiler does not
    /// emit; it runs once a recording, O(body) as recording one iteration
    /// is.
    pub fn forBodyKeepsAlias(code: []const bytecode.Instr, prep_pc: u32) bool {
        const body: u32 = prep_pc + 1;
        const loop_pc: i64 = @as(i64, body) + code[prep_pc].aux;
        if (loop_pc < body or loop_pc >= code.len or code[@intCast(loop_pc)].op != .for_loop) return false;
        const index = code[prep_pc].a;
        var p: u32 = body;
        while (p < loop_pc) : (p += 1) {
            if (bc_liveness.mayWrite(code[p], p, code.len, index) or
                bc_liveness.mayWrite(code[p], p, code.len, index + 3)) return false;
        }
        return true;
    }

    pub fn recordOne(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, pc: u32, resolved: Value) error{OutOfMemory}!void {
        // Doc 27: the multret shadow is visible to exactly one instruction — the
        // designated consumer immediately after its producer, mirroring tier-0's
        // `reg_top_pending` scope. Stash and clear before dispatch; only the
        // consumer arms (`recCall`/`recBuiltin`/`recReturn`) receive the stash,
        // and only producer arms re-set the field (on success).
        const multret = self.multret_top;
        self.multret_top = null;
        switch (instr.op) {
            // loads & moves — define the destination, no guards.
            .load_nil => self.setReg(instr.a, try self.konst(Value.nil())),
            .load_bool => self.setReg(instr.a, try self.konst(Value.boolean(instr.b != 0))),
            .load_int => self.setReg(instr.a, try self.konst(Value.int(instr.aux))),
            .load_const => self.setReg(instr.a, try self.konst(proto.constants[instr.b])),
            .move => self.setReg(instr.a, try self.refOf(instr.b)),

            // arithmetic / bitwise / unary.
            // Doc 66 P3: the constant forms are the register forms with the
            // constant operand's `konst` in the register's place.
            .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar,
            .add_rk, .sub_rk, .mul_rk, .div_rk, .mod_rk, .idiv_rk, .pow_rk,
            .add_kr, .sub_kr, .mul_kr, .div_kr, .mod_kr, .idiv_kr, .pow_kr,
            .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk,
            => try self.recArithInstr(instr, regs, proto),
            .neg => try self.recNeg(instr, regs, proto),
            .not => try self.recNot(instr, regs),
            .bnot => try self.recBnot(instr, regs, proto),

            // comparisons (gt/ge normalise to lt/le with swapped operands).
            .eq, .ne, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => try self.recEq(if (bytecode.eqFormOf(instr.op).?.negate) .ne else .eq, eqFrameOf(instr, proto), regs),
            .lt => try self.recCompare(.lt, false, instr, regs, proto),
            .le => try self.recCompare(.le, false, instr, regs, proto),
            .gt => try self.recCompare(.lt, true, instr, regs, proto),
            .ge => try self.recCompare(.le, true, instr, regs, proto),

            // control flow.
            // Doc 58: a `jmp` records nothing. Every jump is now straight-line
            // control flow in the trace — the two backward ones are loop
            // closers, and the loop's iteration is owned by its marker below
            // (LuaJIT's `BC_JMP`, which only shrinks `maxslot`).
            .jmp => {},
            // Doc 58: the loop marker is where a nested `while`/`repeat` is
            // entered, so it carries the linking decision the backward `jmp`
            // used to (LuaJIT `rec_loop_jit` on `JLOOP` / `rec_loop_interp` on
            // `LOOP`): link to the inner root at its header, unroll it, or
            // abort LINNER. Otherwise it records nothing.
            .loop => try self.recLoopLink(instr, regs, proto, pc),
            .jmp_if_false, .jmp_if_true => try self.recBranch(instr, regs, proto, pc),
            .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => try self.recCmpBranch(instr, regs, proto, pc),
            .for_loop => try self.recForLoop(instr, regs, pc),
            // Doc 30 c4: the generic-for back-edge — mirrors the CONTINUE
            // direction (first loop var non-nil → publish it as ctrl).
            .tfor_loop => try self.recTForLoop(instr, regs, proto, pc),
            // Doc 76 §6, doc 77 §8: a to-be-closed value that is nil or
            // false needs no `__close` (a generic `for`'s closing value,
            // nearly always) and is pinned so. A closable one is proved
            // closable at `tbc`, and each `close` calls its `__close` as an
            // inlined handler (`recCloseStage`).
            .tbc => _ = try self.recTbc(instr.a, regs),
            .close => _ = try self.recCloseStage(proto, pc - 1, instr.a, std.math.maxInt(u16), regs),
            // `tbc` of the closing value as it moves down, then the jump,
            // which records nothing (as `jmp`).
            .tfor_prep => if (try self.recTbc(instr.a + 4, regs))
                self.setReg(instr.a, try self.refOf(instr.a + 4)),
            // Nested-loop trace linking (doc 15, Phase 2). A continuation recording
            // re-reaching an inner numeric-`for`'s `for_prep` whose loop header
            // already has a root trace records `for_prep`'s pre-decrement and closes
            // with a `.link` to that root, instead of unrolling the inner loop.
            // When no inner root exists yet (or the shape isn't linkable), this falls
            // back to the historical LINNER abort (`.nyi_opcode`) — byte-identical to
            // before — so the inner loop spawns its own root first.
            .for_prep => try self.recForPrepLink(instr, regs, proto, pc),

            // Cross-frame tracing: inline a Lua callee's body straight into the
            // trace (LuaJIT-style `lj_record_call`/`lj_record_ret`). A host
            // (`native`) call stays a trace barrier unless it carries a
            // `RecordedBuiltin` tag; anything we can't inline (vararg, `__call`,
            // too deep) aborts cleanly and tier-0 owns the loop. Dynamic multret
            // windows resolve against the one-instruction `multret` shadow
            // (doc 27) instead of aborting.
            .call => try self.recCall(instr, regs, proto, multret),
            .itern => try self.recItern(instr, regs, proto, multret),
            .ret, .ret_close => try self.recRet(instr, regs, proto, pc, multret),
            // `.halt` ends the top-level chunk; never a return from an inlined
            // callee. Always a barrier.
            .halt => self.abort(.cross_frame),

            // Table read `t[k]`: an INTEGER key takes the lane-aware packed-array
            // path (Phase B; in-bounds dense narrow-lane slot only); a constant
            // STRING key takes the hash-field path (doc 11, `obj.field`); anything
            // else aborts cleanly. The key type is observed at record time.
            // `#R[b]` (doc 23 D3 / doc 24 D4): a table records through the
            // guarded `alen` producer; a konst string folds to its `cp_len`
            // (code points — the `#s` semantic, deliberately distinct from
            // `rawlen`'s bytes). A NON-konst string records through the pure
            // `slen` producer: when its producing op already proves stringness
            // (`tostr_*` — proven by construction), `slen` rides bare; an
            // *observed* string (a loaded slot / hash load) pins first with
            // `guard_string`.
            .len => {
                const v = regs.get(instr.b);
                if (v.isHeap() and v.heapType() == .table) {
                    try self.recAlenShape(instr.a, instr.b, .b, regs, false, proto);
                } else if (Bytes.asBytes(v) != null) {
                    const r = try self.refOf(instr.b);
                    try self.guardBytes(r, .b);
                    self.setReg(instr.a, try self.emit(.{ .op = .blen, .a = r, .ty = .int }));
                } else if (v.isHeap() and v.heapType() == .string) {
                    const rstr = try self.refOf(instr.b);
                    if (self.konstValueOf(rstr)) |kv| {
                        if (!kv.isHeap() or kv.heapType() != .string) return self.abort(.nyi_opcode);
                        const s = string_mod.String.fromHeader(kv.asHeap());
                        self.setReg(instr.a, try self.konst(Value.int(@intCast(s.cp_len))));
                    } else {
                        const proven = self.isProvenStringRef(rstr);
                        // Emitted raw; tropt's guard dedup (GuardKey) drops an
                        // exact duplicate — same discipline as `guard_table`.
                        if (!proven)
                            self.stampProv(try self.emit(.{ .op = .guard_string, .a = rstr }), .operand_type, .b, .neutral);
                        const r = try self.emit(.{ .op = .slen, .a = rstr, .ty = .int });
                        self.setReg(instr.a, r);
                    }
                } else return self.abort(.nyi_opcode);
            },

            // NUMBER covers the integral-float key (`v[j]` with `j` from float
            // division) — `recArrayGet` narrows it via `keyRefNarrowed` or aborts
            // `.bad_type` for a fractional float, same net abort as before.
            .get_index => if (regs.get(instr.c).isNumber())
                try self.recArrayGet(instr, regs, proto)
            else if (isStringKey(regs.get(instr.c)))
                try self.recHashGet(instr, regs, proto)
            else blk: {
                self.dbg("bad_type get_index dispatch: isInt={} isFloat={} isNil={} isHeap={} pc={d}", .{ regs.get(instr.c).isInt(), regs.get(instr.c).isFloat(), regs.get(instr.c).isNil(), regs.get(instr.c).isHeap(), self.cur_pc });
                break :blk self.abort(.bad_type);
            },

            // Table write `t[k]=v`: INTEGER key → packed-array write (Phase B,
            // in-bounds in-lane, C1 deopt-replay rule); constant STRING key →
            // hash-field write (doc 11, present-key overwrite only); else abort.
            .set_index => if (regs.get(instr.b).isNumber())
                try self.recArraySet(instr, regs, proto)
            else if (isStringKey(regs.get(instr.b)))
                try self.recHashSet(instr, regs, proto)
            else
                try self.recPreciseTset(regs, .{ .tab = instr.a, .key = .{ .reg = instr.b }, .val = instr.c, .tab_od = .a, .key_od = .b, .val_od = .c, .frame_proto = proto }, .bad_type),

            // Doc 66 P2: the constant-key forms are the string-key shapes with
            // the key taken from the proto's constants.
            .get_field => try self.hashGetShape(regs, .{ .dst = instr.a, .tab = instr.b, .key = .{ .konst = proto.constants[instr.c] }, .tab_od = .b, .key_od = .c, .frame_proto = proto }),
            .set_field => try self.hashSetShape(regs, .{ .tab = instr.a, .key = .{ .konst = proto.constants[instr.b] }, .val = instr.c, .tab_od = .a, .key_od = .b, .val_od = .c, .frame_proto = proto }),

            // Fused two-level access `a[i][j]` / `a[i][j]=v` (doc 14, Phase 8). A
            // grid records as a cell access ONLY when it has an int or f64
            // element lane and the access is a present, in-bounds, in-lane cell
            // — exactly the shape the grid native/oracle path models; a
            // grow/widen store aborts to tier-0, which reshapes. A read or a
            // store on a plain nested table records as the read and the read
            // or store it is (`recIndex2Get`, `recIndex2Set`).
            .get_index2 => try self.recIndex2Get(instr, regs, proto),
            .set_index2 => try self.recIndex2Set(instr, regs, proto),

            // Cluster sub-lever 1: a callee (or any loop-invariant value) reached
            // through an UPVALUE or GLOBAL. The executor cannot read these (no
            // `*Vm`, no closure), so we snapshot the loop-invariant value into a
            // dead slab slot above the anchor window (`slot_load` from a synthetic
            // input slot the dispatch loop re-seeds each entry) and — when it is a
            // function — pin its identity with `guard_func`. `set_global` stays an
            // abort (not in this switch): a write in the traced region would make
            // the snapshot stale, so such loops keep running on tier-0.
            // `set_upval` records since doc 43 P5 (closed cells, scalar values)
            // — see `recSetUpval`; the snapshot-staleness concern is enforced by
            // `snapshot_read_cells` + the `.upvalue_mutable` memo/retry.
            .get_upval => try self.recInputGet(.upvalue, instr.a, instr.b, resolved, proto, regs),
            .get_global => try self.recInputGet(.global, instr.a, instr.b, resolved, proto, regs),
            // Doc 81 §7: a store into the globals table (`recSetGlobal`).
            .set_global => try self.recSetGlobal(instr, regs, proto),
            // Doc 43 P5: a write through a CLOSED upvalue cell records as
            // `uref`/`ustore` (scalar values only in v1); everything else —
            // open cells, heap values, snapshot-staled reads — aborts, and the
            // `.upvalue_mutable` abort memoizes the anchor so the retry routes
            // its reads through `uload` and the store can record.
            .set_upval => try self.recSetUpval(instr, regs),

            // Doc 45 D2: table construction needs per-bytecode precise deopt
            // to record (the constructed table is visible mid-episode, so
            // entry replay would double-construct). A non-precise candidate
            // cancels with `.needs_precise` — memoized + counter re-armed, so
            // the retry arms in precise mode from the first instruction.
            // Doc 45 D3 (increment 5): the precise retry records `tnew` —
            // routed through `emitAlloc` so the body's `guard_gc` bound
            // covers its object ID, and snapshot-stamped like every precise
            // body op so an OOM exits `.raise` at exactly this
            // bytecode (finalize rejects a snap-less `tnew`,
            // `requiresPreciseSnapshot`). The produced ref IS the fresh
            // table of the current iteration; no operands, never reused.
            .set_list => try self.recSetList(instr, regs),
            .new_table => {
                if (self.kind == .glue) return self.abort(.nyi_opcode);
                if (!self.precise) return self.abort(.needs_precise);
                self.setReg(instr.a, try self.emitAlloc(.{ .op = .tnew, .ty = .heap, .aux = instr.c }));
            },

            // Doc 82 §5: a template's per-hole conversion and its one join.
            .tostr => try self.recTostr(instr, regs, proto),
            .interp => try self.recInterp(instr, regs),
            .concat => try self.recConcat(instr, regs, proto),

            // closures, concat, for_prep, len, …: each pulls in heap-effect
            // / cross-frame / invalidation machinery that is later work. Abort
            // cleanly.
            else => self.abort(.nyi_opcode),
        }
    }

    /// `tostr a` (doc 82 §5): `R[a]` becomes its string form in place. A
    /// string is itself (as tier-0's `opTostr` leaves it; the join pins it).
    /// A number records `tostr_int`/`tostr_num` through `emitAlloc`, the
    /// intern `tostring(n)` makes, so the id stream is tier-0's; a pinned
    /// nil/bool folds to its already-interned rendering. Anything else (a
    /// table, whose `__tostring` or `table: 0x..` rendering needs the VM)
    /// aborts, and tier-0 owns the loop.
    fn recTostr(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        const slot: u16 = instr.a;
        const v = regs.get(slot);
        if (v.isHeap()) return switch (v.heapType()) {
            .string => {},
            .table => self.recTostrHandler(instr, regs, proto, v),
            else => self.abort(.host_barrier),
        };
        if (v.isRowView()) return self.abort(.host_barrier);
        try self.recTostrScalar(slot, v);
    }

    /// `tostr` of a table whose metatable carries a Lua-closure `__tostring`
    /// (doc 82 §5, doc 89 §6.18): tier 0 calls `handler(t)` in a `.finish_op`
    /// frame (`pushMetaFrame`) at its window end, so the recording does what
    /// every other metamethod call does: the receiver is typed
    /// (`metaReceiver`: `guard_table`, which a `load_meta` needs), the
    /// handler is loaded from the metatable (`loadMetaField`) and pinned by
    /// `guard_func`, and the frame is pushed with that closure ref as its
    /// callee (`recMetaCall`), so the handler's upvalue reads go through the
    /// closure it really is. The frame is a `tostr_answer` one, so
    /// `recRet` converts its answer the way `tostringAnswer` does. A deopt
    /// anywhere inside re-runs the iteration in tier-0 (the coarse model), so
    /// the handler never runs twice: nothing it does is on the trace until
    /// the whole iteration commits. Precise recordings never inline. No
    /// handler (the `table: 0x..` rendering) or a native one stays with
    /// tier 0.
    fn recTostrHandler(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, v: Value) !void {
        _ = regs;
        if (self.pending_link_close != null or self.precise) return self.abort(.nyi_opcode);
        const tref = try self.refOf(instr.a);
        const mt = (try self.metaReceiver(tref, v, "__tostring", .a, instr.a)) orelse return self.abort(.bad_type);
        return self.recMetaCall(proto, tref, mt, "__tostring", &.{tref}, .a, .{});
    }

    /// The `ret` of a `tostr_answer` frame: `tostringAnswer` on the returned
    /// value. A string stays (pinned), a number is converted, and anything
    /// else (or no value) raises in tier-0, so the recording aborts and
    /// tier-0 owns it.
    fn recTostrAnswer(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b == 0 or instr.b == bytecode.all_results) return self.abort(.cross_frame);
        const v = regs.get(instr.a);
        if (v.isNumber()) return self.recTostrScalar(instr.a, v);
        if (!v.isHeap() or v.heapType() != .string) return self.abort(.bad_type);
        _ = (try self.stringArgRef(instr.a, regs, .a)) orelse return;
    }

    /// A non-string, non-table `tostr` operand in `slot` (the current frame's
    /// register): nil/bool fold, numbers record the intern.
    fn recTostrScalar(self: *RecordingSession, slot: u16, v: Value) !void {
        const raw = try self.refOf(slot);
        const ref = (try self.pinPrim(raw, v, .a)) orelse raw;
        if (self.konstValueOf(ref)) |kv| {
            if (kv.isHeap() or kv.isRowView()) return self.abort(.bad_type);
            var buf: [128]u8 = undefined;
            var w = io.Writer.fixed(&buf);
            io.writeValue(&w, kv) catch unreachable; // scalars render in <32 bytes
            const kref = (try self.foldInternedStr(w.buffered())) orelse return self.abort(.bad_type);
            self.setReg(slot, kref);
            return;
        }
        if (!v.isNumber()) return self.abort(.bad_type);
        try self.guardNum(ref, v, .operand_type, .a);
        const op: IrOp = if (v.isInt()) .tostr_int else .tostr_num;
        self.setReg(slot, try self.emitAlloc(.{ .op = op, .a = ref, .ty = .heap }));
    }

    /// `interp a, b, c` (doc 82 §5): `R[a]` is the `c` strings in `R[b ..]`
    /// joined. Every part is pinned a string, then recorded as an `sjpart`
    /// (kept, in order) and one `sjoin` that interns the whole: the single
    /// intern tier-0's `Heap.internJoin` makes, with no intermediate strings.
    /// A template with more than `gc.join_max` parts is left to tier-0.
    fn recInterp(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        const n: u16 = instr.c;
        if (n == 0 or n > gc.join_max) return self.abort(.nyi_opcode);
        var refs: [gc.join_max]Ref = undefined;
        var k: u16 = 0;
        while (k < n) : (k += 1) {
            refs[k] = (try self.stringArgRef(instr.b + k, regs, .b)) orelse return;
        }
        // `sjpart` links nothing: it joins the body's allocating class without
        // adding to the bound `A` (only `sjoin`, one link, does).
        try self.ensureAllocGuard();
        var last: Ref = refs[0];
        k = 0;
        while (k < n) : (k += 1) {
            last = try self.emit(.{ .op = .sjpart, .a = refs[k], .b = try self.konst(Value.int(k)), .ty = .heap });
        }
        const count = try self.konst(Value.int(n));
        self.setReg(instr.a, try self.emitAlloc(.{ .op = .sjoin, .a = last, .b = count, .ty = .heap }));
    }

    /// `concat a, b, c` (`R[a] = R[b] .. R[c]`):
    /// - When both operands are concatable (string / int / float), guard each
    ///   operand's type and emit `sconcat` (single intern, zero intermediate
    ///   string allocation for numeric operands — identical to `Vm.concat`).
    /// - Otherwise dispatch `__concat` metamethod (first `lhs`, else `rhs`)
    ///   through `recMetaCall`, proving `lhs` has no `__concat` when falling
    ///   through to `rhs` (including `guard_absent` on `string_metatable` for
    ///   `string .. table`).
    fn recConcat(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        const vb = regs.get(instr.b);
        const vc = regs.get(instr.c);
        const b_ok = vb.isNumber() or isStringValue(vb);
        const c_ok = vc.isNumber() or isStringValue(vc);
        if (b_ok and c_ok) {
            const rb = try self.refOf(instr.b);
            const rc = try self.refOf(instr.c);
            if (isStringValue(vb)) {
                try self.pinString(rb, .b);
            } else {
                try self.guardNum(rb, vb, .operand_type, .b);
            }
            if (isStringValue(vc)) {
                try self.pinString(rc, .c);
            } else {
                try self.guardNum(rc, vc, .operand_type, .c);
            }
            const r = try self.emitAlloc(.{ .op = .sconcat, .a = rb, .b = rc, .ty = .heap });
            self.setReg(instr.a, r);
            return;
        }

        // Metamethod path (`__concat`).
        var rb = try self.refOf(instr.b);
        const rc = try self.refOf(instr.c);
        if (isTableValue(vb)) {
            if (try self.metaReceiver(rb, vb, "__concat", .b, instr.a)) |mt| {
                const args = [_]Ref{ rb, rc };
                return self.recMetaCall(proto, rb, mt, "__concat", &args, .b, .{});
            }
            if (!self.active) return;
        } else if (vb.isNumber()) {
            try self.guardNum(rb, vb, .operand_type, .b);
        } else if (vb.isNil() or vb.isBool()) {
            if (try self.pinPrim(rb, vb, .b)) |p| {
                rb = p;
            } else if (!self.boolTyped(rb)) {
                return self.abort(.bad_type);
            }
        } else if (isStringValue(vb)) {
            try self.pinString(rb, .b);
            const heap = self.context.heap orelse return self.abort(.bad_type);
            const smt_hdr = heap.string_metatable orelse return self.abort(.bad_type);
            const smt = table_mod.Table.fromHeader(smt_hdr);
            const key_ref = (try self.foldInternedStr("__concat")) orelse return self.abort(.has_metatable);
            if (!smt.get(self.konstValueOf(key_ref).?).isNil()) return self.abort(.has_metatable);
            const rsmt = (try self.stringMetatableRef()) orelse return;
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rsmt, .aux = metaAux(smt) | GUARD_TABLE_ALLOW_GRID }), .metamethod, .b, .neutral);
            if (try self.forwardPendingHashLoad(instr.a, rsmt, key_ref, smt_hdr)) return;
            self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rsmt, .b = key_ref }), .metamethod, .b, .neutral);
        } else {
            return self.abort(.bad_type);
        }

        if (isTableValue(vc)) {
            if (try self.metaReceiver(rc, vc, "__concat", .c, instr.a)) |mt| {
                const args = [_]Ref{ rb, rc };
                return self.recMetaCall(proto, rc, mt, "__concat", &args, .c, .{});
            }
            if (!self.active) return;
        }
        return self.abort(.bad_type);
    }

    // --- recording helpers -------------------------------------------------

    /// Append an IR instruction, returning its SSA ref (its index).
    /// For simple type-guard ops (`guard_int`, `guard_float`, `guard_number`,
    /// `guard_true`, `guard_false`), the current **post-increment resume/exit PC**
    /// (`rec.cur_pc`, = source-opcode PC + 1) is stored in `aux` so the executor
    /// can report which guard failed and chain to the exit PC. `guardExitPc` reads
    /// it back; `guardSourcePc` recovers the owning source opcode. Other ops keep
    /// their caller-set `aux`.
    pub fn emit(self: *RecordingSession, ins: IrInstr) !Ref {
        var ins_mut = ins;
        switch (ins_mut.op) {
            // `int_of_float` and `alen` are value-producing but also side-exit, so
            // they stamp their PC for exit-PC chaining like the type guards (their
            // `aux` is unused for anything else — the result kind is `.int`, the
            // operand is `a`).
            .guard_int, .guard_float, .guard_number, .guard_true, .guard_false, .int_of_float, .alen => {
                ins_mut.aux = @intCast(self.cur_pc);
            },
            // Doc 57: the primitive pins are type guards too, and so is doc
            // 63 §5.10.7's `guard_bool`.
            .guard_is_nil, .guard_is_false, .guard_is_true, .guard_bool => {
                ins_mut.aux = @intCast(self.cur_pc);
            },
            .guard_step_up, .guard_step_down, .guard_for_nov => ins_mut.aux = @intCast(self.cur_pc),
            else => {},
        }
        // Doc 56 §4.2: every op carries its bytecode's boundary ordinal
        // (dead metadata on ops that cannot exit); the bytecode's first
        // side exit (a guard or a typed load) commits the boundary snapshot
        // it will resume from.
        ins_mut.ord = self.cur_ord;
        // Doc 89 §6.6: with committed exits, EVERY exit site (not only the
        // side exits) commits its bytecode's boundary snapshot and names it
        // itself. A bytecode with no record (glue, budget, no eligible
        // boundary) leaves `snap == 0` on a body op, which finalize reads as
        // "not commit-eligible".
        // Doc 89 §6.17: a precise recording's exit sites do the same whatever
        // the switch says (it selects how an ORDINARY recording exits; a
        // precise one has no other way), and for it a body exit site without
        // a record fails the candidate. An op emitted before any boundary
        // exists (`cur_ord == 0`, `bindEntry`'s) stays an entry-state exit.
        // A host op exits through
        // its coherent record (`host_snap`).
        const committed_site = (self.options.committed_exits or self.precise) and trace_ir.isExitSiteOp(ins_mut.op);
        if (self.exit_snap_pending and (committed_site or trace_ir.isSideExitInstr(ins_mut))) try self.commitExitSnap();
        if (committed_site and self.cur_ord != 0)
            ins_mut.snap = if (self.host_snap != 0) self.host_snap else self.exit_snap_by_ord.items[self.cur_ord];
        const ref: Ref = @intCast(self.instrs.items.len);
        try self.instrs.append(self.gpa, ins_mut);
        // Grow the exit-provenance table in lockstep (A-i.1): one `null` per append,
        // so `exit_prov.items[ref]` is always addressable. Guard / fused-producer
        // sites overwrite their slot via `stampProv` (A-i.3); everything else stays
        // `null`. If this append OOMs, `emit` returns the error → the recording
        // aborts → `reset` clears both lists back to equal length, so a transient
        // length skew never outlives the failed recording.
        try self.exit_prov.append(self.gpa, null);
        return ref;
    }

    /// Emit an `.alloc`-kind op (doc 24 D4): ensures the body's single
    /// `guard_gc` entry guard exists — emitted lazily immediately before the
    /// FIRST `.alloc` op, which places it before *every* `.alloc` op. That is
    /// the only ordering the D3 soundness argument needs: any effects that
    /// precede it in the body (inline `astore`s) are already required to be
    /// header-replay-idempotent by the C1 discipline (every later guard can
    /// fail below them today), and a failing `guard_gc` means ZERO allocations
    /// were performed this iteration, so the D2 corollary's clean-replay
    /// premise holds at its exit. The guard's `aux` (the bound `A`) is a
    /// placeholder until `commit()` stamps the final `alloc_count`.
    pub fn emitAlloc(self: *RecordingSession, ins: IrInstr) !Ref {
        try self.ensureAllocGuard();
        self.alloc_count += 1;
        return self.emit(ins);
    }

    /// Doc 89 §6.12: the frame-room guard before an inlined push of the
    /// callee window `[callee_base_off, callee_base_off + nreg)`. Tier 0's
    /// push raises `StackOverflow` at the depth wall or the slab's end; the
    /// trace pushes no frame, so it checks both walls first, from the entry
    /// state: the frames pushed past the entry depth once this push is made
    /// (the inlined frames plus this one, less the ancestors a glue trace has
    /// popped) and the window's end above the entry base (a glue recording's
    /// `base_off` origin sits `glue_reserved_shift` below it). Emitted after
    /// the callee pin and before the push, so its exit, at the call
    /// bytecode, precedes every effect of the call. Every inlined push is
    /// one tier-0 frame: no native activation is ever inlined (`tostring()`
    /// with a Lua `__tostring` aborts, `recBTostring`).
    fn emitRoomGuard(self: *RecordingSession, callee_base_off: u32, nreg: u32) !void {
        const frames: i64 = @as(i64, self.inline_depth) + 1 - @as(i64, self.glue_pops_used);
        const end: i64 = @as(i64, callee_base_off) + nreg - @as(i64, self.glue_reserved_shift);
        const aux: trace_ir.RoomAux = .{
            .frames = @intCast(@max(frames, 0)),
            .extent = @intCast(@max(end, 0)),
        };
        _ = try self.emit(.{ .op = .guard_room, .aux = aux.encode() });
    }

    /// The body's one `guard_gc`, emitted before its first allocating op. An
    /// op that belongs to the allocating class but links nothing (`sjpart`)
    /// calls this and goes through `emit`, so it adds no allocation to the
    /// bound `A`. Doc 89 §6.17 P3: so does a host call (`recHostCall`), which
    /// can allocate or collect before the body's first `emitAlloc`.
    fn ensureAllocGuard(self: *RecordingSession) !void {
        if (self.guard_gc_ref == null) {
            self.guard_gc_ref = try self.emit(.{ .op = .guard_gc });
        }
    }

    /// Intern a constant into the trace's pool and emit a `konst` for it. A
    /// value seen before reuses its existing `konst` ref (and pool slot) — a
    /// `konst` is pure and operand-free, so sharing its ref is sound. This is
    /// what lets identical subexpressions (e.g. the two `i + 7` in
    /// `(i + 7) * (i + 7)`) end up with identical operand refs, so the
    /// optimizer's CSE can collapse them (see docs / TODO.md).
    pub fn konst(self: *RecordingSession, v: Value) !Ref {
        const key = recKonstKey(v);
        if (self.konst_map.get(key)) |existing| return existing;
        const idx: i32 = @intCast(self.consts.items.len);
        try self.consts.append(self.gpa, v);
        const ref = try self.emit(.{ .op = .konst, .aux = idx, .ty = obsTypeOf(v) });
        try self.konst_map.put(self.gpa, key, ref);
        return ref;
    }

    /// The SSA ref currently held by tier-0 register `slot`. The first read of a
    /// register emits a `slot_load` (a trace input) and records it in the entry
    /// snapshot.
    pub fn refOf(self: *RecordingSession, slot: u16) !Ref {
        // Translate the frame-relative `slot` into a `reg_map` index by the current
        // frame's absolute offset (0 for the anchor frame; cross-frame tracing
        // raises it inside an inlined callee). A `slot_load` is only ever emitted
        // for an anchor-frame slot: S1 pre-seeds every callee slot `.def` at the
        // inlining `.call`, so a callee index is never `.undef` here — the
        // executor's `slot_load aux` therefore always lands in `[0,
        // anchor_num_registers)`.
        return self.refOfAbs(self.base_off + slot);
    }

    /// The anchor-absolute-index body of `refOf` (doc 53): the open-upvalue
    /// slot canonicalization reads an ANCHOR-window slot from a depth>0
    /// context, which `refOf`'s frame-relative signature (it adds `base_off`)
    /// cannot express. Same lazy `slot_load` + peel-φ machinery either way.
    pub fn refOfAbs(self: *RecordingSession, abs: usize) !Ref {
        const s = &self.reg_map[abs];
        if (s.state != .undef) {
            // Doc 39: inside a peel's body pass, the first read of an
            // anchor-window slot iteration 1 DEFINED lazily creates the
            // internal φ carrying its steady state — `a` = the iteration-1
            // ref (a run-once value), `b` patched at close — and rebinds the
            // slot so every later consumer naturally uses the φ (φ-before-use
            // falls out of laziness; no operand rewrite pass exists). Slots
            // still `.input` at the marker (invariant reads) and slots the
            // body already wrote (`rebound`, incl. write-before-read — no
            // cross-iteration dataflow of their own) are referenced directly.
            if (self.peel) |*p| {
                if (abs < self.anchor_num_registers) {
                    const ps = &p.slots[abs];
                    if (!ps.rebound and ps.state == .def) {
                        ps.phi_read = true;
                        return self.peelPhi(abs, ps);
                    }
                    // A φ an earlier exit record created (doc 89 §6.14) is
                    // read now: from here on it is a genuine carried value.
                    if (ps.phi_ref) |pr| {
                        if (s.ref == pr) ps.phi_read = true;
                    }
                }
            }
            return s.ref;
        }
        const aux: i32 = @intCast(abs);
        const ref = try self.emit(.{ .op = .slot_load, .aux = aux, .ty = .unknown });
        try self.entry_slots.append(self.gpa, @intCast(abs));
        // A fresh `slot_load` resets `entry_kind` to `.none` by construction:
        // the slot was `.undef`, so no proof can have covered it yet.
        s.* = .{ .ref = ref, .state = .input };
        return ref;
    }

    /// Doc 39 Phase 0 (central capture, codex round-2 finding 11): a numeric
    /// type proof just covered `ref`. If `ref` is an anchor-window `slot_load`,
    /// stamp the slot's `entry_kind` — keyed off the *instruction* (a
    /// `slot_load` carries its absolute slot in `aux`), so the stamp works
    /// regardless of which proof route got here first, after the slot has been
    /// redefined, and even when `guarded_refs` dedup suppresses the guard's
    /// emission (the proof exists either way). First proof wins: the entry
    /// value has exactly one runtime kind per recording, so later proofs agree.
    pub fn noteEntryKind(self: *RecordingSession, ref: Ref, kind: EntryKind) void {
        const ins = self.instrs.items[@intCast(ref)];
        if (ins.op != .slot_load) return;
        const abs: usize = @intCast(ins.aux);
        // Synthetic input slots (upvalue/global/hash-cell snapshots) reuse the
        // `slot_load` op with `aux >= anchor_num_registers`; that aux is an
        // executor window index, NEVER a `reg_map` index — don't alias the
        // inlined-callee scratch the `reg_map` tail reserves.
        if (abs >= self.anchor_num_registers) return;
        const s = &self.reg_map[abs];
        if (s.entry_kind == .none) s.entry_kind = kind;
    }

    /// Doc 39: the lane-implied variant of `noteEntryKind` for the `guard_fits`
    /// proof route (emitted directly, not via `guard`). Fit implies type for the
    /// narrow lanes: the int store-shape lanes (`Lane.isInt`) prove the value
    /// int, `.f64` proves float; `.boolean`/`.value`/`.grid` prove no numeric
    /// kind and stamp nothing.
    pub fn noteEntryKindFromLane(self: *RecordingSession, ref: Ref, lane: arr.Lane) void {
        if (lane.isInt()) {
            self.noteEntryKind(ref, .int);
        } else if (lane == .f64) {
            self.noteEntryKind(ref, .float);
        }
    }

    /// Record that tier-0 register `slot` (in the current frame) now holds the
    /// value produced by `ref` (a loop-carried write — surfaces in the exit
    /// snapshot). Offset by `base_off` like `refOf`.
    pub fn setReg(self: *RecordingSession, slot: u16, ref: Ref) void {
        self.defineSlotAbs(self.base_off + slot, ref);
    }

    /// The single whole-`RegSlot` define: every write that replaces a slot's
    /// binding (`setReg`, inlined-callee seeding, return mapping) funnels here
    /// so that (a) `entry_kind` SURVIVES the write (doc 39 — `k = k/2` must not
    /// erase the evidence that `k` entered int; codex round-2 finding 2), and
    /// (b) an in-flight peel marks the slot `rebound` (a body write before any
    /// read means "no internal φ" — the write-before-read class).
    pub fn defineSlotAbs(self: *RecordingSession, abs: usize, ref: Ref) void {
        if (self.peel) |*p| {
            if (abs < self.anchor_num_registers) p.slots[abs].rebound = true;
        }
        self.noteSlotWrite(abs); // doc 56 §4.2: keep the boundary binding
        const s = &self.reg_map[abs];
        s.* = .{ .ref = ref, .state = .def, .entry_kind = s.entry_kind };
    }

    /// Whether tier-0 register `slot` was *read* during this recording (i.e. it is
    /// in the entry snapshot). Used by `commit()` as a safety net so the dead-
    /// temporary filter never drops a slot the trace actually consumed.
    pub fn readSlot(self: *const RecordingSession, slot: u16) bool {
        return std.mem.indexOfScalar(u16, self.entry_slots.items, slot) != null;
    }

    /// Stamp the exit provenance (doc 17, A-i.3) of the guard / fused-producer just
    /// emitted at emission index `ref` — the lockstep `exit_prov` slot already exists
    /// (appended by `emit`). The leaf is the currently-recording opcode:
    /// `source_proto_id = cur_proto_id`, `source_pc = cur_pc − 1` (`cur_pc` is the
    /// post-increment resume PC), with the live inline-path prefix. Behaviour-neutral:
    /// nothing reads `exit_prov` until Part A (A-ii).
    pub fn stampProv(self: *RecordingSession, ref: Ref, role: GuardRole, operand: OperandDesig, polarity: Polarity) void {
        self.exit_prov.items[ref] = .{
            .guard = .{
                .path = pathFromFrames(&self.frames, self.inline_depth),
                .inline_depth = self.inline_depth,
                .source_proto_id = self.cur_proto_id,
                // `cur_pc` is the post-increment resume PC (= source-opcode PC + 1), so the
                // owning guest opcode is `cur_pc − 1` (same convention as `guardSourcePc`).
                // In production `cur_pc ≥ 1` always; saturating subtraction is identical for
                // every real input and only maps the synthetic `pc = 0` test sentinel to 0
                // (which `guardSourcePc` likewise treats as "no loop-body guard PC").
                .source_pc = self.cur_pc -| 1,
                .role = role,
                .operand = operand,
                .polarity = polarity,
            },
        };
    }

    /// Emit a type guard for `ref` (deduplicated — an SSA value has one type). Stamps
    /// its provenance `(role, operand)` (A-i.3) only when it actually emits: a deduped
    /// guard (already covered) emits nothing, and the existing guard keeps its own
    /// stamp (the many-to-one static-slot → guard map, H-1c).
    pub fn guard(self: *RecordingSession, ref: Ref, op: IrOp, role: GuardRole, operand: OperandDesig) !void {
        // Doc 39: stamp the slot's proven entry kind BEFORE the dedup return —
        // the proof exists even when the guard emission is suppressed.
        switch (op) {
            .guard_int => self.noteEntryKind(ref, .int),
            .guard_float => self.noteEntryKind(ref, .float),
            else => {},
        }
        if (self.guarded_refs.contains(ref)) {
            self.dbg("guard-dedup: ref={d} op={s} ir_len={d}", .{ ref, @tagName(op), self.instrs.items.len });
            return;
        }
        const gref = try self.emit(.{ .op = op, .a = ref });
        try self.guarded_refs.put(self.gpa, ref, @intCast(gref));
        self.stampProv(gref, role, operand, .neutral);
    }

    /// Doc 57 §4.2: value-specialize an untyped nil/bool input (LuaJIT's typed
    /// SLOAD of `IRT_NIL`/`IRT_FALSE`/`IRT_TRUE`). Returns the konst ref that
    /// stands for `ref` from here on, or null when no pin applies:
    ///   * `v` is not nil/bool → null (numbers/heap keep their own paths);
    ///   * `ref` is already a konst → `ref`;
    ///   * `ref` is a `slot_load` or a `phi` (the untyped sources) → emit the
    ///     strict `guard_is_*` (deduped through `guarded_refs`, which
    ///     `peelRewind` already purges correctly — no second map) and return
    ///     the interned konst of `v`;
    ///   * any other producer → null: compares, `not`, bool-lane `aload`, bool
    ///     `hload`/`uload` are typed producers that stay dynamic `.bool`, and
    ///     value-lane loads keep today's behaviour.
    /// The register is NOT rebound: the slot stays `.input` (no φ, no
    /// writeback); later consumers of the same ref pin again and hit the dedup.
    /// Provenance is `(.operand_type, operand)` even at a branch: a pin failing
    /// there is not always the other CFG edge (`true` → a table stays truthy).
    pub fn pinPrim(self: *RecordingSession, ref: Ref, v: Value, operand: OperandDesig) !?Ref {
        const op = trace_ir.primPinOp(v) orelse return null;
        if (self.konstValueOf(ref) != null) return ref;
        switch (self.instrs.items[@intCast(ref)].op) {
            .slot_load, .phi => {},
            else => return null,
        }
        try self.guard(ref, op, .operand_type, operand);
        return try self.konst(v);
    }

    /// Doc 57: is `ref` statically a boolean on every run of the trace? A bool
    /// konst, or a producer whose result type is fixed: the compares and `not`
    /// (always a bool), a bool-LANE `aload`, and a bool `.value`-lane `aload`
    /// or `hload`/`uload` field (their fused tag check exits on drift — the
    /// `recHashSet` P1 discipline). `slot_load`/`phi` are never typed: a peel
    /// φ copies its init's `ty`, which proves nothing about the update.
    fn boolTyped(self: *const RecordingSession, ref: Ref) bool {
        if (self.konstValueOf(ref)) |kv| return kv.isBool();
        const ins = self.instrs.items[@intCast(ref)];
        if (trace_ir.opSpec(ins.op).result == .boolean) return true;
        return switch (ins.op) {
            .aload => ins.aux == @intFromEnum(arr.Lane.boolean) or
                (ins.aux == @intFromEnum(arr.Lane.value) and ins.ty == .boolean),
            .hload, .uload, .uvload, .kvload => ins.ty == .boolean,
            else => false,
        };
    }

    pub fn guardInt(self: *RecordingSession, ref: Ref, role: GuardRole, operand: OperandDesig) !void {
        try self.guard(ref, .guard_int, role, operand);
    }

    /// Doc 48: emit the `container_lane` `guard_lane` AND pin the observed
    /// table's deterministic identity (`GcHeader.id`) for widen-eviction.
    /// The pin is eviction metadata only — append failure (OOM) skips it,
    /// which at worst suppresses a future eviction of this trace.
    pub fn emitLaneGuardPinned(self: *RecordingSession, rtab: Ref, lane_ord: i32, od: OperandDesig, header: *const object.GcHeader) !void {
        const gref = try self.emit(.{ .op = .guard_lane, .a = rtab, .aux = lane_ord });
        self.stampProv(gref, .container_lane, od, .neutral);
        // Only slot_load-rooted guards get pins: `laneWidenedPast` resolves
        // the live table via guard_lane.a → slot_load.aux, so a pin on any
        // other root (e.g. an hloaded per-iteration table, doc 43 P3) could
        // never be consulted — don't capture it (codex round-2).
        if (self.instrs.items[rtab].op != .slot_load) return;
        self.lane_pins.append(self.gpa, .{ .guard_ref = @intCast(gref), .table_id = header.id }) catch {};
    }

    pub fn guardNum(self: *RecordingSession, ref: Ref, v: Value, role: GuardRole, operand: OperandDesig) !void {
        try self.guard(ref, if (v.isInt()) IrOp.guard_int else IrOp.guard_float, role, operand);
    }

    /// Pin a numeric `for`'s step direction (LuaJIT `rec_for_check`). The
    /// caller bakes the loop test's direction into the trace from the
    /// observed step, so a later entry with a step of the other sign must
    /// side-exit rather than run the wrong test. A constant step can't
    /// change sign and needs no guard. Returns whether the loop counts up.
    fn guardForStep(self: *RecordingSession, rstep: Ref, vstep: Value) !bool {
        const ascending = arith.forStepAscending(vstep);
        if (self.instrs.items[rstep].op != .konst) {
            const g = try self.emit(.{ .op = trace_ir.stepGuardOp(vstep), .a = rstep });
            self.stampProv(g, .step_sign, .a2, .neutral);
        }
        return ascending;
    }

    /// Record-time view of an array get/set KEY: the integer index tier-0's
    /// `table.normalizeKey` resolves the key to, or null when the access is hash
    /// territory (fractional float / non-number) and the caller must abort
    /// `.bad_type`. The SAME `value.floatAsExactInt` predicate underpins
    /// `normalizeKey`, tier-1a's `int_of_float`, and the native `cvttsd2si`
    /// round-trip, so all four agree bit-for-bit.
    pub fn keyIndexOf(vkey: Value) ?i64 {
        if (vkey.isInt()) return vkey.asInt();
        if (vkey.isFloat()) return value.floatAsExactInt(vkey.asFloat());
        return null;
    }

    /// Emit the int-typed key ref for an array get/set whose record-time key
    /// `keyIndexOf` already accepted. An int key type-guards as before
    /// (`guard_int`, dedup'd). An integral-FLOAT key — e.g. fft_bitreverse's
    /// `j`, made float by `k = k/2` float division — NARROWS: `guard_float` on
    /// the operand, then `int_of_float`, the same guarded float→int op the
    /// float-loop-limit specialization uses (all three tiers lower it; native
    /// requires exactly this dominating `guard_float`, nativegen.zig ~1522).
    /// This is the recorder mirror of tier-0's `normalizeKey` (LuaJIT:
    /// `lj_opt_narrow` index narrowing): a later NON-integral float at the same
    /// site side-exits `int_of_float` → tier-0 resumes with its exact hash-part
    /// semantics, so the fractional case is never on-trace, just not fast.
    pub fn keyRefNarrowed(self: *RecordingSession, key_reg: u16, operand: OperandDesig, vkey: Value) !Ref {
        const rkey = try self.refOf(key_reg);
        if (vkey.isInt()) {
            try self.guardInt(rkey, .key_type, operand);
            return rkey;
        }
        std.debug.assert(vkey.isFloat()); // caller gated on keyIndexOf != null
        try self.guard(rkey, .guard_float, .key_type, operand);
        const iof = try self.emit(.{ .op = .int_of_float, .a = rkey, .ty = .int });
        self.stampProv(iof, .key_int, operand, .neutral);
        return iof;
    }

    /// Doc 66 P3/P5: a binary instruction's slot frame (arithmetic, bitwise
    /// or equality). `lhs` and `rhs` are the operands in source order, each
    /// designated by the instruction field it lives in (`.b` for the
    /// register of a constant form, `.c` for its constant).
    pub const BinaryFrame = struct {
        dst: u16,
        lhs: Operand,
        rhs: Operand,
        lhs_od: OperandDesig,
        rhs_od: OperandDesig,
        /// The proto of the frame running the instruction, when it is one
        /// tier 0 finishes with a `.finish_op` frame (arithmetic and
        /// bitwise): the frame a metamethod handler is inlined above
        /// (`recBinaryMeta`, doc 77 Phase 4). Null for the other users.
        frame_proto: ?*const Proto = null,
    };

    pub fn arithFrameOf(instr: Instr, proto: *const Proto, shape: bytecode.ArithShape) BinaryFrame {
        return switch (shape) {
            .rr => .{ .dst = instr.a, .lhs = .{ .reg = instr.b }, .rhs = .{ .reg = instr.c }, .lhs_od = .b, .rhs_od = .c },
            .rk => .{ .dst = instr.a, .lhs = .{ .reg = instr.b }, .rhs = .{ .konst = proto.constants[instr.c] }, .lhs_od = .b, .rhs_od = .c },
            .kr => .{ .dst = instr.a, .lhs = .{ .konst = proto.constants[instr.c] }, .rhs = .{ .reg = instr.b }, .lhs_od = .c, .rhs_od = .b },
        };
    }

    /// Doc 66 P5: an equality's frame. A constant form's constant is always
    /// its right operand (the compiler moves a constant on the left there).
    pub fn eqFrameOf(instr: Instr, proto: *const Proto) BinaryFrame {
        const rhs: Operand = if (bytecode.eqConstant(instr, proto)) |k| .{ .konst = k } else .{ .reg = instr.c };
        return .{ .dst = instr.a, .lhs = .{ .reg = instr.b }, .rhs = rhs, .lhs_od = .b, .rhs_od = .c, .frame_proto = proto };
    }

    /// Record an arithmetic or bitwise instruction, any shape.
    fn recArithInstr(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        const f = bytecode.arithFormOf(instr.op).?;
        var fr = arithFrameOf(instr, proto, f.shape);
        fr.frame_proto = proto;
        switch (f.base) {
            .add => try self.recArith(.add, fr, regs),
            .sub => try self.recArith(.sub, fr, regs),
            .mul => try self.recArith(.mul, fr, regs),
            .div => try self.recArith(.div, fr, regs),
            .idiv => try self.recArith(.idiv, fr, regs),
            .mod => try self.recArith(.mod, fr, regs),
            .pow => try self.recArith(.pow, fr, regs),
            .band => try self.recBitwise(.band, fr, regs),
            .bor => try self.recBitwise(.bor, fr, regs),
            .bxor => try self.recBitwise(.bxor, fr, regs),
            .shl => try self.recBitwise(.shl, fr, regs),
            .shr => try self.recBitwise(.shr, fr, regs),
            .sar => try self.recBitwise(.sar, fr, regs),
            else => unreachable,
        }
    }

    pub fn recArith(self: *RecordingSession, op: IrOp, f: BinaryFrame, regs: RegWindow) !void {
        const vb = operandValue(regs, f.lhs);
        const vc = operandValue(regs, f.rhs);
        if (!vb.isNumber() or !vc.isNumber()) return self.recBinaryMeta(arithMetaName(op), f, vb, vc);
        const rb = try self.operandRef(f.lhs);
        const rc = try self.operandRef(f.rhs);
        try self.guardNum(rb, vb, .operand_type, f.lhs_od);
        try self.guardNum(rc, vc, .operand_type, f.rhs_od);
        const r = try self.emit(.{ .op = op, .a = rb, .b = rc, .ty = arithResultType(op, vb, vc) });
        self.setReg(f.dst, r);
    }

    pub fn recBitwise(self: *RecordingSession, op: IrOp, f: BinaryFrame, regs: RegWindow) !void {
        const vb = operandValue(regs, f.lhs);
        const vc = operandValue(regs, f.rhs);
        if (isTableValue(vb) or isTableValue(vc)) return self.recBinaryMeta(arithMetaName(op), f, vb, vc);
        if (!vb.isInt() or !vc.isInt()) return self.abort(.bad_type);
        const rb = try self.operandRef(f.lhs);
        const rc = try self.operandRef(f.rhs);
        try self.guardInt(rb, .operand_type, f.lhs_od);
        try self.guardInt(rc, .operand_type, f.rhs_od);
        const r = try self.emit(.{ .op = op, .a = rb, .b = rc, .ty = .int });
        self.setReg(f.dst, r);
    }

    /// The metamethod tier 0 calls for IR arithmetic or bitwise `op` on a
    /// non-number operand: `"__" ++` the operator's name
    /// (`arithGeneric`).
    fn arithMetaName(op: IrOp) []const u8 {
        return switch (op) {
            .add => "__add",
            .sub => "__sub",
            .mul => "__mul",
            .div => "__div",
            .idiv => "__idiv",
            .mod => "__mod",
            .pow => "__pow",
            .band => "__band",
            .bor => "__bor",
            .bxor => "__bxor",
            .shl => "__shl",
            .shr => "__shr",
            .sar => "__sar",
            else => unreachable,
        };
    }

    fn isTableValue(v: Value) bool {
        return v.isHeap() and v.heapType() == .table;
    }

    /// Doc 77 Phase 4: a binary operator tier 0 hands to metamethod `name`
    /// (`binMeta`): the first operand's handler, else the second's, called
    /// as `h(a, b)` in source order, its first result to `f.dst`. Recorded
    /// when each operand is a number or a table and the handler is a Lua
    /// function (`recMetaCall`), so the instruction has a frame. The first
    /// operand's choice is proved either way: a table's handler is loaded
    /// and pinned, or its absence proved (`guard_table` with no metatable
    /// allowed, or `guardNoMetamethod`); a number is pinned a number, since
    /// a table there would be asked first. Anything else stays with tier 0:
    /// a string operand (its metatable is the string library's), a native
    /// or callable-table handler, or no handler at all (tier 0 raises).
    fn recBinaryMeta(self: *RecordingSession, name: []const u8, f: BinaryFrame, vb: Value, vc: Value) !void {
        const fp = f.frame_proto orelse return self.abort(.bad_type);
        const a: MetaOperand = .{ .ref = try self.operandRef(f.lhs), .v = vb, .od = f.lhs_od };
        const b: MetaOperand = .{ .ref = try self.operandRef(f.rhs), .v = vc, .od = f.rhs_od };
        return self.recBinaryMetaCall(fp, name, a, b, f.dst);
    }

    /// One operand of a binary metamethod call, in the handler's argument
    /// order: its ref, its observed value and its designator.
    const MetaOperand = struct { ref: Ref, v: Value, od: OperandDesig };

    /// Doc 77 Phase 4: `binMeta` for operands `a` and `b`, already in the
    /// order tier 0 passes them (source order for arithmetic, relation
    /// order for `<`/`<=`): `a`'s handler `name`, else `b`'s, called as
    /// `h(a, b)`. `dst` is the instruction's result register, which the
    /// absence proofs name.
    /// Each operand is a number or a table; anything else stays with tier 0.
    /// `a`'s choice is proved either way: a table's handler is loaded and
    /// pinned or its absence proved (`metaReceiver`), and a number is
    /// pinned a number, since a table there would be asked first.
    fn recBinaryMetaCall(self: *RecordingSession, fp: *const Proto, name: []const u8, a: MetaOperand, b: MetaOperand, dst: u16) !void {
        if (!(a.v.isNumber() or isTableValue(a.v)) or !(b.v.isNumber() or isTableValue(b.v))) return self.abort(.bad_type);
        const args = [_]Ref{ a.ref, b.ref };
        for ([_]MetaOperand{ a, b }, 0..) |o, i| {
            if (isTableValue(o.v)) {
                if (try self.metaReceiver(o.ref, o.v, name, o.od, dst)) |mt|
                    return self.recMetaCall(fp, o.ref, mt, name, &args, o.od, .{});
                if (!self.active) return;
            } else if (i == 0) try self.guardNum(o.ref, o.v, .operand_type, o.od);
        }
        // Neither operand has the handler: tier 0 raises.
        return self.abort(.bad_type);
    }

    /// Doc 77 Phase 4: the table `v` (ref `r`) as the receiver of
    /// metamethod `name`: `guard_table`, then `metaHandlerOf`.
    fn metaReceiver(self: *RecordingSession, r: Ref, v: Value, name: []const u8, od: OperandDesig, dst: u16) !?*table_mod.Table {
        const tbl = try self.guardMetaTable(r, v, od);
        return self.metaHandlerOf(r, tbl, name, od, dst);
    }

    /// `guard_table` on the table `v` (ref `r`), allowing a metatable only
    /// when it has one (`metaAux`). Its table.
    fn guardMetaTable(self: *RecordingSession, r: Ref, v: Value, od: OperandDesig) !*table_mod.Table {
        const tbl = table_mod.Table.fromHeader(v.asHeap());
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = r, .aux = metaAux(tbl) | GUARD_TABLE_ALLOW_GRID }), .container_type, od, .neutral);
        return tbl;
    }

    /// The metatable of `tbl` (ref `r`, already guarded by
    /// `guardMetaTable`) when it holds `name` as a Lua function (the caller
    /// inlines it). Null when it does not, with the absence proved (no
    /// metatable: the guard allows none; else `guardNoMetamethod`), or with
    /// the recording stopped (a present `name` that is not a Lua function
    /// aborts `has_metatable`).
    fn metaHandlerOf(self: *RecordingSession, r: Ref, tbl: *table_mod.Table, name: []const u8, od: OperandDesig, dst: u16) !?*table_mod.Table {
        const mt = tbl.metatable orelse return null;
        if (try self.metamethodIsClosure(mt, name)) return mt;
        _ = try self.guardNoMetamethod(r, mt, name, od, dst);
        return null;
    }

    /// Doc 77 Phase 4: a unary operator on a table, which tier 0 hands to
    /// metamethod `name` as `h(v, v)` (`unMeta`; `lenValue` for `__len`),
    /// its first result to `dst`. Recorded when the handler is a Lua
    /// function; anything else stays with tier 0 (`metaReceiver`).
    fn recUnaryMeta(self: *RecordingSession, name: []const u8, frame_proto: *const Proto, dst: u16, src: u16, regs: RegWindow) !void {
        const v = regs.get(src);
        const r = try self.refOf(src);
        // No handler: tier 0 raises (`abort` keeps an earlier reason).
        const mt = (try self.metaReceiver(r, v, name, .b, dst)) orelse return self.abort(.bad_type);
        return self.recMetaCall(frame_proto, r, mt, name, &.{ r, r }, .b, .{});
    }

    /// Doc 77 Phase 4: `==`/`~=` over two tables (refs `rb`, `rc`), as
    /// `valuesEqual` decides it: when neither metatable has `__eq`, by
    /// identity (the IR `eq`/`ne` compares `GcHeader.id`), with the
    /// absences proved. Otherwise the identity is pinned to what it is now:
    /// the same table is equal without a call, and two tables call the
    /// first one's `__eq`, else the second's (`h(a, b)`; null is
    /// returned). A handler that is not a Lua
    /// function stays with tier 0.
    fn eqTables(self: *RecordingSession, op: IrOp, f: BinaryFrame, vb: Value, vc: Value, rb: Ref, rc: Ref) !?Ref {
        const tb = try self.guardMetaTable(rb, vb, f.lhs_od);
        const tc = try self.guardMetaTable(rc, vc, f.rhs_od);
        const a: MetaOperand = .{ .ref = rb, .v = vb, .od = f.lhs_od };
        const b: MetaOperand = .{ .ref = rc, .v = vc, .od = f.rhs_od };
        const tables = [_]*table_mod.Table{ tb, tc };
        if (!(try self.hasMetamethod(tb, "__eq")) and !(try self.hasMetamethod(tc, "__eq"))) {
            for ([_]MetaOperand{ a, b }, tables) |o, t| {
                _ = try self.metaHandlerOf(o.ref, t, "__eq", o.od, f.dst);
                if (!self.active) return null;
            }
            return try self.emit(.{ .op = op, .a = rb, .b = rc, .ty = .boolean });
        }
        const identical = vb.eql(vc);
        const same = try self.emit(.{ .op = .eq, .a = rb, .b = rc, .ty = .boolean });
        self.stampProv(try self.emit(.{ .op = if (identical) .guard_true else .guard_false, .a = same }), .operand_type, f.lhs_od, .neutral);
        if (identical) return try self.konst(Value.boolean(op == .eq));
        const fp = f.frame_proto orelse {
            self.abort(.bad_type);
            return null;
        };
        const args = [_]Ref{ rb, rc };
        for ([_]MetaOperand{ a, b }, tables) |o, t| {
            if (try self.metaHandlerOf(o.ref, t, "__eq", o.od, f.dst)) |mt| {
                try self.recMetaCall(fp, o.ref, mt, "__eq", &args, o.od, .{});
                return null;
            }
            if (!self.active) return null;
        }
        unreachable; // one of them has `__eq`: a handler, or an abort above
    }

    /// Whether `tbl`'s metatable has a `name` field at all.
    fn hasMetamethod(self: *RecordingSession, tbl: *const table_mod.Table, name: []const u8) !bool {
        const mt = tbl.metatable orelse return false;
        return !(try self.metamethodValue(mt, name)).isNil();
    }

    /// Doc 77 §6.3: a compare handler's `ret` (`v` its first result, `r`
    /// that result's ref, both of the handler's frame, which the caller has
    /// popped) finishes the comparison as `finishOp` does: its truthiness
    /// into the calling frame's register (`.truthy`), or the branch taken on
    /// it (`.branch`). The ops this emits belong to the triggering
    /// instruction (doc 77 §7), so they are stamped with its pc and proto
    /// at depth 0. The result's pins stay in the `ret`'s bytecode ordinal,
    /// which has no exit snapshot (`exitBoundary` takes none inside an
    /// inlined frame): a failure there is coarse and re-runs the iteration,
    /// so the handler is not called twice. The branch guard gets a boundary
    /// of its own, a second ordinal of the triggering instruction, after
    /// the handler: its exit resumes at the successor the recorded path did
    /// not take (`resumeOf`'s branch fix-up), never at the instruction, and
    /// the handler's stores, of lower ordinals, are applied there. That is
    /// a plain `if f(a, b) then` exit, which a side trace can take.
    fn finishMetaCompare(self: *RecordingSession, fr: InlineFrame, r: Ref, v: Value) !void {
        const saved_pc = self.cur_pc;
        const saved_proto = self.cur_proto_id;
        defer {
            self.cur_pc = saved_pc;
            self.cur_proto_id = saved_proto;
        }
        self.cur_pc = fr.call_pc + 1;
        self.cur_proto_id = fr.caller_proto_id;
        const t = (try self.truthRef(r, v)) orelse return self.abort(.bad_type);
        switch (fr.finish) {
            .result, .index2_mid, .index2_set_mid, .close, .protect_ok => unreachable,
            .truthy => self.setReg(fr.ret_dest, t),
            .truthy_not => self.setReg(fr.ret_dest, if (self.konstValueOf(t)) |kv|
                try self.konst(Value.boolean(!kv.isTruthy()))
            else
                try self.emit(.{ .op = .not, .a = t, .ty = .boolean })),
            .branch => {
                const pc = fr.call_pc + 1;
                // recReturn popped the handler. Its ret boundary cannot
                // carry a successor pc belonging to the caller's branch.
                const proto = self.frameProto();
                const cb = bytecode.condBranchOf(proto.code[fr.call_pc], fr.call_pc).?;
                try self.exitBoundary(proto, pc);
                try self.branchOn(t, v.isTruthy(), cb, proto, pc);
            },
        }
    }

    /// A boolean ref for the truthiness of `r` (observed `v`): a typed
    /// boolean as it is, a slot's boolean or nil pinned to its konst, a
    /// konst folded, a number (always truthy) pinned a number. Null for any
    /// other value, whose truthiness has no native form.
    fn truthRef(self: *RecordingSession, r: Ref, v: Value) !?Ref {
        if (self.konstValueOf(r)) |kv| return try self.konst(Value.boolean(kv.isTruthy()));
        if (v.isBool() and self.boolTyped(r)) return r;
        if (v.isBool() or v.isNil()) {
            const k = (try self.pinPrim(r, v, .a)) orelse return null;
            return try self.konst(Value.boolean(self.konstValueOf(k).?.isTruthy()));
        }
        if (v.isNumber()) {
            try self.guardNum(r, v, .operand_type, .a);
            return try self.konst(Value.boolean(true));
        }
        return null;
    }

    pub fn recNeg(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        const vb = regs.get(instr.b);
        if (isTableValue(vb)) return self.recUnaryMeta("__unm", proto, instr.a, instr.b, regs);
        if (!vb.isNumber()) return self.abort(.bad_type);
        const rb = try self.refOf(instr.b);
        try self.guardNum(rb, vb, .operand_type, .b);
        const r = try self.emit(.{ .op = .neg, .a = rb, .ty = if (vb.isInt()) .int else .float });
        self.setReg(instr.a, r);
    }

    /// `not` works on any value via Lua truthiness, so it needs no type guard —
    /// the IR `not` is defined over truthiness, like tier-0. Doc 57: a nil/bool
    /// input is value-specialized first, and a konst operand folds to the konst
    /// result (LuaJIT BC_NOT: "type specialization already forces const
    /// result"). Only a dynamic operand (a compare result, a bool-lane load, a
    /// heap value) still emits the IR `not`.
    pub fn recNot(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        const rb_raw = try self.refOf(instr.b);
        const rb = (try self.pinPrim(rb_raw, regs.get(instr.b), .b)) orelse rb_raw;
        if (self.konstValueOf(rb)) |kv| {
            self.setReg(instr.a, try self.konst(Value.boolean(!kv.isTruthy())));
            return;
        }
        const r = try self.emit(.{ .op = .not, .a = rb, .ty = .boolean });
        self.setReg(instr.a, r);
    }

    pub fn recBnot(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        const vb = regs.get(instr.b);
        if (isTableValue(vb)) return self.recUnaryMeta("__bnot", proto, instr.a, instr.b, regs);
        if (!vb.isInt()) return self.abort(.bad_type);
        const rb = try self.refOf(instr.b);
        try self.guardInt(rb, .operand_type, .b);
        const r = try self.emit(.{ .op = .bnot, .a = rb, .ty = .int });
        self.setReg(instr.a, r);
    }

    /// `lt`/`le`/`gt`/`ge` into `R[a]`.
    pub fn recCompare(self: *RecordingSession, op: IrOp, swap: bool, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        const f: BinaryFrame = .{ .dst = instr.a, .lhs = .{ .reg = instr.b }, .rhs = .{ .reg = instr.c }, .lhs_od = .b, .rhs_od = .c, .frame_proto = proto };
        if (try self.compareRef(op, swap, f, regs)) |r| self.setReg(instr.a, r);
    }

    /// The IR value of `lt`/`le` over `f`'s operands, swapped for `gt`/`ge`
    /// (`f.dst` unused), or null after an abort or when a metamethod
    /// handler was inlined (doc 77 Phase 4: a table operand, `__lt`/`__le`
    /// called in relation order as `compareMeta` does). Numbers otherwise.
    fn compareRef(self: *RecordingSession, op: IrOp, swap: bool, f: BinaryFrame, regs: RegWindow) !?Ref {
        const vb = operandValue(regs, f.lhs);
        const vc = operandValue(regs, f.rhs);
        if (!vb.isNumber() or !vc.isNumber()) {
            const fp = f.frame_proto orelse {
                self.abort(.bad_type);
                return null;
            };
            if (!isTableValue(vb) and !isTableValue(vc)) {
                self.abort(.bad_type);
                return null;
            }
            const l: MetaOperand = .{ .ref = try self.operandRef(f.lhs), .v = vb, .od = f.lhs_od };
            const r: MetaOperand = .{ .ref = try self.operandRef(f.rhs), .v = vc, .od = f.rhs_od };
            const name: []const u8 = if (op == .lt) "__lt" else "__le";
            try self.recBinaryMetaCall(fp, name, if (swap) r else l, if (swap) l else r, f.dst);
            return null;
        }
        var rb = try self.operandRef(f.lhs);
        var rc = try self.operandRef(f.rhs);
        try self.guardNum(rb, vb, .operand_type, f.lhs_od);
        try self.guardNum(rc, vc, .operand_type, f.rhs_od);
        // Native exact mixed int/float comparison cannot round the int through f64
        // (`compareIntFloat` deliberately does not). When the observed float is
        // integral, narrow only that operand and compare two ints. A later
        // fractional float exits at `int_of_float` before any sunk store executes,
        // and tier-0 replays with the full exact mixed-number semantics.
        if (vb.isInt() and vc.isFloat() and value.floatAsExactInt(vc.asFloat()) != null) {
            rc = try self.emit(.{ .op = .int_of_float, .a = rc, .ty = .int });
            self.stampProv(rc, .operand_int, f.rhs_od, .neutral);
        } else if (vb.isFloat() and vc.isInt() and value.floatAsExactInt(vb.asFloat()) != null) {
            rb = try self.emit(.{ .op = .int_of_float, .a = rb, .ty = .int });
            self.stampProv(rb, .operand_int, f.lhs_od, .neutral);
        }
        if (swap) {
            const t = rb;
            rb = rc;
            rc = t;
        }
        return try self.emit(.{ .op = op, .a = rb, .b = rc, .ty = .boolean });
    }

    /// Doc 66 P4: a compare-and-branch, recorded as the value form and the
    /// branch it replaced: the comparison's IR (`compareRef`/`eqRef`), then
    /// the branch guard on it (`branchOn`), with the outcome the operands
    /// give now, which is the one tier-0 is about to act on.
    fn recCmpBranch(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, pc: u32) !void {
        const form = bytecode.cmpBranchOf(instr.op).?;
        const rhs: Operand = if (bytecode.cmpConstant(instr, proto)) |k| .{ .konst = k } else .{ .reg = instr.c };
        const f: BinaryFrame = .{ .dst = 0, .lhs = .{ .reg = instr.b }, .rhs = rhs, .lhs_od = .b, .rhs_od = .c, .frame_proto = proto };
        const vb = operandValue(regs, f.lhs);
        const vc = operandValue(regs, f.rhs);
        const cb = bytecode.condBranchOf(instr, pc - 1).?;
        // Doc 77 Phase 4: a metamethod handler the comparison inlines takes
        // the branch when it returns (`finishMetaCompare`); `ref_or_abort`
        // is then null, as after an abort.
        const holds: bool, const ref_or_abort: ?Ref = switch (form.rel) {
            .eq => .{ vb.eql(vc), try self.eqRef(.eq, f, regs) },
            // Numbers only past `compareRef`, which `arith` orders exactly.
            .lt => .{ arith.lt(vb, vc) catch false, try self.compareRef(.lt, false, f, regs) },
            .le => .{ arith.le(vb, vc) catch false, try self.compareRef(.le, false, f, regs) },
            .gt => .{ arith.lt(vc, vb) catch false, try self.compareRef(.lt, true, f, regs) },
            .ge => .{ arith.le(vc, vb) catch false, try self.compareRef(.le, true, f, regs) },
        };
        const r = ref_or_abort orelse return;
        try self.branchOn(r, holds, cb, proto, pc);
    }

    // --- index-recording shapes (doc 23 D3) --------------------------------
    //
    // The `get_index`/`set_index` opcode arms and the call-shaped `rawget`/
    // `rawset` builtins record the SAME guarded access — on a metatable-free
    // table (which every shape re-proves with `guard_table` after aborting
    // `.has_metatable` at record time) raw and non-raw access are one
    // operation. So the cores are shape functions over an explicit slot frame:
    // which guest register plays table/key/value/dest, plus how each guard's
    // operand is designated in exit provenance (`.b`/`.c` for the opcodes,
    // `.a1`/`.a2`/`.a3` — call args — for the builtins).

    /// Doc 66: where an operand comes from: an access's key (P2) or an
    /// arithmetic operand (P3).
    pub const Operand = union(enum) {
        /// A guest register (`get_index`/`set_index`, `rawget`/`rawset`, the
        /// register forms of arithmetic).
        reg: u16,
        /// A proto constant: an interned string for `get_field`/`set_field`
        /// (so the array shapes never see one), a number for the constant
        /// arithmetic forms.
        konst: Value,
    };

    /// The operand's observed value.
    fn operandValue(regs: RegWindow, k: Operand) Value {
        return switch (k) {
            .reg => |r| regs.get(r),
            .konst => |v| v,
        };
    }

    /// The operand's SSA ref: the register's, or the interned `konst` that a
    /// `load_const` of the same constant would have produced.
    fn operandRef(self: *RecordingSession, k: Operand) !Ref {
        return switch (k) {
            .reg => |r| self.refOf(r),
            .konst => |v| self.konst(v),
        };
    }

    /// A table operand no register holds: the globals table, which a
    /// `get_global`/`set_global` names implicitly (doc 81 §7). `ref` is its
    /// `.globals` seed.
    pub const TabIn = struct { ref: Ref, value: Value };

    /// Slot frame for the read shapes: `dst` receives the loaded value. The
    /// table is register `tab` unless `tab_in` gives it.
    pub const GetFrame = struct {
        dst: u16,
        tab: u16 = 0,
        tab_in: ?TabIn = null,
        key: Operand,
        tab_od: OperandDesig,
        key_od: OperandDesig,
        /// `rawget`: never consults the metatable, so an absent key needs
        /// no "no `__index`" proof (doc 77 §5.4).
        raw: bool = false,
        /// `__index` table hops taken to reach this table (doc 77 §6.2).
        hops: u8 = 0,
        /// The proto of the frame the instruction runs in, when a Lua
        /// function `__index` would get a frame of its own: tier 0's
        /// `.finish_op` instructions (`get_index`, `get_field`), whose
        /// handler `recMetaCall` inlines (doc 77 Phase 4). Null for every
        /// other read (globals, builtins), where tier 0 calls the handler
        /// in place and a function handler stops the recording.
        frame_proto: ?*const Proto = null,
        /// The key's observed value when no register of the running frame
        /// holds it now (a library loop's index, with `key_ref`).
        key_in: ?Value = null,
        /// Pre-computed SSA key ref when no register holds the key (e.g.
        /// `@ipairs_iter`'s `i + 1`). When set, `arrayGetShape` uses it directly
        /// instead of reading `f.key.reg`.
        key_ref: ?Ref = null,
        /// Where the value lands instead of `R[dst]`: the first lookup of a
        /// fused store, whose row no register holds (`recIndex2Set`). Such a
        /// read takes no function `__index` and no absent key (tier 0 would
        /// call the handler or index nil); both abort.
        out: ?*?Ref = null,
        /// Tier 0's `phase` for a function `__index` this read calls (doc
        /// 89 §6.18 D1): 1 for a fused `get_index2`'s second lookup
        /// (`index2Second`, tier 0's `indexGetOp(.., 1)`), else 0. Carried
        /// through `__index` table hops, as tier 0's phase is.
        phase: u1 = 0,
    };

    /// Land read `f`'s value `r`: in `R[f.dst]`, or in `f.out`.
    fn landGet(self: *RecordingSession, f: GetFrame, r: Ref) void {
        if (f.out) |o| o.* = r else self.setReg(f.dst, r);
    }

    /// Land a forwarded pending store for read `f` (`HashForward`): true
    /// when the read is done (forwarded, or the recording stopped).
    fn landForward(self: *RecordingSession, f: GetFrame, fwd: HashForward) bool {
        switch (fwd) {
            .miss => return false,
            .hit => |r| {
                self.landGet(f, r);
                return true;
            },
            .stopped => return true,
        }
    }

    /// The observed key of get frame `f`.
    fn frameKeyValue(regs: RegWindow, f: GetFrame) Value {
        return f.key_in orelse operandValue(regs, f.key);
    }

    /// Doc 77 Q2: the longest `__index`/`__newindex` table chain a recording
    /// unrolls, as LuaJIT's `LJ_MAX_IDXCHAIN`. Counted in hops of the access
    /// being recorded, so it is deterministic.
    pub const MAX_INDEX_CHAIN: u8 = 100;

    /// Slot frame for the write shapes: `val` is the stored value's register.
    /// The table is register `tab` unless `tab_in` gives it.
    pub const SetFrame = struct {
        tab: u16 = 0,
        tab_in: ?TabIn = null,
        key: Operand,
        val: u16,
        tab_od: OperandDesig,
        key_od: OperandDesig,
        val_od: OperandDesig,
        /// `rawset`: never consults the metatable, so a store to an absent
        /// key needs no "no `__newindex`" proof (doc 77 §5.4).
        raw: bool = false,
        /// `__newindex` table hops taken to reach this table (doc 77 §6.2).
        hops: u8 = 0,
        /// `set_global`'s own store: the table is the globals table by
        /// construction and `recSetGlobal` has checked the name against the
        /// snapshots. Every other store, including one whose table came
        /// from a `__newindex` hop or a fused `a[i][k] = v` (`tab_in`),
        /// goes through `globalsStoreBars` and `storeClearOfGlobalSeeds`.
        own_global: bool = false,
        /// As `GetFrame.frame_proto`, for `set_index`/`set_field`.
        frame_proto: ?*const Proto = null,
        /// As `GetFrame.phase`, for a function `__newindex`: 1 for a fused
        /// `set_index2`'s store (tier 0's `indexSetOp(.., 1)`), else 0.
        phase: u1 = 0,
    };

    /// The observed table of a get or set frame.
    fn frameTabValue(regs: RegWindow, tab: u16, tab_in: ?TabIn) Value {
        return if (tab_in) |t| t.value else regs.get(tab);
    }

    /// The SSA ref of a get or set frame's table.
    fn frameTabRef(self: *RecordingSession, tab: u16, tab_in: ?TabIn) !Ref {
        return if (tab_in) |t| t.ref else self.refOf(tab);
    }

    /// Doc 77 §4.1: the `guard_table` aux bit for an access that does not
    /// consult `tbl`'s metatable. `GUARD_TABLE_ANY_META` when it has one, 0
    /// otherwise, so a trace that never sees a metatable keeps its IR (and
    /// the guard keeps refusing a metatable that appears later).
    fn metaAux(tbl: *const table_mod.Table) i32 {
        return if (tbl.metatable != null) GUARD_TABLE_ANY_META else 0;
    }

    /// Doc 77 §5.2: prove that the metatable of `rtab` (observed `mt`) has
    /// no `name` metamethod, LuaJIT's `lj_record_mm_lookup` for the miss:
    /// `load_meta` (whose fused exit fires if the table has lost its
    /// metatable), then a raw `guard_absent` of the interned name on it. A
    /// metamethod that is present aborts `.has_metatable` (calling it is
    /// doc 77 Phase 3/4). The lookup is a read of the metatable, so a sunk
    /// store goes through `forwardPendingHashLoad` first: a pending store
    /// that may write `name` into this metatable gets the usual alias
    /// guard, or aborts. A forward is impossible here: tier-0 has already
    /// run every pending store, so a store into `mt.name` would have made
    /// the name present above. Returns false when the recording stopped.
    fn guardNoMetamethod(self: *RecordingSession, rtab: Ref, mt: *table_mod.Table, name: []const u8, od: OperandDesig, dst: u16) !bool {
        const key_ref = (try self.foldInternedStr(name)) orelse {
            self.abort(.has_metatable);
            return false;
        };
        if (!mt.get(self.konstValueOf(key_ref).?).isNil()) {
            self.abort(.has_metatable);
            return false;
        }
        const rmt = try self.emit(.{ .op = .load_meta, .a = rtab, .ty = .heap });
        self.stampProv(rmt, .metamethod, od, .neutral);
        if (try self.forwardPendingHashLoad(dst, rmt, key_ref, &mt.header)) return false;
        self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rmt, .b = key_ref }), .metamethod, od, .neutral);
        return true;
    }

    /// The error set of the get and set shapes, explicit because they
    /// recurse through `__index`/`__newindex` chains (doc 77 §6.2) and an
    /// inferred set cannot resolve a cycle.
    pub const RecordError = std.mem.Allocator.Error;

    /// A metamethod whose value is a table (`__index`/`__newindex`, doc 77
    /// §6.2): the table and its ref.
    const MetaTable = struct { ref: Ref, tbl: *table_mod.Table };

    /// Doc 77 §6.2: the next table of an `__index`/`__newindex` chain from
    /// `rtab` (observed metatable `mt`, whose `name` field the caller saw to
    /// be a table): `load_meta`, then the raw constant-key read of `name`
    /// on it, forwarded through the pending stores first (§5.2). The
    /// result is an `hload ty=.heap`; the next hop's shape guards it as a
    /// table before reaching into it. Null when the recording stopped.
    /// `hops` is the hop count so far; the chain bound is checked here.
    fn metaTableHop(self: *RecordingSession, rtab: Ref, mt: *table_mod.Table, name: []const u8, hops: u8, od: OperandDesig) !?MetaTable {
        if (hops >= MAX_INDEX_CHAIN) {
            self.abort(.index_chain);
            return null;
        }
        const key_ref = (try self.foldInternedStr(name)) orelse {
            self.abort(.has_metatable);
            return null;
        };
        const key = self.konstValueOf(key_ref).?;
        const cell = mt.fieldPtr(key) orelse {
            self.abort(.has_metatable);
            return null;
        };
        const hv = cell.*;
        if (!(hv.isHeap() and hv.heapType() == .table)) {
            self.abort(.has_metatable);
            return null;
        }
        const next = table_mod.Table.fromHeader(hv.asHeap());
        // Tier 0 deflates a grid it indexes through (`indexResolve`), a
        // heap mutation this read cannot replay; a grid never has a
        // metatable, but a metatable's `__index` may be one.
        if (next.array.isGrid()) {
            self.abort(.has_metatable);
            return null;
        }
        const ref = (try self.loadMetaField(rtab, mt, key_ref, od)) orelse return null;
        return .{ .ref = ref, .tbl = next };
    }

    /// The metamethod `rtab`'s metatable (observed `mt`) holds under the
    /// interned name `key_ref`, which the caller saw present: `load_meta`,
    /// then the raw constant-key read on it, forwarded through the pending
    /// stores first (§5.2), as an `hload ty=.heap` the caller pins. Null
    /// when the recording stopped.
    fn loadMetaField(self: *RecordingSession, rtab: Ref, mt: *table_mod.Table, key_ref: Ref, od: OperandDesig) !?Ref {
        const key = self.konstValueOf(key_ref).?;
        const rmt = try self.emit(.{ .op = .load_meta, .a = rtab, .ty = .heap });
        self.stampProv(rmt, .metamethod, od, .neutral);
        switch (try self.forwardHashLoadRef(rmt, key_ref, &mt.header)) {
            .stopped => return null,
            .hit => |r| return r,
            .miss => {},
        }
        const count: u32 = @intCast(mt.hash.count());
        const seed_slot = try self.seedHashCell(rmt, key_ref, count, hrefkAuxOf(mt, key));
        const ref = try self.emit(.{ .op = .href, .a = rmt, .b = key_ref, .aux = hrefAuxFor(seed_slot, mt, key) });
        self.stampProv(ref, .metamethod, od, .neutral);
        self.stampProv(try self.emit(.{ .op = .guard_hash, .a = ref, .aux = @intCast(count) }), .metamethod, od, .neutral);
        const rload = try self.emit(.{ .op = .hload, .a = ref, .ty = .heap });
        self.stampProv(rload, .metamethod, od, .neutral);
        return rload;
    }

    /// Doc 77 Phase 4: the Lua function `name` of `rtab`'s metatable `mt`
    /// (`__index`/`__newindex`), called as `handler(args...)` for the
    /// instruction being recorded, which runs in a frame of `frame_proto`.
    /// Tier 0 gives the handler a `.finish_op` frame (`pushMetaFrame`) on
    /// the window a call would use, and `finishOp` stores its first result
    /// in `ret_dest` (`ret_count` 1) or drops it (`ret_count` 0). The
    /// recording does the same as `recCall` does for a call: the handler is
    /// loaded from the metatable and pinned by `guard_func` (its proto id),
    /// the callee window is seeded with `args`, and the frame is pushed with
    /// the handler as its callee, so its upvalue reads go through it
    /// (§6.1). Its `ret` lands through `recReturn`. Every guard inside runs
    /// at inline depth > 0, so it has no snapshot of its own and exits
    /// coarse (§7): tier 0 re-runs the whole iteration and calls the
    /// handler once.
    /// `cont` is what tier 0's `pushMetaFrame` stores for this site (doc 89
    /// §6.18 D1, `MetaCont`); what the return does follows from it and the
    /// instruction (`returnWiring`).
    fn recMetaCall(self: *RecordingSession, frame_proto: *const Proto, rtab: Ref, mt: *table_mod.Table, name: []const u8, args: []const Ref, od: OperandDesig, cont: MetaCont) !void {
        return self.recMetaCallAt(frame_proto.num_registers, .{ .finish_op = cont }, frame_proto, rtab, mt, name, args, od);
    }

    /// `recMetaCall` with the handler's window `callee_off` registers above
    /// the calling frame's base, where tier 0 puts it: the window end for a
    /// `.finish_op` frame (`pushMetaFrame`), and above the argument span
    /// when a `__call`'s span reaches past it (`enterCallee`, doc 61 P1).
    /// `push` is which of the two tier 0 makes (doc 89 §6.18 D1).
    fn recMetaCallAt(self: *RecordingSession, callee_off: u32, push: FramePush, frame_proto: *const Proto, rtab: Ref, mt: *table_mod.Table, name: []const u8, args: []const Ref, od: OperandDesig) !void {
        std.debug.assert(callee_off >= frame_proto.num_registers);
        if (self.pending_link_close != null or self.precise) return self.abort(.nyi_opcode);
        const key_ref = (try self.foldInternedStr(name)) orelse return self.abort(.has_metatable);
        const handler = mt.get(self.konstValueOf(key_ref).?);
        std.debug.assert(handler.isHeap() and handler.heapType() == .function);
        const cp = function.Closure.fromHeader(handler.asHeap()).proto;
        if (cp.is_vararg) return self.abort(.cross_frame);
        if (self.inline_depth >= MAX_INLINE_DEPTH) return self.abort(.too_deep);
        const callee_base_off: u32 = self.base_off + callee_off;
        if (@as(usize, callee_base_off) + cp.num_registers > self.reg_map.len)
            return self.abort(.frame_bounds);
        const href = (try self.loadMetaField(rtab, mt, key_ref, od)) orelse return;
        self.stampProv(try self.emit(.{ .op = .guard_func, .a = href, .aux = @bitCast(cp.id) }), .callee_identity, od, .neutral);
        var i: u16 = 0;
        while (i < cp.num_registers) : (i += 1) {
            const seed: Ref = if (i < cp.num_params and i < args.len) args[i] else try self.konst(Value.nil());
            self.defineSlotAbs(callee_base_off + i, seed);
        }
        try self.emitRoomGuard(callee_base_off, cp.num_registers);
        self.pushInlineFrame(push, cp, href, callee_base_off);
    }

    /// Open an inlined frame for a callee of proto `cp` running closure
    /// `closure`, whose window is `callee_base_off` slots above the anchor
    /// base, called by the current instruction (at `cur_pc - 1`), and
    /// descend into it. Every recorder push goes through here: `push` is the
    /// site's description of tier 0's push, which gives the frame's image
    /// (doc 89 §6.18 D1, `frameImage`), and the image gives how it returns
    /// (`returnWiring`). O(1), no allocation.
    fn pushInlineFrame(self: *RecordingSession, push: FramePush, cp: *const Proto, closure: Ref, callee_base_off: u32) void {
        const d = self.inline_depth;
        std.debug.assert(d < MAX_INLINE_DEPTH);
        const caller = self.frameProto();
        const image = frameImage(push, self.cur_pc - 1, cp, closure, callee_base_off);
        self.frames[d] = inlineFrameOf(caller, self.base_off, image);
        self.frame_images[d] = image;
        self.inline_depth = d + 1;
        self.base_off = callee_base_off;
    }

    /// The proto of the innermost frame open now: an inlined callee's, else
    /// the one a glue recording has returned to, else the anchor's.
    fn frameProto(self: *const RecordingSession) *const Proto {
        if (self.inline_depth != 0) return self.frame_images[self.inline_depth - 1].proto.?;
        if (self.glue_pops_used != 0) return self.glue_avail_pops[self.glue_pops_used - 1].parent_proto;
        return self.anchor.proto;
    }

    /// Doc 89 §6.18 D1: tier 0's push images of the frames open now,
    /// outermost first. Valid until the next push or pop.
    pub fn liveFrameImages(self: *const RecordingSession) []const FrameImage {
        return self.frame_images[0..self.inline_depth];
    }

    /// The read shape for `f`'s key on the table `f` names: the array
    /// shapes for a number, the hash shapes for a string (the `get_index`
    /// dispatch in `recordInstr`).
    fn getShape(self: *RecordingSession, regs: RegWindow, f: GetFrame) RecordError!void {
        const key = frameKeyValue(regs, f);
        if (key.isNumber()) return self.arrayGetShape(regs, f);
        if (isStringKey(key)) return self.hashGetShape(regs, f);
        return self.abort(.bad_type);
    }

    /// The store shape for `f`'s key, as `getShape`.
    fn setShape(self: *RecordingSession, regs: RegWindow, f: SetFrame) RecordError!void {
        const key = operandValue(regs, f.key);
        if (key.isNumber()) return self.arraySetShape(regs, f);
        if (isStringKey(key)) return self.hashSetShape(regs, f);
        return self.abort(.bad_type);
    }

    fn guardBytes(self: *RecordingSession, r: Ref, operand: OperandDesig) !void {
        self.stampProv(try self.emit(.{ .op = .guard_bytes, .a = r }), .container_type, operand, .neutral);
    }

    /// Both executors check the index before dereferencing data. Record only
    /// the successful path: tier 0 supplies nil on a read miss and the located
    /// error on a failed store. Never accept bytes for rawget/rawset.
    fn bytesGet(self: *RecordingSession, f: GetFrame, buf: *Bytes, key: Value) RecordError!void {
        if (f.raw) return self.abort(.bad_type);
        const i = keyIndexOf(key) orelse return self.abort(.bad_type);
        if (i < 1 or i > buf.len) return self.abort(.bad_type);
        const r = try self.frameTabRef(f.tab, f.tab_in);
        try self.guardBytes(r, f.tab_od);
        const k = f.key_ref orelse try self.keyRefNarrowed(f.key.reg, f.key_od, key);
        const load = try self.emit(.{ .op = .bload, .a = r, .b = k, .ty = .int });
        self.stampProv(load, .bounds, f.key_od, .neutral);
        self.landGet(f, load);
    }

    fn bytesSet(self: *RecordingSession, f: SetFrame, buf: *Bytes, key: Value, val: Value) RecordError!void {
        if (f.raw or self.kind == .glue) return self.abort(.bad_type);
        const i = keyIndexOf(key) orelse return self.abort(.bad_type);
        const byte = keyIndexOf(val) orelse return self.abort(.bad_type);
        if (i < 1 or i > buf.len or byte < 0 or byte > 255) return self.abort(.bad_type);
        // No store sinking: subsequent alias reads and decodes observe this
        // mutation. Later exits resume after it rather than replaying it.
        if (!self.precise) return self.abort(if (self.canPromotePrecise()) .needs_precise else .host_barrier);
        const r = try self.frameTabRef(f.tab, f.tab_in);
        try self.guardBytes(r, f.tab_od);
        const k = try self.keyRefNarrowed(f.key.reg, f.key_od, key);
        const v = try self.keyRefNarrowed(f.val, f.val_od, val);
        const store = try self.emit(.{ .op = .bstore, .a = r, .b = k, .aux = @intCast(v) });
        self.stampProv(store, .bounds, f.key_od, .neutral);
    }

    /// Record `t[k]` (`get_index`, `dst=a b=table c=key`) as an array read.
    ///
    /// **Narrow lanes** (i8–i64/f64/u8/boolean): emits `guard_table` + `guard_lane`
    /// on the table ref, `guard_int` on the key, then `aref` + `guard_bounds` +
    /// `guard_present` + `aload`. The result is a scalar value.
    ///
    /// **`.value` lane** (the type-erased lane holding full 16-byte Values): emits the
    /// same prefix but omits `guard_present` (`.value` lane has no presence bitmap —
    /// nil is in-band). The load is TYPED: both executors exit at the `aload` when
    /// the element's tag is not the recorded `ty`'s (the `hload` discipline), and a
    /// subtype pin follows where one is needed. The element shapes:
    ///   * a **table** — the array-of-structs pattern (`bodies[i].x`), pinned by
    ///     `guard_table` on the load. The result is a heap table ref subsequent
    ///     `recHashGet`/`recHashSet` calls chain from.
    ///   * an **int or float** — the mixed/erased numeric array (doc 32), pinned by
    ///     `guard_int`/`guard_float`. Arises whenever an int-lane array takes a float
    ///     store (or vice versa): `widenFor` has no cross-family rung, so the array
    ///     erases to `.value` permanently.
    ///   * a **string** (doc 85 §5, `names[i]`) — pinned by `guard_string`.
    ///   * a **bytes** buffer (doc 94 §3) — pinned by `guard_bytes`.
    ///   * a **closure** — pinned by `guard_func` (its proto id), as a function
    ///     field is (doc 43 P2).
    ///   * a **native** — no pin at the load: its consumer pins it, as for a
    ///     native field (`hashGetShape`).
    ///   * a **bool** — the load's own tag check is the strict pin, as for a bool
    ///     field (doc 43 P1).
    ///
    /// Aborts (leaving tier-0 untouched) when:
    ///   * non-table container or non-int key → `.bad_type`;
    ///   * out-of-bounds at record time → `.bad_type`;
    ///   * `.value`-lane with an element of any other heap type (a coroutine,
    ///     userdata) → `.nyi_opcode`.
    pub fn recArrayGet(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        return self.arrayGetShape(regs, .{ .dst = instr.a, .tab = instr.b, .key = .{ .reg = instr.c }, .tab_od = .b, .key_od = .c, .frame_proto = proto });
    }

    pub fn arrayGetShape(self: *RecordingSession, regs: RegWindow, f: GetFrame) RecordError!void {
        const vtab = frameTabValue(regs, f.tab, f.tab_in);
        const vkey = frameKeyValue(regs, f);
        if (Bytes.asBytes(vtab)) |buf| return self.bytesGet(f, buf, vkey);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const idx = keyIndexOf(vkey) orelse {
            self.dbg("bad_type arrayGet key: isInt={} isFloat={} pc={d}", .{ vkey.isInt(), vkey.isFloat(), self.cur_pc });
            return self.abort(.bad_type);
        };
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        // A metatable (doc 77 §5.3): a present slot never consults it, and the
        // presence proof below (`guard_present`, or the `.value` lane's type
        // guard that nil fails) exits when the slot becomes a hole, so the
        // read records under `GUARD_TABLE_ANY_META`. An absent slot is
        // `recordAbsentGet`'s, which proves "no `__index`".
        const meta_aux = metaAux(tbl);
        const lane = tbl.array.lane;
        if (lane == .grid) return self.abort(.bad_type);
        const loaded = tbl.getInt(idx);
        if (loaded.isNil()) return self.recordAbsentGet(regs, f);
        if (!arr.ArrayPart.inArray(idx, tbl.array.asize)) {
            // Sparse/hash-part integer key (e.g. `table.pack(a, nil, c)[3]` or
            // `t[1000]`): constant integer keys present in the hash part trace
            // through `hashGetShape` (`href` + `guard_hash` + `hload`).
            if (f.key_ref == null and vkey.isInt() and tbl.fieldPtr(vkey) != null)
                return self.hashGetShape(regs, f);
            self.dbg("bad_type arrayGet: idx={d} asize={d} lane={d} pc={d}", .{ idx, tbl.array.asize, @intFromEnum(lane), self.cur_pc });
            return self.abort(.bad_type);
        }

        if (lane == .value) {
            // The `.value` lane stores full 16-byte Values (tag+payload, nil in-band).
            // The address/bounds prefix is the same for every element; the shapes
            // differ in the recorded `ty` (which the load itself checks, in both
            // executors) and the subtype pin behind it. The element types are
            // exactly `hashGetShape`'s field types, pinned the same way: a table
            // (`guard_table`), a number (`guard_int`/`guard_float`), a string
            // (`guard_string`), a closure (`guard_func`), a native (pinned by its
            // consumer) and a bool (the load's tag check). Any other heap type
            // (a coroutine, userdata) has no pin and aborts.
            const elem_heap: ?object.ObjectType = if (loaded.isHeap()) loaded.heapType() else null;
            const elem_is_table = elem_heap == .table;
            const elem_is_num = loaded.isInt() or loaded.isFloat();
            const elem_is_bytes = elem_heap == .bytes;
            const elem_is_str = elem_heap == .string;
            const elem_is_fn = elem_heap == .function;
            const elem_is_native = elem_heap == .native;
            if (!(elem_is_table or elem_is_num or elem_is_bytes or elem_is_str or elem_is_fn or elem_is_native or loaded.isBool())) return self.abort(.nyi_opcode);
            // Loading an element consults none of its metatable; whatever
            // the trace does with it next guards its own needs.
            const elem_aux: i32 = if (elem_is_table) metaAux(table_mod.Table.fromHeader(loaded.asHeap())) else 0;

            const lane_ord: i32 = @intFromEnum(lane); // 0 for .value
            const rtab = try self.frameTabRef(f.tab, f.tab_in);
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = meta_aux | GUARD_TABLE_ALLOW_GRID }), .container_type, f.tab_od, .neutral);
            try self.emitLaneGuardPinned(rtab, lane_ord, f.tab_od, vtab.asHeap());
            const rkey = f.key_ref orelse try self.keyRefNarrowed(f.key.reg, f.key_od, vkey);
            if (self.landForward(f, try self.forwardArrayLoadRef(rtab, rkey, idx, vtab.asHeap()))) return;
            const ref = try self.emit(.{ .op = .aref, .a = rtab, .b = rkey, .aux = lane_ord });
            self.stampProv(try self.emit(.{ .op = .guard_bounds, .a = ref }), .bounds, .none, .neutral);
            // No guard_present: the `.value` lane has no presence bitmap — nil is
            // encoded in-band (tag == .nil). A nil element fails the load's own
            // tag check (nil is no heap_ref, number or bool) and side-exits to
            // tier-0. Correct for every element shape.
            const rload = try self.emit(.{ .op = .aload, .a = ref, .aux = lane_ord, .ty = obsTypeOf(loaded) });
            // Fused producer-exit (A-i.3): the `.value` `aload` tag-checks the
            // loaded element against the tag its recorded `ty` implies and
            // side-exits there, with no `guard_*` node, so the exit identity
            // rides the `aload` itself. Native has always done this; tier 1a
            // does since doc 85 §5, which is what lets a native or a bool
            // element go without a trailing guard.
            self.stampProv(rload, .element_type, .loaded, .neutral);
            // Pin the element's subtype so a later iteration changing it side-exits.
            if (elem_is_table) {
                self.stampProv(try self.emit(.{ .op = .guard_table, .a = rload, .aux = elem_aux | GUARD_TABLE_ALLOW_GRID }), .element_type, .loaded, .neutral);
            } else if (elem_is_bytes) {
                try self.guardBytes(rload, .loaded);
            } else if (elem_is_str) {
                self.stampProv(try self.emit(.{ .op = .guard_string, .a = rload }), .element_type, .loaded, .neutral);
            } else if (elem_is_fn) {
                // The identity pin a function field gets (doc 43 P2).
                const cl = function.Closure.fromHeader(loaded.asHeap());
                self.stampProv(try self.emit(.{ .op = .guard_func, .a = rload, .aux = @bitCast(cl.proto.id) }), .callee_identity, .loaded, .neutral);
            } else if (elem_is_native or loaded.isBool()) {
                // A native is pinned by its consumer; a bool by the load.
            } else {
                try self.guardNum(rload, loaded, .element_type, .loaded);
            }
            self.landGet(f, rload);
            return;
        }

        const lane_ord: i32 = @intFromEnum(lane);
        const rtab = try self.frameTabRef(f.tab, f.tab_in);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = meta_aux | GUARD_TABLE_ALLOW_GRID }), .container_type, f.tab_od, .neutral);
        try self.emitLaneGuardPinned(rtab, lane_ord, f.tab_od, vtab.asHeap());
        const rkey = f.key_ref orelse try self.keyRefNarrowed(f.key.reg, f.key_od, vkey);
        if (self.landForward(f, try self.forwardArrayLoadRef(rtab, rkey, idx, vtab.asHeap()))) return;
        const ref = try self.emit(.{ .op = .aref, .a = rtab, .b = rkey, .aux = lane_ord });
        self.stampProv(try self.emit(.{ .op = .guard_bounds, .a = ref }), .bounds, .none, .neutral);
        self.stampProv(try self.emit(.{ .op = .guard_present, .a = ref }), .present, .none, .neutral);
        const rload = try self.emit(.{ .op = .aload, .a = ref, .aux = lane_ord, .ty = obsTypeOf(loaded) });
        self.landGet(f, rload);
    }

    /// Resolve an array load against the recorder's deferred-store buffer using
    /// LuaJIT's `aa_ahref` rule extended with RECORD-TIME TRUTH (doc 51 Fix A):
    /// forward on a must-alias, skip on a proven no-alias, and — where static
    /// analysis is ambiguous — specialize to the direction actually OBSERVED
    /// during recording, guarded. A guard contrary to the observed state is a
    /// dead-on-arrival trace (it fails on the very iteration that recorded it —
    /// the F1 turnstile of doc 51), so the observed values decide the guard's
    /// direction, never its necessity. Table identity alone is NOT cell
    /// identity: the decision combines the observed table relation with the
    /// static key class (the doc 51 matrix). The one deliberate abort:
    /// loop-varying (`.may`) keys observed EQUAL — forwarding behind a key-
    /// equality guard would pin an unproven per-iteration collision (the
    /// turnstile the pre-existing policy warns against); proving such a
    /// relation is `classifyArrayKeyAlias`'s job, not a record sample's.
    /// Walking newest-to-oldest preserves last-writer-wins.
    pub fn forwardPendingArrayLoad(self: *RecordingSession, dst: u16, rtab: Ref, rkey: Ref, idx: i64, load_tab: *const object.GcHeader) !bool {
        switch (try self.forwardArrayLoadRef(rtab, rkey, idx, load_tab)) {
            .miss => return false,
            .hit => |r| {
                self.setReg(dst, r);
                return true;
            },
            .stopped => return true,
        }
    }

    /// `forwardPendingArrayLoad` without a destination register: the
    /// forwarded value comes back as a ref, as `forwardHashLoadRef`'s.
    pub fn forwardArrayLoadRef(self: *RecordingSession, rtab: Ref, rkey: Ref, idx: i64, load_tab: *const object.GcHeader) !HashForward {
        var n = self.pending_stores.items.len;
        while (n > 0) {
            n -= 1;
            const ps = self.pending_stores.items[n];
            switch (ps.op) {
                .astore => {},
                // A present hash overwrite cannot change an array slot; a
                // closed-cell upvalue store (doc 43 P5) writes an `Upvalue`'s
                // owned `Value`, which is never a table slot.
                .hstore, .ustore => continue,
                // Doc 30: a pending `sgm_setpos` DOES write an array cell
                // (the gmatch state's slot 3) — fail closed on any store op
                // this classifier wasn't written for.
                else => {
                    self.abort(.store_fwd_ambiguity);
                    return .stopped;
                },
            }
            const addr = self.instrs.items[ps.aref];
            std.debug.assert(addr.op == .aref);
            const same_ref = addr.a == rtab;
            const tables_observed_equal = same_ref or ps.storedTo(load_tab);
            if (!tables_observed_equal) {
                // Observed-distinct tables: the honest specialization is
                // "they differ" — guard it and ignore the keys entirely. If
                // the refs collide on a later iteration, side-exit (sound in
                // C1: no pending store has executed).
                try self.guardDistinctTables(rtab, addr.a);
                continue;
            }
            switch (self.classifyArrayKeyAlias(rkey, addr.b)) {
                .must => {
                    // Statically the same cell. Same SSA ref needs no guard;
                    // different refs to the observed-same table pin the
                    // identity (`ne` observed FALSE → guard_false).
                    if (!same_ref) {
                        const cmp = try self.emit(.{ .op = .ne, .a = rtab, .b = addr.a, .ty = .boolean });
                        self.stampProv(try self.emit(.{ .op = .guard_false, .a = cmp }), .alias_disambig, .none, .neutral);
                    }
                    return .{ .hit = ps.value };
                },
                // Statically-distinct keys can't share a cell regardless of
                // which table each ref holds — no guard needed.
                .no => continue,
                .may => {
                    if (idx != ps.key_idx) {
                        // Loop-varying keys observed DIFFERENT: guard the key
                        // inequality ONLY — adding a table-equality guard
                        // would over-specialize (if the tables differ at
                        // runtime the store can't touch our cell anyway, and
                        // a spurious key-collision exit is C1-sound).
                        const cmp = try self.emit(.{ .op = .ne, .a = rkey, .b = addr.b, .ty = .boolean });
                        self.stampProv(try self.emit(.{ .op = .guard_true, .a = cmp }), .alias_disambig, .none, .neutral);
                        continue;
                    }
                    // Loop-varying keys observed EQUAL: an unproven
                    // collision — abort rather than pin it (see doc comment).
                    self.abort(.store_fwd_ambiguity);
                    return .stopped;
                },
            }
        }
        return .miss;
    }

    /// Resolve a hash load against the deferred-store buffer (doc 08 §2026-08-20,
    /// LuaJIT's `aa_href`). Every key that reaches the hash recorders is an
    /// interned-string `.konst` (dispatch routes numeric keys to the array path),
    /// so key identity is exactly konst-ref equality — interning + `konst()`'s
    /// `(tag, bits)` dedup make equal content ⇔ the same ref. Walks newest→oldest
    /// (last-writer-wins; `commit()` flushes oldest→newest — the pair keeps
    /// repeated same-cell stores exact). Same-key/different-table-ref cases
    /// specialize to the RECORD-TIME table object identity (doc 51 Fix A): observed
    /// equal → the store aliases this cell, forward its value behind an
    /// identity guard; observed distinct → guard the inequality (honest) and
    /// keep scanning. Returns `true` when the load was resolved (value
    /// forwarded or recording aborted); `false` → caller emits the heap read.
    pub fn forwardPendingHashLoad(self: *RecordingSession, dst: u16, rtab: Ref, rkey: Ref, load_tab: *const object.GcHeader) !bool {
        switch (try self.forwardHashLoadRef(rtab, rkey, load_tab)) {
            .miss => return false,
            .hit => |r| {
                self.setReg(dst, r);
                return true;
            },
            .stopped => return true,
        }
    }

    /// What `forwardHashLoadRef` found: no pending store reaches the cell
    /// (`miss`, emit the heap read), the newest pending value that does
    /// (`hit`), or the recording stopped.
    pub const HashForward = union(enum) { miss, hit: Ref, stopped };

    /// `forwardPendingHashLoad` without a destination register: the
    /// forwarded value comes back as a ref (a metamethod lookup feeds the
    /// next hop, not a register, doc 77 §6.2).
    pub fn forwardHashLoadRef(self: *RecordingSession, rtab: Ref, rkey: Ref, load_tab: *const object.GcHeader) !HashForward {
        var n = self.pending_stores.items.len;
        while (n > 0) {
            n -= 1;
            const ps = self.pending_stores.items[n];
            switch (ps.op) {
                // An in-bounds array store (the only array op ever buffered —
                // `astore_append` is emitted inline) can neither grow the array nor
                // migrate a hash cell, and every recordable hash key is a string:
                // NO alias, keep scanning. A closed-cell upvalue store (doc 43
                // P5) likewise can never alias a table's hash cell, and a
                // gmatch cursor store writes one in-lane array cell of its
                // state (`sgmSetposRuntime` exits on any other layout).
                .astore, .ustore, .sgm_setpos => continue,
                .hstore => {},
                // Fail closed on any store op this classifier wasn't written for.
                else => {
                    self.abort(.store_fwd_ambiguity);
                    return .stopped;
                },
            }
            const addr = self.instrs.items[ps.aref];
            std.debug.assert(addr.op == .href);
            // Two distinct `.konst` interned-string keys are provably distinct
            // cells (`konst` dedups by value). If either key is dynamic, they
            // may alias at runtime — fail closed (promote to precise mode so
            // stores execute inline before loads, or abort ambiguity).
            if (addr.b != rkey) {
                if (self.instrs.items[addr.b].op == .konst and self.instrs.items[rkey].op == .konst) continue;
                self.abort(if (self.precise) .store_fwd_ambiguity else .needs_precise);
                return .stopped;
            }
            // Same key + same table SSA ref → MUST: forward the newest pending
            // value. Its type is already pinned by the store-side `guardNum`, and
            // at record time tier-0 has executed the store, so the observed loaded
            // value IS the stored value.
            if (addr.a == rtab) return .{ .hit = ps.value };
            // Same key, different table SSA refs — the record-time identity
            // decides the specialization direction (doc 51 Fix A; guarding
            // contrary to the observed state minted DOA turnstile traces).
            if (ps.storedTo(load_tab)) {
                // Observed the SAME table: the sunk store aliases this cell.
                // Pin the identity (`ne` observed FALSE → guard_false) and
                // forward the newest pending value — at record time tier-0
                // has executed the store, so the observed loaded value IS
                // the stored value; at native time the flush below all
                // guards makes the same value visible.
                const cmp = try self.emit(.{ .op = .ne, .a = rtab, .b = addr.a, .ty = .boolean });
                self.stampProv(try self.emit(.{ .op = .guard_false, .a = cmp }), .alias_disambig, .none, .neutral);
                return .{ .hit = ps.value };
            }
            // Observed DISTINCT tables: guard the inequality (honest) and
            // keep scanning — the store can't touch our cell.
            try self.guardDistinctTables(rtab, addr.a);
            continue;
        }
        return .miss;
    }

    pub fn classifyArrayKeyAlias(self: *const RecordingSession, lhs: Ref, rhs: Ref) AliasClass {
        if (lhs == rhs) return .must;
        const lc = self.intKonstRef(lhs);
        const rc = self.intKonstRef(rhs);
        if (lc != null and rc != null) return if (lc.? == rc.?) .must else .no;
        const la = self.affineIntKey(lhs, 0) orelse return .may;
        const ra = self.affineIntKey(rhs, 0) orelse return .may;
        if (la.base != ra.base) return .may;
        return if (la.offset == ra.offset) .must else .no;
    }

    pub fn intKonstRef(self: *const RecordingSession, ref: Ref) ?i64 {
        if (ref >= self.instrs.items.len) return null;
        const ins = self.instrs.items[ref];
        if (ins.op != .konst or ins.aux < 0) return null;
        const ci: usize = @intCast(ins.aux);
        if (ci >= self.consts.items.len) return null;
        const v = self.consts.items[ci];
        return if (v.isInt()) v.asInt() else null;
    }

    /// Canonicalise integer `base + constant` chains. Distinct offsets from the
    /// same SSA base cannot alias; unrelated bases remain MAY. The recursion is
    /// bounded defensively even though SSA operands point backward.
    pub fn affineIntKey(self: *const RecordingSession, ref: Ref, depth: u8) ?AffineIntKey {
        if (depth == 16 or ref >= self.instrs.items.len) return null;
        const ins = self.instrs.items[ref];
        if (ins.op != .add or ins.ty != .int) return .{ .base = ref, .offset = 0 };
        if (self.intKonstRef(ins.a)) |c| {
            var key = self.affineIntKey(ins.b, depth + 1) orelse return null;
            key.offset +%= c;
            return key;
        }
        if (self.intKonstRef(ins.b)) |c| {
            var key = self.affineIntKey(ins.a, depth + 1) orelse return null;
            key.offset +%= c;
            return key;
        }
        return .{ .base = ref, .offset = 0 };
    }

    /// Record `t[k]=v` (`set_index`, `a=table b=key c=value`) as a lane-aware
    /// packed-array write. Emits, in order: `guard_table` + `guard_lane` on the
    /// table ref, `guard_int` on the key, then `aref` + `guard_bounds` + `astore`
    /// — the FIRST mid-iteration heap mutation in the system. Aborts (leaving
    /// tier-0 untouched) unless the store is a *present, in-bounds, in-lane*
    /// slot whose value is deopt-replay-safe:
    ///   * non-table container or non-integral key → `.bad_type` (hash-part /
    ///     metatable territory, out of scope; an integral-FLOAT key narrows via
    ///     `keyRefNarrowed`, mirroring tier-0's `normalizeKey`);
    ///   * `.value`-lane array with a non-numeric value → `.nyi_opcode`. An int or
    ///     float IS recordable there (doc 32): every value fits the type-erased lane,
    ///     so no widen can be forced, and `guardNum` on the stored value replaces the
    ///     vacuous `guard_fits` as the type pin. A heap value stays out — it would be
    ///     the one shape needing a real write barrier under a future
    ///     generational/incremental collector. A `.value`-lane *append* is also still
    ///     out of scope: the append branch admits only bool/int lanes, so a `.value`
    ///     append falls through to the bounds check and aborts `.bad_type`;
    ///   * out-of-bounds (`k>len` would *grow*, `k<1` is the hash part) → `.bad_type`;
    ///   * `nil` value → `.bad_type` (a hole-punch / delete, not a normal store; B3
    ///     models presence-creating writes only — keeps `astore creates presence`);
    ///   * out-of-lane value (a value the current narrow lane can't hold would
    ///     *widen* — a shape change / allocation the native store can't do) →
    ///     `.bad_type`;
    ///   * **C1 (deopt-replay idempotence):** *any* packed-array read (`aload`)
    ///     recorded earlier in this trace → `.bad_type`. On a side-exit, tier-0
    ///     re-runs the aborted iteration against the *already-mutated* heap, so a
    ///     write whose value — OR whose very occurrence (control flow) — was decided
    ///     by a read could double-apply. A *data*-only check is unsound: a guard on a
    ///     read picks the branch, so `if t[i] then t[i]=false else t[i]=true end`
    ///     stores a constant yet replays differently. In a straight-line trace every
    ///     prior guard dominates this store, and every read-derived decision flows
    ///     through a guard, so "no earlier `aload` at all" covers both the data and
    ///     control channels with one obviously-sound rule. nsieve's sieve-clearing
    ///     loop is a pure write of `false` (no `aload`), so the rule costs it nothing.
    pub fn recArraySet(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        return self.arraySetShape(regs, .{ .tab = instr.a, .key = .{ .reg = instr.b }, .val = instr.c, .tab_od = .a, .key_od = .b, .val_od = .c, .frame_proto = proto });
    }

    pub fn arraySetShape(self: *RecordingSession, regs: RegWindow, f: SetFrame) RecordError!void {
        // NB (Gap C): unlike the single-store original, a store arriving while other
        // stores are already deferred is NOT blanket-aborted here. An in-bounds RMW
        // store appends to `pending_stores` (the in-bounds path below); an *append*
        // store (which changes `len`) must still abort — handled in the append branch.
        // The pending-store checks live at those two sites, not at the top,
        // because we cannot tell append-vs-in-bounds until we know `idx`/`len` below.
        // See `docs/design/08-multi-store-sinking.md`.
        const vtab = frameTabValue(regs, f.tab, f.tab_in);
        const vkey = operandValue(regs, f.key);
        const vval = regs.get(f.val);
        if (Bytes.asBytes(vtab)) |buf| return self.bytesSet(f, buf, vkey, vval);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        if (!f.own_global and self.globalsStoreBars(vtab)) return self.abort(.aliased_input); // doc 43 P0b
        const idx = keyIndexOf(vkey) orelse {
            self.dbg("bad_type arraySet key: isInt={} isFloat={} isNil={} pc={d}", .{ vkey.isInt(), vkey.isFloat(), vkey.isNil(), self.cur_pc });
            return self.abort(.bad_type);
        };
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        // A metatable (doc 77 §5.3): a store to an absent key could fire
        // `__newindex`, and the append path below stores to exactly such a key
        // (`len+1`), so that aborts (deferred: an append after a `guard_absent`
        // conflicts). An overwrite of a present slot never consults the
        // metatable: it records under `GUARD_TABLE_ANY_META` with a
        // `guard_present` (below) so a hole exits first. The `.value` lane has
        // no presence guard (nil is in-band), so it aborts. `rawset` consults
        // nothing and records as on a metatable-free table.
        const meta_guarded = tbl.metatable != null and !f.raw;
        const lane = tbl.array.lane;
        if (lane == .grid) return self.abort(.bad_type);
        // An absent key on a table whose `__newindex` is a table stores into
        // that table instead (doc 77 §6.2), and a function one takes the
        // value as an argument, whatever it is (Phase 4).
        if (meta_guarded and tbl.getInt(idx).isNil()) return self.recordNewindexHop(regs, f, tbl);
        if (vval.isNil()) return self.recPreciseTset(regs, f, .bad_type);
        if (meta_guarded and lane == .value) return self.abort(.has_metatable);
        if (tbl.isReadonly()) return self.abort(.readonly_table);
        const table_aux = GUARD_TABLE_WRITABLE | metaAux(tbl);
        // Grow (append) store: `t[asize] = v` extends the dense run by one (doc 18
        // D2.3: under identity mapping the contiguous successor key IS `asize`).
        // This is
        // the bulk of an array-fill loop (nsieve's `for i=2,m do p[i]=true end` after
        // its first rehash narrows to the boolean lane and drains the hash). Rather
        // than abort the whole trace (the historic behaviour — the fill then ran fully
        // tier-0), record an `astore_append` guarded so the realloc/migrate cases fall
        // back to tier-0 while the in-capacity common case runs native. Phase A
        // covered the boolean lane (one in-band byte/slot) and the fixed-width int
        // lanes (i8…i64: width store + presence bit); doc 47 extends it to `.f64`
        // (movsd store + presence bit — the XMM path the in-bounds F64_LANE
        // `astore` already emits), unblocking float array-fill loops
        // (`x[i]=rand()`-style setup, and sparse's grow-then-reuse `vy` whose
        // append aborts permanently record-blacklisted the loop-done continuation
        // anchor during scimark's calibration call). Only `.value` still aborts
        // below (write-barrier territory, doc 32). The emitted IR sequence is
        // lane-generic; `guard_fits` (below) supplies the int lane's runtime range
        // check (for f64 it degenerates to the float type pin), and the value's
        // static kind comes from its producing ref — same as the in-bounds store.
        if ((lane == .boolean or lane.isInt() or lane == .f64) and
            idx == @as(i64, @intCast(tbl.array.asize)) and
            tbl.hash.count() == 0 and
            tbl.array.fits(vval))
        {
            // Same C1 deopt-replay rule as `astore`, but scoped to the reads an
            // append can actually invalidate (doc 43 P4): a prior ARRAY read
            // (`aload`/`gload`/`alen`) could have steered this store's value or
            // occurrence, and re-running the iteration on a side-exit (against
            // the now-longer array) would diverge — barred. A pure HASH read
            // (`hload`) cannot witness an append — `guard_append` re-proves
            // this table's hash EMPTY while `guard_hash` requires the hload's
            // cell POPULATED, so aliasing side-exits before the append runs —
            // and is admitted (the method-fill idiom: `self.image` hloads
            // feeding `image[pos] = p`). Pending SUNK stores may therefore now
            // coexist with an inline append (hload→hstore traces have no
            // aload): sound because the flush stays below every guard — a
            // failed guard leaves them unapplied and tier-0's re-run applies
            // each exactly once, while the re-run's append lands as an
            // idempotent in-bounds overwrite (its key/value derive only from
            // state the append didn't touch); hash and array parts are
            // disjoint, and same-table hstore+append contradict at the guards
            // (`docs/design/08-multi-store-sinking.md` §soundness).
            if (self.traceHasArrayRead()) return self.recPreciseTset(regs, f, .store_after_load);
            // Doc 57: a bool input is value-specialized (the store writes the
            // konst; its `guard_fits` then folds in tropt).
            const rval_raw = try self.refOf(f.val);
            const rval = (try self.pinPrim(rval_raw, vval, f.val_od)) orelse rval_raw;
            const lane_ord: i32 = @intFromEnum(lane);
            const rtab = try self.frameTabRef(f.tab, f.tab_in);
            // P0d: `t[#t+1] = v` (length-dependent append) is non-idempotent under
            // coarse deopt-replay — bar it fail-closed. See `traceHasAlenOf`.
            if (self.traceHasAlenOf(rtab)) return self.recPreciseTset(regs, f, .aliased_input);
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = table_aux | GUARD_TABLE_ALLOW_GRID }), .container_type, f.tab_od, .neutral);
            try self.emitLaneGuardPinned(rtab, lane_ord, f.tab_od, vtab.asHeap());
            const rkey = try self.keyRefNarrowed(f.key.reg, f.key_od, vkey);
            const ref = try self.emit(.{ .op = .aref, .a = rtab, .b = rkey, .aux = lane_ord });
            // guard_append: hash-empty + `idx==asize` + `asize<cap`. The grow analogue
            // of guard_bounds — side-exits to tier-0 (which reallocs/migrates) when
            // any precondition fails, so the on-trace append never allocates.
            self.stampProv(try self.emit(.{ .op = .guard_append, .a = ref }), .append_precond, .none, .neutral);
            // guard_fits: the value still fits the narrow lane (the oracle re-checks a
            // free-variable store; native bool already proves `.bool`). Same as astore.
            self.noteEntryKindFromLane(rval, lane); // doc 39: fit implies type
            self.stampProv(try self.emit(.{ .op = .guard_fits, .a = rval, .aux = lane_ord }), .value_fits, f.val_od, .neutral);
            _ = try self.emit(.{ .op = .astore_append, .a = ref, .b = rval, .aux = lane_ord });
            return;
        }

        if (!arr.ArrayPart.inArray(idx, tbl.array.asize)) {
            // In ordinary mode, near-contiguous positive growth (`0 <= idx <=
            // max(asize*2, 64)`, e.g. `for i=2,m do p[i]=true end` before
            // rehash or a transient capacity-full append) stays an ordinary
            // `.bad_type` abort so tier-0 grows/rehashes the array and the
            // next recording takes fast non-precise `astore_append`.
            // Already-precise traces and genuinely sparse/negative integer
            // keys route through `tset`.
            // Only bool/int/float values on an empty or already-packed array
            // can narrow to / stay on a packed `astore_append` lane; heap
            // values and live `.value`-lane arrays promote to precise `tset`.
            const live_value_lane = tbl.array.asize > 0 and lane == .value;
            const can_pack_append = !live_value_lane and (vval.isBool() or vval.isInt() or vval.isFloat());
            const near_grow = can_pack_append and idx >= 0 and idx <= @as(i64, @intCast(@max(tbl.array.asize * 2, 64)));
            if (self.precise or !near_grow)
                return self.recPreciseTset(regs, f, if (live_value_lane) .nyi_opcode else .bad_type);
            self.dbg("bad_type arraySet grow: idx={d} asize={d} lane={d} hash={d} pc={d}", .{ idx, tbl.array.asize, @intFromEnum(lane), tbl.hash.count(), self.cur_pc });
            return self.abort(.bad_type);
        }
        // `.value`-lane store (doc 32): the type-erased lane holds full 16-byte
        // Values, so *any* value fits and no widen can ever be forced. Admitted for
        // **int/float** values only in ordinary mode; bool/heap values on a live
        // `.value`-lane array route through precise `tset` (with write barrier).
        if (lane == .value and !(vval.isInt() or vval.isFloat())) return self.recPreciseTset(regs, f, .nyi_opcode);
        // The value must fit the current lane unchanged — an out-of-lane store
        // would widen the array (shape change / allocation) which the ordinary
        // native ABI cannot perform; in precise mode, `tset` handles widening.
        if (!tbl.array.fits(vval)) {
            if (self.precise) return self.recPreciseTset(regs, f, .bad_type);
            return self.abort(.bad_type);
        }
        // Precise mode forbids sunk stores; emit `tset` inline before emitting
        // any redundant `guard_lane`/`aref`.
        if (self.precise and self.traceHasHeapLoad()) return self.recPreciseTset(regs, f, .nyi_opcode);

        // C1 / store-sinking: if this trace has already read the packed array, an
        // inline store would be deopt-unsound — on a side-exit *after* the store,
        // tier-0 re-runs the whole iteration against the mutated heap and a
        // read-modify-write double-applies (the read steered this store's value or
        // its control flow). Instead of aborting, DEFER the store: emit its address
        // + guards inline here, but stash the `astore` node and flush it at trace
        // close (`commit`) below every guard — incl. the `for_loop` continuation
        // guard — so every side-exit leaves the store un-executed and replay stores
        // exactly once. The virtual store buffer grows only within `maxrecord`, and
        // flushes in recorded order. A later array load either forwards from it or
        // proves non-aliasing with fail-closed guards; append remains unsupported
        // because it changes shape. A pure-write store (no prior `aload`) is
        // deopt-idempotent and emits inline as before.
        const defer_store = self.traceHasHeapLoad();
        // Doc 57: a bool input is value-specialized (see the append path).
        const rval_raw = try self.refOf(f.val);
        const rval = (try self.pinPrim(rval_raw, vval, f.val_od)) orelse rval_raw;

        const lane_ord: i32 = @intFromEnum(lane);
        const rtab = try self.frameTabRef(f.tab, f.tab_in);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = table_aux | GUARD_TABLE_ALLOW_GRID }), .container_type, f.tab_od, .neutral);
        try self.emitLaneGuardPinned(rtab, lane_ord, f.tab_od, vtab.asHeap());
        const rkey = try self.keyRefNarrowed(f.key.reg, f.key_od, vkey);
        if (lane == .value and !try self.storeClearOfGmatchStates(rtab, rkey, vtab.asHeap())) return;
        const ref = try self.emit(.{ .op = .aref, .a = rtab, .b = rkey, .aux = lane_ord });
        self.stampProv(try self.emit(.{ .op = .guard_bounds, .a = ref }), .bounds, .none, .neutral);
        // Doc 77 §5.3: on a table with a metatable only an overwrite is
        // raw — a hole here would fire `__newindex` in tier-0, so exit.
        if (meta_guarded) self.stampProv(try self.emit(.{ .op = .guard_present, .a = ref }), .present, .none, .neutral);
        // Pin the stored value's type. Which guard does that depends on the lane, and
        // exactly one of the two is emitted:
        //
        // **Narrow lane → `guard_fits`.** The value must still fit the recorded lane:
        // a later iteration storing an out-of-lane value (an out-of-range/non-int int
        // into an int lane, a non-bool into the bool lane, a non-float into f64) would
        // force tier-0 to WIDEN the lane (alloc + relayout), which the native store
        // can't do mid-run and which would trip the tier-1a oracle's in-place
        // `setInLane` encode (`assert(fits(val))`) — so `guard_fits` side-exits
        // instead and lets tier-0 re-run + widen. The `astore` value can be a free
        // variable (a loop-carried slot), not just a constant, so the recorder cannot
        // assume it stays in-lane. For the bool lane native lowers this to nothing —
        // the value is already proven `.bool` at analysis time — but the oracle, which
        // runs the raw trace, still needs the runtime check. Fit implies type here
        // (`laneFits(.i32, v)` requires `v.isInt()`), so this doubles as the type pin.
        //
        // **`.value` lane → `guardNum` (doc 32).** `laneFits(.value, _)` is
        // unconditionally true, so `guard_fits` would degenerate to a no-op that pins
        // NOTHING — tropt would fold it as always-pass, and the oracle's `fits` assert
        // passes for any value. Recording observed an int/float once; that does not
        // make the producing ref numeric on a later iteration. Without an explicit
        // pin, tier-1a would store a drifted bool/heap into the cell while native had
        // assumed a numeric kind — an oracle divergence. This is the same guard, for
        // the same reason, that `hashSetShape` emits on a hash-cell store: neither
        // site has a lane to constrain the value. It also carries the *forwarded*
        // read: `forwardPendingArrayLoad` returns before any load guard is emitted, so
        // a forwarded `.value` load inherits its type pin entirely from here.
        if (lane == .value) {
            try self.guardNum(rval, vval, .value_type, f.val_od);
        } else {
            self.noteEntryKindFromLane(rval, lane); // doc 39: fit implies type
            self.stampProv(try self.emit(.{ .op = .guard_fits, .a = rval, .aux = lane_ord }), .value_fits, f.val_od, .neutral);
        }
        // No `guard_present`: on a narrow lane `astore` *creates* presence (the slot
        // is in-bounds by `guard_bounds`; storing a non-nil value sets the presence
        // bit), and the `.value` lane has no presence bitmap at all — nil is in-band,
        // and the store writes a non-nil value by the `isNil` abort above. The store
        // is effectful and not register-defining, so nothing is `setReg`'d.
        if (defer_store) {
            // Doc 45 D3: precise candidates keep `pending_stores` EMPTY — a
            // sunk store would float past the per-bytecode snapshot ordering.
            // Store-at-position for these shapes lands with the effect-order
            // increment; until then refuse, fail-closed.
            if (self.precise) return self.abort(.nyi_opcode);
            // Read-modify-write: stash the store; `commit()` flushes it (and any
            // siblings) below every guard, just before `.loop`, in this recorded
            // order. The guards above (table/lane/int/bounds/fits) stay inline and
            // continue to dominate the sunk store.
            try self.pending_stores.append(self.gpa, .{
                .aref = ref,
                .value = rval,
                .lane_ord = lane_ord,
                .tab_obj = objIdentity(vtab.asHeap()),
                .key_idx = idx,
                .ord = self.cur_ord,
            });
        } else {
            _ = try self.emit(.{ .op = .astore, .a = ref, .b = rval, .aux = lane_ord });
        }
    }

    /// Guard that two table refs observed distinct stay distinct: the alias
    /// specialization of a store against a read (or another store) that it
    /// was not when recorded. The exit must precede every sunk store.
    fn guardDistinctTables(self: *RecordingSession, a: Ref, b: Ref) !void {
        const cmp = try self.emit(.{ .op = .ne, .a = a, .b = b, .ty = .boolean });
        self.stampProv(try self.emit(.{ .op = .guard_true, .a = cmp }), .alias_disambig, .none, .neutral);
    }

    /// Doc 30 §6: an in-bounds `.value`-lane store recorded after a gmatch
    /// step could write a cell that step read: the cursor (the state's
    /// cell 3), whose advance is a pending `sgm_setpos` flushed after this
    /// store, or the subject or the pattern (cells 1 and 2), which the
    /// replay of a later exit would read again. Observed the same table:
    /// abort (the flush would overwrite this store, or this store would
    /// leave a layout the flush or the replayed step exits on). Observed
    /// distinct: guard the inequality, before the store. Only a constant
    /// key outside 1..3 is another cell. False after an abort. The other
    /// half is in `recBSGmatchIter`.
    ///
    /// `sgmatch` is deliberately not one of `traceHasHeapLoad`'s reads: it
    /// reads these three cells of one table (and that table's read-only
    /// flag, lane and size), so this guard is the whole C1 rule for it and
    /// a store elsewhere stays inline. That holds because the in-bounds
    /// `astore` is ordinary mode's only inline writer of a `.value`-lane
    /// array cell: appends are narrow-lane, and everything else that can
    /// change a state (`tset`, insert/remove/move/sort, `set_list`, freeze,
    /// `setmetatable`) is precise-only, where exits resume. An ordinary-
    /// mode inline writer added later must come through here.
    fn storeClearOfGmatchStates(self: *RecordingSession, rtab: Ref, rkey: Ref, store_tab: *const object.GcHeader) !bool {
        if (self.intKonstRef(rkey)) |k| {
            if (k < 1 or k > 3) return true;
        }
        for (self.pending_stores.items) |ps| {
            if (ps.op != .sgm_setpos) continue;
            if (ps.aref == rtab or ps.storedTo(store_tab)) {
                self.abort(.store_fwd_ambiguity);
                return false;
            }
            try self.guardDistinctTables(rtab, ps.aref);
        }
        return true;
    }

    /// Record `a[i][j]` (`get_index2`, `dst=a tab=b key1=c key2=aux`). On a
    /// grid it is a cell read (`recGridGet`). On any other table tier 0 runs
    /// two index operations (`fusedGetOp`), and the recording does the same
    /// with the read shapes: `b[c]` into `R[a]`, then that value indexed by
    /// `R[aux]` into `R[a]`, its table given as the first read's ref and
    /// observed value (`tab_in`, as an `__index` hop gives its next table).
    /// The first read's guards prove the container is not a grid (an array
    /// read's `guard_lane`; a grid holds no hash entries, so a hash read's
    /// presence guard). Neither read gets a frame proto, so a function
    /// `__index` on either stops the recording (doc 77 §6.3, the
    /// pending-instruction stack, owns that). A second read's guard that
    /// fails exits to the instruction, which tier 0 runs whole.
    fn recIndex2Get(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        const vtab = regs.get(instr.b);
        if (isTableValue(vtab) and table_mod.Table.fromHeader(vtab.asHeap()).array.isGrid())
            return self.recGridGet(instr, regs);
        const key2: u16 = @intCast(instr.aux);
        // The first read lands in `R[a]`; the second reads its key after.
        if (instr.a == key2) return self.abort(.nyi_opcode);
        const first: GetFrame = .{ .dst = instr.a, .tab = instr.b, .key = .{ .reg = instr.c }, .tab_od = .b, .key_od = .c, .frame_proto = proto };
        const mid = (try self.observedIndex(vtab, regs.get(instr.c))) orelse {
            // A handler answers the first lookup (tier 0's phase 0): it is
            // inlined, and its return makes the second (`finishIndex2Mid`).
            const depth = self.inline_depth;
            try self.getShape(regs, first);
            if (!self.active) return;
            if (self.inline_depth != depth + 1) return self.abort(.has_metatable);
            std.debug.assert(self.frames[depth].finish == .index2_mid);
            return;
        };
        // A grid row read by one key is a row view, which no shape models.
        if (isTableValue(mid) and table_mod.Table.fromHeader(mid.asHeap()).array.isGrid()) return self.abort(.nyi_opcode);
        try self.getShape(regs, first);
        if (!self.active) return;
        const rmid = try self.refOf(instr.a);
        return self.index2Second(regs, proto, instr.a, key2, .{ .ref = rmid, .value = mid });
    }

    /// The second lookup of a fused read: the table `mid` indexed by the
    /// key in register `key2` of the window `regs`, into `R[dst]` of the frame of `proto`. A
    /// function `__index` here is tier 0's phase 1, a `.finish_op` frame
    /// whose first result lands in `R[dst]` as a plain read's does.
    fn index2Second(self: *RecordingSession, regs: RegWindow, proto: *const Proto, dst: u16, key2: u16, mid: TabIn) !void {
        return self.getShape(regs, .{ .dst = dst, .tab_in = mid, .key = .{ .reg = key2 }, .tab_od = .loaded, .key_od = .aux, .frame_proto = proto, .phase = 1 });
    }

    /// Doc 77 §6.3: the first lookup's handler of a fused read returned `v`
    /// (ref `r`), the table the second lookup reads, in the frame running
    /// the instruction (window `regs`), whose second key tier 0's `finishOp`
    /// reads there too. As `finishMetaCompare`, the second lookup's
    /// guards stay in the `ret`'s ordinal, which has no snapshot: a failure
    /// is coarse and re-runs the iteration, so the handler is not called
    /// twice. A result that is not a table, or a grid (a bare read would
    /// deflate it), stays with tier 0.
    fn finishIndex2Mid(self: *RecordingSession, fr: InlineFrame, r: Ref, v: Value, regs: RegWindow) !void {
        const saved_pc = self.cur_pc;
        const saved_proto = self.cur_proto_id;
        defer {
            self.cur_pc = saved_pc;
            self.cur_proto_id = saved_proto;
        }
        self.cur_pc = fr.call_pc + 1;
        self.cur_proto_id = fr.caller_proto_id;
        const proto = self.frameProto();
        const ins = proto.code[fr.call_pc];
        if (!isTableValue(v)) return self.abort(.bad_type);
        if (table_mod.Table.fromHeader(v.asHeap()).array.isGrid()) return self.abort(.nyi_opcode);
        // Every read shape guards its table (`guard_table`), which pins the
        // handler's result as one.
        return self.index2Second(regs, proto, ins.a, @intCast(ins.aux), .{ .ref = r, .value = v });
    }

    /// Doc 77 §6.3: the handler answering a fused store's first lookup
    /// returned `v` (ref `r`): the store into it by the second key, in the
    /// frame running the instruction (window `regs`), whose operands tier
    /// 0's `finishOp` reads there too. Its guards follow the handler's
    /// return with no boundary of their own, so they exit coarse (§7 route
    /// 2).
    fn finishIndex2SetMid(self: *RecordingSession, fr: InlineFrame, r: Ref, v: Value, regs: RegWindow) !void {
        const saved_pc = self.cur_pc;
        const saved_proto = self.cur_proto_id;
        defer {
            self.cur_pc = saved_pc;
            self.cur_proto_id = saved_proto;
        }
        self.cur_pc = fr.call_pc + 1;
        self.cur_proto_id = fr.caller_proto_id;
        const proto = self.frameProto();
        const ins = proto.code[fr.call_pc];
        if (!isTableValue(v)) return self.abort(.bad_type);
        if (table_mod.Table.fromHeader(v.asHeap()).array.isGrid()) return self.abort(.nyi_opcode);
        return self.setShape(regs, .{ .tab_in = .{ .ref = r, .value = v }, .key = .{ .reg = ins.c }, .val = @intCast(ins.aux), .tab_od = .loaded, .key_od = .c, .val_od = .aux, .frame_proto = proto, .phase = 1 });
    }

    /// What `tbl[key]` reads for an index operation (`indexGet`): the raw
    /// value, else through a table `__index` chain of at most
    /// `MAX_INDEX_CHAIN` hops. Null when the chain reaches a handler that is
    /// not a table (tier 0 would call it) or is too long; nil when `v` is no
    /// table at all, which the shape then refuses.
    fn observedIndex(self: *RecordingSession, v: Value, key: Value) !?Value {
        var cur = v;
        var hops: u8 = 0;
        while (isTableValue(cur)) {
            const tbl = table_mod.Table.fromHeader(cur.asHeap());
            if (tbl.array.isGrid()) return Value.nil();
            const raw = tbl.get(key);
            if (!raw.isNil()) return raw;
            const mt = tbl.metatable orelse return raw;
            const h = try self.metamethodValue(mt, "__index");
            if (h.isNil()) return raw;
            if (!isTableValue(h) or hops >= MAX_INDEX_CHAIN) return null;
            hops += 1;
            cur = h;
        }
        return Value.nil();
    }

    /// Record `a[i][j]` (`get_index2`, `dst=a tab=b row=c col=aux`) as a flattened-
    /// grid cell read (doc 14, Phase 8). Emits, in order: `guard_grid` + `guard_stride`
    /// on the table, `guard_int` on row + col, the `garow`/`gcell` address chain with
    /// `guard_bounds` (row) + `guard_gcol` (col), then `guard_gpresent` + `gload`.
    /// Aborts (leaving tier-0 untouched) unless the container is already a grid with an
    /// **int or f64** element lane and the access is a *present, in-bounds* cell — every
    /// other shape (a not-yet-inflated nested table, an out-of-bounds/hole cell) runs on
    /// tier-0.
    pub fn recGridGet(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        // Like recArrayGet: a grid load after a sunk store would read stale on-trace.
        if (self.pending_stores.items.len > 0) return self.abort(.store_after_load);
        const col_reg: u16 = @intCast(instr.aux);
        const vtab = regs.get(instr.b);
        const vrow = regs.get(instr.c);
        const vcol = regs.get(col_reg);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        if (!vrow.isInt() or !vcol.isInt()) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.metatable != null) return self.abort(.has_metatable);
        const ap = &tbl.array;
        if (ap.lane != .grid) return self.abort(.nyi_opcode); // not inflated → nested-table path (deferred)
        if (!ap.grid_elem.isInt() and ap.grid_elem != .f64) return self.abort(.nyi_opcode); // only int + f64 cells lower
        if (ap.stride > std.math.maxInt(i32)) return self.abort(.bad_type); // guard_stride aux is i32
        const row = vrow.asInt();
        const col = vcol.asInt();
        if (row < 1 or row > @as(i64, @intCast(ap.gridRows()))) return self.abort(.bad_type);
        if (col < 1 or col > @as(i64, @intCast(ap.stride))) return self.abort(.bad_type);
        const loaded = ap.gridGet(@intCast(row - 1), @intCast(col - 1));
        if (loaded.isNil()) return self.abort(.bad_type); // hole — not a profitable trace

        const ge: i32 = @intFromEnum(ap.grid_elem);
        const stride_aux: i32 = @intCast(ap.stride);
        const rtab = try self.refOf(instr.b);
        self.stampProv(try self.emit(.{ .op = .guard_grid, .a = rtab, .aux = ge }), .grid_shape, .b, .neutral);
        self.stampProv(try self.emit(.{ .op = .guard_stride, .a = rtab, .aux = stride_aux }), .grid_stride, .b, .neutral);
        const rrow = try self.refOf(instr.c);
        try self.guardInt(rrow, .row_type, .c);
        const rcol = try self.refOf(col_reg);
        try self.guardInt(rcol, .col_type, .aux);
        const garow = try self.emit(.{ .op = .garow, .a = rtab, .b = rrow, .aux = ge });
        self.stampProv(try self.emit(.{ .op = .guard_bounds, .a = garow }), .row_bounds, .none, .neutral); // row in [1,rows]
        const gcell = try self.emit(.{ .op = .gcell, .a = garow, .b = rcol, .aux = ge });
        // guard_gcol carries the column ref in `.b` (col in [1,stride]); native keeps
        // it live for the range-compare, the oracle re-reads gcell.b instead.
        self.stampProv(try self.emit(.{ .op = .guard_gcol, .a = gcell, .b = rcol }), .col_bounds, .none, .neutral);
        self.stampProv(try self.emit(.{ .op = .guard_gpresent, .a = gcell }), .present, .none, .neutral);
        const rload = try self.emit(.{ .op = .gload, .a = gcell, .aux = ge, .ty = obsTypeOf(loaded) });
        self.setReg(instr.a, rload);
    }

    /// Record `a[i][j]=v` (`set_index2`, `tab=a row=b col=c val=aux`) as a flattened-
    /// grid cell write (doc 14, Phase 8). Mirrors `recGridGet`'s addressing, then
    /// `guard_fits` + `gstore`. Aborts unless the store is an in-grid, in-bounds,
    /// in-lane cell write: a new row (`row>rows`) or column past `stride` would GROW
    /// the grid, and an out-of-lane value would WIDEN it — both reshape/realloc the
    /// flat buffer, which the on-trace store cannot do, so they run on tier-0 (the
    /// guards then side-exit on a later iteration that would reshape). Phase 8a keeps
    /// the C1 deopt-replay rule simple: a store after *any* heap read aborts (no
    /// store-sinking yet) — matmul's hot inner loop is read-only, so this is free.
    /// `R[a][R[b]][R[c]] = R[aux]` (`set_index2`). A grid is a cell store
    /// (`recGridSet`). A plain table records as tier 0's two steps
    /// (`fusedStore`): the row read by the first key, then the store into it
    /// by the second, each with its own shape. Tier 0 first tries to inflate
    /// a table not yet marked `no_grid` (`fusedStoreGrid`), so the trace
    /// proves the mark (`GUARD_TABLE_NO_GRID`); a table that would inflate
    /// (`Heap.gridPlan`) stays with tier 0. The row is held in no
    /// register (`GetFrame.out`). A function `__index` on the first lookup
    /// is inlined with finish `.index2_set_mid`, and its return makes the
    /// store (`finishIndex2SetMid`); a function `__newindex` on the row is
    /// the store shape's, inlined. Stays with tier 0: a row that is absent,
    /// not a table or a grid.
    fn recIndex2Set(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        const vtab = regs.get(instr.a);
        if (!isTableValue(vtab)) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.recGridSet(instr, regs);
        // Recording runs before tier 0 executes the store, so a table not
        // yet ruled out is still unmarked here. Tier 0 marks it now unless it
        // qualifies to inflate, and the trace then proves the mark on entry.
        if (!tbl.no_grid and gc.Heap.gridPlan(tbl) != null) {
            self.dbg("nyi set_index2: container would inflate to a grid pc={d}", .{self.cur_pc});
            return self.abort(.nyi_opcode);
        }
        const val_reg: u16 = @intCast(instr.aux);
        const observed = try self.observedIndex(vtab, regs.get(instr.b));
        if (observed) |mid| {
            if (!isTableValue(mid) and Bytes.asBytes(mid) == null) return self.abort(.bad_type);
            // A grid row stored to by one key would deflate its grid.
            if (isTableValue(mid) and table_mod.Table.fromHeader(mid.asHeap()).array.isGrid()) return self.abort(.nyi_opcode);
        }
        const rtab = try self.refOf(instr.a);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_NO_GRID | GUARD_TABLE_ANY_META | GUARD_TABLE_ALLOW_GRID }), .container_type, .a, .neutral);
        const mid = observed orelse {
            // A handler answers the first lookup (tier 0's phase 0): it is
            // inlined, and its return makes the store.
            const depth = self.inline_depth;
            try self.getShape(regs, .{ .dst = instr.a, .tab = instr.a, .key = .{ .reg = instr.b }, .tab_od = .a, .key_od = .b, .frame_proto = proto });
            if (!self.active) return;
            if (self.inline_depth != depth + 1) return self.abort(.has_metatable);
            std.debug.assert(self.frames[depth].finish == .index2_set_mid);
            return;
        };
        var held: ?Ref = null;
        try self.getShape(regs, .{ .dst = instr.a, .tab = instr.a, .key = .{ .reg = instr.b }, .tab_od = .a, .key_od = .b, .out = &held });
        if (!self.active) return;
        const rmid = held orelse return self.abort(.nyi_opcode);
        return self.setShape(regs, .{ .tab_in = .{ .ref = rmid, .value = mid }, .key = .{ .reg = instr.c }, .val = val_reg, .tab_od = .loaded, .key_od = .c, .val_od = .aux, .frame_proto = proto, .phase = 1 });
    }

    pub fn recGridSet(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        const val_reg: u16 = @intCast(instr.aux);
        const vtab = regs.get(instr.a);
        const vrow = regs.get(instr.b);
        const vcol = regs.get(instr.c);
        const vval = regs.get(val_reg);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        if (!vrow.isInt() or !vcol.isInt()) return self.abort(.bad_type);
        if (vval.isNil()) return self.abort(.bad_type); // hole-punch — out of scope
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.metatable != null) return self.abort(.has_metatable);
        const ap = &tbl.array;
        if (ap.lane != .grid) return self.abort(.nyi_opcode);
        if (!ap.grid_elem.isInt() and ap.grid_elem != .f64) return self.abort(.nyi_opcode); // only int + f64 cells lower
        if (ap.stride > std.math.maxInt(i32)) return self.abort(.bad_type);
        const row = vrow.asInt();
        const col = vcol.asInt();
        if (row < 1 or row > @as(i64, @intCast(ap.gridRows()))) return self.abort(.bad_type); // grow row → tier-0
        if (col < 1 or col > @as(i64, @intCast(ap.stride))) return self.abort(.bad_type); // grow stride → tier-0
        if (!arr.ArrayPart.laneFits(ap.grid_elem, vval)) return self.abort(.bad_type); // widen elem → tier-0
        // C1 (deopt-replay idempotence): a store after any prior heap read could
        // double-apply when a side-exit re-runs the iteration against the already-
        // mutated grid. Phase 8a aborts rather than sinking (see recArraySet for the
        // sinking machinery a later phase can extend to grids).
        if (self.traceHasHeapLoad()) return self.abort(.store_after_load);

        const ge: i32 = @intFromEnum(ap.grid_elem);
        const stride_aux: i32 = @intCast(ap.stride);
        const rval = try self.refOf(val_reg);
        const rtab = try self.refOf(instr.a);
        self.stampProv(try self.emit(.{ .op = .guard_grid, .a = rtab, .aux = ge }), .grid_shape, .a, .neutral);
        self.stampProv(try self.emit(.{ .op = .guard_stride, .a = rtab, .aux = stride_aux }), .grid_stride, .a, .neutral);
        const rrow = try self.refOf(instr.b);
        try self.guardInt(rrow, .row_type, .b);
        const rcol = try self.refOf(instr.c);
        try self.guardInt(rcol, .col_type, .c);
        const garow = try self.emit(.{ .op = .garow, .a = rtab, .b = rrow, .aux = ge });
        self.stampProv(try self.emit(.{ .op = .guard_bounds, .a = garow }), .row_bounds, .none, .neutral);
        const gcell = try self.emit(.{ .op = .gcell, .a = garow, .b = rcol, .aux = ge });
        self.stampProv(try self.emit(.{ .op = .guard_gcol, .a = gcell, .b = rcol }), .col_bounds, .none, .neutral);
        self.stampProv(try self.emit(.{ .op = .guard_fits, .a = rval, .aux = ge }), .value_fits, .aux, .neutral);
        // No guard_gpresent: gstore *creates* presence (mirrors astore).
        _ = try self.emit(.{ .op = .gstore, .a = gcell, .b = rval, .aux = ge });
    }

    /// C1 support: has *any* heap read — a packed-array `aload`, a hash-field
    /// `hload` (doc 11), OR a grid-cell `gload` (doc 14) — been recorded so far in
    /// this trace? Used by `recArraySet`/`recHashSet`/`recGridSet` to decide whether a
    /// write is a read-modify-write that must be deopt-sunk (or, for grids in Phase 8a,
    /// aborted). This is the conservative-sound C1 rule: in a straight-line trace any
    /// earlier read can influence a later write through its value (data) or through a
    /// guard that selected the path (control), and a side-exit replays the iteration
    /// against the already-mutated heap. Rejecting on the mere presence of an earlier
    /// read covers both channels without per-value taint reasoning. A pure-write loop
    /// (no `aload`/`hload`/`gload`, e.g. nsieve's sieve clear) is unaffected. The three
    /// load kinds are pooled because an `aload`-then-`hstore` (or any cross pair) is
    /// just as deopt-unsound as same-kind RMW.
    pub fn traceHasHeapLoad(self: *const RecordingSession) bool {
        for (self.instrs.items) |ins| {
            // `uload` (doc 43 P5) is a heap read for the C1 store-sink
            // decision: a store following it is a read-modify-write whose
            // write must defer below every guard.
            // `load_meta` (doc 77) too, fail-closed: no trace store writes
            // the metatable field, but it reads the table's state. And
            // `uvload` (doc 77 §6.6), `uload`'s computed-callee twin.
            if (ins.op == .aload or ins.op == .hload or ins.op == .gload or ins.op == .uload or ins.op == .guard_absent or ins.op == .load_meta or ins.op == .uvload or ins.op == .tconcat or ins.op == .sdecode or ins.op == .sgsub or ins.op == .tnext or ins.op == .tlen) return true;
        }
        return false;
    }

    /// Has this trace already read any ARRAY-part state (`aload`/`gload`) or a
    /// table length (`alen`)? The narrower cousin of `traceHasHeapLoad` for the
    /// APPEND branch's C1 idempotence bar (doc 43 P4): an append mutates only
    /// array-part state (a slot + `asize`), and `guard_append` re-proves the
    /// table's hash EMPTY every iteration — while an `hload`'s dominating
    /// `guard_hash` requires a POPULATED cell in its table. If the two tables
    /// were ever the same, the guards contradict at runtime and the iteration
    /// side-exits BEFORE the append executes, so a pure hash-field read can
    /// never witness an append and is safe to precede one (the method-call
    /// idiom: `self.nx`/`self.image` hloads feeding an `image[pos] = p` fill).
    /// Array reads and `alen`s of ANY ref stay barred — a different SSA root
    /// may alias the appended table (fail-closed, no alias analysis).
    pub fn traceHasArrayRead(self: *const RecordingSession) bool {
        for (self.instrs.items) |ins| {
            if (ins.op == .aload or ins.op == .gload or ins.op == .alen or ins.op == .tlen or ins.op == .guard_absent or ins.op == .tconcat or ins.op == .sdecode or ins.op == .sgsub or ins.op == .tnext) return true;
        }
        return false;
    }

    /// Has this trace already read `#t` (an `.alen`) of the SAME table `rtab`?
    /// The push idiom `t[#t+1] = v` reads the table's own length to form the
    /// append index, then appends — growing that very length. Under coarse C1
    /// deopt-replay a loop-done side-exit re-runs the final body iteration, and
    /// the re-run observes the now-longer `#t`, so the append double-applies at
    /// `asize+1` (doc 43 P0d: a16/a20 diverged, t0=N vs trace=N+1). A loop-var-
    /// indexed append (`t[i]=v`, nsieve) never reads `#t` and is idempotent, so
    /// it stays traced. Fail-closed: any `alen(rtab)` in the trace bars the
    /// append. Correct native tracing of the push idiom is a perf follow-up
    /// (needs a loop-done snapshot that pins the pre-append length).
    fn traceHasAlenOf(self: *const RecordingSession, rtab: Ref) bool {
        for (self.instrs.items) |ins| {
            if ((ins.op == .alen or ins.op == .tlen) and ins.a == rtab) return true;
        }
        return false;
    }

    /// Reuse an earlier `href(rtab, rkey)` + `guard_hash` when no state-effect
    /// op intervened (keeps RMW patterns like `counts[k] = counts[k] + 1` to a
    /// single dynamic `resolveHashCell` lookup).
    fn lastUnmutatedHref(self: *const RecordingSession, rtab: Ref, rkey: Ref) ?Ref {
        var idx: usize = self.instrs.items.len;
        while (idx > 0) {
            idx -= 1;
            const ins = self.instrs.items[idx];
            if (ins.op == .href and ins.a == rtab and ins.b == rkey) {
                if (idx + 1 < self.instrs.items.len and
                    self.instrs.items[idx + 1].op == .guard_hash and
                    self.instrs.items[idx + 1].a == @as(Ref, @intCast(idx)))
                {
                    return @intCast(idx);
                }
            }
            if (trace_ir.isStateEffectOp(ins.op)) return null;
        }
        return null;
    }

    /// Reuse an earlier `.alen`/`.tlen` of the same table ref when no
    /// state-effect op (and no pending sunk store) intervened. Keeps repeated
    /// `#t` reads (e.g. `if #t > 0 then ... t[#t]; t[#t] = nil end`) to one
    /// border query in both ordinary and precise traces.
    fn lastUnmutatedLenRef(self: *const RecordingSession, rtab: Ref) ?Ref {
        if (self.pending_stores.items.len > 0) return null;
        var idx: usize = self.instrs.items.len;
        while (idx > 0) {
            idx -= 1;
            const ins = self.instrs.items[idx];
            if ((ins.op == .alen or ins.op == .tlen) and ins.a == rtab) return @intCast(idx);
            if (trace_ir.isStateEffectOp(ins.op)) return null;
        }
        return null;
    }

    /// Is `v` a heap **string** — i.e. an `obj.field`-shaped (hash-part) table key?
    /// The compiler lowers every `obj.field` to `get_index`/`set_index` with an
    /// interned-string key, so this is the gate that routes such accesses to the
    /// hash-field path (doc 11) instead of the integer-array path.
    pub fn isStringKey(v: Value) bool {
        return v.isHeap() and v.heapType() == .string;
    }

    /// H1 native seeding (Approach B, doc 11 §5). Register the loop-invariant
    /// **value-cell pointer** of a constant-key field access as a `hash_cell` entry
    /// input so the *native* path can read the cell from the slab prologue
    /// (`[rsi + slot*8]`), exactly as U0 hoists an upvalue/global. Returns the
    /// synthetic slab slot to stamp into `href.aux`, or `null` when the cell can't be
    /// seeded — in which case the trace is still valid at **tier-1a** (the oracle
    /// re-derives the cell from `href`'s `(table,key)` operands each iteration and
    /// ignores `aux`); only *native* execution declines for this entry.
    ///
    /// `rtab` must resolve to a `slot_load` so the dispatch loop can re-read the
    /// table value from an anchor slot every entry; a table produced on-trace (e.g. a
    /// call result) isn't seedable. `rkey` is the `konst` ref whose `aux` is the
    /// key's const-pool index — recorded as `source` so `seedTraceInputs` can recover
    /// the key `Value` and call `Table.fieldPtr`. `count` is the recorded
    /// `hash.count()` (the `guard_hash` aux) the seed re-validates at entry, the
    /// native analogue of the oracle's per-iteration `guard_hash` population check.
    ///
    /// Unlike `recInputGet`, exhausting the input budget is **not** an abort: the
    /// tier-1a trace stands, native just declines (returns `null`). An RMW's read and
    /// write `href`s dedup onto one slot via `hash_cell_dedup`.
    pub fn seedHashCell(self: *RecordingSession, rtab: Ref, rkey: Ref, count: u32, hrefk_aux: i32) !?u16 {
        // One-shot traces (.head/.cont) execute their body once per entry, so
        // hoisting `href` into a `.hash_cell` entry seed pays a C-ABI
        // `nativeSeedFn -> seedHashCell` lookup for one use instead of inline
        // `hrefk` (slot+mask check), and sets `has_hash_seed = true` which
        // disqualifies them from `headEpisodeQuiet`/`enterOneShotLane` and
        // `sibling_handoff`. Keep `.hash_cell` on `.root`/`.side`/`.continuation`
        // where heterogeneous-layout tables or multi-iteration loops benefit.
        if ((self.kind == .head or self.kind == .cont) and hrefk_aux < -1) return null;
        const tab_instr = self.instrs.items[@intCast(rtab)];
        // The table must live in a re-readable anchor slot (a `slot_load`, which both
        // an ordinary register read and a U0-seeded upvalue/global resolve to). A
        // table computed on-trace has no entry slab slot to re-resolve from.
        if (tab_instr.op != .slot_load) return null;
        const table_reg: u16 = @intCast(tab_instr.aux);
        const key_const: u32 = @intCast(self.instrs.items[@intCast(rkey)].aux);

        const dkey = (@as(u64, table_reg) << 32) | key_const;
        if (self.hash_cell_dedup.get(dkey)) |slot| return slot;

        // Budget/index guards mirror `recInputGet`, but a miss declines native rather
        // than aborting the (still-valid-at-tier-1a) trace.
        if (self.input_seeds.items.len >= MAX_TRACE_INPUTS) return null;
        if (self.next_input_slot == std.math.maxInt(u16)) return null;

        const slot = self.next_input_slot;
        self.next_input_slot += 1;
        try self.input_seeds.append(self.gpa, .{
            .kind = .hash_cell,
            .source = key_const,
            .slot = slot,
            .table_reg = table_reg,
            .expected_count = count,
            // Doc 49 P5: the hrefk fallback hint for when emission discovers
            // the root is carried-heap and deactivates this seed. Same
            // observed table + key within one recording (dedup key), so the
            // first stamp is the only stamp.
            .hrefk_aux = hrefk_aux,
        });
        try self.hash_cell_dedup.put(self.gpa, dkey, slot);
        return slot;
    }

    /// The hrefk `(slot, mask)` encoding for a HEAP (string) constant key
    /// present LIVE in the observed table, else `-1`. Scalar-key hrefk is
    /// deferred (doc 49) — the native key guard compares the node key's
    /// `GcHeader.id`, which only heap keys have. Shared by `hrefAuxFor` (the
    /// dynamic-root aux) and `seedHashCell` (the doc 49 P5 fallback hint
    /// stamped into the seed), so both record the identical encoding.
    fn hrefkAuxOf(tbl: *const table_mod.Table, vkey: Value) i32 {
        if (vkey.isHeap()) {
            if (tbl.hashSlotOf(vkey)) |sm| {
                if (trace_ir.HrefAux.encode(sm.slot, sm.mask)) |aux| return aux;
            }
        }
        return -1;
    }

    /// The `href.aux` for a hash-field access (doc 49): seed slab slot when the
    /// root is invariant, else the hrefk `(slot, mask)` encoding, else `-1`
    /// (the per-iteration `resolveHashCell` callout).
    fn hrefAuxFor(seed_slot: ?u16, tbl: *const table_mod.Table, vkey: Value) i32 {
        if (seed_slot) |s| return @as(i32, s);
        return hrefkAuxOf(tbl, vkey);
    }

    /// Record `t.field` (`get_index`, `dst=a b=table c=key`, key an interned
    /// string) as a hash-part field read. The string analogue of `recArrayGet`.
    /// Emits, in order: `guard_table`(table) → `href`(table, keyconst) →
    /// `guard_hash`(href, aux=recorded population) → `hload`(href) → the existing
    /// type-guard on the `hload` ref (`guard_int`/`guard_float`/…). The cell address
    /// is loop-invariant for a constant key (hoistable to the native prologue in
    /// H1), so the read mirrors the array `aref`/`aload` path. Aborts (leaving
    /// tier-0 untouched) unless the access is a *present, constant-key* hash
    /// field — the only shape the oracle/native path models. A metatable is
    /// allowed (doc 77 §5.3): a present slot never consults it, and the
    /// pinned cell's `guard_hash` exits once the slot could be absent:
    ///   * non-table container → `.bad_type`;
    ///   * key absent from the hash part at record time → `.bad_type` (an absent-key
    ///     access is the migrate/`__index`/grow territory v1 excludes; the present-
    ///     key rule is what keeps the hoisted cell from dangling);
    ///   * computed (non-`konst`) key → `.bad_type` (a runtime-varying key cannot be
    ///     pinned to one cell — v1 scope; `t[expr]` stays tier-0);
    ///   * a pending (sunk) store that MAY-aliases this load → `.bad_type` (doc 08
    ///     §2026-08-20): the deferred-store buffer is consulted first via
    ///     `forwardPendingHashLoad` — a MUST-alias forwards the pending value, a
    ///     proven NO falls through to the heap read, and only the ambiguous
    ///     same-key/different-table-ref case aborts fail-closed.
    /// General absent lookup. Keep the nil constant behind a runtime proof;
    /// never specialize an observed absence into an unconditional result.
    fn recordAbsentGet(self: *RecordingSession, regs: RegWindow, f: GetFrame) RecordError!void {
        const key = frameKeyValue(regs, f);
        const rtab = try self.frameTabRef(f.tab, f.tab_in);
        const rkey = f.key_ref orelse if (key.isNumber())
            try self.keyRefNarrowed(f.key.reg, f.key_od, key)
        else
            try self.operandRef(f.key);
        if (!key.isNumber() and self.konstValueOf(rkey) == null) {
            if (!isStringKey(key)) return self.abort(.bad_type);
            if (!self.isProvenStringRef(rkey)) {
                self.stampProv(try self.emit(.{ .op = .guard_string, .a = rkey }), .value_type, f.key_od, .neutral);
            }
        }
        // Pending mutations are not yet in the executor heap. The existing
        // forwarding paths either resolve them or refuse ambiguous aliases.
        const vtab = frameTabValue(regs, f.tab, f.tab_in);
        if (key.isNumber()) {
            if (self.landForward(f, try self.forwardArrayLoadRef(rtab, rkey, keyIndexOf(key).?, vtab.asHeap()))) return;
        } else if (self.landForward(f, try self.forwardHashLoadRef(rtab, rkey, vtab.asHeap()))) return;
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = metaAux(tbl) }), .container_type, f.tab_od, .neutral);
        self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rtab, .b = rkey }), .present, .loaded, .neutral);
        // Doc 77 §5.3: a raw miss on a table with a metatable reads nil only
        // while that metatable has no `__index`; `rawget` never asks. An
        // `__index` table repeats the read on it (§6.2), as `indexResolve`
        // does. A Lua function `__index` is called as `handler(t, k)` with the
        // key as the instruction read it (not narrowed: tier 0 passes the
        // register), when the instruction gives it a frame (Phase 4); any
        // other present `__index` stops the recording (`guardNoMetamethod`).
        if (tbl.metatable) |mt| if (!f.raw) {
            if (try self.metamethodIsTable(mt, "__index")) {
                const next = (try self.metaTableHop(rtab, mt, "__index", f.hops, f.tab_od)) orelse return;
                var nf = f;
                nf.tab_in = .{ .ref = next.ref, .value = Value.heap(&next.tbl.header) };
                nf.tab_od = .none;
                nf.hops = f.hops + 1;
                return self.getShape(regs, nf);
            }
            if (f.out != null) return self.abort(.has_metatable);
            if (f.frame_proto) |fp| if (try self.metamethodIsClosure(mt, "__index")) {
                const args = [_]Ref{ rtab, try self.operandRef(f.key) };
                return self.recMetaCall(fp, rtab, mt, "__index", &args, f.tab_od, .{ .phase = f.phase });
            };
            if (!try self.guardNoMetamethod(rtab, mt, "__index", f.tab_od, f.dst)) return;
        };
        if (f.out != null) return self.abort(.bad_type);
        self.setReg(f.dst, try self.konst(Value.nil()));
    }

    /// Whether `mt`'s `name` field is a table, i.e. a chain hop (doc 77
    /// §6.2). False when the name is not interned (`guardNoMetamethod`
    /// then aborts) or the field is absent or not a table.
    fn metamethodIsTable(self: *RecordingSession, mt: *const table_mod.Table, name: []const u8) !bool {
        const v = try self.metamethodValue(mt, name);
        return v.isHeap() and v.heapType() == .table;
    }

    /// Whether `mt`'s `name` field is a Lua function, which tier 0 calls in
    /// a frame of its own (`metaCall`); a native is called in place.
    fn metamethodIsClosure(self: *RecordingSession, mt: *const table_mod.Table, name: []const u8) !bool {
        const v = try self.metamethodValue(mt, name);
        return v.isHeap() and v.heapType() == .function;
    }

    /// `mt`'s raw `name` field; nil when the name is not interned.
    fn metamethodValue(self: *RecordingSession, mt: *const table_mod.Table, name: []const u8) !Value {
        const key_ref = (try self.foldInternedStr(name)) orelse return Value.nil();
        return mt.get(self.konstValueOf(key_ref).?);
    }

    /// Doc 77 §6.2: a store to an absent key of `tbl` (a table with a
    /// metatable, not raw). With a table `__newindex` the store is redone
    /// on that table (`newindexResolve`): `guard_absent` on this one, the
    /// hop, then the store shape on the next table, whose own rules apply
    /// (a present key overwrites; an absent one hops again or aborts as an
    /// insert). A Lua function `__newindex` is called as `handler(t, k, v)`
    /// when the instruction gives it a frame (Phase 4, `recMetaCall`), with
    /// the key and value as the instruction read them. Anything else
    /// aborts: an insert with no `__newindex` is deferred hash insertion.
    /// This table is only read, so its frozenness does not matter, as in
    /// tier 0.
    fn recordNewindexHop(self: *RecordingSession, regs: RegWindow, f: SetFrame, tbl: *const table_mod.Table) RecordError!void {
        const mt = tbl.metatable.?;
        const hop = try self.metamethodIsTable(mt, "__newindex");
        if (!hop and !(f.frame_proto != null and try self.metamethodIsClosure(mt, "__newindex")))
            return self.recPreciseTset(regs, f, .has_metatable);
        const vkey = operandValue(regs, f.key);
        const vtab = frameTabValue(regs, f.tab, f.tab_in);
        const rtab = try self.frameTabRef(f.tab, f.tab_in);
        const rkey = if (vkey.isNumber())
            try self.keyRefNarrowed(f.key.reg, f.key_od, vkey)
        else
            try self.operandRef(f.key);
        if (!vkey.isNumber() and self.konstValueOf(rkey) == null) return self.abort(.bad_type);
        // A pending store that reaches this key would have made it present
        // (tier 0 has run it), so a forward means the alias analysis and
        // the heap disagree: stop.
        if (vkey.isNumber()) {
            // Array stores are buffered only in-bounds and present, so they
            // cannot be this absent slot; the hash buffer cannot hold an
            // integer key.
        } else switch (try self.forwardHashLoadRef(rtab, rkey, vtab.asHeap())) {
            .stopped => return,
            .hit => return self.abort(.store_fwd_ambiguity),
            .miss => {},
        }
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_ALLOW_GRID }), .container_type, f.tab_od, .neutral);
        self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rtab, .b = rkey }), .present, .none, .neutral);
        if (!hop) {
            const args = [_]Ref{ rtab, try self.operandRef(f.key), try self.refOf(f.val) };
            return self.recMetaCall(f.frame_proto.?, rtab, mt, "__newindex", &args, f.tab_od, .{ .phase = f.phase });
        }
        const next = (try self.metaTableHop(rtab, mt, "__newindex", f.hops, f.tab_od)) orelse return;
        var nf = f;
        nf.tab_in = .{ .ref = next.ref, .value = Value.heap(&next.tbl.header) };
        nf.tab_od = .none;
        nf.hops = f.hops + 1;
        nf.own_global = false;
        return self.setShape(regs, nf);
    }

    pub fn recHashGet(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        return self.hashGetShape(regs, .{ .dst = instr.a, .tab = instr.b, .key = .{ .reg = instr.c }, .tab_od = .b, .key_od = .c, .frame_proto = proto });
    }

    pub fn hashGetShape(self: *RecordingSession, regs: RegWindow, f: GetFrame) RecordError!void {
        const vtab = frameTabValue(regs, f.tab, f.tab_in);
        const vkey = frameKeyValue(regs, f);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        // A metatable (doc 77 §5.3): a present field never consults it, and
        // `hload`'s fused tag check exits if the field is gone (a dead cell
        // reads nil), so the read records under `GUARD_TABLE_ANY_META`. A miss
        // is `recordAbsentGet`'s, which proves "no `__index`".
        const cell = tbl.fieldPtr(vkey) orelse return self.recordAbsentGet(regs, f);
        // Field-type restriction (the hash analogue of the narrow-array-lane rule).
        // A present cell holds a non-`nil` tagged `Value` of any type. We trace
        // **int/float/bool/function/table/string/native** fields. The historic
        // objection to bool —
        // "there is no strict bool guard; `guard_true` waves a truthy heap value
        // through" — is answered LuaJIT-style (doc 43 P1): the **load's own tag
        // check** is the strict guard. `hload ty=.boolean` tag-checks the cell in
        // BOTH tiers (tier-1a `type_ok`, native `cmp byte [cell], TAG_BOOL`) and
        // side-exits at the load, before any consumer, so a field drifting
        // bool→heap never flows on-trace. (The old "the scalar exec-log encoder
        // can't take it" half of the objection was already dead — doc 32: the log
        // silently drops unencodables, is viz-only, mutually exclusive with
        // native, and `execlogser.toWire` encodes bools anyway.)
        // A FUNCTION field (doc 43 P2 — `local m = self.method` / `obj:method()`
        // dispatch) records as `hload ty=.heap` + an immediate `guard_func`
        // pinning the closure's `Proto.id` (doc 02: a stable id, never a pointer
        // — survives keyframe restore). Proto-id identity — not closure identity
        // — is sound because nothing about a computed callee's cells is baked:
        // its upvalue reads are `uvload`s through the loaded closure itself
        // (doc 77 §6.6, `recComputedCalleeUpval`), so two closures of one proto
        // each read their own cells, and the proto fixes the cell count. Writes
        // and alias-class reads through a computed callee still abort
        // `.cross_frame`. INVARIANT (doc 43 §5, as amended by doc 77 §6.6): a
        // path that seeds or bakes anything about a computed callee's cells at
        // entry must tighten `guard_func` to closure `GcHeader.id` first.
        // A TABLE field (doc 43 P3 — `local image = self.image` inside a loop
        // body, the array3d shape) records as `hload ty=.heap` + an immediate
        // `guard_table` — the exact mirror of the `.value`-lane array-of-structs
        // element pin (`arrayGetShape`). The loaded ref then roots downstream
        // array/hash accesses as a DYNAMIC (per-iteration) table: native lowers
        // its guard_table/guard_lane/guard_hash in-body and resolves href via
        // the `resolveHashCell` callout (no entry seed — `seedHashCell` already
        // declines a non-slot_load root). Metatable-free is checked at record
        // time here AND at run time by guard_table, like the element precedent.
        // A STRING field (doc 85 — `obj.name`) records as `hload ty=.heap` + an
        // immediate `guard_string`, the type pin; a string consumer's own
        // `guard_string` (`stringArgRef`) dedups against it.
        // A NATIVE field (doc 85 — `math.floor`, any library function called
        // by its qualified name) records as `hload ty=.heap` and NO guard at
        // the load: whoever relies on what the native is pins it there, as
        // for a slot-loaded native (`guardBuiltinCallee`'s `guard_builtin`,
        // `recHostCall`'s `guard_native`, or nothing when the trace ends at
        // the call and tier-0 makes it). No op says only "a native".
        // Userdata and the other heap types still abort.
        const fv = cell.*;
        const is_fn_field = fv.isHeap() and fv.heapType() == .function;
        const is_tbl_field = fv.isHeap() and fv.heapType() == .table;
        const is_bytes_field = Bytes.asBytes(fv) != null;
        const is_str_field = fv.isHeap() and fv.heapType() == .string;
        const is_native_field = fv.isHeap() and fv.heapType() == .native;
        if (!(fv.isInt() or fv.isFloat() or fv.isBool() or is_fn_field or is_tbl_field or is_bytes_field or is_str_field or is_native_field)) return self.abort(.nyi_opcode);
        // Loading a table field consults none of its metatable (the element
        // precedent in `arrayGetShape`).
        const field_aux: i32 = if (is_tbl_field) metaAux(table_mod.Table.fromHeader(fv.asHeap())) else 0;
        const rkey = try self.operandRef(f.key);
        const is_konst_key = self.instrs.items[@intCast(rkey)].op == .konst;
        if (!is_konst_key) {
            if (!isStringKey(vkey)) return self.abort(.bad_type);
            if (!self.isProvenStringRef(rkey)) {
                self.stampProv(try self.emit(.{ .op = .guard_string, .a = rkey }), .value_type, f.key_od, .neutral);
            }
        }

        const rtab = try self.frameTabRef(f.tab, f.tab_in);
        // Resolve against the deferred-store buffer BEFORE emitting the load chain
        // (doc 08 §2026-08-20): a MUST-alias forwards the pending value (the store
        // side already emitted `guard_table`/`href`/`guard_hash`/`guardNum` on this
        // same table ref + key, so no chain is re-emitted here), NO keeps
        // scanning / falls through to the heap read, MAY promotes/aborts fail-closed.
        if (self.landForward(f, try self.forwardHashLoadRef(rtab, rkey, vtab.asHeap()))) return;
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = metaAux(tbl) | GUARD_TABLE_ALLOW_GRID }), .container_type, f.tab_od, .neutral);
        const ref = if (self.lastUnmutatedHref(rtab, rkey)) |prev| prev else blk: {
            // Seed the loop-invariant cell pointer for native (H1) when the key is
            // a constant; dynamic string keys resolve per-iteration via `resolveHashCell`
            // (`aux = -1`). The tier-1a oracle ignores `aux`.
            const count: u32 = @intCast(tbl.hash.count());
            const href_aux: i32 = if (is_konst_key) blk2: {
                const seed_slot = try self.seedHashCell(rtab, rkey, count, hrefkAuxOf(tbl, vkey));
                break :blk2 hrefAuxFor(seed_slot, tbl, vkey);
            } else -1;
            const hr = try self.emit(.{ .op = .href, .a = rtab, .b = rkey, .aux = href_aux });
            // Fused native producer-exit (A-i.3): native `href` side-exits at the address
            // node on cell-resolution failure (`nativegen.zig`), no `guard_*` — same guest
            // hash access as `guard_hash`, so it shares `(hash_struct, b)`.
            self.stampProv(hr, .hash_struct, f.tab_od, .neutral);
            self.stampProv(try self.emit(.{ .op = .guard_hash, .a = hr, .aux = @intCast(count) }), .hash_struct, f.tab_od, .neutral);
            break :blk hr;
        };
        const rload = try self.emit(.{ .op = .hload, .a = ref, .ty = obsTypeOf(fv) });
        // Fused native producer-exit (A-i.3): native `hload` side-exits at the load on
        // a field-type change, no `guard_*` node — same site as the consumer guardNum.
        self.stampProv(rload, .field_type, .loaded, .neutral);
        self.landGet(f, rload);
        // Decompose the tagged-cell load into a typed load + the existing consumer
        // type-guard (mirrors `slot_load` + `guardNum`): native lowers `hload` to a
        // tag-check + payload load of the guarded kind. The oracle returns the whole
        // `Value`, so this guard is what makes the two agree on the side-exit
        // iteration (and pins the field type — int→float etc. side-exits).
        // A BOOL field takes no `guardNum` (there is no numeric guard to give it):
        // its strict type pin IS the `hload ty=.boolean` fused tag exit above —
        // both tiers side-exit at the load itself on a tag flip, so the ref is
        // bool-proven for every consumer (`guard_true`/`guard_false`, or a P1
        // bool `hstore` requiring a `.ty == .boolean` producer).
        // A FUNCTION field (P2) instead pins IDENTITY: `guard_func(rload,
        // aux=Proto.id)` right at the load. The `hload ty=.heap` tag exit proves
        // "some heap value"; guard_func proves "a closure of exactly this proto".
        // `recCall` re-emits the same guard on this ref at the call site and
        // tropt's aux-keyed guard CSE (`guardKeyAux`) folds the duplicate.
        if (is_fn_field) {
            const cl = function.Closure.fromHeader(fv.asHeap());
            self.stampProv(try self.emit(.{ .op = .guard_func, .a = rload, .aux = @bitCast(cl.proto.id) }), .callee_identity, .loaded, .neutral);
        } else if (is_tbl_field) {
            // P3: pin "table, metatable-free" at run time — the mirror of the
            // `.value`-lane element pin. Downstream accesses chain off `rload`.
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rload, .aux = field_aux | GUARD_TABLE_ALLOW_GRID }), .field_type, .loaded, .neutral);
        } else if (is_bytes_field) {
            try self.guardBytes(rload, .loaded);
        } else if (is_str_field) {
            self.stampProv(try self.emit(.{ .op = .guard_string, .a = rload }), .field_type, .loaded, .neutral);
        } else if (is_native_field) {
            // Pinned by its consumer (above).
        } else if (!fv.isBool()) {
            try self.guardNum(rload, fv, .field_type, .loaded);
        }
    }

    /// Record `t.field = v` (`set_index`, `a=table b=key c=value`, key an interned
    /// string) as a hash-part field write. The string analogue of `recArraySet`'s
    /// in-bounds store. Present-key overwrite ONLY: the recorder rejects an absent
    /// key (an insert could grow/rehash and dangle every hoisted cell) and a `nil`
    /// value (a delete). Follows the same C1 store-sink discipline as `recArraySet`
    /// — a store following any heap load is deferred below every guard (`commit`).
    /// Aborts unless:
    ///   * non-table container → `.bad_type`;
    ///   * `nil` value (delete) → `.bad_type`;
    ///   * key absent at record time → `.bad_type` (insert — out of v1 scope;
    ///     with a metatable it would be `__newindex` territory). Overwriting a
    ///     present key never consults the metatable (doc 77 §5.3);
    ///   * computed (non-`konst`) key → `.bad_type`;
    ///   * recorder allocation failure → `.alloc` (ordinary recording abort).
    pub fn recHashSet(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        return self.hashSetShape(regs, .{ .tab = instr.a, .key = .{ .reg = instr.b }, .val = instr.c, .tab_od = .a, .key_od = .b, .val_od = .c, .frame_proto = proto });
    }

    /// Doc 43 §3.2 (P0b): record that a store targets `vtab`; if that is the
    /// globals table, enforce the `_G` snapshot-vs-store coherence. Returns true
    /// when the caller must abort `.aliased_input` (a `get_global` snapshot is
    /// already live). On a non-conflicting globals store it latches the flag so a
    /// *later* `get_global` seed aborts. Non-globals stores are ignored.
    fn globalsStoreBars(self: *RecordingSession, vtab: Value) bool {
        const gh = self.context.globals_header orelse return false;
        if (!vtab.isHeap() or vtab.asHeap() != gh) return false;
        if (self.recorded_global_seed) return true;
        self.recorded_global_store = true;
        return false;
    }

    /// A store with a string key through a table handle that was not the
    /// globals table when recorded can still be a global store on a later
    /// run (the handle is `_G` then), and a `get_global` snapshot of that
    /// name would be stale: on trace after the store, and on the replay of
    /// an exit after it (`t.X = X + 1` run twice). `globalsStoreBars` only
    /// sees a handle that IS `_G` at record time. So, before the store:
    ///   * a constant key this recording has snapshotted, or a computed
    ///     string key (any name): guard that the table is not `_G`;
    ///   * a constant key not snapshotted: no guard here, and the key and
    ///     the table are remembered (`alias_stores`) so a later
    ///     `get_global` of that name guards the same thing before it
    ///     snapshots (`guardAliasStoresOf`).
    /// A table built on trace is never `_G`. False after an abort.
    fn storeClearOfGlobalSeeds(self: *RecordingSession, rtab: Ref, vtab: Value, konst_key: ?Value) !bool {
        const gh = self.context.globals_header orelse return true;
        if (vtab.asHeap() == gh) return true;
        const tab_op = self.instrs.items[@intCast(rtab)].op;
        if (trace_ir.opSpec(tab_op).fresh_table) return true;
        if (konst_key) |k| {
            if (!isStringKey(k)) return true;
            const id = objIdentity(k.asHeap());
            if (!self.global_seed_keys.contains(id)) {
                for (self.alias_stores.items) |s| {
                    if (s.tab == rtab and std.meta.eql(s.key, id)) return true;
                }
                try self.alias_stores.append(self.gpa, .{ .key = id, .tab = rtab });
                return true;
            }
        }
        return self.guardNotGlobals(rtab);
    }

    /// Guard that table `rtab` is not the globals table. False after an
    /// abort.
    fn guardNotGlobals(self: *RecordingSession, rtab: Ref) !bool {
        const rg = (try self.globalsTableRef()) orelse return false;
        // Both operands proven tables, as the other alias guards' are: the
        // native compare needs the kind (the seed slot is untyped).
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rg, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_ALLOW_GRID }), .container_type, .none, .neutral);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_ALLOW_GRID }), .container_type, .none, .neutral);
        try self.guardDistinctTables(rtab, rg);
        return true;
    }

    /// The other half of `storeClearOfGlobalSeeds`: global `id` is about to
    /// be snapshotted, and this recording has stored that name through
    /// tables it did not guard. Guard them now. A run where one is `_G`
    /// exits here, behind the store; that is sound because the store
    /// preceded every read of the name in this recording (else the name
    /// was snapshotted and the store guarded), so the replay from the
    /// entry reads nothing the store changed before it repeats the store:
    /// inline, it is a pure write and lands the same value; sunk, it has
    /// not run. An exit that restores its own record instead (a committed
    /// trace) resumes at this read with the earlier sunk stores applied,
    /// and tier 0 reads the stored value. The snapshot itself is only used
    /// behind this guard. The entries are dropped: a later store of the
    /// name finds it snapshotted.
    fn guardAliasStoresOf(self: *RecordingSession, id: ObjIdentity) !bool {
        var i: usize = 0;
        while (i < self.alias_stores.items.len) {
            const s = self.alias_stores.items[i];
            if (!std.meta.eql(s.key, id)) {
                i += 1;
                continue;
            }
            if (!try self.guardNotGlobals(s.tab)) return false;
            _ = self.alias_stores.orderedRemove(i);
        }
        return true;
    }

    pub fn hashSetShape(self: *RecordingSession, regs: RegWindow, f: SetFrame) RecordError!void {
        const vtab = frameTabValue(regs, f.tab, f.tab_in);
        const vkey = operandValue(regs, f.key);
        const vval = regs.get(f.val);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        // A `set_global` checks its own key against the seeds
        // (`recSetGlobal`); a store through a `_G` handle keeps the coarse rule.
        if (!f.own_global and self.globalsStoreBars(vtab)) return self.abort(.aliased_input);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        // A metatable (doc 77 §5.3): an overwrite of a present key never
        // consults `__newindex`, and `guard_hash` exits if the key has gone,
        // so the store records under ANY_META. An absent key with a
        // `__newindex` is a hop or a call (§6.2, Phase 4), which takes the
        // value whatever it is; any other absent key is an insert.
        if (tbl.fieldPtr(vkey) == null) {
            if (tbl.metatable != null and !f.raw) return self.recordNewindexHop(regs, f, tbl);
            return self.recPreciseTset(regs, f, .bad_type);
        }
        if (vval.isNil()) return self.recPreciseTset(regs, f, .bad_type);
        if (!(vval.isInt() or vval.isFloat() or vval.isBool())) return self.recPreciseTset(regs, f, .nyi_opcode);
        if (tbl.isReadonly()) return self.abort(.readonly_table);
        const rkey = try self.operandRef(f.key);
        const is_konst_key = self.instrs.items[@intCast(rkey)].op == .konst;
        if (!is_konst_key and !isStringKey(vkey)) return self.recPreciseTset(regs, f, .bad_type);

        // Precise mode forbids sunk stores; emit `tset` inline before emitting
        // any redundant `href`/`guard_hash`.
        const defer_store = self.traceHasHeapLoad();
        if (self.precise and defer_store) return self.recPreciseTset(regs, f, .nyi_opcode);
        var rval = try self.refOf(f.val);
        // Pin the **store value's** type. A hash cell holds a full tagged `Value`
        // with no lane to constrain it, so this pin is the analogue of the array
        // path's `guard_fits`: it is the sole guarantee the field stays this type
        // on-trace. Without it, a value whose runtime type drifts (int→heap) would
        // be written into the cell, and a later `hload` would read the wrong type.
        //  * int/float: the standard deduped `guardNum`, emitted inline (it stays
        //    in the body even when the store sinks) so a drifted store value
        //    side-exits *before* the write lands. Sound via `guarded_refs`
        //    (holds only numeric guards, so a prior guard on this ref is
        //    necessarily a matching `guard_int`/`guard_float`).
        //  * bool (doc 43 P1): there is no runtime bool guard — instead the value
        //    ref must be STATICALLY bool-proven: a konst bool, or a producer whose
        //    `.ty == .boolean` (an `hload` bool field, whose fused tag exit
        //    already side-exits upstream on drift). Doc 57: an untyped input
        //    (`slot_load`/`phi`) is value-specialized first — its strict pin
        //    is the runtime guard, and the store writes the konst. Anything
        //    still unproven aborts — that is exactly the drifting-store-value
        //    hole `guardNum` plugs for scalars, and fail-closed is the P0
        //    discipline.
        if (vval.isBool()) {
            if (try self.pinPrim(rval, vval, f.val_od)) |k| rval = k;
            if (!self.boolTyped(rval)) return self.abort(.nyi_opcode);
        } else {
            try self.guardNum(rval, vval, .value_type, f.val_od);
        }
        if (!is_konst_key and !self.isProvenStringRef(rkey)) {
            self.stampProv(try self.emit(.{ .op = .guard_string, .a = rkey }), .value_type, f.key_od, .neutral);
        }
        const rtab = try self.frameTabRef(f.tab, f.tab_in);
        if (!f.own_global and !try self.storeClearOfGlobalSeeds(rtab, vtab, if (is_konst_key) vkey else null)) return;
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_WRITABLE | metaAux(tbl) | GUARD_TABLE_ALLOW_GRID }), .container_type, f.tab_od, .neutral);
        const ref = if (self.lastUnmutatedHref(rtab, rkey)) |prev| prev else blk: {
            // Seed the cell pointer for native (H1) when the key is a constant;
            // dynamic string keys resolve per-iteration via `resolveHashCell` (`aux = -1`).
            const count: u32 = @intCast(tbl.hash.count());
            const href_aux: i32 = if (is_konst_key) blk2: {
                const seed_slot = try self.seedHashCell(rtab, rkey, count, hrefkAuxOf(tbl, vkey));
                break :blk2 hrefAuxFor(seed_slot, tbl, vkey);
            } else -1;
            const hr = try self.emit(.{ .op = .href, .a = rtab, .b = rkey, .aux = href_aux });
            // Fused native producer-exit (A-i.3): native `href` cell-resolution failure.
            self.stampProv(hr, .hash_struct, f.tab_od, .neutral);
            self.stampProv(try self.emit(.{ .op = .guard_hash, .a = hr, .aux = @intCast(count) }), .hash_struct, f.tab_od, .neutral);
            break :blk hr;
        };
        // `hstore` is effectful (overwrites the present cell in place) and defines no
        // register. A present-key overwrite never grows the map, so `guard_hash`
        // (population) stays sufficient. The store value's type is pinned by the
        // `guardNum` above (native declines a heap value at H1).
        if (defer_store) {
            // Doc 45 D3: no sunk stores on a precise candidate (see astore).
            if (self.precise) return self.abort(.nyi_opcode);
            try self.pending_stores.append(self.gpa, .{
                .aref = ref,
                .value = rval,
                .lane_ord = 0,
                .op = .hstore,
                .tab_obj = objIdentity(vtab.asHeap()),
                .ord = self.cur_ord,
            });
        } else {
            _ = try self.emit(.{ .op = .hstore, .a = ref, .b = rval });
        }
    }

    /// `eq`/`ne` into `f.dst`.
    pub fn recEq(self: *RecordingSession, op: IrOp, f: BinaryFrame, regs: RegWindow) !void {
        if (try self.eqRef(op, f, regs)) |r| self.setReg(f.dst, r);
    }

    /// The IR value of `eq`/`ne` over `f`'s operands (`f.dst` unused), or
    /// null after an abort or when an `__eq` handler was inlined
    /// (`eqTables`). Numbers, booleans, strings, tables,
    /// and folds of constants and of operands of differing types; other
    /// types abort.
    fn eqRef(self: *RecordingSession, op: IrOp, f: BinaryFrame, regs: RegWindow) !?Ref {
        const vb = operandValue(regs, f.lhs);
        const vc = operandValue(regs, f.rhs);
        // Doc 57: value-specialize nil/bool inputs first, so a pinned input
        // takes the konst paths below (LuaJIT `lj_record_objcmp` on typed
        // primitives). A constant operand (doc 66 P5) is a konst already.
        const rb_raw = try self.operandRef(f.lhs);
        const rc_raw = try self.operandRef(f.rhs);
        const rb = (try self.pinPrim(rb_raw, vb, f.lhs_od)) orelse rb_raw;
        const rc = (try self.pinPrim(rc_raw, vc, f.rhs_od)) orelse rc_raw;
        // Konst×konst folds to a bool konst with zero runtime work — `Value.eql`
        // at record time is exact for every type (interned strings compare by
        // identity). This is what makes the `type(x) == "number"` idiom (doc 23)
        // collapse entirely: both sides are konsts (the `type` fold and the proto
        // constant), so the comparison — and via the branch guard on a constant,
        // the whole test — vanishes from the trace body.
        if (self.konstValueOf(rb)) |kb| if (self.konstValueOf(rc)) |kc| {
            const equal = kb.eql(kc);
            return try self.konst(Value.boolean(if (op == .eq) equal else !equal));
        };
        if (isTableValue(vb) and isTableValue(vc)) return self.eqTables(op, f, vb, vc, rb, rc);
        if (!vb.isNumber() or !vc.isNumber()) {
            // Doc 57: two booleans whose types are both proven (a konst, or a
            // typed producer — a compare, `not`, a bool-lane load, a bool
            // field) compare by value on every tier; native lowers it as the
            // int compare of the 0/1 payloads. (Untyped inputs were pinned to
            // konsts above, so any other bool ref here is a typed producer.)
            if (vb.isBool() and vc.isBool() and self.boolTyped(rb) and self.boolTyped(rc))
                return try self.emit(.{ .op = op, .a = rb, .b = rc, .ty = .boolean });
            // Two strings: interning makes equal bytes one object, so `==` is
            // identity (`Value.eql` compares ids; no `__eq` for strings).
            // Pinned as strings, every tier compares the two by id; native
            // lowers it as the heap compare of their `GcHeader.id`s.
            const b_str = isStringValue(vb);
            const c_str = isStringValue(vc);
            if (b_str and c_str) {
                try self.pinString(rb, f.lhs_od);
                try self.pinString(rc, f.rhs_od);
                return try self.emit(.{ .op = op, .a = rb, .b = rc, .ty = .boolean });
            }
            // Cross-type fold — the `x == nil` idiom. Lua equality across
            // distinct type classes is unconditionally false (`__eq` only fires
            // table×table / userdata×userdata, never number×anything-else), and
            // int↔float — the one cross-type pair that CAN compare equal — is
            // one class here. So when BOTH sides' classes are pinned and they
            // differ, the answer is fixed: pin a non-konst number side with
            // guardNum (an iteration where it drifts off-number side-exits
            // before the fold lies) and fold to a bool konst. Pinned means: a
            // konst (the bytecode literal, or a doc 57 pin), a number (pinned by
            // the guardNum emitted here), or a proven-bool producer. Anything
            // else (an unproven heap/nil value) still aborts.
            //
            // A table is pinned by a `guard_table` that allows any
            // metatable: against a value of another type `__eq` never fires
            // (`valuesEqual`), so the fold holds whatever its metatable. A
            // string is pinned by `pinString`. Heap values are of one class
            // only when their heap types agree (a string is never a table).
            const b_pinned = self.konstValueOf(rb) != null or vb.isNumber() or self.boolTyped(rb) or isTableValue(vb) or b_str;
            const c_pinned = self.konstValueOf(rc) != null or vc.isNumber() or self.boolTyped(rc) or isTableValue(vc) or c_str;
            const same_class = (vb.isNumber() and vc.isNumber()) or
                (vb.tag == vc.tag and (!vb.isHeap() or vb.heapType() == vc.heapType()));
            if (b_pinned and c_pinned and !same_class) {
                if (vb.isNumber() and self.konstValueOf(rb) == null) try self.guardNum(rb, vb, .operand_type, f.lhs_od);
                if (vc.isNumber() and self.konstValueOf(rc) == null) try self.guardNum(rc, vc, .operand_type, f.rhs_od);
                if (b_str) try self.pinString(rb, f.lhs_od);
                if (c_str) try self.pinString(rc, f.rhs_od);
                if (isTableValue(vb)) self.stampProv(try self.emit(.{ .op = .guard_table, .a = rb, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_ALLOW_GRID }), .operand_type, f.lhs_od, .neutral);
                if (isTableValue(vc)) self.stampProv(try self.emit(.{ .op = .guard_table, .a = rc, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_ALLOW_GRID }), .operand_type, f.rhs_od, .neutral);
                return try self.konst(Value.boolean(op == .ne));
            }
            self.abort(.bad_type);
            return null;
        }
        try self.guardNum(rb, vb, .operand_type, f.lhs_od);
        try self.guardNum(rc, vc, .operand_type, f.rhs_od);
        return try self.emit(.{ .op = op, .a = rb, .b = rc, .ty = .boolean });
    }

    /// `ret`, and doc 76's `ret_close`. A `ret_close` with a fixed result
    /// count first calls its `__close` handlers (`recCloseStage`; the last
    /// one's return makes the return, `finishClose`), in an inlined frame
    /// and, for a one-shot recording, at depth 0, whose return terminal then
    /// resumes tier 0 with the closes done (`return_closed_interp`, doc 77
    /// §8 second amendment). A dynamic result count keeps doc 76's rule in
    /// an inlined frame: it records only when it closes nothing
    /// (`recCloseScope`). At depth 0 its return terminal resumes tier 0 at
    /// the `ret_close`, which runs the closes, so the trace records none.
    fn recRet(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, pc: u32, multret: ?u32) !void {
        if (instr.op == .ret_close) {
            if (self.inline_depth == 0) {
                // A loop root aborts at the return below; it records no
                // closes first.
                if (instr.b != bytecode.all_results and isOneShotKind(self.kind)) {
                    if (try self.recCloseStage(proto, pc - 1, 0, std.math.maxInt(u16), regs)) return;
                    if (!self.active) return;
                }
            } else {
                if (instr.b == bytecode.all_results) {
                    try self.recCloseScope(proto, pc - 1, 0, regs);
                } else if (try self.recCloseStage(proto, pc - 1, 0, std.math.maxInt(u16), regs)) return;
                if (!self.active) return;
            }
        }
        return self.recRetTail(instr, regs, multret);
    }

    /// `recRet` once a `ret_close`'s closes are recorded: the return.
    fn recRetTail(self: *RecordingSession, instr: Instr, regs: RegWindow, multret: ?u32) RecordError!void {
        if (self.inline_depth > 0) {
            const fr = self.frames[self.inline_depth - 1];
            if (fr.finish == .close) {
                // A `__close` handler's results are dropped; the caller's
                // window sits `base_off` below the handler's.
                const below = self.base_off - fr.base_off;
                try self.recReturn(instr, multret);
                if (!self.active) return;
                return self.finishClose(fr, regs.below(below, self.frameProto().num_registers));
            }
            if (fr.finish == .protect_ok) {
                try self.recReturn(instr, multret);
                if (!self.active) return;
                self.defineSlotAbs(@as(usize, fr.base_off) + fr.ret_dest - 1, try self.konst(Value.boolean(true)));
                return;
            }
            if (fr.tostr_answer) {
                try self.recTostrAnswer(instr, regs);
                if (!self.active) return;
            }
            if (fr.finish != .result) {
                // Doc 77 §6.3: a compare handler, or a fused read's or
                // store's first lookup. Its first result is read in its own
                // frame, which `recReturn` (`ret_count` 0) pops.
                if (instr.b == bytecode.all_results) return self.abort(.cross_frame);
                const v = if (instr.b == 0) Value.nil() else regs.get(instr.a);
                const r = if (instr.b == 0) try self.konst(Value.nil()) else try self.refOf(instr.a);
                const below = self.base_off - fr.base_off;
                try self.recReturn(instr, multret);
                if (!self.active) return;
                const caller = regs.below(below, self.frameProto().num_registers);
                switch (fr.finish) {
                    .index2_mid => return self.finishIndex2Mid(fr, r, v, caller),
                    .index2_set_mid => return self.finishIndex2SetMid(fr, r, v, caller),
                    else => return self.finishMetaCompare(fr, r, v),
                }
            }
            return self.recReturn(instr, multret);
        }
        // Depth-0 return. A one-shot recording (`.head`/`.cont`, doc 44)
        // CLOSES here — the one-shot terminal, set before tier-0 executes the
        // ret — unless the ret window is dynamic (`b == all_results` reads
        // `multret_top`, which trace execution never sets: refused, codex
        // round-1 change 4). A loop root still aborts (LLEAVE): it must not
        // leave the loop.
        // A fixed-count `ret_close` got here with its closes recorded
        // (`recRet`, `finishClose`): tier 0 performs only the return.
        if (self.kind == .glue) return self.recGlueReturn(instr, multret);
        if (!isOneShotKind(self.kind)) return self.abort(.cross_frame);
        if (instr.b == bytecode.all_results)
            self.closeDynamicTerminal(.return_interp, instr.a, multret)
        else
            self.closeHeadTerminal(if (instr.op == .ret_close) .return_closed_interp else .return_interp, 0);
    }

    /// Doc 87 Phase 1: depth-0 `ret` inside a Shape A `.glue` recording.
    /// Copies the return values from the old callee window (`base_off ==
    /// glue_caller_base_shift`) into the caller's window (`0 .. caller_nreg`),
    /// switches `base_off` to 0, and continues recording in `glue_caller_proto`.
    /// Supports both fixed returns (`instr.b != all_results`) and fixed-callee
    /// dynamic returns (`return f(...)`, `instr.b == all_results` resolved via
    /// the doc 27 `multret` shadow, Bart's Q4 decision).
    fn recGlueReturn(self: *RecordingSession, instr: Instr, multret: ?u32) RecordError!void {
        if (self.glue_pops_used >= self.glue_avail_pop_count) return self.abort(.cross_frame);
        if (instr.op != .ret) return self.abort(.cross_frame);
        if (self.context.ret_has_open_upvals) return self.abort(.cross_frame);
        const pop = self.glue_avail_pops[self.glue_pops_used];
        if (self.base_off < pop.shift) return self.abort(.frame_bounds);
        const new_base_off: u32 = self.base_off - pop.shift;
        const produced: u32 = if (instr.b == bytecode.all_results) blk: {
            const top = multret orelse return self.abort(.cross_frame);
            if (top < instr.a) return self.abort(.cross_frame);
            const n = top - instr.a;
            if (n >= bytecode.all_results) return self.abort(.cross_frame);
            break :blk n;
        } else instr.b;
        const want: u32 = pop.ret_count;
        if (@as(u32, pop.ret_dest) + want > pop.shift)
            return self.abort(.frame_bounds);
        var k: u32 = 0;
        while (k < want) : (k += 1) {
            const ref: Ref = if (k < produced)
                try self.refOf(@intCast(@as(usize, instr.a) + k))
            else
                try self.konst(Value.nil());
            self.defineSlotAbs(new_base_off + @as(usize, pop.ret_dest) + k, ref);
        }
        self.base_off = new_base_off;
        self.glue_avail_pops[self.glue_pops_used].return_pc = self.cur_pc - 1;
        self.glue_avail_pops[self.glue_pops_used].dynamic = instr.b == bytecode.all_results;
        self.glue_pops_used += 1;
        self.cur_proto_id = pop.parent_proto.id;
        if (self.glue_max_open_upval_slot) |m| {
            if (m >= self.writableAbsBase()) return self.abort(.aliased_input);
        }
    }

    /// Lowest absolute register-slab index the trace can write to right now.
    /// For non-glue traces this is `anchor_abs_base`. For `.glue` traces,
    /// `anchor_abs_base` reserves all available poppable ancestors up front;
    /// frames below the deepest popped ancestor so far are not writable.
    fn writableAbsBase(self: *const RecordingSession) usize {
        if (self.kind != .glue) return self.anchor_abs_base;
        var used: usize = 0;
        var pi: usize = 0;
        while (pi < self.glue_pops_used) : (pi += 1) {
            used += self.glue_avail_pops[pi].shift;
        }
        return self.anchor_abs_base + (@as(usize, self.glue_reserved_shift) - used);
    }

    /// Doc 77 §8: `tbc` of the value in `reg` (also `tfor_prep`'s closing
    /// value). Tier 0 raises `NonClosable` unless the value is nil, false,
    /// or has a `__close` (`opTbc`). nil and false are pinned
    /// (`pinUnclosable`). Any other value is recorded when it is a table
    /// whose metatable holds `__close` as a heap value: the field is loaded,
    /// and the heap-typed load exits when it no longer is one. Whether that
    /// value is a function `close` can inline is `close`'s question, which
    /// re-reads it, as tier 0 does. Anything else stays with tier 0.
    /// Returns false when the recording stopped.
    fn recTbc(self: *RecordingSession, reg: u16, regs: RegWindow) !bool {
        const v = regs.get(reg);
        if (!v.isTruthy()) return self.pinUnclosable(reg, regs);
        const mt = if (isTableValue(v)) table_mod.Table.fromHeader(v.asHeap()).metatable else null;
        const key_ref = try self.foldInternedStr("__close");
        if (mt == null or key_ref == null or !mt.?.get(self.konstValueOf(key_ref.?).?).isHeap()) {
            self.abort(.has_metatable);
            return false;
        }
        const r = try self.refOf(reg);
        _ = try self.guardMetaTable(r, v, .a);
        return try self.loadMetaField(r, mt.?, key_ref.?, .a) != null;
    }

    /// Doc 77 §8: the next stage of a `close from` (or a `ret_close`, from
    /// 0) at instruction `cur` of `proto`, as `closeStep` runs it: the
    /// to-be-closed variables in scope there, from `from` up and below
    /// register `cursor`, highest first. nil and false keep their pin
    /// (`pinUnclosable`). The first other one has its `__close` re-read and
    /// called as `h(v, nil)`, an inlined handler with finish `.close`
    /// (`finishClose` makes the next stage at its return). Returns true when
    /// it pushed a handler's frame, false when every variable is done or the
    /// recording stopped. A value whose `__close` is not a Lua function
    /// stays with tier 0, which calls it or raises.
    fn recCloseStage(self: *RecordingSession, proto: *const Proto, cur: u32, from: u16, cursor: u16, regs: RegWindow) RecordError!bool {
        var i = proto.tbc_vars.len;
        while (i > 0) {
            i -= 1;
            const tv = proto.tbc_vars[i];
            if (tv.reg < from or tv.reg >= cursor or !tv.openAt(cur)) continue;
            const v = regs.get(tv.reg);
            if (!v.isTruthy()) {
                if (!try self.pinUnclosable(tv.reg, regs)) return false;
                continue;
            }
            if (!isTableValue(v)) {
                self.abort(.bad_type);
                return false;
            }
            const r = try self.refOf(tv.reg);
            const mt = (try self.metaReceiver(r, v, "__close", .a, tv.reg)) orelse {
                self.abort(.has_metatable);
                return false;
            };
            // Doc 89 §6.18 D1: `closeStep` pushes with the variable's register
            // as the cursor, and the span 0 every recorded close has (a
            // `close`, or a fixed-count `ret_close`; a multret one records
            // `recCloseScope` and pushes nothing).
            try self.recMetaCall(proto, r, mt, "__close", &.{ r, try self.konst(Value.nil()) }, .a, .{ .cursor = tv.reg, .span = 0 });
            return self.active;
        }
        return false;
    }

    /// Doc 77 §8: a `__close` handler of the frame `fr` returned (its frame
    /// is popped): the next stage of its `close`/`ret_close`, in the frame
    /// that runs the instruction (window `regs`), below the variable just
    /// closed (`fr.ret_dest`). When none is left, a `close` is done and a
    /// `ret_close` returns. The guards recorded here sit after a handler's
    /// return with no boundary of their own, so they exit coarse (§7 route
    /// 2).
    fn finishClose(self: *RecordingSession, fr: InlineFrame, regs: RegWindow) RecordError!void {
        const saved_pc = self.cur_pc;
        const saved_proto = self.cur_proto_id;
        defer {
            self.cur_pc = saved_pc;
            self.cur_proto_id = saved_proto;
        }
        self.cur_pc = fr.call_pc + 1;
        self.cur_proto_id = fr.caller_proto_id;
        const proto = self.frameProto();
        const ins = proto.code[fr.call_pc];
        const from: u16 = if (ins.op == .close) ins.a else 0;
        if (try self.recCloseStage(proto, fr.call_pc, from, fr.ret_dest, regs) or !self.active) return;
        if (ins.op == .close) return;
        return self.recRetTail(ins, regs, null);
    }

    /// Doc 76 §6: the to-be-closed value in `reg` is nil or false when the
    /// trace runs, pinned with a guard unless it is a constant. Any other
    /// value aborts the recording (its `__close` is a call no trace makes),
    /// and so does a typed producer, which no guard pins; returns false then.
    fn pinUnclosable(self: *RecordingSession, reg: u16, regs: RegWindow) !bool {
        const v = regs.get(reg);
        if (v.isTruthy() or try self.pinPrim(try self.refOf(reg), v, .a) == null) {
            self.abort(.nyi_opcode);
            return false;
        }
        return true;
    }

    /// Doc 76 §6: `close from` at instruction `cur` of `proto` (or
    /// `ret_close`, from 0). The trace runs it only while it closes nothing:
    /// every to-be-closed value in scope there, from `from` up, is pinned to
    /// nil or false.
    fn recCloseScope(self: *RecordingSession, proto: *const Proto, cur: u32, from: u16, regs: RegWindow) !void {
        for (proto.tbc_vars) |tv| {
            if (tv.reg < from or !tv.openAt(cur)) continue;
            if (!try self.pinUnclosable(tv.reg, regs)) return;
        }
    }

    /// `jmp_if_false`/`jmp_if_true`: pin the *observed* truthiness of the tested
    /// register. Which path the trace records is whatever tier-0 took; the guard
    /// is what keeps the straight-line trace valid.
    pub fn recBranch(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, pc: u32) !void {
        // `pc` is the post-increment cursor, as in applyJump.
        const cb = bytecode.condBranchOf(instr, pc - 1).?;
        std.debug.assert(cb.cond == .truthy);
        const v = regs.get(instr.a);
        if (self.leavesAnchorLoop(cb, v.isTruthy(), proto, pc)) return self.abort(.loop_leave);
        // Doc 57: a nil/bool input is value-specialized first (its strict pin
        // is the only guard left), so the konst fold below removes the branch
        // — LuaJIT's "type specialization suffices" for BC_IST/BC_ISF.
        const ra_raw = try self.refOf(instr.a);
        const ra = (try self.pinPrim(ra_raw, v, .a)) orelse ra_raw;
        try self.branchGuard(ra, v.isTruthy(), cb);
    }

    /// Doc 66 P4: the branch half of a compare-and-branch, on the
    /// comparison's IR value `ref`, which the operands' outcome `holds`.
    fn branchOn(self: *RecordingSession, ref: Ref, holds: bool, cb: bytecode.CondBranch, proto: *const Proto, pc: u32) !void {
        if (self.leavesAnchorLoop(cb, holds, proto, pc)) return self.abort(.loop_leave);
        try self.branchGuard(ref, holds, cb);
    }

    /// Whether the branch `cb` at `pc − 1`, whose test came out `holds`, is
    /// the anchor loop's own exit taken by a root recording.
    fn leavesAnchorLoop(self: *const RecordingSession, cb: bytecode.CondBranch, holds: bool, proto: *const Proto, pc: u32) bool {
        // Doc 38 LLEAVE (LuaJIT `rec_loop_interp`): a ROOT trace anchored at a
        // loop header "must loop back to form a root trace". If this branch is
        // the anchor loop's OWN exit edge and tier-0 took the exit direction,
        // abort instead of recording the enclosing code — the retry (after the
        // record-gate cooldown) lands on a pass that stays in the loop and
        // records the loop-BODY root the continuation machinery links against.
        // Anchor-tied structurally, so exits of OTHER loops (sequential
        // whiles, an inlined callee's loops — excluded by depth 0) never
        // match; side/continuation recordings legitimately cross loop exits.
        if (self.kind == .root and self.inline_depth == 0 and
            self.anchor.proto == proto)
        {
            const jumped = cb.jumpsOn(holds);
            const target_i = cb.target;
            if (target_i >= 0 and target_i < @as(i64, @intCast(proto.code.len))) {
                const target: u32 = @intCast(target_i);
                // Doc 58 §4.3: the own-loop test is structural and LOCAL now —
                // the branch sits right next to this loop's `loop` marker,
                // whose header is our anchor. No CFG walk, and no dependence on
                // where the condition sits.
                //
                // ROOT recordings abort unconditionally (LuaJIT LLEAVE): the
                // retry lands on a condition-true pass and records the body
                // root first.
                if (target > pc) {
                    // `while`: the branch is a link of the test that
                    // leaves the loop (any `and` link, or the last one
                    // right above the marker), and it was taken; `repeat`:
                    // an `or` link to the exit, taken.
                    if (jumped) {
                        if (bytecode.whileTestMarkerOf(proto.code, pc - 1)) |m| {
                            if (m + 1 == self.anchor.pc) return true;
                        }
                        if (bytecode.repeatTestMarkerOf(proto.code, pc - 1)) |m| {
                            if (m + 1 == self.anchor.pc) return true;
                        }
                    }
                } else if (!jumped) {
                    // `repeat`: the branch is the closer onto our marker,
                    // and falling through leaves the loop. (An earlier link
                    // onto the marker falls through to the next link.)
                    if (bytecode.repeatTestMarkerOf(proto.code, pc - 1)) |m| {
                        if (m + 1 == self.anchor.pc) return true;
                    }
                }
            }
        }
        return false;
    }

    /// Guard the branch `cb` on `ra`, whose test came out `truthy` on the
    /// recorded path, stamped with the CFG edge that path took.
    fn branchGuard(self: *RecordingSession, ra: Ref, truthy: bool, cb: bytecode.CondBranch) !void {
        // Fold statically-decided branches (doc 30 c5): a konst's truthiness is
        // fixed forever, and a proven-string producer result (`scap_str`,
        // `tostr_*`, the snew class) is ALWAYS truthy — only nil/false are
        // falsy in Lua, and a reachable string ref is never either. The guard
        // would be a tautology on the recorded direction, so emit nothing:
        // every tier wins (tier-1a skips a per-iteration re-check; native's
        // proveKinds rightly refuses to model heap truthiness, so an emitted
        // guard would bail the whole trace — the `if match(s, "^key")`
        // anchored-test shape). No region/polarity identity is lost either: a
        // branch that cannot diverge has no other CFG edge for a side trace.
        if (self.konstValueOf(ra)) |kv| {
            if (kv.isTruthy() == truthy) return;
            // A konst contradicting the observation is impossible (the konst IS
            // the observed value); fall through and emit the guard fail-closed.
        } else if (truthy and self.isProvenStringRef(ra)) {
            return;
        }
        const op: IrOp = if (truthy) .guard_true else .guard_false;
        const gref = try self.emit(.{ .op = op, .a = ra });
        // Branch polarity IS part of the identity (A-i.3, round-1 BLOCKER 1): the
        // true-exit and false-exit of one `if` are opposite CFG edges of the region.
        // Polarity names which guest CFG edge the RECORDED path took, keyed on the
        // branch's *jump-taken* edge (opcode-relative), NOT raw truthiness: a
        // `jmp_if_false` jumps when the value is falsy, a `jmp_if_true` when truthy.
        // So the recorded path took the branch iff `cb.on_true == truthy`.
        const jumped = cb.jumpsOn(truthy);
        // Doc 58: a `while`'s own condition guard keeps role `.branch_cond` —
        // the role describes the guard's SHAPE, and `resumeOf` needs it for the
        // branch fix-up that sends the exit to the post-loop pc. Which guards
        // are a loop's own test is answered structurally instead, by
        // `TraceCode.isOwnLoopTest`, so it needs no role and matches every
        // unrolled copy (doc 57 P3's `.loop_test_copy` for `while` is gone with
        // the top-of-trace classifier that needed it).
        self.stampProv(gref, .branch_cond, .a, if (jumped) .taken else .fallthrough);
        try self.retargetBranchExit(gref, cb, jumped);
    }

    /// Doc 89 §6.6 (LuaJIT `rec_comp_fixup`): a committed branch exit resumes
    /// at the successor the recorded path did NOT take — the branch itself
    /// writes no register, so the state there is its boundary state, and its
    /// record shares the boundary vector (`Builder.addShared`). `post`: the
    /// branch bytecode counts toward the exit's work. Only a condition test's
    /// successor is retargeted (`??` and the rest keep resuming AT the
    /// branch, which re-executing from its boundary state is exact too). If
    /// `addShared` hits the budget, drop the guard's snapshot (`snap = 0`)
    /// so the trace cannot commit a post-handler exit that resumes at the
    /// comparison and re-runs the handler.
    fn retargetBranchExit(self: *RecordingSession, gref: Ref, cb: bytecode.CondBranch, jumped: bool) !void {
        const si = self.instrs.items[gref].snap;
        if (si == 0 or self.precise or !cb.cond.isCondition()) return;
        const b: i64 = @as(i64, self.cur_pc) - 1;
        const p: i64 = if (jumped) b + 1 else cb.target;
        const proto = self.exitRoot(self.exit_pops).leaf(self.exit_frames[0..self.exit_depth]).proto;
        if (p < 0 or p >= @as(i64, @intCast(proto.code.len))) return;
        const ni = self.snap_builder.addShared(si, @intCast(p), true) catch |e| switch (e) {
            error.SnapshotLimit => {
                // A handler may already have returned. Its caller's comparison
                // cannot be retried once the effect in the handler has run.
                self.instrs.items[gref].snap = 0;
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.instrs.items[gref].snap = ni;
    }

    /// `for_loop` (numeric-for back-edge): record the increment and the
    /// loop-continuation guard, mirroring the opcode. The actual back-edge / close
    /// is handled by `onBackEdge`.
    /// Generic-for back-edge (doc 30 c4): `tfor_loop base, target` — tier-0
    /// continues iff the first loop variable (`base+3`) is non-nil, publishing
    /// it as the next control (`base+2`). The recorder mirrors the CONTINUE
    /// direction only: the observed v1 is pinned non-nil by its type guard
    /// (number → `guardNum`, string → `guard_string`, table → `guard_table`;
    /// a konst or proven string producer — e.g. the composite gmatch step's
    /// `scap_str` — is nil-free statically and needs no pin), and the ctrl
    /// slot inherits v1's ref (a pure ref move, like `.move`). An observed
    /// nil (the loop's end) aborts: leaving the loop is not loop-body code —
    /// the numeric `for_loop`'s exit-direction rule. At run time a
    /// nil-producing iteration side-exits at the pin (or earlier, at the
    /// composite step's negative status) and tier-0 replays the call,
    /// produces the nil, and ends the loop itself. A BOOLEAN v1 aborts
    /// fail-closed: `false` is non-nil (the loop continues) but no guard op
    /// expresses "non-nil" without also pinning truthiness.
    /// Doc 56 G6-Q1(d), LuaJIT `rec_loop_interp`'s side-trace arm ("side
    /// trace enters an inner loop": `--J->loopunroll < 0` → `LJ_TRERR_LUNROLL`).
    /// Is `pc` in `proto`, in the frame being recorded, this recording's own
    /// anchor? Only in the anchor's own frame: the same (proto, pc) inside an
    /// inlined recursive call is a different loop instance, unrolled like any
    /// other. LuaJIT's `framedepth + retdepth == 0` (`rec_loop_interp`).
    pub fn atAnchor(self: *const RecordingSession, proto: *const Proto, pc: u32) bool {
        return self.inline_depth == 0 and self.anchor.proto == proto and self.anchor.pc == pc;
    }

    /// Called where a side or continuation recording goes round a loop
    /// without closing or linking — a taken `for_loop`/`tfor_loop` back-edge,
    /// or a passed `loop` marker, at any inline depth. Its own anchor's
    /// back-edge never gets here (that one closes the trace). Like LuaJIT the
    /// budget is recording-wide and kind-blind: a root reaches it only where it
    /// may unroll at all — the `innerloopleft` escape (`recLoopLink`) and loops
    /// inside inlined callees; elsewhere roots abort LINNER first, and
    /// one-shots abort `cont_backedge`.
    fn noteLoopIteration(self: *RecordingSession) void {
        if (self.close_requested or !self.active) return;
        if (self.loop_iterations >= self.options.loopunroll) return self.abort(.loop_unroll);
        self.loop_iterations += 1;
    }

    /// A root at this instruction's loop header that a `.link` (or a glue
    /// close) at a back-edge may enter: not peeled, with entry guards
    /// `entry` satisfies, the most-hit such one. Any sibling root will do
    /// (`InstructionContext.inner_roots`); the close records the one it
    /// validated (`link_root`).
    fn linkableInnerRoot(self: *const RecordingSession, entry: anytype) ?InnerRoot {
        for (self.context.innerRoots()) |r| {
            if (!r.peeled and entryGuardsMatch(r.guards, entry)) return r;
        }
        return null;
    }

    /// One guard a validated close still owes its root's contract
    /// (`transferLinkContract`): `ref` is null for a slot the trace never
    /// read (its `slot_load` is made at emission, at `abs`).
    pub const ContractGuard = struct {
        abs: usize,
        ref: ?Ref,
        op: IrOp,
        aux: i32 = 0,
        /// Set by the implication scan: an existing guard on `ref` already
        /// proves the predicate, so nothing is emitted.
        proven: bool = false,
        /// Only an existing guard can prove it (a computed value whose type
        /// does not): unproven after the scan refuses the close.
        needs_proof: bool = false,
        ty: trace_code.EntryGuardType,
    };

    /// Doc 89 §6.15 "The link carries its root's contract" (part 1). A close
    /// that validated root `guards` against `view` makes the linking trace
    /// carry that contract, so a state that reaches the `.link` satisfies the
    /// root it arms (LuaJIT's side trace starts from a typed snapshot; mahina
    /// shares continuations and glue across parents, so the shared trace
    /// splits by type instead). Each guard's destination slot holds a konst
    /// (checked here), an entry `slot_load` (guarded unless an existing guard
    /// implies the predicate; finalize makes it an entry guard), or a
    /// computed value (proven by its static type, a value pin over a proven
    /// boolean becoming a body pin, else refused). Classification runs to
    /// completion before anything is emitted, so a refusal (false) leaves no
    /// guard behind; the caller then takes its site's no-root outcome.
    fn transferLinkContract(self: *RecordingSession, guards: []const trace_code.EntryGuard, view: anytype) !bool {
        const acts = &self.contract_scratch;
        acts.clearRetainingCapacity();
        for (guards) |g| {
            const abs = self.base_off + g.slot;
            if (abs >= self.reg_map.len) return false;
            const v = view.get(g.slot);
            // The close validated the contract against this view.
            if (!g.ty.accepts(v)) return false;
            const s = self.reg_map[abs];
            if (s.state == .undef) {
                if (abs >= self.anchor_num_registers) return false;
                const low = lowerContractGuard(g.ty, v);
                try acts.append(self.gpa, .{ .abs = abs, .ref = null, .op = low.op, .aux = low.aux, .ty = g.ty });
                continue;
            }
            // A doc 39 peel φ not yet materialised: its steady type is not
            // the iteration-1 ref's. Refuse rather than make the φ here.
            if (self.peel) |*p| {
                if (abs < self.anchor_num_registers and !p.slots[abs].rebound and p.slots[abs].state == .def) return false;
            }
            const ref = s.ref;
            if (self.konstValueOf(ref)) |kv| {
                if (!g.ty.accepts(kv)) return false;
                continue;
            }
            const ins = self.instrs.items[@intCast(ref)];
            if (ins.op == .slot_load) {
                const low = lowerContractGuard(g.ty, v);
                try acts.append(self.gpa, .{ .abs = abs, .ref = ref, .op = low.op, .aux = low.aux, .ty = g.ty });
                continue;
            }
            switch (computedContract(ins, g.ty, self.boolTyped(ref))) {
                .holds => {},
                .pin => try acts.append(self.gpa, .{
                    .abs = abs,
                    .ref = ref,
                    .op = if (g.ty == .true_) .guard_is_true else .guard_is_false,
                    .ty = g.ty,
                }),
                .refuse => {
                    // An existing guard may still prove it (a `guard_table`
                    // on an `hload` result); the scan below decides.
                    try acts.append(self.gpa, .{ .abs = abs, .ref = ref, .op = .guard_int, .ty = g.ty, .needs_proof = true });
                },
            }
        }
        if (acts.items.len == 0) return true;
        // One pass over the IR marks every owed guard an existing guard on
        // the same ref already proves: O(IR · log contract), no allocation.
        std.sort.pdq(ContractGuard, acts.items, {}, struct {
            fn lt(_: void, x: ContractGuard, y: ContractGuard) bool {
                const xr: u64 = if (x.ref) |r| r else std.math.maxInt(u64);
                const yr: u64 = if (y.ref) |r| r else std.math.maxInt(u64);
                return xr < yr;
            }
        }.lt);
        for (self.instrs.items) |gi| {
            if (!isContractGuardOp(gi.op)) continue;
            var lo: usize = 0;
            var hi: usize = acts.items.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const mr: u64 = if (acts.items[mid].ref) |r| r else std.math.maxInt(u64);
                if (mr < gi.a) lo = mid + 1 else hi = mid;
            }
            while (lo < acts.items.len) : (lo += 1) {
                const act = &acts.items[lo];
                if (act.ref == null or act.ref.? != gi.a) break;
                if (contractGuardImplies(gi.op, act.ty)) act.proven = true;
            }
        }
        for (acts.items) |act| {
            if (!act.proven and act.needs_proof) return false;
        }
        for (acts.items) |act| {
            if (act.proven) continue;
            const ref = act.ref orelse try self.refOfAbs(act.abs);
            const gref = try self.emit(.{ .op = act.op, .a = ref, .aux = act.aux });
            const gop = try self.guarded_refs.getOrPut(self.gpa, ref);
            if (!gop.found_existing) gop.value_ptr.* = @intCast(gref);
            switch (act.op) {
                .guard_int => self.noteEntryKind(ref, .int),
                .guard_float => self.noteEntryKind(ref, .float),
                else => {},
            }
            self.stampProv(gref, .operand_type, .none, .neutral);
        }
        return true;
    }

    const ContractLowering = struct { op: IrOp, aux: i32 = 0 };

    /// The guard a contract predicate becomes on an entry load: what `ty`
    /// admits, specialised to the observed value only where `ty` has no
    /// native guard of its own (`.number`: `guard_number` does not compile),
    /// and never stricter otherwise (`.table` allows a metatable).
    fn lowerContractGuard(ty: trace_code.EntryGuardType, v: Value) ContractLowering {
        return switch (ty) {
            .int => .{ .op = .guard_int },
            .float => .{ .op = .guard_float },
            .number => .{ .op = if (v.isInt()) .guard_int else .guard_float },
            .table => .{ .op = .guard_table, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_ALLOW_GRID },
            .string => .{ .op = .guard_string },
            .bytes => .{ .op = .guard_bytes },
            .nil => .{ .op = .guard_is_nil },
            .false_ => .{ .op = .guard_is_false },
            .true_ => .{ .op = .guard_is_true },
            .boolean => .{ .op = .guard_bool },
        };
    }

    const ComputedContract = enum { holds, pin, refuse };

    /// Whether a computed value's static type proves contract predicate
    /// `ty` (`holds`), proves it once a body value pin is added (`pin`: a
    /// proven boolean under `.true_`/`.false_`, which native compiles as a
    /// compare), or cannot (`refuse`). A peel φ copies its init's `ty`,
    /// which proves nothing about the update, so it never holds.
    fn computedContract(ins: IrInstr, ty: trace_code.EntryGuardType, bool_typed: bool) ComputedContract {
        if (ins.op == .phi) return .refuse;
        return switch (ty) {
            .int => if (ins.ty == .int) .holds else .refuse,
            .float => if (ins.ty == .float) .holds else .refuse,
            .number => if (ins.ty == .int or ins.ty == .float) .holds else .refuse,
            .boolean => if (bool_typed) .holds else .refuse,
            .true_, .false_ => if (bool_typed) .pin else .refuse,
            .table, .string, .bytes, .nil => .refuse,
        };
    }

    fn isContractGuardOp(op: IrOp) bool {
        return switch (op) {
            .guard_int, .guard_float, .guard_number, .guard_is_true, .guard_is_false, .guard_is_nil, .guard_bool, .guard_table, .guard_string, .guard_bytes => true,
            else => false,
        };
    }

    /// Does an existing guard `op` prove contract predicate `ty`?
    fn contractGuardImplies(op: IrOp, ty: trace_code.EntryGuardType) bool {
        return switch (op) {
            .guard_int => ty == .int or ty == .number,
            .guard_float => ty == .float or ty == .number,
            .guard_number => ty == .number,
            .guard_is_true => ty == .true_ or ty == .boolean,
            .guard_is_false => ty == .false_ or ty == .boolean,
            .guard_bool => ty == .boolean,
            .guard_is_nil => ty == .nil,
            .guard_table => ty == .table,
            .guard_string => ty == .string,
            .guard_bytes => ty == .bytes,
            else => false,
        };
    }

    /// The most-hit root at the header, peeled or not, that takes `entry`
    /// (a `for_prep` enters at the loop's first trip, which is what a
    /// peeled root's entry guards describe), or null when none does.
    fn anyInnerRootFits(self: *const RecordingSession, entry: anytype) ?InnerRoot {
        for (self.context.innerRoots()) |r| {
            if (entryGuardsMatch(r.guards, entry)) return r;
        }
        return null;
    }

    /// Doc 47 increment A: the root a peel promotes toward at a `for_prep`
    /// — the most-hit root whose mismatch with `entry` is promotable — or
    /// null when some root already takes `entry` (the `for_prep` links at
    /// once) or promotion reaches none.
    fn peelContract(self: *const RecordingSession, entry: anytype) ?InnerRoot {
        var promotable: ?InnerRoot = null;
        for (self.context.innerRoots()) |r| {
            if (entryGuardsMatch(r.guards, entry)) return null;
            if (promotable == null and entryGuardsMismatchPromotable(r.guards, entry)) promotable = r;
        }
        return promotable;
    }

    const TForEntryView = struct {
        regs: RegWindow,
        ctrl_slot: u16,
        ctrl_val: Value,
        pub inline fn len(self: @This()) usize {
            return self.regs.len();
        }
        pub inline fn get(self: @This(), r: u16) Value {
            return if (r == self.ctrl_slot) self.ctrl_val else self.regs.get(r);
        }
    };

    pub fn recTForLoop(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, pc: u32) !void {
        const a = instr.a;
        const v1 = regs.get(a + 3);
        // Doc 87 Phase 5a: a Shape A `.glue` recording started at a generic
        // `for`'s `tfor_loop` exit sees `v1 == nil`, pins it nil, and falls
        // through to the post-loop code (`pc`) toward `ret`.
        if (self.kind == .glue and v1.isNil()) {
            if (self.glue_pops_used == 0 and self.inline_depth == 0) {
                const r1 = try self.refOf(a + 3);
                if (try self.pinPrim(r1, v1, .a) == null) return self.abort(.bad_type);
                return;
            }
            return self.abort(.bad_type);
        }
        // Same cross-proto pc hazard as `recForLoop`: never process a
        // back-edge inside an inlined callee, except a Shape A `.glue`
        // closing into a called helper's generic `for` root.
        if (self.inline_depth > 0 and !(self.kind == .glue and self.glue_pops_used > 0 and self.inline_depth <= trace_code.MAX_GLUE_PUSHES))
            return self.abort(.cross_frame);
        const target_check: u32 = @intCast(@as(i64, pc) + instr.aux);
        if (v1.isNil()) {
            // Unrolled inner generic `for` finishing cleanly (distinct from
            // our own anchor loop leaving): pin `v1 == nil` and fall through.
            if (self.glue_pops_used > 0 or target_check != self.anchor.pc) {
                const r1 = try self.refOf(a + 3);
                if (try self.pinPrim(r1, v1, .a) == null) return self.abort(.bad_type);
                return;
            }
            return self.abort(.bad_type); // anchor loop end direction
        }
        const r1 = try self.refOf(a + 3);
        if (self.konstValueOf(r1) == null and !self.isProvenStringRef(r1)) {
            if (v1.isNumber()) {
                try self.guardNum(r1, v1, .operand_type, .a);
            } else if (v1.isHeap()) switch (v1.heapType()) {
                .string => self.stampProv(try self.emit(.{ .op = .guard_string, .a = r1 }), .operand_type, .a, .neutral),
                // The control value is only carried (doc 77 §5.4).
                .table => self.stampProv(try self.emit(.{ .op = .guard_table, .a = r1, .aux = metaAux(table_mod.Table.fromHeader(v1.asHeap())) | GUARD_TABLE_ALLOW_GRID }), .operand_type, .a, .neutral),
                else => return self.abort(.bad_type),
            } else return self.abort(.bad_type);
        }
        self.setReg(a + 2, r1); // publish ctrl = v1
        const target: u32 = @intCast(@as(i64, pc) + instr.aux);
        if (self.kind == .glue and self.glue_pops_used > 0 and !self.precise and self.inline_depth <= trace_code.MAX_GLUE_PUSHES) {
            const view: TForEntryView = .{ .regs = regs, .ctrl_slot = a + 2, .ctrl_val = v1 };
            if (try self.tryGlueCloseAtLoop(proto, target, view)) return;
            if (!self.context.hasInnerRoot() and self.glue_untraced_for == null) {
                self.glue_untraced_for = .{ .proto = proto, .pc = target, .proto_id = proto.id };
            }
        }
        // Doc 89 §6.19 E4: a side or continuation recording that comes back
        // round to a traced generic `for` links to a root there that its
        // state fits, `recForLoop`'s rule (doc 56 Phase 3). The control pin
        // above is the loop's own test and the control is published, so the
        // registers are the root's entry state.
        if ((self.kind == .continuation or self.kind == .side) and self.inline_depth == 0 and
            !self.precise and target != self.anchor.pc) link: {
            const view: TForEntryView = .{ .regs = regs, .ctrl_slot = a + 2, .ctrl_val = v1 };
            const root = self.linkableInnerRoot(view) orelse break :link;
            if (!try self.transferLinkContract(root.guards, view)) {
                self.link_contract_refusals +|= 1;
                break :link;
            }
            self.link_target = target;
            self.link_root = root.id;
            self.link_kind = self.linkKindAt(self.anchor.proto, target);
            self.pending_link_provenance = .{ .link_terminal = .{
                .path = pathFromFrames(&self.frames, self.inline_depth),
                .inline_depth = self.inline_depth,
                .source_proto_id = self.cur_proto_id,
                .source_pc = self.cur_pc -| 1, // the tfor_loop opcode
            } };
            self.close_requested = true;
            return;
        }
        // Going round a generic `for` that is not our own anchor's unrolls it
        // (G6-Q1(d)).
        if (self.glue_pops_used > 0 or target != self.anchor.pc) self.noteLoopIteration();
    }

    /// Pin a generic `for`'s ctrl (`a+2`) by observed type, where `itern`
    /// reads it. Copying it into the call window materializes an UNGUARDED
    /// slot_load of it (the arg the iterator may ignore), and an unguarded
    /// slot_load has no provable kind — proveKinds would refuse the whole
    /// trace for native. The pin sits at the read because that is the last
    /// point the register is live: until `tfor_loop` overwrites it, it is
    /// dead, so a collection in between may scrub it (doc 61), and a pin read
    /// there saw nil under GC stress. The guard has no loop semantics (any
    /// ctrl continues the loop); it exists purely so the shuttle has a kind,
    /// so the policy differs at the edges:
    ///   * nil → abort. Only reachable when recording starts at a loop
    ///     instance's FIRST iteration (ctrl still the initial nil); the
    ///     back-edge hotcount discipline starts recordings via the back
    ///     edge (iteration ≥ 2), so this is a rare race, and a retry lands
    ///     on a pinnable iteration — better than committing a trace that
    ///     can never leave tier-1a.
    ///   * bool / exotic heap → record UNPINNED. No guard op can pin them
    ///     (no non-nil guard exists), the trace stays sound (native
    ///     declines it; tier-1a executes it), and aborting forever would
    ///     be strictly worse than tier-1a.
    fn pinIterCtrl(self: *RecordingSession, a: u16, regs: RegWindow) !void {
        const vc = regs.get(a + 2);
        if (vc.isNil()) return self.abort(.bad_type);
        const rc = try self.refOf(a + 2);
        if (self.konstValueOf(rc) == null and !self.isProvenStringRef(rc)) {
            if (vc.isNumber()) {
                try self.guardNum(rc, vc, .operand_type, .a);
            } else if (vc.isHeap()) {
                switch (vc.heapType()) {
                    .string => self.stampProv(try self.emit(.{ .op = .guard_string, .a = rc }), .operand_type, .a, .neutral),
                    // Doc 77 §5.4: a ctrl with a metatable pins under ANY_META;
                    // nothing here consults it.
                    .table => self.stampProv(try self.emit(.{ .op = .guard_table, .a = rc, .aux = metaAux(table_mod.Table.fromHeader(vc.asHeap())) | GUARD_TABLE_ALLOW_GRID }), .operand_type, .a, .neutral),
                    else => {}, // exotic heap ctrl: leave unpinned (tier-1a).
                }
            }
            // bool ctrl: leave unpinned (tier-1a).
        }
    }

    /// The limit ref a numeric `for`'s test compares against. Float loop-limit
    /// specialization: when the index and step are ints but the limit is a
    /// **float** whose observed value is an exact integer, convert the
    /// (loop-invariant) limit to an int once via `int_of_float`, so the compare
    /// is int-vs-int. tier-0 compares int-vs-float EXACTLY, and for an integral
    /// limit `L` in i64 range `idx <= L ⟺ idx <= (i64)L` — so the trip count
    /// and registers are byte-identical, while the native backend (which bails
    /// on a mixed compare) can lower it. A later non-integral limit side-exits
    /// the op → tier-0 resumes the exact mixed compare. The `guard_float`
    /// already emitted on the limit pins the trace to float-limit entries. The
    /// limit is never written by the loop, so the exit snapshot is unchanged.
    /// Only for an integral, in-range limit (else stays mixed, which bails to
    /// tier-1a).
    fn forLimitRef(self: *RecordingSession, rlimit: Ref, vlimit: Value, all_int: bool) !Ref {
        if (!(all_int and vlimit.isFloat() and value.floatAsExactInt(vlimit.asFloat()) != null)) return rlimit;
        const iof = try self.emit(.{ .op = .int_of_float, .a = rlimit, .ty = .int });
        self.stampProv(iof, .limit_int, .a1, .neutral); // float-limit → int side-exit
        return iof;
    }

    /// The entry test tier-0's `for_prep` runs, mirrored into the trace:
    /// type-guard init/limit/step, pin the step's direction, form the first
    /// index (`arith.forFirstIndex`: `init`, or `init + 0.0` — exactly its
    /// float — unless init and step are both ints), and guard the limit test
    /// in the direction tier-0 took (`within`, from `arith.forWithin`):
    /// `guard_true` when the loop runs, `guard_false` when it is skipped. These
    /// are ordinary guards (role `.for_entry`): the loop-done machinery keys on
    /// a guard sourced at a `for_loop`, and a failure here deopts to tier-0,
    /// which re-runs the `for_prep` — so the exit attaches a child there, the
    /// side trace LuaJIT grows off a FORI exit. Returns the first index's ref;
    /// the caller publishes it.
    fn recForEntryTest(self: *RecordingSession, a: u16, vinit: Value, vlimit: Value, vstep: Value, within: bool) !Ref {
        const rinit = try self.refOf(a);
        const rlimit = try self.refOf(a + 1);
        const rstep = try self.refOf(a + 2);
        try self.guardNum(rinit, vinit, .operand_type, .a);
        try self.guardNum(rlimit, vlimit, .operand_type, .a1);
        try self.guardNum(rstep, vstep, .operand_type, .a2);
        const ascending = try self.guardForStep(rstep, vstep);
        const all_int = vinit.isInt() and vstep.isInt();
        const rfirst = if (vinit.isInt() and !vstep.isInt())
            try self.emit(.{ .op = .add, .a = rinit, .b = try self.konst(Value.float(0.0)), .ty = .float })
        else
            rinit;
        const rlimit_cmp = try self.forLimitRef(rlimit, vlimit, all_int);
        const cmp = if (ascending)
            try self.emit(.{ .op = .le, .a = rfirst, .b = rlimit_cmp, .ty = .boolean })
        else
            try self.emit(.{ .op = .le, .a = rlimit_cmp, .b = rfirst, .ty = .boolean });
        const g = try self.emit(.{ .op = if (within) .guard_true else .guard_false, .a = cmp });
        self.stampProv(g, .for_entry, .none, .neutral);
        return rfirst;
    }

    pub fn recForLoop(self: *RecordingSession, instr: Instr, regs: RegWindow, pc: u32) !void {
        // Trace stitching: a `.cont` recording reaching the back-edge of a
        // traced loop ends there; tier-0 runs the `for_loop` and the loop's
        // patched entry takes the next iteration.
        if (self.kind == .cont and self.inline_depth == 0 and self.context.loop_traced and self.pending_link_close == null and
            self.instrs.items.len >= self.options.minstitch)
            return self.closeHeadTerminal(.backedge_interp, 0);
        const a = instr.a;
        // The back-edge target, computed exactly as the interpreter's
        // `applyJump`.
        const target: u32 = @intCast(@as(i64, pc) + instr.aux);
        const vidx = regs.get(a);
        const vlimit = regs.get(a + 1);
        const vstep = regs.get(a + 2);
        if (!vidx.isNumber() or !vlimit.isNumber() or !vstep.isNumber()) return self.abort(.bad_type);
        const ridx = try self.refOf(a);
        const rlimit = try self.refOf(a + 1);
        const rstep = try self.refOf(a + 2);
        try self.guardNum(ridx, vidx, .operand_type, .a);
        try self.guardNum(rlimit, vlimit, .operand_type, .a1);
        try self.guardNum(rstep, vstep, .operand_type, .a2);
        const ascending = try self.guardForStep(rstep, vstep);
        const all_int = vidx.isInt() and vstep.isInt();
        const rlimit_cmp = try self.forLimitRef(rlimit, vlimit, all_int);

        // tier-0 ends an int loop whose add overflows; the trace's `add` wraps.
        // So an int loop guards that the add can't overflow: on the limit when
        // that holds for every index the test admits — loop-invariant, so LICM
        // hoists it to once per entry (LuaJIT's ADDOV in `rec_for_check`) —
        // else per iteration on the index. An add that overflows right now is
        // the rare loop end at the int range's edge: not modelled, abort. A
        // constant limit and step need no guard: it would always pass. The
        // limit is the compare's (`int_of_float`'d when integral, so native
        // code keeps an int bound).
        if (all_int) {
            if (trace_ir.forNoOverflow(vlimit, vstep)) {
                if (self.konstValueOf(rlimit_cmp) == null or self.konstValueOf(rstep) == null) {
                    const nov = try self.emit(.{ .op = .guard_for_nov, .a = rlimit_cmp, .b = rstep });
                    self.stampProv(nov, .step_overflow, .a1, .neutral);
                }
            } else if (trace_ir.forNoOverflow(vidx, vstep)) {
                const nov = try self.emit(.{ .op = .guard_for_nov, .a = ridx, .b = rstep });
                self.stampProv(nov, .step_overflow, .a, .neutral);
            } else return self.abort(.bad_type);
        }

        // idx_next = idx + step
        const rnext = try self.emit(.{ .op = .add, .a = ridx, .b = rstep, .ty = if (all_int) .int else .float });

        // loop continues while (ascending) idx_next <= limit, else limit <= idx_next.
        const cmp = if (ascending)
            try self.emit(.{ .op = .le, .a = rnext, .b = rlimit_cmp, .ty = .boolean })
        else
            try self.emit(.{ .op = .le, .a = rlimit_cmp, .b = rnext, .ty = .boolean });

        // Polarity-aware continuation test (the zero-trip / loop-exit direction was
        // previously unrecordable — the recorder unconditionally asserted `guard_true`,
        // which contradicts the observed execution whenever tier-0 falls OUT of the
        // loop here, e.g. a `.side` recording of a skip-shaped iteration whose inner
        // loop zero-trips). Compute the observed decision with the SAME value-level
        // ops tier-0 uses (`arith.add`, `arith.forWithin`), so the recorded
        // direction is byte-identical to the path tier-0 actually took — a pure
        // function of deterministic register values, identical in every
        // record/exec mode. (The add can't overflow here: that aborted above.)
        const vnext = arith.add(vidx, vstep) catch return self.abort(.bad_type);
        const within = arith.forWithin(vnext, vlimit, vstep);

        if (within) {
            // Loop-taken direction (the historical shape): assert the continue test,
            // publish the stepped index and the loop variable (R[a+3]). The
            // `guard_true` sourced at a `for_loop` is the loop-done guard — its
            // failure is the committed post-loop exit (isNumericForLoopDoneGuard).
            const done_g = try self.emit(.{ .op = .guard_true, .a = cmp });
            self.stampProv(done_g, .loop_done, .none, .neutral); // loop-continuation test
            self.setReg(a, rnext);
            // Doc 89 §6.6: the loop ends here — tier-0 leaves `R[a]` stepped
            // and the visible variable as it was, and goes on after the loop.
            if (!self.precise and self.instrs.items[done_g].snap != 0)
                self.instrs.items[done_g].snap = try self.addPostExitSnap(pc, null);
            self.setReg(a + 3, rnext);
        } else {
            // Loop-exit direction (zero-trip skip / final fall-out): assert the
            // continue test FAILED and keep recording straight-line past the loop.
            // tier-0 writes the stepped index back to R[a] but does NOT publish the
            // visible var R[a+3] on this path — mirror that exactly. A `guard_false`
            // here is an ORDINARY guard everywhere (loop-done machinery keys on
            // `guard_true`: isLoopDoneGuardIndex / isNumericForLoopDoneGuard /
            // irinterp all short-circuit on the op), so its failure deopts under the
            // H-1b re-execute convention — resume at the anchor with entry values,
            // tier-0 re-runs the iteration and takes the loop normally.
            const skip_g = try self.emit(.{ .op = .guard_false, .a = cmp });
            self.stampProv(skip_g, .loop_done, .none, .neutral); // loop-exit test
            self.setReg(a, rnext);
            // Doc 89 §6.6: the loop goes on here — tier-0 steps `R[a]`,
            // publishes it to the visible variable, and jumps into the body.
            if (!self.precise and self.instrs.items[skip_g].snap != 0)
                self.instrs.items[skip_g].snap = try self.addPostExitSnap(target, .{ .slot = @intCast(a + 3), .ref = rnext });
        }

        // Doc 56 Phase 3: a `.continuation` recording that loops back into a
        // numeric `for` whose body start already has a root links to it, the
        // `for` twin of `recLoopLink` (LuaJIT `rec_loop_jit`, whose side
        // traces end `LJ_TRLINK_ROOT` at any loop that has a trace). Before
        // this the recording unrolled the enclosing loop's next iteration.
        // Doc 56 G6-Q1(a): `.side` recordings too — LuaJIT's rule is any trace
        // with a parent; leaving them out let nsieve's `.side` trace unroll
        // the outer loop with one prime gap baked in (§4.8.4).
        // The continue test and the stepped index/loop var were published
        // above, so the registers are the root's entry state, exactly as at
        // the doc 47 peel close below. Only into a non-peeled root whose
        // entry guards the live registers already satisfy; otherwise keep
        // recording as before. Skipped while a doc 47 peel is pending (that
        // close owns this back-edge).
        const entry: ForEntryView = .{ .regs = regs, .a = a, .next = vnext };
        // Doc 87 Phase 1/5b (kR0C): a `.glue` recording back in an ancestor
        // frame that reaches a traced numeric `for`'s back-edge closes as
        // `.glue_pop` directly into that ancestor loop root.
        const glue_pop_root = if (within and self.kind == .glue and self.glue_pops_used > 0 and
            self.inline_depth == 0 and !self.precise) self.linkableInnerRoot(entry) else null;
        const glue_pop_carried = if (glue_pop_root) |root| try self.transferLinkContract(root.guards, entry) else false;
        if (glue_pop_root != null and !glue_pop_carried) self.link_contract_refusals +|= 1;
        if (glue_pop_carried) {
            const root = glue_pop_root.?;
            const gm = self.buildGlueMeta(self.frameProto()) orelse return self.abort(.cross_frame);
            self.link_target = target;
            self.link_root = root.id;
            self.link_kind = .glue_pop;
            self.glue_meta = gm;
            self.pending_link_provenance = .{ .link_terminal = .{
                .path = pathFromFrames(&self.frames, self.inline_depth),
                .inline_depth = self.inline_depth,
                .source_proto_id = self.cur_proto_id,
                .source_pc = self.cur_pc -| 1,
            } };
            self.close_requested = true;
            return;
        }
        const side_root = if (within and self.pending_link_close == null and (self.kind == .continuation or self.kind == .side) and
            self.inline_depth == 0 and !self.precise and target != self.anchor.pc) self.linkableInnerRoot(entry) else null;
        const side_carried = if (side_root) |root| try self.transferLinkContract(root.guards, entry) else false;
        if (side_root != null and !side_carried) self.link_contract_refusals +|= 1;
        if (side_carried) {
            const root = side_root.?;
            self.link_target = target;
            self.link_root = root.id;
            self.link_kind = self.linkKindAt(self.anchor.proto, target);
            self.pending_link_provenance = .{ .link_terminal = .{
                .path = pathFromFrames(&self.frames, self.inline_depth),
                .inline_depth = self.inline_depth,
                .source_proto_id = self.cur_proto_id,
                .source_pc = self.cur_pc -| 1, // the for_loop opcode
            } };
            self.close_requested = true;
            return;
        }

        // A precise `.root` that exits its own loop and reaches an ENCLOSING
        // outer `for_loop` (`target < anchor.pc`) has left its loop — abort
        // `.loop_leave` so it does not wrap around and re-enter its own
        // `for_prep` out of phase.
        if (within and self.precise and self.kind == .root and self.inline_depth == 0 and
            self.glue_pops_used == 0 and target < self.anchor.pc)
        {
            return self.abort(.loop_leave);
        }
        // No link: going round this loop unrolls it (bounded, G6-Q1(d)). Not
        // our own anchor's back-edge (that closes), and not under a doc 47
        // peel (the peel bounds itself and owns this back-edge).
        if (within and self.pending_link_close == null and
            !(self.inline_depth == 0 and self.glue_pops_used == 0 and target == self.anchor.pc))
            self.noteLoopIteration();

        // Doc 47 increment A: consume a pending link close from a continuation
        // that recorded through an inner `for_prep` to promote accumulator types.
        // The peel's first `for_loop` visit is post-body: `for_prep` recorded
        // the entry test and entered the body directly.
        if (self.pending_link_close) |*plc| {
            if (self.inline_depth == 0 and target == plc.inner_anchor_pc) {
                if (within) {
                    // Check compatibility against the inner root's entry
                    // guards using the CURRENT register state (types have
                    // been promoted by the inner body), as this `for_loop`
                    // leaves it.
                    const carried = entryGuardsMatch(plc.contract, entry) and
                        try self.transferLinkContract(plc.contract, entry);
                    if (carried) {
                        // Types now match. Close `.link` with the promoted
                        // state. The for_loop's `guard_true` (continue test)
                        // was already emitted above, and the stepped
                        // index/loop-var are published; the contract was
                        // carried from these post-body refs.
                        self.link_target = plc.inner_anchor_pc;
                        self.link_root = plc.root_id;
                        self.pending_link_provenance = .{
                            .link_terminal = .{
                                .path = pathFromFrames(&self.frames, self.inline_depth),
                                .inline_depth = self.inline_depth,
                                .source_proto_id = self.cur_proto_id,
                                .source_pc = self.cur_pc -| 1, // the for_loop opcode
                            },
                        };
                        self.close_requested = true;
                        self.clearPendingLinkClose(.linked);
                    } else {
                        // Still mismatched after one iteration — abort. The
                        // peel can't help; fall back to today's behavior (no
                        // link, eventual gate). Clear the peel BEFORE the
                        // abort so it is an ordinary strike, not a
                        // `.link_peel` retry (the peel completed; a plain
                        // `.link` would hand the inner root the same
                        // mismatched state).
                        // A match no guard can carry ends the same way.
                        if (entryGuardsMatch(plc.contract, entry)) self.link_contract_refusals +|= 1;
                        self.clearPendingLinkClose(.type_mismatch);
                        return self.abort(.type_instability);
                    }
                } else {
                    // One-trip inner loop: the body ran once but no iteration
                    // 2 exists. Clear the peel and continue recording past the
                    // loop — may produce a useful one-trip-specialized
                    // continuation trace.
                    self.clearPendingLinkClose(.one_trip);
                }
            }
        }
    }

    /// `for_prep` (numeric-for entry): the nested-loop **trace-link** site (doc 15,
    /// Phase 2 — the mahina analogue of LuaJIT's `rec_loop_jit` / `LJ_TRLINK_ROOT`).
    ///
    /// A `for_prep` tests the first index against the limit and either enters the
    /// loop body — its *post-increment* pc (`pc` here), also the `for_loop`'s
    /// back-edge target, so the inner loop's **root-trace anchor pc == `pc`** — or
    /// skips past the `for_loop`. If a root trace is already cached at `pc`, this
    /// recording (a continuation that fell out of the inner loop and recorded the
    /// outer body forward) records the entry test and **links** to the inner root
    /// instead of recording the inner `for_loop`/unrolling. Otherwise it aborts
    /// `.nyi_opcode` (LINNER): let the inner loop spawn its own root first. The
    /// decision is a pure function of the cache + bytecode (no clock/RNG/address),
    /// so it is identical across every record/exec mode — P1 carries to P2.
    ///
    /// **P2 (the critical hand-off invariant, doc 15).** The link hand-off must
    /// reproduce the inner root's *entry state* — the tier-0 registers it reads at its
    /// anchor (`entry_slots`). tier-0's `for_prep` enters the body with the first
    /// index (`arith.forFirstIndex`) in BOTH `R[a]` and the visible loop var `R[a+3]`
    /// — the body reads `R[a+3]` at the trace top, and the `for_loop` at the trace
    /// bottom reads `R[a]` to step it, so both are live entry inputs. (An earlier
    /// draft left `R[a+3]` stale — verified wrong by dumping the inner root's
    /// `entry_slots`, which include the visible-var slot; the inner root would then
    /// re-run the first iteration and read a stale loop var.) `R[a+1]` (limit) /
    /// `R[a+2]` (step) are untouched by the loop and flow straight through. The
    /// entry test's `guard_true` gates the link: a zero-trip inner loop fails it and
    /// falls back to tier-0 rather than entering the inner root, which assumes ≥1
    /// iteration. Phase 3 consumes this snapshot to follow the link through
    /// `driveChain`.
    pub fn recForPrepLink(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, pc: u32) !void {
        // Doc 47 increment A: a pending link peel forbids nested inner for-loops
        // (a nested for_prep inside the peeled body is too complex for v1).
        if (self.pending_link_close != null) return self.abort(.nyi_opcode);
        const a = instr.a;

        // Read + type-check the numeric-for control values up front (both directions
        // need them; tier-0 `for_prep` type-checks all three and raises TypeError on
        // a non-number, so a non-number is not a numeric `for` we model — abort).
        const vinit = regs.get(a);
        const vlimit = regs.get(a + 1);
        const vstep = regs.get(a + 2);
        if (!vinit.isNumber() or !vlimit.isNumber() or !vstep.isNumber()) return self.abort(.bad_type);
        // A zero step raises `ForStepZero` in tier-0 `for_prep`: the error path
        // is not a loop we model, exactly like the non-number case above.
        if (arith.forStepIsZero(vstep)) return self.abort(.bad_type);

        // RECORD-THROUGH. Decide which direction tier-0 is about to take, with
        // the SAME value-level ops it uses (`arith.forFirstIndex`,
        // `arith.forWithin`). The decision is a pure function of deterministic
        // register values, so it is identical in every record/exec mode.
        //
        // If the loop runs AND we are at depth 0, fall through to the `.link`
        // hand-off below. If it ZERO-TRIPS, the link is meaningless (the inner root
        // assumes ≥1 iteration) and force-closing with `.link` recorded the WRONG
        // shape — the duplicate-continuation bug that made the skip direction
        // unrecordable. Instead, record the entry test in its observed (skip)
        // direction and keep recording straight-line past the loop, where tier-0
        // jumps. This is sound for every recording kind — no link is taken, it is
        // just straight-line code — so a `.root` may record through a
        // zero-tripping inner `for_prep` too.
        //
        // At `inline_depth > 0` the same record-through path handles BOTH zero-trip
        // AND running loops: the link path cannot work at depth > 0 (`driveChain`
        // resolves `link_target` in the anchor proto, not the callee's), so we record
        // the entry test, publish the first index, and let `recForLoop` unroll the
        // inner loop. The trace specializes to the iteration count observed during
        // recording; a mismatch on replay deopts via `guard_true`/`guard_false`
        // failure.
        const within = arith.forWithin(arith.forFirstIndex(vinit, vstep), vlimit, vstep);
        if (self.kind == .glue) {
            if (!within) {
                _ = try self.recForEntryTest(a, vinit, vlimit, vstep, false);
                return;
            }
            if (self.glue_pops_used == 0) return self.abort(.nyi_opcode);
            if (self.inline_depth <= trace_code.MAX_GLUE_PUSHES and self.context.hasInnerRoot()) {
                if (self.buildGlueMeta(proto)) |gm| {
                    return self.recGlueForPrepClose(instr, regs, proto, pc, vinit, vlimit, vstep, gm);
                }
            }
            // Rootless loop in an ancestor (e.g. `for k = 1, K` in RBBC) or a
            // helper whose loop has not rooted yet: record through up to
            // `loopunroll`, remembering the first untraced loop header so a
            // `loopunroll` abort can wake this glue anchor once that loop commits.
            if (self.glue_untraced_for == null and self.inline_depth <= trace_code.MAX_GLUE_PUSHES) {
                self.glue_untraced_for = .{ .proto = proto, .pc = pc, .proto_id = proto.id };
            }
            const rfirst = try self.recForEntryTest(a, vinit, vlimit, vstep, true);
            self.setReg(a, rfirst);
            self.setReg(a + 3, rfirst);
            self.noteLoopIteration();
            return;
        }
        // Precise roots cannot participate in continuation-linking (`trace_link`
        // excludes `inline_effects` traces), so a short strictly-inner `for`
        // (`pc > anchor.pc`) inside a precise root unrolls inline, bounded by
        // `loopunroll` — exact same path as `inline_depth > 0`. Never re-enter
        // our own anchor (`pc == anchor.pc`) or an outer loop (`pc < anchor.pc`).
        if (!within or self.inline_depth > 0 or (self.precise and self.kind == .root and pc > self.anchor.pc)) {
            const rfirst = try self.recForEntryTest(a, vinit, vlimit, vstep, within);
            if (within) {
                self.setReg(a, rfirst);
                self.setReg(a + 3, rfirst);
                // Entering the body is this unrolled loop's first iteration.
                self.noteLoopIteration();
            }
            return;
        }

        // Only a *side* or *continuation* links (LuaJIT's model). A `.root` recording
        // that reaches an inner `for_prep` aborts LINNER — byte-identical to the
        // pre-Phase-2 behaviour — so it never anchors a link trace at a real
        // back-edge target. A `.head` root (doc 44) is root-like here: its body's
        // loops record their own root traces.
        if (self.kind == .root or self.kind == .head) return self.abort(.nyi_opcode);
        // Doc 44 D12b: a `.cont` recording never links and never enters a
        // running loop — straight-line-to-terminal v1, fail-closed.
        if (self.kind == .cont) return self.abort(.cont_backedge);

        // Locate the matching `for_loop` (the forward jump target) and verify the
        // shape. `pc` is the post-increment pc, so `pc + instr.aux` is the `for_loop`
        // bytecode index (mirrors the interpreter's `applyJump(pc, aux)`), and that
        // `for_loop`'s back-edge target — the inner loop header / root anchor — is
        // `pc` itself (the instruction immediately after `for_prep`).
        const fl_i: i64 = @as(i64, pc) + instr.aux;
        if (fl_i < 0 or fl_i >= @as(i64, @intCast(proto.code.len))) return self.abort(.nyi_opcode);
        const fl_pc: u32 = @intCast(fl_i);
        if (proto.code[fl_pc].op != .for_loop) return self.abort(.nyi_opcode);
        const inner_anchor: u32 = pc; // body start == for_loop back-edge target
        // Cross-check the layout assumption: the `for_loop`'s own back-edge resolves
        // to `inner_anchor`. Treat a mismatch as an ordinary LINNER abort in release
        // builds too; otherwise a malformed bytecode shape could link to the wrong pc.
        if (@as(i64, @intCast(fl_pc)) + 1 + proto.code[fl_pc].aux != @as(i64, @intCast(inner_anchor)))
            return self.abort(.nyi_opcode);

        // No root at the inner header yet. LINNER (LuaJIT `rec_loop_jit`): abort,
        // so the inner loop roots first and a later continuation links here —
        // except for a recording that STARTS at this `for_prep`, the side trace
        // off a `.for_entry` exit. It has nothing to record but the loop, so
        // aborting would leave the loop's first trip on tier-0 for good (fft's
        // `for a`, whose body only reaches the inner root at its own inner
        // `for_prep`). It enters the loop and unrolls it, bounded by
        // `loopunroll` — LuaJIT's `rec_loop_interp` side-trace arm. LuaJIT lets
        // every side trace do this; here a continuation that reaches a rootless
        // `for_prep` mid-body would grow a prefix chain INTO the inner loop's
        // region from outside it, and bursts entered there never go silent
        // (scimark-lu's `for i`: +13% instructions). TODO.md tracks that.
        if (!self.context.hasInnerRoot()) {
            const starts_here = self.inline_depth == 0 and self.anchor.proto == proto and self.anchor.pc + 1 == pc;
            if (!starts_here) return self.abort(.nyi_opcode);
            const rfirst = try self.recForEntryTest(a, vinit, vlimit, vstep, true);
            self.setReg(a, rfirst);
            self.setReg(a + 3, rfirst);
            self.noteLoopIteration();
            return;
        }

        // Doc 47 increment A: check whether the current register state matches the
        // inner root's entry guards. If it does, use the existing immediate `.link`
        // close. If not — and the mismatch is int→float promotable — take the
        // record-through path and peel one inner iteration to promote types.
        // The inner root's entry state is the P2 hand-off above: `R[a]` and
        // `R[a+3]` both hold the first index. With several sibling roots at
        // the header (`InstructionContext.inner_roots`), one the state already
        // fits closes at once; a peel promotes toward the most-hit root whose
        // mismatch is promotable only when none does (`peelContract`).
        // `no_link_peel`: this anchor's peel aborted before, so the state
        // closes the plain `.link` below, as it does when no root is
        // promotable.
        if (!self.precise and !self.no_link_peel and self.pending_link_close == null) {
            const entry: ForEntryView = .{ .regs = regs, .a = a, .next = arith.forFirstIndex(vinit, vstep) };
            if (self.peelContract(entry)) |toward| {
                // Promotable int→float mismatch: record the entry test (like
                // zero-trip / inline_depth>0) and peel one inner iteration.
                // OOM propagates: `record` aborts the recording (`.alloc`).
                // Returning quietly instead would skip recording this
                // `for_prep` entirely while the recording stays active (codex
                // Phase Q review).
                const contract = try self.gpa.dupe(trace_code.EntryGuard, toward.guards);
                errdefer self.gpa.free(contract);
                const rfirst = try self.recForEntryTest(a, vinit, vlimit, vstep, true);
                self.setReg(a, rfirst);
                self.setReg(a + 3, rfirst);
                self.pending_link_close = .{
                    .inner_anchor_pc = inner_anchor,
                    .for_loop_pc = fl_pc,
                    .contract = contract,
                    .root_id = toward.id,
                };
                self.link_peel_setups +|= 1;
                return;
            }
        }

        // Reconstruct the inner root's entry state (discharges P2 — see the doc
        // comment): the entry test, then the control index `R[a]` and the visible
        // loop var `R[a+3]` both hold the first index. (limit `R[a+1]` / step
        // `R[a+2]` are untouched by the loop and flow through the exit snapshot.)
        const rfirst = try self.recForEntryTest(a, vinit, vlimit, vstep, true);
        self.setReg(a, rfirst);
        self.setReg(a + 3, rfirst);

        // Doc 45 D6 (P2): a PRECISE candidate never closes `.link` — no link
        // OUT of a precise page (the chain machinery has no precise-exit
        // consumer, and a `.link` tail would make this page selectable by
        // `findLinkTrace`'s structural predicate). Ordinary admission
        // refusal; constructing outers with inner loops stay tier-0 until
        // their own phase (P3+) lands a precise link contract.
        if (self.precise) return self.abort(.nyi_opcode);
        // Close with the `.link` terminator (commit reads `link_target`). closeTrace
        // commits + clears `active`; a build failure gates the anchor, like any abort.
        // A-i.4: stamp the `.link` terminal's provenance (edge 2). `for_prep` is the
        // owning guest opcode, so `source_pc = pc − 1` (= `cur_pc − 1`, this recorded
        // op), and `inline_depth == 0` here (the guard at the top of this fn aborts any
        // inlined `for_prep`), so the path prefix is empty. Set together with
        // `link_target` so the commit-time ⇔ invariant holds by construction.
        // The root the first-trip state fits names the arm's target; a close
        // whose state fits none (and promotes toward none) names no root.
        // A fitting root whose contract no guard can carry leaves the
        // close speculative (no `link_root`): it still links, and call A
        // runs only a root the live state fits.
        self.link_target = inner_anchor;
        const prep_view = ForEntryView{ .regs = regs, .a = a, .next = arith.forFirstIndex(vinit, vstep) };
        self.link_root = null;
        if (self.anyInnerRootFits(prep_view)) |root| {
            if (try self.transferLinkContract(root.guards, prep_view)) {
                self.link_root = root.id;
            } else self.link_contract_refusals +|= 1;
        }
        self.pending_link_provenance = .{ .link_terminal = .{
            .path = pathFromFrames(&self.frames, self.inline_depth),
            .inline_depth = self.inline_depth,
            .source_proto_id = self.cur_proto_id,
            .source_pc = self.cur_pc -| 1,
        } };
        self.close_requested = true;
    }

    /// Doc 87 Phase 1: close a `.glue` recording at a running `for_prep` whose
    /// target loop already has a compiled/cached root (`1R0C` when `call == null`,
    /// `1R1C` when `call != null`). Validates the `for_loop` target and entry
    /// guards, emits the entry test and first-index bindings, and stamps
    /// `glue_meta` for `trace_finalize`.
    /// Doc 87 Phase 5b: build `GlueMeta` for the current `(glue_pops_used,
    /// inline_depth)` frame transition and record `glue_unused_shift` for
    /// `trace_finalize`'s slot rebase. The pushes come from the live frames'
    /// images (`frame_images`). Null when a frame is not a plain call's.
    fn buildGlueMeta(self: *RecordingSession, target_proto: *const Proto) ?trace_code.GlueMeta {
        const pop_count = self.glue_pops_used;
        if (pop_count == 0 or pop_count > self.glue_avail_pop_count) return null;
        const push_count = self.inline_depth;
        if (push_count > trace_code.MAX_GLUE_PUSHES) return null;
        var actual_pop_shift: u32 = 0;
        var pi: usize = 0;
        while (pi < pop_count) : (pi += 1) {
            actual_pop_shift += self.glue_avail_pops[pi].shift;
        }
        if (actual_pop_shift > self.glue_reserved_shift) return null;
        const unused_shift: u16 = @intCast(@as(u32, self.glue_reserved_shift) - actual_pop_shift);
        if (self.base_off < unused_shift) return null;
        var gm = trace_code.GlueMeta{
            .pop_count = pop_count,
            .push_count = push_count,
            .total_pop_shift = @intCast(actual_pop_shift),
            .target_base_shift = 0,
            .target_proto = target_proto,
        };
        pi = 0;
        while (pi < pop_count) : (pi += 1) gm.pops[pi] = self.glue_avail_pops[pi];
        var caller_off: u32 = unused_shift;
        for (self.liveFrameImages(), 0..) |image, j| {
            std.debug.assert(self.frames[j].base_off == caller_off);
            // The glue pushes what tier 0 pushes for a call: the closure in
            // the call's `R[a]`, where the results land, and no protection.
            // A `.finish_op` frame's handler is in no register of its caller
            // and a protected callee's return lands past its `true`, so
            // neither can be pushed from a `GlueCall`.
            if (image.cont != .none or image.protect != .none) return null;
            const callee_proto = image.proto.?;
            const caller_rel: u32 = caller_off - unused_shift;
            const next_rel: u32 = image.base_off - unused_shift;
            if (caller_rel + image.ret_dest > std.math.maxInt(u16)) return null;
            if (next_rel + callee_proto.num_registers > std.math.maxInt(u16)) return null;
            std.debug.assert(self.reg_map[caller_off + image.ret_dest].ref == image.closure);
            gm.pushes[j] = .{
                .callee_proto = callee_proto,
                .call_pc = pendingPc(image),
                .callee_slot = @intCast(caller_rel + image.ret_dest),
                .ret_dest = image.ret_dest,
                .ret_count = image.ret_count,
                .base_off = @intCast(next_rel),
            };
            caller_off = image.base_off;
        }
        gm.target_base_shift = if (push_count == 0) 0 else gm.pushes[push_count - 1].base_off;
        if (@as(u32, gm.target_base_shift) + target_proto.num_registers > std.math.maxInt(u16)) return null;
        if (push_count > 0 and gm.pushes[push_count - 1].callee_proto != target_proto) return null;
        if (push_count == 0 and gm.ancestorProto() != target_proto) return null;
        self.glue_unused_shift = unused_shift;
        return gm;
    }

    fn recGlueForPrepClose(
        self: *RecordingSession,
        instr: Instr,
        regs: RegWindow,
        proto: *const Proto,
        pc: u32,
        vinit: Value,
        vlimit: Value,
        vstep: Value,
        gm: trace_code.GlueMeta,
    ) !void {
        const a = instr.a;
        const fl_i: i64 = @as(i64, pc) + instr.aux;
        if (fl_i < 0 or fl_i >= @as(i64, @intCast(proto.code.len))) return self.abort(.nyi_opcode);
        const fl_pc: u32 = @intCast(fl_i);
        if (proto.code[fl_pc].op != .for_loop) return self.abort(.nyi_opcode);
        const inner_anchor: u32 = pc;
        if (@as(i64, @intCast(fl_pc)) + 1 + proto.code[fl_pc].aux != @as(i64, @intCast(inner_anchor)))
            return self.abort(.nyi_opcode);
        const entry: ForEntryView = .{ .regs = regs, .a = a, .next = arith.forFirstIndex(vinit, vstep) };
        const root = self.anyInnerRootFits(entry) orelse return self.abort(.type_instability);
        const rfirst = try self.recForEntryTest(a, vinit, vlimit, vstep, true);
        self.setReg(a, rfirst);
        self.setReg(a + 3, rfirst);
        if (!try self.transferLinkContract(root.guards, entry)) {
            self.link_contract_refusals +|= 1;
            return self.abort(.type_instability);
        }
        self.link_target = inner_anchor;
        self.link_root = root.id;
        self.link_kind = if (gm.push_count > 0) .glue_call else .glue_pop;
        self.glue_meta = gm;
        self.pending_link_provenance = .{ .link_terminal = .{
            .path = pathFromFrames(&self.frames, self.inline_depth),
            .inline_depth = self.inline_depth,
            .source_proto_id = self.cur_proto_id,
            .source_pc = self.cur_pc -| 1,
        } };
        self.close_requested = true;
    }

    /// Doc 56 Phase 3: tag a `.link` close made into the loop whose header (body
    /// start) is `target`. The loop contains this recording's anchor exactly
    /// when the anchor lies inside the loop's static extent (loops nest
    /// properly), and then one run to the `.link` finishes one iteration of it.
    ///
    /// Doc 58 (review r2 finding 6): the extent comes from
    /// `bytecode.loopExtentFor`, not from "header .. back-edge pc" — for the
    /// two marker kinds the back-edge sits at the TOP of the loop, and a
    /// `while`'s condition sits BELOW its header, so a pc-ordering test on the
    /// header alone would misclassify both. No extent (ambiguous or malformed)
    /// fails closed to `.inner_root`, the conservative answer: it credits no
    /// enclosing iteration.
    ///
    /// Only called at inline depth 0, so `target` is an anchor-proto pc like
    /// `anchor.pc` (a `.continuation` anchor is a raw pc).
    /// Doc 87 Phase 5a: close a `.glue` recording at any traced loop header
    /// (`while`/`repeat` `.loop` marker or generic-`for` `tfor_loop`) in the
    /// caller (`inline_depth == 0`, `1R0C`) or a called helper (`inline_depth == 1`,
    /// `1R1C`). Returns true if the recording closed.
    fn tryGlueCloseAtLoop(self: *RecordingSession, proto: *const Proto, target: u32, entry_view: anytype) !bool {
        const root = self.linkableInnerRoot(entry_view) orelse return false;
        const gm = self.buildGlueMeta(proto) orelse return false;
        if (!try self.transferLinkContract(root.guards, entry_view)) {
            self.link_contract_refusals +|= 1;
            return false;
        }
        self.link_target = target;
        self.link_root = root.id;
        self.link_kind = if (gm.push_count > 0) .glue_call else .glue_pop;
        self.glue_meta = gm;
        self.pending_link_provenance = .{ .link_terminal = .{
            .path = pathFromFrames(&self.frames, self.inline_depth),
            .inline_depth = self.inline_depth,
            .source_proto_id = self.cur_proto_id,
            .source_pc = self.cur_pc -| 1,
        } };
        self.close_requested = true;
        return true;
    }

    fn linkKindAt(self: *const RecordingSession, proto: *const Proto, target: u32) trace_ir.LinkKind {
        std.debug.assert(self.inline_depth == 0);
        // Doc 89 §6.19 E1: a framed recording's place in this proto is where
        // its outermost call returns.
        const a = if (self.entry_frames.isEmpty()) trace_code.entryPc(self.anchor.pc) else self.entry_frames.rootPc();
        const ext = bytecode.loopExtentFor(proto, target) orelse return .inner_root;
        return if (ext.start <= a and a <= ext.end) .enclosing_iteration else .inner_root;
    }

    /// Doc 58 — nested `while`/`repeat` loop linking, at the loop's `loop`
    /// marker (LuaJIT `rec_loop_jit` on `JLOOP`, `rec_loop_interp` on `LOOP`).
    /// This is doc 38's `recWhileLink` re-keyed: the decision now happens where
    /// the inner loop is ENTERED — its marker, whose header is the body start —
    /// instead of at the backward `jmp` that closed it, which is no longer a
    /// back-edge and records nothing.
    ///
    /// When a continuation/side recording reaches an inner loop's marker and a
    /// `.loop` root trace exists at its header, the recording closes with a
    /// `.link` terminal to that root — the numeric-for pattern from
    /// `recForPrepLink`, but simpler: no pre-decrement arithmetic and no
    /// explicit bounds guard. The inner loop's condition has already been
    /// recorded as an ordinary guard before the marker is reached, so a
    /// zero-trip arrival never gets here at all (the guard's other direction
    /// leaves the loop, and the recording simply continues past it — LuaJIT's
    /// "a side trace continues across a loop that is left or not entered").
    ///
    /// Root recordings abort LINNER (matching `recForPrepLink` and LuaJIT's
    /// `rec_loop_jit` root gate): the inner loop must spawn its own root first.
    ///
    /// Our own anchor's marker, OOB markers, and markers at inline depth > 0
    /// are silently ignored (the marker stays a no-op).
    pub fn recLoopLink(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, pc: u32) !void {
        std.debug.assert(instr.op == .loop);
        // `pc` is the post-increment cursor — the instruction after the marker,
        // which IS the loop header (`bytecode.loopHeaderOf`).
        if (pc >= proto.code.len) return; // marker at end-of-code → no-op
        const target: u32 = pc;

        // Our own loop: reaching the marker again means the iteration closed,
        // which `maybeCloseAtAnchor` (called before the mirror) and `onBackEdge`
        // own — the same path `for_loop` takes.
        if (self.atAnchor(proto, target)) return;

        // Doc 87 Phase 5a: a Shape A `.glue` recording that has returned to
        // its caller can close directly into a traced `while`/`repeat` root
        // in either the caller (`inline_depth == 0`, `1R0C`) or a called
        // helper (`inline_depth == 1`, `1R1C`). If the target loop is not yet
        // rooted, remember it in `glue_untraced_for` so `glue_waiting` wakes
        // this glue anchor once the loop commits.
        if (self.kind == .glue) {
            if (self.glue_pops_used > 0 and !self.precise and self.inline_depth <= trace_code.MAX_GLUE_PUSHES) {
                if (try self.tryGlueCloseAtLoop(proto, target, regs)) return;
                if (!self.context.hasInnerRoot() and self.glue_untraced_for == null) {
                    self.glue_untraced_for = .{ .proto = proto, .pc = target, .proto_id = proto.id };
                }
            }
            return self.noteLoopIteration();
        }
        // Links at inline depth > 0 can't work: `driveChain` resolves
        // `link_target` in the anchor proto, not the callee's. Same constraint
        // as `recForPrepLink`. Going round the callee's loop unrolls it, so it
        // counts against `loopunroll` (G6-Q1(d)) for every kind.
        if (self.inline_depth > 0) return self.noteLoopIteration();

        // Root recordings abort LINNER — REGARDLESS of whether the inner while
        // has a root yet (LuaJIT `rec_loop_interp`: entering an inner loop in a
        // root aborts so the inner loop traces FIRST; making it conditional on
        // an existing inner root made the outcome a recording race). The
        // continuation machinery then owns the nest: doc 38's `while` leg of
        // `maybeArmContinuation` is GONE (doc 58 B2 — a `while`/`repeat`
        // condition is now an ordinary exit, and only `for_loop` arms a
        // continuation), so for those two shapes the nest re-forms through doc
        // 56's exit-side route at the post-loop pc, which records the outer body
        // and links back here. A numeric `for` still arms. Unrolling
        // instead would commit a trip-count-pinned trace that thrashes on trip
        // variance AND clogs the anchor's trace population.
        //
        // Escape hatch (LuaJIT `innerloopleft`): an inner anchor that
        // repeatedly failed to loop back (`loop_leave` aborts exhausting the
        // fast-retry budget — reason-specific, exactly like LuaJIT keys its
        // check on LLEAVE/LINNER penalties) has a low/zero remaining-trip
        // pattern; a root may then unroll it, which is strictly better than
        // both sides backing off forever. Deterministic — a pure abort count.
        if (self.kind == .root or self.kind == .head) {
            // innerloopleft: an inner that PROVED it cannot root (LLEAVE budget
            // exhausted) can only ever be unrolled — no evidence overrides this.
            // Precise roots likewise cannot link to inner roots (their traces
            // have `inline_effects`), so they unroll short inner while/repeat loops inline,
            // bounded by `loopunroll`.
            if (self.context.unroll_while or (self.precise and self.kind == .root and target > self.anchor.pc)) {
                if (self.context.unroll_while) self.unrolled_while = true;
                // LuaJIT bounds this unrolling too (`--J->loopunroll < 0` in
                // the root arm of `rec_loop_interp`). An abort here carries
                // `unrolled_while`, so it feeds the outer anchor's
                // `unroll_fail` evidence like any dying unrolled root.
                return self.noteLoopIteration();
            }
            return self.abort(.nyi_opcode); // LINNER → inner root + link
        }
        // Doc 44 D12b: a `.cont` recording never links and never unrolls a
        // while — any backward jmp aborts (straight-line-to-terminal v1).
        if (self.kind == .cont) return self.abort(.cont_backedge);


        // Side/continuation recordings: no inner root yet → unroll this
        // iteration (bounded by `loopunroll`, G6-Q1(d)). The inner while warms
        // up via `onBackEdge` and spawns its own root; a later continuation
        // then links here.
        if (!self.context.hasInnerRoot()) return self.noteLoopIteration();

        // Doc 45 D6 (P2): no `.link` close on a PRECISE candidate (see
        // `recForPrepLink` — same refusal, same rationale).
        if (self.precise) return self.abort(.nyi_opcode);
        // The root's entry contract, exactly as `recForLoop`'s link close
        // checks it (doc 58 B2 review should-fix 4): never into a PEELED root
        // (its entry guards are its run-once iteration's types, doc 56 review
        // finding 5), and only when the live registers already satisfy its
        // entry guards. A link the root's prologue would refuse is a hop that
        // fails before the body; the body-start link point makes that easy to
        // reach (a reset int arriving at a root specialised for a later float
        // trip). Otherwise keep recording into the loop, as with no root.
        // Any sibling root at the header that fits will do
        // (`linkableInnerRoot`).
        const root = self.linkableInnerRoot(regs) orelse return self.noteLoopIteration();
        if (!try self.transferLinkContract(root.guards, regs)) {
            self.link_contract_refusals +|= 1;
            return self.noteLoopIteration();
        }
        // Close with a `.link` terminal to the inner while root. The φ writeback
        // in `commit()` ensures all modified slots are flushed; unmodified slots
        // remain coherent in the physical register file.
        self.link_target = target;
        self.link_root = root.id;
        self.link_kind = self.linkKindAt(proto, target);
        self.pending_link_provenance = .{ .link_terminal = .{
            .path = pathFromFrames(&self.frames, self.inline_depth),
            .inline_depth = self.inline_depth,
            .source_proto_id = self.cur_proto_id,
            .source_pc = self.cur_pc -| 1,
        } };
        self.close_requested = true;
    }

    /// Cross-frame tracing — inline a Lua callee's body straight into the trace
    /// (LuaJIT's `lj_record_call`). The dispatch loop keeps driving the recorder
    /// through the callee's bytecode after tier-0 pushes the frame, so all this
    /// does is: (1) emit a `guard_func` pinning the runtime callee to the recorded
    /// `Proto.id` (fails closed → deopt to tier-0, which really calls it); (2)
    /// **S1**-seed every callee slot `.def` so no callee index is ever read
    /// `.undef` (which would emit an OOB `slot_load`); (3) push a recorder frame and
    /// shift `base_off` into the callee window. The call's frame-push / param-copy /
    /// pop never executes on the trace — callee slots are pure internal SSA
    /// temporaries on the single anchor `RegWindow` (see the safety rails, doc 10).
    ///
    /// Aborts cleanly (tier-0 owns the loop) on every shape we don't inline:
    /// a host (`native`) callee is a trace barrier; a non-callable value (a
    /// table goes to `recCallMeta`, doc 77 §6.7), a vararg callee, and exceeding `MAX_INLINE_DEPTH` or the
    /// `reg_map` reservation all abort. Dynamic multret windows (doc 27) no
    /// longer abort per se: an `all_results` ARGUMENT window resolves its fixed
    /// count against the recorder's multret shadow (`multret`, set by the
    /// immediately-preceding recorded producer — fails closed on `null`), and an
    /// `all_results` RESULT window stores the sentinel in `ret_count` verbatim,
    /// resolved by `recReturn` once the callee's `ret` fixes `produced`.
    pub fn recCall(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, multret: ?u32) !void {
        // Doc 47 increment A: a pending link peel forbids inlined calls (v1
        // conservative — sparse's inner body has no calls; a future version
        // may allow balanced loop-free inlined calls).
        if (self.pending_link_close != null) return self.abort(.nyi_opcode);
        const callee = regs.get(instr.a);
        if (!callee.isHeap()) return self.abort(.cross_frame);
        switch (callee.heapType()) {
            // A host call crosses the embedding boundary — heap effects we can't
            // model on the trace — UNLESS the native carries a `RecordedBuiltin`
            // tag, i.e. the recorder knows how to record its calls (doc 23:
            // fold-to-konst, reuse of the index shapes, or a leaf op/callout).
            // Anything untagged stays the host barrier.
            .native => {
                const nat = function.Native.fromHeader(callee.asHeap());
                if (nat.recorded) |rb| return self.recBuiltin(rb, instr, regs, proto, multret);
                // Doc 63: a host call in a precise loop root is recorded, not a
                // barrier; every shape it declines falls through to stitching.
                if (try self.recHostCall(nat, instr, regs, multret)) return;
                // Doc 44 D4 follow-up: a one-shot (head/cont) recording at
                // depth 0 ends HERE instead of aborting — everything before
                // the call stays native, tier-0 performs the call. Without
                // this a recursion's base case (`return abs(x)`) never gets
                // a sibling, so the ancestors' returns can't unwind natively.
                // Only for a natively RECURSING anchor: the sibling's value
                // is its place in the frame-link chains; for any other
                // proto it is a prefix-only trace whose episode entry costs
                // more per call than the few instructions it covers.
                // Trace stitching (LuaJIT's `LJ_TRLINK_STITCH`, adapted): a
                // numeric-`for` ROOT, or a stitched continuation, ends here
                // too; the continuation armed after the call carries the
                // iteration on and links back into the root. Deeper
                // (inlined) calls keep the barrier.
                if (self.mayEndAtHostCall() and (self.kind == .head or self.instrs.items.len >= self.options.minstitch)) {
                    if (instr.b == bytecode.all_results)
                        return self.closeDynamicTerminal(.call_interp, @as(u32, instr.a) + 1, multret);
                    return self.closeHeadTerminal(.call_interp, 0);
                }
                return self.abort(.host_barrier);
            },
            .function => {},
            // Doc 77 §6.7: a table called through its `__call`.
            .table => return self.recCallMeta(instr, regs, proto, multret),
            // Anything else callable only via a metamethod (userdata) is not
            // a plain Lua-closure call. Not inlined.
            else => return self.abort(.cross_frame),
        }
        const nargs = callArgCount(instr, multret) orelse return self.abort(.cross_frame);

        const cl = function.Closure.fromHeader(callee.asHeap());
        const cp = cl.proto;
        // Loaded (`load`/`require`) callees inline like static ones (doc 19): their
        // proto constants are rooted VM-lifetime via `loaded_chunks` in both root
        // walks, so a trace konst over them is always redundant — the H-2
        // sole-root hazard that used to force an abort here is unreachable.
        // Doc 44 P0: a depth-0 DIRECT self-call in a `.head` recording closes
        // the trace — the staged up-recursion analogue. Closed BEFORE any
        // guard is emitted: on the terminal exit tier-0 re-executes the call
        // generically, so no callee pin is needed (a different callee at this
        // pc at run time simply gets called normally — correct either way).
        // A dynamic argument window is resolved from the multret shadow and
        // carried on the terminal (`closeDynamicTerminal`): the re-executed
        // call reads `reg_top`, which the terminal consumers publish.
        // (Doc 44 D12b: `.cont` inherits the same close — a depth-0 direct
        // call of the anchor proto, i.e. the caller recursing, terminates
        // the continuation one-shot exactly like the head's.)
        if (isOneShotKind(self.kind) and self.inline_depth == 0 and cp == self.anchor.proto) {
            if (instr.b == bytecode.all_results)
                return self.closeDynamicTerminal(.self_call_interp, @as(u32, instr.a) + 1, multret);
            return self.closeHeadTerminal(.self_call_interp, 0);
        }
        // Doc 45 D1/D3: precise mode records NO inlined frames — snapshots
        // describe the anchor activation only, and no call may be inlined once
        // precision is required (a checked admission boundary, not a fallback).
        // The depth-zero terminal self-call above is real frame motion, not an
        // inline, and stays supported.
        if (self.precise) return self.abort(.nyi_opcode);
        // A vararg callee's extra-args frame cursor isn't modelled on the trace.
        if (cp.is_vararg) return self.abort(.cross_frame);
        if (self.inline_depth >= MAX_INLINE_DEPTH) return self.abort(.too_deep);

        // Callee window starts `caller_proto.num_registers` above the current
        // frame's base — exactly tier-0's `callee_base = base + caller.num_registers`,
        // in the recorder's anchor-relative `base_off` space. `proto` here is the
        // *caller* proto (the frame the `.call` executes in).
        const callee_base_off: u32 = self.base_off + proto.num_registers;
        if (@as(usize, callee_base_off) + cp.num_registers > self.reg_map.len)
            return self.abort(.frame_bounds);
        // Doc 61 P1: a dynamic argument span past the caller window makes
        // tier-0 lay the callee above the span instead, and the native inline
        // push hard-codes `base + nreg`. Leave that rare shape to tier-0.
        if (@as(u32, instr.a) + 1 + nargs > proto.num_registers)
            return self.abort(.frame_bounds);

        // (1) guard_func: pin the runtime callee to this proto's stable id. `aux`
        // carries `Proto.id` (a `u32`, NOT a pointer — pointers change across a
        // keyframe restore and would break replay). Fails closed in the executor.
        const callee_ref = try self.refOf(instr.a);
        self.stampProv(try self.emit(.{ .op = .guard_func, .a = callee_ref, .aux = @bitCast(cp.id) }), .callee_identity, .a, .neutral);

        // (2) S1: seed every callee slot `.def`. Param slots (`i < num_params` and
        // an arg was actually passed) take the caller arg's SSA ref; everything else
        // is `nil`, matching tier-0's nil-fill of an unset register. After this no
        // callee slot is `.undef`, so `refOf` never emits a `slot_load` on a callee
        // index (which would be an out-of-window trace input). `nargs` was resolved
        // above (fixed, or doc 27's shadow resolution of `all_results`).
        var i: u16 = 0;
        while (i < cp.num_registers) : (i += 1) {
            const seed: Ref = if (i < cp.num_params and i < nargs)
                try self.refOf(@intCast(@as(usize, instr.a) + 1 + i))
            else
                try self.konst(Value.nil());
            // Whole-RegSlot write → `defineSlotAbs` (doc 39: preserves
            // `entry_kind`; a callee index is >= anchor_num_registers so the
            // peel-rebound branch never fires here, but the funnel keeps every
            // define on one audited path).
            self.defineSlotAbs(callee_base_off + i, seed);
        }

        // (3) push the recorder frame and descend into the callee window. Record the
        // inline call edge (A-i.2): `proto` is the caller here, and `cur_pc` is the
        // `.call`'s post-increment PC, so the source `.call` opcode is at `cur_pc − 1`.
        try self.emitRoomGuard(callee_base_off, cp.num_registers);
        self.pushInlineFrame(.{ .call = .{ .a = instr.a, .c = instr.c } }, cp, callee_ref, callee_base_off);
    }

    /// Doc 27 D3: the argument count of `call a, b, c`. A dynamic argument
    /// window resolves against the multret shadow — `top - (a + 1)`, the
    /// same arithmetic tier-0 runs against `reg_top` (`interp.zig` `.call`),
    /// in recorder frame-space (producer and consumer always share a frame,
    /// so `base` never enters). All arithmetic in u32 and fail-closed below
    /// the `all_results` sentinel (§3a): null, and the caller aborts
    /// `.cross_frame`. A dynamic RESULT window needs nothing here:
    /// `ret_count = instr.c` stores the sentinel verbatim and `recReturn`
    /// resolves it (D4).
    fn callArgCount(instr: Instr, multret: ?u32) ?u32 {
        if (instr.b != bytecode.all_results) return instr.b;
        const top = multret orelse return null;
        const first_arg = @as(u32, instr.a) + 1;
        if (top < first_arg) return null;
        const n = top - first_arg;
        if (n >= bytecode.all_results) return null;
        return n;
    }

    /// Doc 77 §6.7: `call a, b, c` on a table, which tier 0 calls through
    /// its `__call` (`callTail`): a Lua handler is entered as an ordinary
    /// frame after the span `[obj, args...]` moves up one slot and the
    /// handler takes `R[a]`, so it runs as `h(obj, args...)` and its results
    /// land in the call's own window. The recording makes the same move in
    /// the caller's registers and inlines the handler through `recMetaCall`
    /// (loaded from the metatable, pinned by `guard_func`). Stays with tier
    /// 0: no `__call` (tier 0 raises, `bad_type`), a native or table
    /// handler (`has_metatable`), and a dynamic argument span past the
    /// caller's window, which `recCall` refuses too. A fixed span ends at
    /// the window's end or below it, so the move takes at most one slot
    /// past it; tier 0 then puts the handler's window above the span
    /// (`enterCallee`, doc 61 P1), and so does the recording. That slot is
    /// no register of the caller, and the handler's window does not
    /// overlap it.
    fn recCallMeta(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, multret: ?u32) !void {
        const nargs = callArgCount(instr, multret) orelse return self.abort(.cross_frame);
        const a: u32 = instr.a;
        if (a + 1 + nargs > proto.num_registers) return self.abort(.frame_bounds);
        const span_end = a + 2 + nargs;
        const obj = try self.refOf(instr.a);
        const mt = (try self.metaReceiver(obj, regs.get(instr.a), "__call", .a, instr.a)) orelse return self.abort(.bad_type);
        const args = try self.gpa.alloc(Ref, nargs + 1);
        defer self.gpa.free(args);
        args[0] = obj;
        var k: u32 = 0;
        while (k < nargs) : (k += 1) args[1 + k] = try self.refOf(@intCast(a + 1 + k));
        // Tier 0's move: `[obj, args...]` one slot up, the caller's
        // registers only (the slot past the window is the span's, which the
        // handler's frame reads as its arguments).
        k = 0;
        while (k <= nargs and a + 1 + k < proto.num_registers) : (k += 1) self.setReg(@intCast(a + 1 + k), args[k]);
        const depth = self.inline_depth;
        // Tier 0 enters the handler as an ordinary call of `a` with `c`
        // (`enterCallee`, shift 0), not as a `.finish_op` frame.
        try self.recMetaCallAt(@max(proto.num_registers, span_end), .{ .call = .{ .a = instr.a, .c = instr.c } }, proto, obj, mt, "__call", args, .a);
        if (self.inline_depth == depth) return;
        // And the handler in `R[a]`, which its results overwrite.
        const fr = self.frames[depth];
        self.defineSlotAbs(fr.base_off + a, fr.callee.?);
        // Doc 89 §6.18 D2: the span's last value, shifted to the window end,
        // is tier 0's value in that slot. It is no caller register and lies
        // below the handler's window, so define it here or an exit record
        // could not hold it. `recMetaCallAt` bounded the handler's window
        // above it inside `reg_map`, so the slot is in the map too.
        if (callMetaGapSlot(a, nargs, proto.num_registers)) |gap| {
            std.debug.assert(fr.base_off + gap < self.frame_images[depth].base_off);
            self.defineSlotAbs(@as(usize, fr.base_off) + gap, args[nargs]);
        }
    }

    /// Doc 66 P1: `itern a, c`, the generic-`for` step. With the `next`
    /// builtin tier-0 steps inline, which aborts `.itern_next`. Anything else
    /// is tier-0's fallback, `move a+3,a; move a+4,a+1; move a+5,a+2` then
    /// `call a+3, 2, c`, recorded exactly as that sequence was. The recorder
    /// observes an instruction before tier-0 runs it, so `recCall` reads the
    /// window as the moves leave it: a scratch copy of the frame's registers
    /// with R[a+3..a+5] = R[a..a+2]. Recording-time only, one frame's worth.
    fn recItern(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, multret: ?u32) !void {
        const a = instr.a;
        const f = regs.get(a);
        if (f.isHeap() and f.heapType() == .native and stdbase.isNext(function.Native.fromHeader(f.asHeap()))) {
            return self.recNextStep(a, a + 1, a + 2, a + 3, instr.c, regs);
        }
        try self.pinIterCtrl(a, regs);
        var k: u16 = 0;
        while (k < 3) : (k += 1) self.setReg(a + 3 + k, try self.refOf(a + k));
        const tags = try self.gpa.alloc(u8, regs.n);
        defer self.gpa.free(tags);
        const payloads = try self.gpa.alloc(u64, regs.n);
        defer self.gpa.free(payloads);
        @memcpy(tags, regs.tags[0..regs.n]);
        @memcpy(payloads, regs.payloads[0..regs.n]);
        const moved = RegWindow.of(tags, payloads);
        k = 0;
        while (k < 3) : (k += 1) moved.set(a + 3 + k, regs.get(a + k));
        const call = bytecode.callOperandsOf(instr).?;
        try self.recCall(Instr.opABC(.call, call.a, call.b, call.c), moved, proto, multret);
    }

    /// Dispatch a `.call` whose callee is a `RecordedBuiltin`-tagged native to
    /// its per-builtin recorder arm (doc 23 D1 — mahina's `recff_idmap`). The
    /// common preamble here rejects dynamic windows once; each arm owns its own
    /// arity (`instr.b`), result-count (`instr.c`), and observed-shape abort
    /// matrix. Arms whose recorder has not landed yet abort `.host_barrier`,
    /// byte-identical to the untagged path — a registry row only gains its
    /// `.recorded` tag together with its arm, so those prongs are unreachable
    /// until then and exist to keep the switch exhaustive as the enum grows.
    /// Doc 63 §5.1/§5.3: record a host call as `guard_native`, `call_host` and
    /// `guard_host_epoch`; its `host_result`s follow at the next instruction
    /// (`recHostResults`), once tier-0 has written the results to type. True
    /// when the call is handled (recorded, or the recording was aborted or
    /// cancelled for it); false to fall through to the existing paths.
    ///
    /// Recorded only where v1 can run it (§5.3): a loop-anchored root, no
    /// multret operand or result, a native not yet disturbing. A non-precise
    /// recording cancels with `.needs_precise` and is re-recorded precisely.
    fn recHostCall(self: *RecordingSession, nat: *function.Native, instr: Instr, regs: RegWindow, multret: ?u32) !bool {
        if (!self.options.host_calls or nat.host == null) return false;
        if (self.kind != .root or self.inline_depth != 0 or self.pending_link_close != null) return false;
        if (trace_code.anchorKind(self.anchor.pc) != .loop) return false;
        if (instr.b == bytecode.all_results or instr.c == bytecode.all_results or multret != null) return false;
        const probe = self.host_epoch_probe orelse return false;
        // A native that has disturbed (§5.9) is declined like any other
        // shape, so it falls back to whatever the recorder does without
        // doc 63: stitching, or the host barrier.
        if (nat.disturbs >= function.disturb_threshold) return false;
        if (!self.precise) {
            self.abort(.needs_precise);
            return true;
        }
        const callee_ref = try self.refOf(instr.a);
        // The native joins the constant pool without a `konst` op: only the
        // guard names it, and finalize indexes it into the weak pool (§5.10).
        const callee = regs.get(instr.a);
        var k: ?usize = null;
        for (self.consts.items, 0..) |c, i| {
            if (c.isHeap() and c.asHeap() == callee.asHeap()) k = i;
        }
        const const_ix = k orelse blk: {
            try self.consts.append(self.gpa, callee);
            break :blk self.consts.items.len - 1;
        };
        const b_pc = self.cur_pc - 1;
        const n: u16 = @intCast(self.anchor_num_registers);
        const site: u32 = @intCast(self.host_sites.items.len);
        try self.host_sites.append(self.gpa, .{ .a = instr.a, .nargs = instr.b, .nwanted = instr.c, .b_pc = b_pc });
        // Doc 89 §6.17 P3: the call can allocate or collect, so the body's
        // `guard_gc` precedes it when nothing allocated before (it then
        // resumes at S_B like `guard_native`, and the next instruction
        // stays the `call_host` placement wants).
        try self.ensureAllocGuard();
        // `guard_native` commits and names the bytecode's boundary record
        // S_B, like any exit site; it is also the record the preflush
        // applies on a pass (§5.5).
        _ = try self.emit(.{ .op = .guard_native, .a = callee_ref, .aux = @intCast(const_ix) });
        // The call and its epoch guard exit through the coherent records,
        // added after S_B so the boundary record keeps its place in the
        // store. C_B+1 resumes past the call: `post`.
        const c_b = self.snap_builder.addCoherent(b_pc, n, false) catch |e| switch (e) {
            error.SnapshotLimit => {
                self.abort(.snapshot_limit);
                return true;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        const c_b1 = self.snap_builder.addCoherent(b_pc + 1, n, true) catch |e| switch (e) {
            error.SnapshotLimit => {
                self.abort(.snapshot_limit);
                return true;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.host_snap = c_b;
        defer self.host_snap = 0;
        _ = try self.emit(.{ .op = .call_host, .a = @intCast(site) });
        self.host_snap = c_b1;
        // `aux` holds the allocation count so far; finalize turns it into the
        // allocations remaining after the site (`A_rem`).
        _ = try self.emit(.{ .op = .guard_host_epoch, .a = @intCast(site), .aux = @intCast(self.alloc_count) });
        self.pending_host = .{ .site = site, .a = instr.a, .nwanted = instr.c, .epoch = probe.*, .c_b1 = c_b1 };
        return true;
    }

    /// Doc 63 §5.3: type the results of the host call recorded by the previous
    /// instruction from the registers tier-0 wrote, and bind them to their
    /// window slots. An epoch that moved across the call means the recording
    /// no longer describes the VM.
    fn recHostResults(self: *RecordingSession, ph: PendingHost, regs: RegWindow) error{ OutOfMemory, SnapshotLimit, EpochMoved }!void {
        const probe = self.host_epoch_probe orelse return error.EpochMoved;
        if (probe.* != ph.epoch) return error.EpochMoved;
        self.host_snap = ph.c_b1;
        defer self.host_snap = 0;
        var k: u16 = 0;
        while (k < ph.nwanted) : (k += 1) {
            const v = regs.get(ph.a + k);
            const ty = obsTypeOf(v);
            const ref = try self.emit(.{ .op = .host_result, .a = @intCast(ph.site), .aux = k, .ty = ty });
            self.setReg(ph.a + k, ref);
        }
    }

    pub fn recBuiltin(self: *RecordingSession, rb: function.RecordedBuiltin, instr: Instr, regs: RegWindow, proto: *const Proto, multret: ?u32) !void {
        // Doc 27: dynamic multret windows resolve here instead of aborting.
        //
        // Consumer half (D2, `b == all_results`): the actual argument count is
        // `top - (a + 1)` against the multret shadow — the identical arithmetic
        // tier-0 runs against `reg_top`, in recorder frame-space. Fails closed on
        // a `null` shadow (vararg spreads, recordings starting at a consumer) and
        // on any count not representable below the sentinel (§3a, u32 math).
        //
        // Producer half (D1, `c == all_results`): only structurally single-result
        // builtins qualify — tier-0's `all` path calls `nat.func` and
        // `stampSingleResult` (exactly one value) for every recorded builtin
        // WITHOUT a `.multi` projection. `codepoint`/`select` have one (can
        // produce ≠1 values) and stay barriers. The arm itself records under an
        // effective `c = 1` (the exact mirror of `stampSingleResult`'s one-value
        // write); the shadow publishes after the arm succeeds.
        //
        // Both flags are captured BEFORE the effective-instr rewrite (§3b): the
        // middle call of `f(g(h()))` is consumer AND producer at once, and the
        // rewrite destroys both sentinels.
        const was_dynamic_c = instr.c == bytecode.all_results;
        var eff = instr;
        if (instr.b == bytecode.all_results) {
            const top = multret orelse return self.abort(.cross_frame);
            const first_arg = @as(u32, instr.a) + 1;
            if (top < first_arg) return self.abort(.cross_frame);
            const nargs = top - first_arg;
            if (nargs >= bytecode.all_results) return self.abort(.cross_frame);
            eff.b = @intCast(nargs);
        }
        const inline_dynamic_c = (rb == .pcall or rb == .xpcall);
        if (was_dynamic_c and !inline_dynamic_c) {
            switch (rb) {
                // Doc 30 §5: find/match/gmatch_iter join the D1 EXCLUDED list
                // in v1 — the producer shadow would need the census count.
                // Doc 43 P4: assert returns ALL its arguments (variable-result
                // like select), so a dynamic result window is excluded too.
                .codepoint, .select, .find, .match, .gmatch_iter, .assert, .ipairs, .ipairs_iter, .pairs, .next, .modf, .table_unpack, .codes_iter, .gsub, .table_insert, .table_sort, .codes, .gmatch => return self.abort(.cross_frame),
                else => {},
            }
            eff.c = 1;
        }
        switch (rb) {
            .sqrt => try self.recPureSqrt(eff, regs),
            .type => try self.recBType(eff, regs),
            .tostring => try self.recBTostring(eff, regs, was_dynamic_c),
            .tonumber => try self.recBTonumber(eff, regs),
            .select => try self.recBSelect(eff),
            .rawequal => try self.recBRawequal(eff, regs),
            .rawlen => try self.recBRawlen(eff, regs),
            .rawget => try self.recBRawget(eff, regs),
            .rawset => try self.recBRawset(eff, regs),
            .sin => try self.recFloatUnary(eff, regs, .sin, .fsin),
            .cos => try self.recFloatUnary(eff, regs, .cos, .fcos),
            .mtype => try self.recBMType(eff, regs),
            .len => try self.recBSLen(eff, regs),
            .sub => try self.recBSSub(eff, regs),
            .reverse => try self.recBSRev(eff, regs),
            .char => try self.recBSChar1(eff, regs),
            .rep => try self.recBSRep2(eff, regs),
            .upper => try self.recBSCase(eff, regs, .upper, .supper),
            .lower => try self.recBSCase(eff, regs, .lower, .slower),
            .codepoint => try self.recBSCodepoint(eff, regs),
            .find => try self.recBSFind(eff, regs),
            .match => try self.recBSMatch(eff, regs),
            .gmatch_iter => try self.recBSGmatchIter(eff, regs),
            .floor => try self.recFloorCeil(eff, regs, .floor, .ffloor),
            .ceil => try self.recFloorCeil(eff, regs, .ceil, .fceil),
            .assert => try self.recBAssert(eff, regs),
            .abs => try self.recMathAbs(eff, regs),
            .min => try self.recMathMinMax(eff, regs, .min, false),
            .max => try self.recMathMinMax(eff, regs, .max, true),
            .ipairs => try self.recBIpairs(eff, regs),
            .ipairs_iter => try self.recBIpairsIter(eff, regs),
            .getmetatable => try self.recBGetMetatable(eff, regs),
            .deg => try self.recMathScale(eff, regs, .deg, 180.0 / std.math.pi),
            .rad => try self.recMathScale(eff, regs, .rad, std.math.pi / 180.0),
            .tointeger => try self.recMathToInteger(eff, regs),
            .difftime => try self.recOsDifftime(eff, regs),
            .exp => try self.recFloatUnary(eff, regs, .exp, .fexp),
            .log => try self.recMathLog(eff, regs),
            .tan => try self.recFloatUnary(eff, regs, .tan, .ftan),
            .asin => try self.recFloatUnary(eff, regs, .asin, .fasin),
            .acos => try self.recFloatUnary(eff, regs, .acos, .facos),
            .atan => try self.recMathAtan(eff, regs),
            .fmod => try self.recMathFmod(eff, regs),
            .ult => try self.recMathUlt(eff, regs),
            .modf => try self.recMathModf(eff, regs),
            .table_isfrozen => try self.recTableIsFrozen(eff, regs),
            .table_unpack => try self.recTableUnpack(eff, regs),
            .codes_iter => try self.recBCodesIter(eff, regs),
            .table_concat => try self.recTableConcat(eff, regs),
            .gsub => try self.recBSGsub(eff, regs),
            .format => try self.recBSFormat(eff, regs),
            .pairs => try self.recBPairs(eff, regs),
            .next => try self.recBNext(eff, regs),
            .table_pack => try self.recTablePack(eff, regs),
            .table_clone => try self.recTableClone(eff, regs),
            .table_freeze => try self.recTableFreeze(eff, regs),
            .table_insert => try self.recTableInsert(eff, regs),
            .table_remove => try self.recTableRemove(eff, regs),
            .table_move => try self.recTableMove(eff, regs),
            .table_sort => try self.recTableSort(eff, regs),
            .setmetatable => try self.recBSetMetatable(eff, regs),
            .codes => try self.recBSCodes(eff, regs),
            .gmatch => try self.recBSGmatch(eff, regs),
            .encode => try self.recBSEncode(eff, regs),
            .decode => try self.recBSDecode(eff, regs),
            .pcall => try self.recBProtectedCall(eff, regs, proto, false),
            .xpcall => try self.recBProtectedCall(eff, regs, proto, true),
        }
        // Doc 45 D2: inline-effects traces still exclude dynamic multret.
        if (was_dynamic_c and !inline_dynamic_c and self.active and self.precise)
            return self.abort(.nyi_opcode);
        // D1 publish — only a LIVE recording may leave a shadow (an aborting arm
        // set `rec.active = false`; §3a truthfulness: set only by a successfully
        // recorded producer).
        if (was_dynamic_c and !inline_dynamic_c and self.active)
            self.multret_top = @as(u32, eff.a) + 1;
    }

    /// `math.type(v)` — konst fold under the same pins as `type()` (doc 24
    /// ride-along): a numeric argument's `guardNum` pin decides
    /// "integer"/"float" (the pin is exactly the query!), a pinned
    /// table/native/closure folds `nil` (Value.nil needs no interning), and
    /// a string pins with `guard_string` and folds `nil`, and a nil/bool input
    /// is value-specialized (doc 57) and folds `nil` too.
    /// Never allocates: string results via `foldInternedStr`.
    pub fn recBMType(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 1) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .mtype);
        const arg_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const argv = regs.get(arg_slot);
        const arg_ref = try self.refOf(arg_slot);
        if (self.konstValueOf(arg_ref) == null) {
            if (argv.isNumber()) {
                try self.guardNum(arg_ref, argv, .operand_type, .a1);
            } else if ((try self.pinPrim(arg_ref, argv, .a1)) != null or self.boolTyped(arg_ref)) {
                // Doc 57: a nil/bool input is value-specialized, and a typed
                // bool producer is always a bool — either way the result is
                // fixed.
            } else if (argv.isHeap()) {
                try self.pinHeapTypeOf(arg_slot, arg_ref, argv);
            } else return self.abort(.bad_type);
        }
        if (!self.active) return;
        if (argv.isInt()) {
            const r = (try self.foldInternedStr("integer")) orelse return self.abort(.bad_type);
            self.setReg(instr.a, r);
        } else if (argv.isFloat()) {
            const r = (try self.foldInternedStr("float")) orelse return self.abort(.bad_type);
            self.setReg(instr.a, r);
        } else {
            self.setReg(instr.a, try self.konst(Value.nil()));
        }
    }

    // --- doc 23 D2: fold-to-konst builtin arms -----------------------------
    //
    // Shared discipline: the recorder runs BEFORE tier-0 executes the call, so a
    // fold may never allocate a guest heap object — interned-string results go
    // through `foldInternedStr` (read-only lookup, abort on miss; in steady state
    // the hot-count threshold guarantees prior tier-0 iterations interned them).
    // Guards follow the house rules: numeric pins via the *registered* `guardNum`
    // (`guarded_refs` holds only numeric guards), heap-shape pins (`guard_table`,
    // `guard_func`) emitted raw and deduped by CSE, builtin identity via
    // `guardBuiltinCallee` (disjoint use of the registered set — a native-valued
    // ref never carries a numeric guard).

    /// The `Value` behind `ref` iff `ref` is a trace konst (else null). The
    /// fold arms use this to recognize compile-time-constant arguments, whose
    /// identity needs no runtime guard (konst refs are literals by construction).
    pub fn konstValueOf(self: *const RecordingSession, ref: Ref) ?Value {
        const ins = self.instrs.items[@intCast(ref)];
        if (ins.op != .konst) return null;
        return self.consts.items[@intCast(ins.aux)];
    }

    /// Fold an interned-string result: konst ref for `bytes`'s already-interned
    /// string, or null when it is not interned yet or no heap channel exists
    /// (bare test harness) — callers abort `.bad_type` and recording retries
    /// later, by which time tier-0 has interned the value. NEVER interns.
    pub fn foldInternedStr(self: *RecordingSession, bytes: []const u8) !?Ref {
        const heap = self.context.heap orelse return null;
        const s = heap.internedLookup(bytes) orelse return null;
        return try self.konst(Value.heap(&s.header));
    }

    /// `type(v)` — the result is a constant type-name string once the argument's
    /// runtime type is pinned (doc 23 D2 table). Number/table/string/bytes/recorded-
    /// native/closure observations pin with existing guards (`pinHeapTypeOf`
    /// for the heap kinds); a nil/bool is value-specialized (doc 57). The
    /// number, table and closure pins are deliberately *stronger* than `type()` needs
    /// (`guardNum` pins int-vs-float; `guard_table` also demands no metatable;
    /// `guard_func` pins the exact proto) — a drifting argument deopts and
    /// re-records, which is conservative, never wrong.
    pub fn recBType(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 1) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .type);
        const arg_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const argv = regs.get(arg_slot);
        const arg_ref = try self.refOf(arg_slot);
        if (self.konstValueOf(arg_ref) == null) {
            if (argv.isNumber()) {
                try self.guardNum(arg_ref, argv, .operand_type, .a1);
            } else if ((try self.pinPrim(arg_ref, argv, .a1)) != null or self.boolTyped(arg_ref)) {
                // Doc 57: a nil/bool input is value-specialized, and a typed
                // bool producer is always a bool — either way the result is
                // fixed.
            } else if (argv.isHeap()) {
                try self.pinHeapTypeOf(arg_slot, arg_ref, argv);
            } else return self.abort(.bad_type);
        }
        if (!self.active) return;
        const kref = (try self.foldInternedStr(argv.typeName())) orelse return self.abort(.bad_type);
        self.setReg(instr.a, kref);
    }

    /// Pin the heap type of a `type()`/`math.type()` argument, so the answer
    /// is a trace constant. The answer never consults a metatable (doc 77
    /// §5.4); the table, native and closure pins are the existing guards and
    /// stronger than the query needs (see `recBType`). An unrecorded native
    /// and the remaining heap kinds abort — check `active` after the call.
    fn pinHeapTypeOf(self: *RecordingSession, arg_slot: u16, arg_ref: Ref, argv: Value) !void {
        switch (argv.heapType()) {
            .bytes => try self.guardBytes(arg_ref, .a1),
            .table => self.stampProv(try self.emit(.{ .op = .guard_table, .a = arg_ref, .aux = metaAux(table_mod.Table.fromHeader(argv.asHeap())) | GUARD_TABLE_ALLOW_GRID }), .operand_type, .a1, .neutral),
            // A proven producer needs no pin, and tropt's GuardKey dedup
            // drops the duplicate behind a string load's own pin.
            .string => if (!self.isProvenStringRef(arg_ref)) {
                self.stampProv(try self.emit(.{ .op = .guard_string, .a = arg_ref }), .operand_type, .a1, .neutral);
            },
            .native => {
                const nat = function.Native.fromHeader(argv.asHeap());
                const tag = nat.recorded orelse return self.abort(.bad_type);
                try self.guardBuiltinCallee(arg_slot, tag);
            },
            .function => {
                const cl = function.Closure.fromHeader(argv.asHeap());
                if (!self.guarded_refs.contains(arg_ref)) {
                    const gref = try self.emit(.{ .op = .guard_func, .a = arg_ref, .aux = @bitCast(cl.proto.id) });
                    try self.guarded_refs.put(self.gpa, arg_ref, @intCast(gref));
                    self.stampProv(gref, .callee_identity, .a1, .neutral);
                }
            },
            else => return self.abort(.bad_type),
        }
    }

    /// `tostring(v)` — two recorded shapes:
    ///
    /// **Konst fold (arc A / doc 23).** Only non-heap konsts fold:
    /// numbers/bools/nil can never carry a metatable (`Vm.metatableOf` returns
    /// null for every non-heap value), so the `__tostring` metacall tier-0's
    /// `bToString` probes first is statically impossible and the scalar
    /// rendering is the whole story. A konst *string* does NOT fold: strings
    /// share the mutable built-in string metatable, so a runtime `__tostring`
    /// could appear with no guard to catch it. The rendering goes through
    /// `io.writeValue` — the exact renderer `bToString` uses — into a bounded
    /// stack buffer, then a read-only lookup.
    ///
    /// **Allocating producer (arc B / doc 24).** A non-konst observed
    /// int/float pins with `guardNum` (int-vs-float — the pin selects the op)
    /// and records `tostr_int`/`tostr_num` through `emitAlloc` (which arms the
    /// body's `guard_gc` budget guard). The `__tostring` impossibility argument
    /// is the same (the guard proves non-heap). Everything else (observed
    /// strings/bools/nil/heap) stays a tier-0 barrier.
    pub fn recBTostring(self: *RecordingSession, instr: Instr, regs: RegWindow, was_dynamic_c: bool) !void {
        if (instr.b != 1) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        const arg_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const argv = regs.get(arg_slot);
        // Doc 57: a nil/bool input is value-specialized, so it takes the konst
        // fold below ("true"/"false"/"nil").
        const arg_raw = try self.refOf(arg_slot);
        const arg_ref = (try self.pinPrim(arg_raw, argv, .a1)) orelse arg_raw;
        if (self.konstValueOf(arg_ref)) |kv| {
            if (!kv.isHeap() and !kv.isRowView()) {
                try self.guardBuiltinCallee(instr.a, .tostring);
                var buf: [128]u8 = undefined;
                var w = io.Writer.fixed(&buf);
                io.writeValue(&w, kv) catch unreachable; // scalars render in <32 bytes
                const kref = (try self.foldInternedStr(w.buffered())) orelse return self.abort(.bad_type);
                self.setReg(instr.a, kref);
                return;
            }
        }
        if (argv.isNumber()) {
            try self.guardBuiltinCallee(instr.a, .tostring);
            try self.guardNum(arg_ref, argv, .operand_type, .a1);
            const op: IrOp = if (argv.isInt()) .tostr_int else .tostr_num;
            const r = try self.emitAlloc(.{ .op = op, .a = arg_ref, .ty = .heap });
            self.setReg(instr.a, r);
            return;
        }
        if (isStringValue(argv)) {
            const heap = self.context.heap orelse return self.abort(.bad_type);
            const smt_hdr = heap.string_metatable orelse return self.abort(.bad_type);
            const smt = table_mod.Table.fromHeader(smt_hdr);
            const key_ref = (try self.foldInternedStr("__tostring")) orelse return self.abort(.has_metatable);
            if (!smt.get(self.konstValueOf(key_ref).?).isNil()) return self.abort(.has_metatable);
            try self.guardBuiltinCallee(instr.a, .tostring);
            try self.pinString(arg_ref, .a1);
            const rsmt = (try self.stringMetatableRef()) orelse return;
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rsmt, .aux = metaAux(smt) | GUARD_TABLE_ALLOW_GRID }), .metamethod, .a1, .neutral);
            if (try self.forwardPendingHashLoad(instr.a, rsmt, key_ref, smt_hdr)) return;
            self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rsmt, .b = key_ref }), .metamethod, .a1, .neutral);
            self.setReg(instr.a, arg_ref);
            return;
        }
        if (isTableValue(argv)) {
            if (was_dynamic_c) return self.abort(.cross_frame);
            // A Lua `__tostring` runs from the `.tostring` native activation,
            // whose fresh closure takes an object id (`enterActivation`). An
            // ordinary trace cannot mint it (an entry-replay exit after it
            // would mint it again) and a precise one does not inline the
            // handler (doc 89 Phase 9), so the call stays tier 0's, as
            // `table.sort`'s comparator does. Inlining the handler without
            // the closure shifted every later object id (review round 28).
            if (try self.metaReceiver(arg_ref, argv, "__tostring", .a1, instr.a)) |_| return self.abort(.host_barrier);
            if (!self.active) return;
        }
        return self.abort(.bad_type);
    }

    /// Is `r`'s producer an op whose result is a PROVEN string (needs no
    /// `guard_string`)? The tostr/snew producers stamp `ty = .heap` with
    /// string-typed results by construction.
    pub fn isProvenStringRef(self: *const RecordingSession, r: Ref) bool {
        return trace_ir.opSpec(self.instrs.items[@intCast(r)].op).result == .string;
    }

    /// Resolve a builtin STRING argument (doc 24 c3): a konst interned string
    /// or a proven producer passes ref-through; an observed string gets a
    /// `guard_string` pin; anything else aborts (tier-0 owns coercions and
    /// error raising). Returns the operand ref.
    /// Null = the recording was aborted (`abort` flags it; the caller must
    /// return without emitting) — the house `!?Ref` convention: `abort()`
    /// itself is not an error, allocator failures still propagate as errors.
    pub fn stringArgRef(self: *RecordingSession, arg_slot: u16, regs: RegWindow, operand: OperandDesig) !?Ref {
        const r = try self.refOf(arg_slot);
        if (self.konstValueOf(r)) |kv| {
            if (!kv.isHeap() or kv.heapType() != .string) {
                self.abort(.bad_type);
                return null;
            }
            return r;
        }
        const v = regs.get(arg_slot);
        if (!self.isProvenStringRef(r) and !isStringValue(v)) {
            self.abort(.bad_type);
            return null;
        }
        try self.pinString(r, operand);
        return r;
    }

    /// Prove `r`, whose observed value is a string, a string on every run:
    /// a konst or a proven producer (`isProvenStringRef`) already is; any
    /// other ref gets a `guard_string` pin (tropt's GuardKey dedup drops an
    /// exact duplicate, so a load's own pin and this one are one guard).
    pub fn pinString(self: *RecordingSession, r: Ref, operand: OperandDesig) !void {
        if (self.konstValueOf(r) != null or self.isProvenStringRef(r)) return;
        self.stampProv(try self.emit(.{ .op = .guard_string, .a = r }), .operand_type, operand, .neutral);
    }

    fn isStringValue(v: Value) bool {
        return v.isHeap() and v.heapType() == .string;
    }

    /// Resolve a builtin INT argument: konst int passes through; an observed
    /// int gets a `guard_int` pin; float/other aborts (tier-0 owns the
    /// integral-float coercion these builtins perform — recording it would
    /// need an `int_of_float` shape no string bench exercises).
    /// Null = aborted (see `stringArgRef`).
    pub fn intArgRef(self: *RecordingSession, arg_slot: u16, regs: RegWindow, operand: OperandDesig) !?Ref {
        const r = try self.refOf(arg_slot);
        if (self.konstValueOf(r)) |kv| {
            if (!kv.isInt()) {
                self.abort(.bad_type);
                return null;
            }
            return r;
        }
        if (!regs.get(arg_slot).isInt()) {
            self.abort(.bad_type);
            return null;
        }
        try self.guard(r, .guard_int, .operand_type, operand);
        return r;
    }

    /// `string.len(s)` — non-allocating: the `#s` shape under `guard_builtin`.
    /// Konst string folds to a `cp_len` konst (code points — NOT `rawlen`'s
    /// byte length); otherwise `slen` on the proven/guarded ref.
    pub fn recBSLen(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 1) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .len);
        const arg_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const r = try self.refOf(arg_slot);
        if (self.konstValueOf(r)) |kv| {
            if (!kv.isHeap() or kv.heapType() != .string) return self.abort(.bad_type);
            const str = string_mod.String.fromHeader(kv.asHeap());
            self.setReg(instr.a, try self.konst(Value.int(@intCast(str.cp_len))));
            return;
        }
        const sref = (try self.stringArgRef(arg_slot, regs, .a1)) orelse return;
        self.setReg(instr.a, try self.emit(.{ .op = .slen, .a = sref, .ty = .int }));
    }

    /// `string.sub(s, i[, j])` → `ssub` (snew class). The 2-arg shape records
    /// its default `j = -1` as a konst — same value tier-0 defaults to — so
    /// both shapes share one op. The third operand rides `aux` as a ref
    /// (codex #4); clamping semantics mean the op itself never errors.
    pub fn recBSSub(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 2 and instr.b != 3) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .sub);
        const base: usize = instr.a;
        const sref = (try self.stringArgRef(@intCast(base + 1), regs, .a1)) orelse return;
        const iref = (try self.intArgRef(@intCast(base + 2), regs, .a2)) orelse return;
        const jref: Ref = if (instr.b == 3)
            (try self.intArgRef(@intCast(base + 3), regs, .a3)) orelse return
        else
            try self.konst(Value.int(-1));
        const r = try self.emitAlloc(.{ .op = .ssub, .a = sref, .b = iref, .aux = @intCast(jref), .ty = .heap });
        self.setReg(instr.a, r);
    }

    /// `string.reverse(s)` → `srev` (snew class).
    pub fn recBSRev(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 1) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .reverse);
        const sref = (try self.stringArgRef(@intCast(@as(usize, instr.a) + 1), regs, .a1)) orelse return;
        self.setReg(instr.a, try self.emitAlloc(.{ .op = .srev, .a = sref, .ty = .heap }));
    }

    /// 1-argument `string.char(c)` → `schar1`. The variadic shape aborts
    /// (`IrInstr` carries no operand vector — codex #4). Range failure is a
    /// side-exit at run time, not a record-time concern.
    pub fn recBSChar1(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 1) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .char);
        const cref = (try self.intArgRef(@intCast(@as(usize, instr.a) + 1), regs, .a1)) orelse return;
        self.setReg(instr.a, try self.emitAlloc(.{ .op = .schar1, .a = cref, .ty = .heap }));
    }

    /// 2-argument `string.rep(s, n)` → `srep2`. A separator argument aborts
    /// (pinned arity, codex #4) — tier-0 owns the 3-arg shape.
    pub fn recBSRep2(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 2) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .rep);
        const base: usize = instr.a;
        const sref = (try self.stringArgRef(@intCast(base + 1), regs, .a1)) orelse return;
        const nref = (try self.intArgRef(@intCast(base + 2), regs, .a2)) orelse return;
        self.setReg(instr.a, try self.emitAlloc(.{ .op = .srep2, .a = sref, .b = nref, .ty = .heap }));
    }

    /// `string.upper(s)` / `string.lower(s)` → `supper`/`slower` (doc 26 D2,
    /// snew class — one arm, two ops). The recording is only reachable because
    /// tier-0 is executing the very call being mirrored, which commits the
    /// session's Unicode-version pin (or raises — D1a then kills this
    /// recording), so the on-trace op is heap-only. No konst fold: a fold
    /// would intern a derived string into the konst pool at record time; the
    /// konst ref passes through and the op's repeat is an intern hit.
    pub fn recBSCase(self: *RecordingSession, instr: Instr, regs: RegWindow, rb: function.RecordedBuiltin, op: IrOp) !void {
        if (instr.b != 1) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, rb);
        const sref = (try self.stringArgRef(@intCast(@as(usize, instr.a) + 1), regs, .a1)) orelse return;
        self.setReg(instr.a, try self.emitAlloc(.{ .op = op, .a = sref, .ty = .heap }));
    }

    /// Single-result `string.codepoint(s [, i [, j]])` → `scp` (doc 26 D3).
    /// Pure, non-allocating (plain `emit`, NOT `emitAlloc` — bound A must not
    /// inflate). Arity pins: 1–3 arguments, exactly one wanted result (the
    /// `nwanted >= 2` multi path stays a barrier — `recBuiltin`'s preamble
    /// already rejected `all_results`, this rejects fixed multi shapes).
    /// Defaults record the SAME refs tier-0 derives: 1-arg → both konst 1;
    /// 2-arg → `aux` IS the i ref (j defaults to the runtime i). Indices are
    /// int-only (tier-0's integral-float coercion stays tier-0-owned — the
    /// ssub precedent). An empty range side-exits at run time.
    pub fn recBSCodepoint(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1 or instr.b > 3) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .codepoint);
        const base: usize = instr.a;
        const sref = (try self.stringArgRef(@intCast(base + 1), regs, .a1)) orelse return;
        const iref: Ref = if (instr.b >= 2)
            (try self.intArgRef(@intCast(base + 2), regs, .a2)) orelse return
        else
            try self.konst(Value.int(1));
        const jref: Ref = if (instr.b == 3)
            (try self.intArgRef(@intCast(base + 3), regs, .a3)) orelse return
        else
            iref; // j defaults to the RUNTIME i — the same ref, not a konst
        self.setReg(instr.a, try self.emit(.{ .op = .scp, .a = sref, .b = iref, .aux = @intCast(jref), .ty = .int }));
    }

    // --- doc 30: the pattern-engine arms -----------------------------------

    pub const PatternPin = struct { ref: Ref, str: *const string_mod.String };

    /// P1: pin the pattern argument. A konst interned string passes ref-
    /// through (bytes from the pool value); an observed runtime string gets
    /// the interned-identity pin — `guard_string` for the dominating type
    /// proof (unless the producer already proves it) plus `guard_sid` against
    /// the pattern's konst-pool entry (§2a: equal bytes ⇔ same object within
    /// a heap, so identity pins content — a cached-in-a-local pattern records
    /// as well as a literal). Anything else aborts; tier-0 owns coercions.
    /// Null = aborted (the `stringArgRef` convention).
    pub fn patternArgPin(self: *RecordingSession, arg_slot: u16, regs: RegWindow, operand: OperandDesig) !?PatternPin {
        const r = try self.refOf(arg_slot);
        if (self.konstValueOf(r)) |kv| {
            if (!kv.isHeap() or kv.heapType() != .string) {
                self.abort(.bad_type);
                return null;
            }
            return .{ .ref = r, .str = string_mod.String.fromHeader(kv.asHeap()) };
        }
        const v = regs.get(arg_slot);
        if (!isStringValue(v)) {
            self.abort(.bad_type);
            return null;
        }
        try self.pinString(r, operand);
        // Rooting: `konst` interns the pattern Value into the trace pool
        // (an explicit GC root); the guard carries the POOL ID, never a
        // pointer — tier-1a resolves via `t.consts`, native bakes at compile
        // time (§2a).
        const pk = try self.konst(v);
        const pool_id = self.instrs.items[@intCast(pk)].aux;
        self.stampProv(try self.emit(.{ .op = .guard_sid, .a = r, .aux = pool_id }), .operand_type, operand, .neutral);
        return .{ .ref = r, .str = string_mod.String.fromHeader(v.asHeap()) };
    }

    /// Project a completed match's result window out of the scratch (doc 30
    /// §3): `first_slot` is the caller's first result register offset within
    /// the window this helper owns (find offsets captures by 2). Emits one
    /// `scap_str` per STRING capture in capture order REGARDLESS of the
    /// wanted count (B02 — tier-0 materializes every capture before the
    /// result window truncates, so the id stream must too); position
    /// captures are non-allocating and emitted only when register-wanted.
    /// Nil-pads wanted results beyond the produced span (M04).
    pub fn projectCaptures(self: *RecordingSession, m: Ref, base: usize, first: usize, census: pattern_mod.Census, nwanted: usize) !void {
        var k: usize = 0;
        while (k < census.ncap) : (k += 1) {
            const slot = gc.MatchScratch.slot_cap0 + k;
            const wanted = (first + k) < nwanted;
            if (census.kinds[k] == .span) {
                const r = try self.emitAlloc(.{ .op = .scap_str, .a = m, .b = @intCast(slot), .ty = .heap });
                if (wanted) self.setReg(@intCast(base + first + k), r);
            } else if (wanted) {
                self.setReg(@intCast(base + first + k), try self.emit(.{ .op = .scap_int, .a = m, .b = @intCast(slot), .ty = .int }));
            }
        }
        var w: usize = first + census.ncap;
        while (w < nwanted) : (w += 1)
            self.setReg(@intCast(base + w), try self.konst(Value.nil()));
    }

    /// `string.find(s, pat [, init [, plain]])` (doc 30 §5). Plain flag must
    /// be konst (its truthiness picks the shape at record time). Plain or
    /// no-specials → `sfindp` with the end index as recorder arithmetic
    /// (`start + cpLen(pat) − 1`, konst-folded from the pinned pattern — the
    /// empty pattern's `(st, st−1)` falls out with `cpLen == 0`); else
    /// `smatch` + scratch projections. v1 records the MATCHED direction only
    /// (P2): the arm runs the same core tier-0 is about to and aborts on
    /// no-match/raise.
    pub fn recBSFind(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 2 or instr.b > 4) return self.abort(.cross_frame);
        if (instr.c < 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .find);
        const base: usize = instr.a;
        const sref = (try self.stringArgRef(@intCast(base + 1), regs, .a1)) orelse return;
        const sobj: *const string_mod.String = string_mod.String.fromHeader(regs.get(@intCast(base + 1)).asHeap());
        var plain = false;
        if (instr.b == 4) {
            const pref = try self.refOf(@intCast(base + 4));
            const pkv = self.konstValueOf(pref) orelse return self.abort(.bad_type);
            plain = pkv.isTruthy();
        }
        const init_ref: Ref = if (instr.b >= 3)
            (try self.intArgRef(@intCast(base + 3), regs, .a3)) orelse return
        else
            try self.konst(Value.int(1));
        const init_v: i64 = if (instr.b >= 3) regs.get(@intCast(base + 3)).asInt() else 1;
        const pat = (try self.patternArgPin(@intCast(base + 2), regs, .a2)) orelse return;
        const pat_bytes = pat.str.bytes();

        if (plain or !pattern_mod.hasSpecials(pat_bytes)) {
            // P2 via the same heap-free core the shim runs.
            if (string_stdlib.sfindPlainCore(sobj, init_v, pat_bytes) < 1) return self.abort(.bad_type);
            const r_start = try self.emit(.{ .op = .sfindp, .a = sref, .b = init_ref, .aux = @intCast(pat.ref), .ty = .int });
            self.setReg(instr.a, r_start);
            if (instr.c >= 2) {
                const cp_minus1: i64 = @as(i64, @intCast(pat.str.cpLen())) - 1;
                const kref = try self.konst(Value.int(cp_minus1));
                self.setReg(@intCast(base + 1), try self.emit(.{ .op = .add, .a = r_start, .b = kref, .ty = .int }));
            }
            var w: usize = 2;
            while (w < instr.c) : (w += 1) // M04: plain find has no captures
                self.setReg(@intCast(base + w), try self.konst(Value.nil()));
            return;
        }
        const census = pattern_mod.census(pat_bytes) orelse return self.abort(.bad_type);
        const st = string_stdlib.resolveInit(init_v, sobj) orelse return self.abort(.bad_type);
        var ms = pattern_mod.MatchState.init(sobj.bytes(), pat_bytes);
        _ = (pattern_mod.locateMatch(&ms, st, true) catch null) orelse return self.abort(.bad_type);
        const m = try self.emit(.{ .op = .smatch, .a = sref, .b = init_ref, .aux = @intCast(pat.ref), .ty = .int });
        self.setReg(instr.a, try self.emit(.{ .op = .scap_int, .a = m, .b = @intCast(gc.MatchScratch.slot_start), .ty = .int }));
        if (instr.c >= 2)
            self.setReg(@intCast(base + 1), try self.emit(.{ .op = .scap_int, .a = m, .b = @intCast(gc.MatchScratch.slot_end), .ty = .int }));
        try self.projectCaptures(m, base, 2, census, instr.c);
    }

    /// `string.match(s, pat [, init])` (doc 30 §5): always the `smatch` shape.
    /// `ncap == 0` → the whole match interned from `slot_whole`; else the
    /// capture window per B02/M04. Matched direction only (P2).
    pub fn recBSMatch(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 2 or instr.b > 3) return self.abort(.cross_frame);
        if (instr.c < 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .match);
        const base: usize = instr.a;
        const sref = (try self.stringArgRef(@intCast(base + 1), regs, .a1)) orelse return;
        const sobj: *const string_mod.String = string_mod.String.fromHeader(regs.get(@intCast(base + 1)).asHeap());
        const init_ref: Ref = if (instr.b >= 3)
            (try self.intArgRef(@intCast(base + 3), regs, .a3)) orelse return
        else
            try self.konst(Value.int(1));
        const init_v: i64 = if (instr.b >= 3) regs.get(@intCast(base + 3)).asInt() else 1;
        const pat = (try self.patternArgPin(@intCast(base + 2), regs, .a2)) orelse return;
        const pat_bytes = pat.str.bytes();
        const census = pattern_mod.census(pat_bytes) orelse return self.abort(.bad_type);
        const st = string_stdlib.resolveInit(init_v, sobj) orelse return self.abort(.bad_type);
        var ms = pattern_mod.MatchState.init(sobj.bytes(), pat_bytes);
        _ = (pattern_mod.locateMatch(&ms, st, true) catch null) orelse return self.abort(.bad_type);
        const m = try self.emit(.{ .op = .smatch, .a = sref, .b = init_ref, .aux = @intCast(pat.ref), .ty = .int });
        if (census.ncap == 0) {
            self.setReg(instr.a, try self.emitAlloc(.{ .op = .scap_str, .a = m, .b = @intCast(gc.MatchScratch.slot_whole), .ty = .heap }));
            var w: usize = 1;
            while (w < instr.c) : (w += 1)
                self.setReg(@intCast(base + w), try self.konst(Value.nil()));
        } else {
            try self.projectCaptures(m, base, 0, census, instr.c);
        }
    }

    /// `@gmatch_iter(state)` → the composite `sgmatch` step (doc 30 §6). The
    /// state is guarded a table; the pattern lives in `state[2]` where no SSA
    /// ref exists, so the pin is NOT `guard_sid` — the expected pattern's
    /// konst-pool id rides `sgmatch.aux` and the SHIM compares identity per
    /// execution. The census only fixes the projection list, a syntactic
    /// property of the pattern alone; subject/pos are read by the shim at run
    /// time (a non-string subject / broken B03 layout → negative status →
    /// side-exit). The cursor advance is a DEFERRED `sgm_setpos` through the
    /// docs-07/08 pending-store discipline: any exit in the iteration replays
    /// tier-0 against the UN-advanced pos and reproduces the same token.
    /// v1 records the matched direction only; exhaustion aborts (the for-in
    /// end is one side-exit per gmatch() call at run time).
    pub fn recBSGmatchIter(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1 or instr.b > 2) return self.abort(.cross_frame);
        if (instr.c < 1) return self.abort(.cross_frame);
        try self.guardBuiltinCallee(instr.a, .gmatch_iter);
        const base: usize = instr.a;
        const state_slot: u16 = @intCast(base + 1);
        const stv = regs.get(state_slot);
        if (!stv.isHeap() or stv.heapType() != .table) return self.abort(.bad_type);
        const st_tbl = table_mod.Table.fromHeader(stv.asHeap());
        if (st_tbl.array.isGrid()) return self.abort(.bad_type);
        if (st_tbl.metatable != null) return self.abort(.has_metatable);
        const state_ref = try self.refOf(state_slot);
        // Fail-closed corner (§6): a SECOND composite step against the same
        // state ref in one iteration would read a stale pos under the
        // deferred store. The for-in shape (one aux call per iteration) never
        // trips this.
        //
        // The cursor is the state's array cell 3, and this step reads it
        // from the heap, with the subject and the pattern in cells 1 and
        // 2. Every pending store that could be one of those cells must
        // therefore be ruled out here: a second step on the same table
        // under another register, and a sunk in-bounds store (`u[3] = v`)
        // whose table is this state. Observed the same table: abort (the
        // step would read a stale cursor). Observed distinct: guard the
        // inequality, as `forwardArrayLoadRef` does, so a run where they
        // alias exits here, before any sunk store is applied. With the
        // check in `arraySetShape` for a store recorded AFTER the step,
        // nothing on trace can change cell 3 between `sgmatch` and the
        // flushed `sgm_setpos`, which is what keeps that store's exit
        // (`sgmSetposRuntime`) from firing after another sunk store.
        for (self.pending_stores.items) |ps| {
            const other: Ref = switch (ps.op) {
                // A hash overwrite or a closed-cell store cannot write an
                // array cell.
                .hstore, .ustore => continue,
                .sgm_setpos => blk: {
                    if (ps.aref == state_ref or ps.storedTo(stv.asHeap())) return self.abort(.bad_type);
                    break :blk ps.aref;
                },
                .astore => blk: {
                    // A narrow lane cannot be a state (`guard_lane` pins it;
                    // the cursor is an in-lane `.value` int). The step
                    // reads the subject and the pattern from cells 1 and
                    // 2 as well, so only a constant key outside 1..3 is
                    // another cell.
                    if (ps.lane_ord != @intFromEnum(arr.Lane.value)) continue;
                    const addr = self.instrs.items[ps.aref];
                    if (self.intKonstRef(addr.b)) |k| {
                        if (k < 1 or k > 3) continue;
                    }
                    if (addr.a == state_ref or ps.storedTo(stv.asHeap())) return self.abort(.store_fwd_ambiguity);
                    break :blk addr.a;
                },
                else => return self.abort(.store_fwd_ambiguity),
            };
            try self.guardDistinctTables(state_ref, other);
        }
        // Record-time state reads: census inputs only — every runtime
        // assumption is shim-verified per execution or guarded.
        const subj_v = st_tbl.getInt(1);
        if (!subj_v.isHeap() or subj_v.heapType() != .string) return self.abort(.bad_type);
        const sobj = string_mod.String.fromHeader(subj_v.asHeap());
        const pat_v = st_tbl.getInt(2);
        if (!pat_v.isHeap() or pat_v.heapType() != .string) return self.abort(.bad_type);
        const pat_bytes = string_mod.String.fromHeader(pat_v.asHeap()).bytes();
        const pos = st_tbl.inLaneValueIntCell(3) orelse return self.abort(.bad_type); // B03
        if (pos < 0) return self.abort(.bad_type);
        const census = pattern_mod.census(pat_bytes) orelse return self.abort(.bad_type);
        // P2, gmatch flavor: continue from the stored pos, no anchor
        // consumption — exactly `gmatchAuxCore`'s locate.
        var ms = pattern_mod.MatchState.init(sobj.bytes(), pat_bytes);
        _ = (pattern_mod.locateMatch(&ms, @intCast(pos), false) catch null) orelse return self.abort(.bad_type);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = state_ref }), .operand_type, .a1, .neutral);
        const pk = try self.konst(pat_v);
        const pool_id = self.instrs.items[@intCast(pk)].aux;
        const m = try self.emit(.{ .op = .sgmatch, .a = state_ref, .aux = pool_id, .ty = .int });
        if (census.ncap == 0) {
            self.setReg(instr.a, try self.emitAlloc(.{ .op = .scap_str, .a = m, .b = @intCast(gc.MatchScratch.slot_whole), .ty = .heap }));
            var w: usize = 1;
            while (w < instr.c) : (w += 1)
                self.setReg(@intCast(base + w), try self.konst(Value.nil()));
        } else {
            try self.projectCaptures(m, base, 0, census, instr.c);
        }
        const np = try self.emit(.{ .op = .scap_int, .a = m, .b = @intCast(gc.MatchScratch.slot_next_pos), .ty = .int });
        if (self.precise) {
            const k3 = try self.konst(Value.int(3));
            _ = try self.emit(.{ .op = .tset, .a = state_ref, .b = k3, .aux = @intCast(np) });
        } else {
            try self.pending_stores.append(self.gpa, .{ .op = .sgm_setpos, .aref = state_ref, .value = np, .lane_ord = 0, .tab_obj = objIdentity(stv.asHeap()), .ord = self.cur_ord });
        }
    }

    /// `tonumber(v[, base])` — konst arguments fold at record time through
    /// `arith.toNumber`, the ONE conversion core shared with tier-0's
    /// `bToNumber` (so the fold and the builtin can never disagree); the result
    /// is an int/float/nil konst, never an interned string. A konst base call
    /// folds only when it converts (`arith.tonumberBase`); one that raises is
    /// tier-0's. A non-konst
    /// observed-*number* 1-arg call is the identity: pin with `guardNum` and
    /// pass the ref through. Everything else (non-konst strings — a guarded
    /// runtime parse — and dynamic bases) aborts; tier-0 owns it.
    pub fn recBTonumber(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.c != 1) return self.abort(.cross_frame);
        if (instr.b < 1 or instr.b > 2) return self.abort(.cross_frame);
        const arg_ref = try self.refOf(@intCast(@as(usize, instr.a) + 1));
        const kv = self.konstValueOf(arg_ref);
        if (instr.b == 2) {
            const base_ref = try self.refOf(@intCast(@as(usize, instr.a) + 2));
            const kb = self.konstValueOf(base_ref) orelse return self.abort(.bad_type);
            const ka = kv orelse return self.abort(.bad_type);
            const base: ?u8 = if (kb.isNil()) null else arith.tonumberBase(ka, kb) orelse return self.abort(.bad_type);
            try self.guardBuiltinCallee(instr.a, .tonumber);
            self.setReg(instr.a, try self.konst(arith.toNumber(ka, base)));
            return;
        }
        if (kv) |ka| {
            try self.guardBuiltinCallee(instr.a, .tonumber);
            self.setReg(instr.a, try self.konst(arith.toNumber(ka, null)));
            return;
        }
        const argv = regs.get(@intCast(@as(usize, instr.a) + 1));
        if (argv.isNumber()) {
            try self.guardBuiltinCallee(instr.a, .tonumber);
            try self.guardNum(arg_ref, argv, .operand_type, .a1);
            self.setReg(instr.a, arg_ref);
            return;
        }
        // Doc 30: the observed-STRING 1-arg call — a guarded runtime parse
        // through the ONE `arith.toNumber` core (`str2numRuntime` calls the
        // same function, so the recorder's observation, tier-0, and the
        // trace can never disagree). The observed outcome bakes the op's
        // kind (P2); a later kind flip or non-number side-exits at run time.
        // The nil direction stays tier-0 in v1.
        if (argv.isHeap() and argv.heapType() == .string) {
            try self.guardBuiltinCallee(instr.a, .tonumber);
            const sref = (try self.stringArgRef(@intCast(@as(usize, instr.a) + 1), regs, .a1)) orelse return;
            const outcome = arith.toNumber(argv, null);
            if (outcome.isInt()) {
                self.setReg(instr.a, try self.emit(.{ .op = .str2num_i, .a = sref, .ty = .int }));
            } else if (outcome.isFloat()) {
                self.setReg(instr.a, try self.emit(.{ .op = .str2num_f, .a = sref, .ty = .float }));
            } else {
                return self.abort(.bad_type);
            }
            return;
        }
        return self.abort(.bad_type);
    }

    /// `select('#', a…)` — only the konst-`'#'` selector records: the arg count
    /// is compile-time fixed (`instr.b − 1`; `instr.b` excludes the callee), so
    /// the result is a constant with no runtime guard beyond the callee
    /// identity — konst args need no re-proving. The numeric form (a slot
    /// shuffle, multi-result) is a non-goal; vararg callers can't trace anyway
    /// (`is_vararg` aborts in `recCall`).
    pub fn recBSelect(self: *RecordingSession, instr: Instr) !void {
        if (instr.c != 1) return self.abort(.cross_frame);
        if (instr.b < 1) return self.abort(.cross_frame);
        const sel_ref = try self.refOf(@intCast(@as(usize, instr.a) + 1));
        const sel = self.konstValueOf(sel_ref) orelse return self.abort(.bad_type);
        if (!sel.isHeap() or sel.heapType() != .string) return self.abort(.bad_type);
        const bytes = string_mod.String.fromHeader(sel.asHeap()).bytes();
        if (bytes.len != 1 or bytes[0] != '#') return self.abort(.bad_type);
        try self.guardBuiltinCallee(instr.a, .select);
        self.setReg(instr.a, try self.konst(Value.int(@as(i64, instr.b) - 1)));
    }

    /// `assert(v[, message, ...])` — doc 43 P4. mahina cannot do LuaJIT's
    /// zero-IR version (our refs don't carry nil/false-excluding types), but
    /// one deduped truthiness pin is close. The observed `v` was truthy — a
    /// falsy one raises, and the raise is a trace barrier, so that observation
    /// aborts fail-closed here. The pin per observed shape mirrors the branch
    /// recorder's folds: a truthy konst and a proven-string ref are tautologies
    /// (emit nothing); an observed NUMBER pins its type via `guardNum` — every
    /// int/float is truthy (0 and 0.0 included), so the tag pin IS the
    /// truthiness pin, and native models it where a `guard_true` on a float
    /// kind would bail; an observed bool emits `guard_true` (both tiers lower
    /// it). Other heap shapes abort in v1 (a type pin there is not a
    /// worthwhile tautology yet). Results: assert returns ALL its arguments —
    /// a fixed `c` copies `min(nargs, c)` argument REFS to the destination
    /// window and nil-pads the remainder; the statement form (`c == 0`, the
    /// array3d shape) copies nothing; `c == all_results` was excluded upstream
    /// (the `select` list). The message argument is evaluated but never
    /// guarded — it is observed only on the error path, a side-exit by
    /// construction.
    pub fn recBAssert(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame); // `assert()` raises — barrier
        const arg_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const ra = try self.refOf(arg_slot);
        const argv = regs.get(arg_slot);
        if (!argv.isTruthy()) return self.abort(.cross_frame); // THIS call raises — barrier
        try self.guardBuiltinCallee(instr.a, .assert);
        if (self.konstValueOf(ra)) |_| {
            // konst: truthiness fixed forever; observed truthy → tautology.
        } else if (self.isProvenStringRef(ra)) {
            // a reachable string ref is never nil/false → tautology.
        } else if (argv.isInt() or argv.isFloat()) {
            try self.guardNum(ra, argv, .operand_type, .a1);
        } else if (argv.isBool()) {
            self.stampProv(try self.emit(.{ .op = .guard_true, .a = ra }), .operand_type, .a1, .neutral);
        } else {
            return self.abort(.bad_type);
        }
        // Copy argument refs forward (dest slot a+k reads arg slot a+1+k,
        // strictly above every slot already written — no clobber), then pad.
        const nres: u32 = instr.c;
        const ncopy: u32 = @min(@as(u32, instr.b), nres);
        var k: u32 = 0;
        while (k < ncopy) : (k += 1) {
            const rsrc = try self.refOf(@intCast(@as(usize, instr.a) + 1 + k));
            self.setReg(@intCast(@as(usize, instr.a) + k), rsrc);
        }
        while (k < nres) : (k += 1) {
            self.setReg(@intCast(@as(usize, instr.a) + k), try self.konst(Value.nil()));
        }
    }

    /// `rawequal(a, b)` — the NaN-safe fold subset (doc 23 D2, codex catch #6:
    /// `Value.eql` is false for NaN==NaN, so same-ref must NOT blindly fold
    /// true). Konst×konst folds exactly; a same-ref pair folds true only once
    /// the ref is *pinned non-float* — observed table → raw `guard_table`,
    /// observed int → registered `guardNum` (pins int) — because a float (or
    /// unguarded) same-ref could be NaN on a later entry. Everything else
    /// aborts; a general value-compare op has no consumer yet.
    pub fn recBRawequal(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 2) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        const ra = try self.refOf(@intCast(@as(usize, instr.a) + 1));
        const rb2 = try self.refOf(@intCast(@as(usize, instr.a) + 2));
        const ka = self.konstValueOf(ra);
        const kb = self.konstValueOf(rb2);
        if (ka != null and kb != null) {
            try self.guardBuiltinCallee(instr.a, .rawequal);
            self.setReg(instr.a, try self.konst(Value.boolean(ka.?.eql(kb.?))));
            return;
        }
        if (ra != rb2) return self.abort(.bad_type);
        const argv = regs.get(@intCast(@as(usize, instr.a) + 1));
        if (argv.isInt()) {
            try self.guardBuiltinCallee(instr.a, .rawequal);
            try self.guardNum(ra, argv, .operand_type, .a1);
        } else if (argv.isHeap() and argv.heapType() == .table) {
            // Doc 77 §5.4: raw, so a metatable is never consulted.
            const tbl = table_mod.Table.fromHeader(argv.asHeap());
            try self.guardBuiltinCallee(instr.a, .rawequal);
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = ra, .aux = metaAux(tbl) | GUARD_TABLE_ALLOW_GRID }), .operand_type, .a1, .neutral);
        } else {
            return self.abort(.bad_type); // float same-ref: NaN ~= NaN
        }
        self.setReg(instr.a, try self.konst(Value.boolean(true)));
    }

    /// `rawlen(v)` — arc A folds the konst-string case to its **byte** length
    /// (`bRawLen` returns `String.len`; `#s` is `cp_len`, a different quantity
    /// — codex catch #7, the two must never share an emission), and records an
    /// observed table through the same guarded `alen` shape as `#t` (`bRawLen`
    /// on a table is `Table.length()`, the identical border — and `rawget`-
    /// style raw-vs-plain is moot since the shape aborts on any metatable).
    pub fn recBRawlen(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 1) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        const arg_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const argv = regs.get(arg_slot);
        if (argv.isHeap() and argv.heapType() == .table) {
            try self.guardBuiltinCallee(instr.a, .rawlen);
            return self.recAlenShape(instr.a, arg_slot, .a1, regs, true, null);
        }
        const arg_ref = try self.refOf(arg_slot);
        const kv = self.konstValueOf(arg_ref) orelse return self.abort(.bad_type);
        if (!kv.isHeap() or kv.heapType() != .string) return self.abort(.bad_type);
        try self.guardBuiltinCallee(instr.a, .rawlen);
        const len = string_mod.String.fromHeader(kv.asHeap()).len;
        self.setReg(instr.a, try self.konst(Value.int(@intCast(len))));
    }

    /// `rawget(t, k)` — records through the extracted index shapes (doc 23 D3).
    /// On a metatable-free table raw and non-raw access are the same operation,
    /// and the shapes abort `.has_metatable` at record time with `guard_table`
    /// re-proving absence at runtime — so the reuse is sound rather than
    /// assumed. Numeric key → array-get shape; string key → hash-get shape
    /// (konst-key-only, enforced inside). Grid-lane tables abort `.bad_type`:
    /// tier-0's raw access deflates grids, and a trace must not bake a
    /// deflation (`guard_lane` deopts if a table becomes a grid between
    /// entries). Provenance designates the call args (`.a1` table, `.a2` key).
    pub fn recBRawget(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 2) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const key_slot: u16 = @intCast(@as(usize, instr.a) + 2);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        if (table_mod.Table.fromHeader(vtab.asHeap()).array.lane == .grid) return self.abort(.bad_type);
        try self.guardBuiltinCallee(instr.a, .rawget);
        const vkey = regs.get(key_slot);
        if (vkey.isNumber())
            try self.arrayGetShape(regs, .{ .dst = instr.a, .tab = tab_slot, .key = .{ .reg = key_slot }, .tab_od = .a1, .key_od = .a2, .raw = true })
        else if (isStringKey(vkey))
            try self.hashGetShape(regs, .{ .dst = instr.a, .tab = tab_slot, .key = .{ .reg = key_slot }, .tab_od = .a1, .key_od = .a2, .raw = true })
        else
            return self.abort(.bad_type);
    }

    /// `rawset(t, k, v)` — the write mirror of `recBRawget`, through the same
    /// extracted shapes with the store-sinking discipline unchanged (a sunk
    /// store commits below every guard exactly as for `set_index`). A nil/NaN
    /// key falls out naturally: nil is neither number nor string key (abort),
    /// NaN fails `keyIndexOf` inside the array shape — tier-0 owns the error.
    /// The statement-tolerant arm (doc 23 D1): `c ∈ {0,1}` — a statement call
    /// (`rawset(t, k, v)` discarding the result, the common form, compiled
    /// with `c == 0`) records the store alone; a value call (`c == 1`) also
    /// defines the dest register with the table ref (tier-0 `bRawSet` returns
    /// `args[0]`).
    pub fn recBRawset(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 3) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const key_slot: u16 = @intCast(@as(usize, instr.a) + 2);
        const val_slot: u16 = @intCast(@as(usize, instr.a) + 3);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        if (table_mod.Table.fromHeader(vtab.asHeap()).array.lane == .grid) return self.abort(.bad_type);
        try self.guardBuiltinCallee(instr.a, .rawset);
        const vkey = regs.get(key_slot);
        if (vkey.isNumber())
            try self.arraySetShape(regs, .{ .tab = tab_slot, .key = .{ .reg = key_slot }, .val = val_slot, .tab_od = .a1, .key_od = .a2, .val_od = .a3, .raw = true })
        else if (isStringKey(vkey))
            try self.hashSetShape(regs, .{ .tab = tab_slot, .key = .{ .reg = key_slot }, .val = val_slot, .tab_od = .a1, .key_od = .a2, .val_od = .a3, .raw = true })
        else
            try self.recPreciseTset(regs, .{ .tab = tab_slot, .key = .{ .reg = key_slot }, .val = val_slot, .tab_od = .a1, .key_od = .a2, .val_od = .a3, .raw = true }, .bad_type);
        if (!self.active) return; // the shape aborted
        if (instr.c == 1) self.setReg(instr.a, try self.refOf(tab_slot));
    }

    /// Record `#t` / `rawlen(t)` as the guarded `alen` producer (doc 23 D3):
    /// `guard_table(t)` then `alen(t)`, whose own runtime check side-exits
    /// unless the exact fast case holds (`Table.lengthFast`: hash empty ∧ not a
    /// grid ∧ (asize ≤ 1 ∨ slot asize−1 is occupied)). The record-time
    /// observation must already satisfy the fast case — an already-failing
    /// shape would be an instant turnstile. How "occupied" is read depends on
    /// the lane, so the op carries an `AlenProbe` in `b`: the presence bitmap
    /// for the scalar lanes, the element's tag for `.value`, the element's
    /// byte for `.boolean`. The op also exits when the table's lane has left
    /// the recorded probe's class. A grid has no probe and aborts.
    ///
    /// Sunk-store interaction (arc-A codex #4, REFINED in doc 24 D7): pending
    /// RMW stores flush at commit, below every guard, so on-trace `alen` reads
    /// the pre-store table state mid-iteration. That is sound WITHOUT an abort
    /// because sunk stores cannot change the guarded fast-case answer:
    ///   - only in-bounds stores sink (appends are never deferred — they change
    ///     `len` and abort/`astore_append` inline), so `asize` is invariant;
    ///   - stores never empty a slot on any lane (a nil store aborts the
    ///     recording, and a recorded store pins its value's type: int/float
    ///     on `.value`, `guard_fits` elsewhere), so "slot asize−1 occupied"
    ///     can only go false→true; the trace's alen check
    ///     reading the stale FALSE side-exits — and since `alen` is a
    ///     side-exiting op, the sunk stores are un-executed at that exit and
    ///     tier-0's replay applies them exactly once (the doc-08 argument);
    ///   - when the check passes on the pre-store state, the result depends
    ///     only on `asize` — identical pre- and post-store;
    ///   - a sunk `hstore` implies a non-empty hash on ITS table; if that is
    ///     this table, the record-time `hash.count()` check below aborts, and
    ///     a different table cannot alias this one's header fields.
    /// So: no pending-store abort. Gate: the rawset-then-`#t` differential in
    /// trace_record_test.zig plus scalar's end-to-end run (doc 24 D7).
    pub fn recAlenShape(self: *RecordingSession, dst: u16, tab_slot: u16, tab_od: OperandDesig, regs: RegWindow, raw: bool, frame_proto: ?*const Proto) !void {
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        // Doc 77 Phase 4: a Lua function `__len` is called as `h(t, t)`
        // (`lenValue`), whatever the raw length would be. `rawlen` gives no
        // frame.
        if (tbl.metatable) |mt| if (!raw) if (frame_proto) |fp| if (try self.metamethodIsClosure(mt, "__len"))
            return self.recUnaryMeta("__len", fp, dst, tab_slot, regs);
        // Prefer the inline `alen` fast case (zero callout / zero reg-clobber)
        // when the observed table satisfies it; otherwise emit general `tlen`
        // (calls `Table.length()`, handling trailing nils, hash borders, grids).
        const probe = trace_ir.AlenProbe.ofLane(tbl.array.lane);
        const use_fast = probe != null and tbl.lengthFast() != null;
        // `tlen` reads the live table without side-exiting on a stale pre-store
        // border, so deferred sunk stores must not precede it; promote to
        // precise mode where stores execute inline.
        if (!use_fast and self.pending_stores.items.len > 0) {
            return self.abort(if (self.precise) .nyi_opcode else .needs_precise);
        }
        const rtab = try self.refOf(tab_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = metaAux(tbl) | GUARD_TABLE_ALLOW_GRID }), .container_type, tab_od, .neutral);
        // Doc 77 §5.4: `#t` on a table with a metatable is the raw border
        // only while it has no `__len` (a Lua function one is called
        // above); `rawlen` never asks.
        if (tbl.metatable) |mt| if (!raw) {
            if (!try self.guardNoMetamethod(rtab, mt, "__len", tab_od, dst)) return;
        };
        if (self.lastUnmutatedLenRef(rtab)) |prev| {
            self.setReg(dst, prev);
            return;
        }
        const r = if (use_fast) blk: {
            const ra = try self.emit(.{ .op = .alen, .a = rtab, .b = @intFromEnum(probe.?), .ty = .int });
            self.stampProv(ra, .border, tab_od, .neutral);
            break :blk ra;
        } else try self.emit(.{ .op = .tlen, .a = rtab, .ty = .int });
        self.setReg(dst, r);
    }

    /// Emit `guard_builtin(callee, rb)` unless this callee ref already carries
    /// one — re-proving, in both tiers, that the seeded callee is still this
    /// exact builtin. The callee ref is the seeded loop-invariant input (so the
    /// guard checks the same value `seedTraceInputs` re-resolves). Deduped
    /// against `guarded_refs` — one SSA value, one identity check (a native
    /// callee never carries a numeric type guard, so reusing the set is sound).
    /// `aux` carries the `RecordedBuiltin` ordinal, not a PC.
    pub fn guardBuiltinCallee(self: *RecordingSession, callee_slot: u16, rb: function.RecordedBuiltin) !void {
        const callee_ref = try self.refOf(callee_slot);
        if (!self.guarded_refs.contains(callee_ref)) {
            const gref = try self.emit(.{ .op = .guard_builtin, .a = callee_ref, .aux = @intFromEnum(rb) });
            try self.guarded_refs.put(self.gpa, callee_ref, @intCast(gref));
            self.stampProv(gref, .callee_pure, .a, .neutral);
        }
    }

    /// Inline a `math.sqrt(x)` call (callee flagged `RecordedBuiltin.sqrt`, doc 12) as a
    /// leaf `fsqrt` producer instead of aborting `.host_barrier`. Emits, in order:
    /// `guard_builtin(callee)` (re-prove the seeded callee is still this exact builtin —
    /// deduped like a type guard, LICM-hoistable since the callee is a once-seeded
    /// loop invariant), a type guard pinning the numeric operand, then
    /// `fsqrt(arg)` whose result lands directly in the call's destination register.
    /// NO frame push / NO `recReturn`: `fsqrt` is a leaf producer — the single value
    /// the call site wants is `instr.a` itself, with no callee window to model.
    pub fn recPureSqrt(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        return self.recFloatUnary(instr, regs, .sqrt, .fsqrt);
    }

    /// The shared float-leaf shape (doc 23 D4): `f(x)` with one fixed numeric
    /// arg and one result inlines as `guard_builtin(callee)` + a type guard on
    /// the arg + a leaf float-producer op (`fsqrt`/`fsin`/`fcos`) whose result
    /// lands in the call's destination. One fixed arg, one fixed result — any
    /// other arity has no leaf shape, abort, tier-0 owns the call.
    ///
    /// Numeric args only: the observed type (int or float) is pinned by
    /// `guard_int`/`guard_float`, and an int operand is promoted by the SAME
    /// operand-level discipline the float binary ops already use — tier-1a
    /// `@floatFromInt`, native `cvtsi2sd` in `floatOperandToXmm`, both
    /// round-to-nearest and bit-identical (partialsums' `sin(k)`/`sqrt(k)`
    /// with an integer loop var is exactly this shape; doc 23 D4 note).
    /// Anything non-numeric aborts `.bad_type`.
    pub fn recFloatUnary(self: *RecordingSession, instr: Instr, regs: RegWindow, rb: function.RecordedBuiltin, op: IrOp) !void {
        if (instr.b != 1) return self.abort(.cross_frame);
        if (instr.c != 1) return self.abort(.cross_frame);
        const arg = regs.get(@intCast(@as(usize, instr.a) + 1));
        if (!arg.isFloat() and !arg.isInt()) return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, rb);
        const arg_ref = try self.refOf(@intCast(@as(usize, instr.a) + 1));
        const g: IrOp = if (arg.isFloat()) .guard_float else .guard_int;
        try self.guard(arg_ref, g, .operand_type, .a1);
        const r = try self.emit(.{ .op = op, .a = arg_ref, .ty = .float });
        self.setReg(instr.a, r);
    }

    /// Record `math.floor(x)` / `math.ceil(x)`. Unlike `recFloatUnary`
    /// (sin/cos/sqrt → float result), these produce an INTEGER result (Lua 5.4
    /// semantics: `math.floor(2.7) == 2`, an int, not `2.0`).
    ///
    /// Integer path: `floor(int) == int` (identity). Emit `guard_int(arg)` and
    /// reuse the same ref — no `ffloor`/`fceil` emitted.
    /// Float path: emit `guard_float(arg)` + `ffloor`/`fceil` with `.ty = .int`.
    /// The IR op side-exits on NaN / inf / out-of-`[-2^63, 2^63)`.
    pub fn recFloorCeil(self: *RecordingSession, instr: Instr, regs: RegWindow, rb: function.RecordedBuiltin, op: IrOp) !void {
        if (instr.b != 1) return self.abort(.cross_frame); // single-arg only
        if (instr.c != 1) return self.abort(.cross_frame); // single-result only
        const arg = regs.get(@intCast(@as(usize, instr.a) + 1));
        if (!arg.isFloat() and !arg.isInt()) return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, rb);
        const arg_ref = try self.refOf(@intCast(@as(usize, instr.a) + 1));

        if (arg.isInt()) {
            // Integer → identity: floor/ceil of an int is itself.
            try self.guard(arg_ref, .guard_int, .operand_type, .a1);
            self.setReg(instr.a, arg_ref);
        } else {
            // Float → ffloor/fceil producing an integer.
            try self.guard(arg_ref, .guard_float, .operand_type, .a1);
            const r = try self.emit(.{ .op = op, .a = arg_ref, .ty = .int });
            self.setReg(instr.a, r);
        }
    }

    /// Record `math.abs(x)` as a branchless leaf `iabs` (wrapping int) or
    /// `fabs` (sign-bit clear float), preserving Lua 5.4 numeric subtype.
    pub fn recMathAbs(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const arg = regs.get(@intCast(@as(usize, instr.a) + 1));
        if (!arg.isInt() and !arg.isFloat()) return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, .abs);
        const arg_ref = try self.refOf(@intCast(@as(usize, instr.a) + 1));
        if (arg.isInt()) {
            try self.guard(arg_ref, .guard_int, .operand_type, .a1);
            const r = try self.emit(.{ .op = .iabs, .a = arg_ref, .ty = .int });
            if (instr.c == 1) self.setReg(instr.a, r);
        } else {
            try self.guard(arg_ref, .guard_float, .operand_type, .a1);
            const r = try self.emit(.{ .op = .fabs, .a = arg_ref, .ty = .float });
            if (instr.c == 1) self.setReg(instr.a, r);
        }
    }

    /// Record `math.min(x, ...)` / `math.max(x, ...)` as a left-fold of
    /// branchless `imin`/`imax` (all ints) or `fmin`/`fmax` (all floats).
    /// Mixed int/float argument lists abort `.bad_type` so tier-0 runs the
    /// exact cross-type `compareNumeric` preserving the winning subtype.
    pub fn recMathMinMax(self: *RecordingSession, instr: Instr, regs: RegWindow, rb: function.RecordedBuiltin, comptime is_max: bool) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const first = regs.get(@intCast(@as(usize, instr.a) + 1));
        if (!first.isInt() and !first.isFloat()) return self.abort(.bad_type);
        const all_int = first.isInt();
        var k: u16 = 1;
        while (k < instr.b) : (k += 1) {
            const v = regs.get(@intCast(@as(usize, instr.a) + 1 + k));
            if (all_int) {
                if (!v.isInt()) return self.abort(.bad_type);
            } else {
                if (!v.isFloat()) return self.abort(.bad_type);
            }
        }

        try self.guardBuiltinCallee(instr.a, rb);
        const g: IrOp = if (all_int) .guard_int else .guard_float;
        const bin_op: IrOp = if (all_int)
            (if (is_max) .imax else .imin)
        else
            (if (is_max) .fmax else .fmin);
        const ty: ObsType = if (all_int) .int else .float;

        var best_ref = try self.refOf(@intCast(@as(usize, instr.a) + 1));
        try self.guard(best_ref, g, .operand_type, .a1);
        k = 1;
        while (k < instr.b) : (k += 1) {
            const arg_ref = try self.refOf(@intCast(@as(usize, instr.a) + 1 + k));
            try self.guard(arg_ref, g, .operand_type, .a1);
            best_ref = try self.emit(.{ .op = bin_op, .a = best_ref, .b = arg_ref, .ty = ty });
        }
        if (instr.c == 1) self.setReg(instr.a, best_ref);
    }

    /// Seed a VM-lifetime library native singleton (`Vm.lib_natives[slot]`)
    /// into a synthetic entry slot, deduped via `input_dedup`. Never places a
    /// raw `*Native` pointer in `t.consts` (stays keyframe/traceser-safe).
    fn recLibNativeSlot(self: *RecordingSession, lib_slot: function.LibNative) RecordError!?Ref {
        const src: u16 = @intFromEnum(lib_slot);
        const key = (@as(u64, @intFromEnum(InputKind.lib_native)) << 40) | src;
        if (self.input_dedup.get(key)) |ref| return ref;
        if (self.input_seeds.items.len >= MAX_TRACE_INPUTS) {
            self.abort(.input_cap);
            return null;
        }
        if (self.next_input_slot == std.math.maxInt(u16)) {
            self.abort(.input_cap);
            return null;
        }
        const slot = self.next_input_slot;
        self.next_input_slot += 1;
        const ref = try self.emit(.{ .op = .slot_load, .aux = @intCast(slot), .ty = .unknown });
        try self.entry_slots.append(self.gpa, slot);
        try self.input_seeds.append(self.gpa, .{ .kind = .lib_native, .source = src, .slot = slot });
        try self.input_dedup.put(self.gpa, key, ref);
        return ref;
    }

    /// Record `ipairs(t)` → `(@ipairs_iter, t, 0)` (nil-padded beyond 3 results,
    /// covering Lua 5.4's 4th closing-variable slot in `tfor_prep`).
    pub fn recBIpairs(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, .ipairs);
        const rtab = try self.refOf(tab_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = metaAux(tbl) }), .container_type, .a1, .neutral);
        if (instr.c >= 1) {
            const iter_ref = (try self.recLibNativeSlot(.ipairs_iter)) orelse return;
            // Pin as `.ipairs_iter` so `nativegen_prove` proves `.native` even
            // if the trace exits before `itern` consumes it (and dedups with
            // `recBIpairsIter`'s callee check via `guarded_refs`).
            if (!self.guarded_refs.contains(iter_ref)) {
                const gref = try self.emit(.{ .op = .guard_builtin, .a = iter_ref, .aux = @intFromEnum(function.RecordedBuiltin.ipairs_iter) });
                try self.guarded_refs.put(self.gpa, iter_ref, @intCast(gref));
                self.stampProv(gref, .callee_pure, .a, .neutral);
            }
            self.setReg(instr.a, iter_ref);
        }
        if (instr.c >= 2) self.setReg(instr.a + 1, rtab);
        if (instr.c >= 3) self.setReg(instr.a + 2, try self.konst(Value.int(0)));
        var k: u16 = 3;
        while (k < instr.c) : (k += 1) {
            self.setReg(instr.a + k, try self.konst(Value.nil()));
        }
    }

    /// Record `@ipairs_iter(t, i)` → `(i + 1, t[i + 1])` when `t[i + 1] ~= nil`,
    /// or `nil` (nil-padded across `instr.c`) when `t[i + 1] == nil`. Uses raw
    /// array lookup (`Table.getInt`, never `__index`), matching `nInextN`.
    pub fn recBIpairsIter(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 2) return self.abort(.cross_frame);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const ctrl_slot: u16 = @intCast(@as(usize, instr.a) + 2);
        const vtab = regs.get(tab_slot);
        const vctrl = regs.get(ctrl_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        if (!vctrl.isInt()) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.lane == .grid) return self.abort(.bad_type);

        const j: i64 = vctrl.asInt() +% 1;
        const loaded = tbl.getInt(j);

        try self.guardBuiltinCallee(instr.a, .ipairs_iter);
        const rctrl = try self.refOf(ctrl_slot);
        try self.guard(rctrl, .guard_int, .operand_type, .a2);
        const k1 = try self.konst(Value.int(1));
        const rj = try self.emit(.{ .op = .add, .a = rctrl, .b = k1, .ty = .int });

        if (loaded.isNil()) {
            const rtab = try self.refOf(tab_slot);
            if (try self.forwardArrayLoadRef(rtab, rj, j, vtab.asHeap()) != .miss)
                return self.abort(.bad_type);
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = metaAux(tbl) }), .container_type, .a1, .neutral);
            self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rtab, .b = rj }), .present, .loaded, .neutral);
            const knil = try self.konst(Value.nil());
            var k: u16 = 0;
            while (k < instr.c) : (k += 1) self.setReg(instr.a + k, knil);
            return;
        }

        var val_ref: ?Ref = null;
        try self.arrayGetShape(regs, .{
            .dst = instr.a,
            .tab = tab_slot,
            .key = .{ .reg = ctrl_slot },
            .key_in = Value.int(j),
            .key_ref = rj,
            .tab_od = .a1,
            .key_od = .a2,
            .raw = true,
            .out = &val_ref,
        });
        if (!self.active) return;
        const vref = val_ref orelse return self.abort(.bad_type);
        if (instr.c >= 1) self.setReg(instr.a, rj);
        if (instr.c >= 2) self.setReg(instr.a + 1, vref);
        var k: u16 = 2;
        while (k < instr.c) : (k += 1) {
            self.setReg(instr.a + k, try self.konst(Value.nil()));
        }
    }

    /// Record `pairs(t)` → `(lib_native(.next), t, nil)` (mirroring `recBIpairs`).
    pub fn recBPairs(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, .pairs);
        const rtab = try self.refOf(tab_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = metaAux(tbl) }), .container_type, .a1, .neutral);
        if (instr.c >= 1) {
            const iter_ref = (try self.recLibNativeSlot(.next)) orelse return;
            if (!self.guarded_refs.contains(iter_ref)) {
                const gref = try self.emit(.{ .op = .guard_builtin, .a = iter_ref, .aux = @intFromEnum(function.RecordedBuiltin.next) });
                try self.guarded_refs.put(self.gpa, iter_ref, @intCast(gref));
                self.stampProv(gref, .callee_pure, .a, .neutral);
            }
            self.setReg(instr.a, iter_ref);
        }
        if (instr.c >= 2) self.setReg(instr.a + 1, rtab);
        var k: u16 = 2;
        while (k < instr.c) : (k += 1) {
            self.setReg(instr.a + k, try self.konst(Value.nil()));
        }
    }

    /// Record direct `next(t[, ctrl])` calls.
    pub fn recBNext(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const ctrl_slot_opt: ?u16 = if (instr.b >= 2) @intCast(@as(usize, instr.a) + 2) else null;
        return self.recNextStep(instr.a, tab_slot, ctrl_slot_opt, instr.a, instr.c, regs);
    }

    fn isRecordableNextVal(v: Value) bool {
        return v.isInt() or v.isFloat() or v.isBool() or
            (v.isHeap() and switch (v.heapType()) {
                .string, .table, .function, .native => true,
                else => false,
            });
    }

    fn pinKvLoaded(self: *RecordingSession, rload: Ref, fv: Value) !void {
        if (fv.isHeap()) {
            switch (fv.heapType()) {
                .function => {
                    const cl = function.Closure.fromHeader(fv.asHeap());
                    self.stampProv(try self.emit(.{ .op = .guard_func, .a = rload, .aux = @bitCast(cl.proto.id) }), .callee_identity, .loaded, .neutral);
                },
                .table => {
                    const ft = table_mod.Table.fromHeader(fv.asHeap());
                    self.stampProv(try self.emit(.{ .op = .guard_table, .a = rload, .aux = metaAux(ft) | GUARD_TABLE_ALLOW_GRID }), .field_type, .loaded, .neutral);
                },
                .string => {
                    self.stampProv(try self.emit(.{ .op = .guard_string, .a = rload }), .field_type, .loaded, .neutral);
                },
                .native => {},
                else => return self.abort(.nyi_opcode),
            }
        } else if (!fv.isBool()) {
            try self.guardNum(rload, fv, .field_type, .loaded);
        }
    }

    /// Shared recorder core for `itern` (`next` lane) and direct `next(t[, ctrl])`.
    /// - Dense packed-scalar array steps (`ctrl` in `0..asize-1`, `t[ctrl+1] ~= nil`)
    ///   reuse `arrayGetShape` for full `ipairs`-speed hoisted unboxed loads.
    /// - Hash-part steps, sparse arrays, `ctrl == nil`, and EOF emit `tnext` +
    ///   typed `kvload` projections (omitting value load/guard when `want < 2`).
    fn recNextStep(
        self: *RecordingSession,
        callee_slot: u16,
        tab_slot: u16,
        ctrl_slot_opt: ?u16,
        dst_base: u16,
        want: u16,
        regs: RegWindow,
    ) !void {
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);

        // Fail closed on pending stores to the same table or unsupported store ops.
        for (self.pending_stores.items) |ps| {
            switch (ps.op) {
                .ustore => continue,
                .astore, .hstore => {
                    if (ps.storedTo(vtab.asHeap())) return self.abort(.store_after_load);
                },
                else => return self.abort(.store_after_load),
            }
        }

        const vctrl = if (ctrl_slot_opt) |cs| regs.get(cs) else Value.nil();
        const ctrl_ok = vctrl.isNil() or vctrl.isInt() or vctrl.isFloat() or vctrl.isBool() or
            (vctrl.isHeap() and switch (vctrl.heapType()) {
                .string, .table, .function => true,
                else => false,
            });
        if (!ctrl_ok) return self.abort(.bad_type);

        // Observe the step without mutating `tbl.hash.iter_pos` or allocating.
        var peek_pair: [2]Value = .{ Value.nil(), Value.nil() };
        const saved_pos = tbl.hash.iter_pos;
        const peek_res = @import("table_runtime.zig").tnextStep(&peek_pair, vtab.asHeap(), vctrl);
        tbl.hash.iter_pos = saved_pos;
        if (peek_res == 0) return self.abort(.itern_next);

        // Dense packed-scalar array fast path: identical speed to `ipairs`.
        if (peek_res > 1 and self.pending_stores.items.len == 0 and ctrl_slot_opt != null and
            vctrl.isInt() and arr.ArrayPart.inArray(vctrl.asInt(), tbl.array.asize) and
            tbl.array.lane != .value and tbl.array.lane != .grid)
        {
            const pair: *const [2]Value = @ptrFromInt(peek_res);
            const j: i64 = vctrl.asInt() +% 1;
            if (pair[0].isInt() and pair[0].asInt() == j) {
                try self.guardBuiltinCallee(callee_slot, .next);
                const rctrl = try self.refOf(ctrl_slot_opt.?);
                try self.guard(rctrl, .guard_int, .operand_type, .a2);
                const k0 = try self.konst(Value.int(0));
                const neg_cmp = try self.emit(.{ .op = .lt, .a = rctrl, .b = k0, .ty = .boolean });
                self.stampProv(try self.emit(.{ .op = .guard_false, .a = neg_cmp }), .bounds, .a2, .neutral);
                const k1 = try self.konst(Value.int(1));
                const rj = try self.emit(.{ .op = .add, .a = rctrl, .b = k1, .ty = .int });
                var val_ref: ?Ref = null;
                try self.arrayGetShape(regs, .{
                    .dst = dst_base,
                    .tab = tab_slot,
                    .key = .{ .reg = ctrl_slot_opt.? },
                    .key_in = Value.int(j),
                    .key_ref = rj,
                    .tab_od = .a1,
                    .key_od = .a2,
                    .raw = true,
                    .out = &val_ref,
                });
                if (!self.active) return;
                const vref = val_ref orelse return self.abort(.bad_type);
                if (want >= 1) self.setReg(dst_base, rj);
                if (want >= 2) self.setReg(dst_base + 1, vref);
                var k: u16 = 2;
                while (k < want) : (k += 1) self.setReg(dst_base + k, try self.konst(Value.nil()));
                return;
            }
        }

        // Validate observed key/val types before emitting IR.
        var obs_key: Value = Value.nil();
        var obs_val: Value = Value.nil();
        if (peek_res > 1) {
            const pair: *const [2]Value = @ptrFromInt(peek_res);
            obs_key = pair[0];
            obs_val = pair[1];
            if (want >= 1 and !isRecordableNextVal(obs_key)) return self.abort(.nyi_opcode);
            if (want >= 2 and !isRecordableNextVal(obs_val)) return self.abort(.nyi_opcode);
        }

        try self.guardBuiltinCallee(callee_slot, .next);
        const rtab = try self.refOf(tab_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = metaAux(tbl) }), .container_type, .a1, .neutral);

        // Disambiguate any pending stores to distinct tables.
        for (self.pending_stores.items) |ps| {
            if (ps.op != .astore and ps.op != .hstore) continue;
            const addr = self.instrs.items[ps.aref];
            if (addr.a == rtab) return self.abort(.store_after_load);
            const cmp = try self.emit(.{ .op = .ne, .a = rtab, .b = addr.a, .ty = .boolean });
            self.stampProv(try self.emit(.{ .op = .guard_true, .a = cmp }), .alias_disambig, .none, .neutral);
        }

        var rctrl: Ref = if (ctrl_slot_opt) |cs| try self.refOf(cs) else try self.konst(Value.nil());
        if (vctrl.isNil() or vctrl.isBool()) {
            if (vctrl.isNil() or !self.boolTyped(rctrl)) {
                if (try self.pinPrim(rctrl, vctrl, .a2)) |k| {
                    rctrl = k;
                } else if (self.konstValueOf(rctrl) == null) {
                    return self.abort(.bad_type);
                }
            }
        } else if (vctrl.isNumber()) {
            try self.guardNum(rctrl, vctrl, .operand_type, .a2);
        } else if (vctrl.isHeap()) {
            if (self.konstValueOf(rctrl) == null) {
                switch (vctrl.heapType()) {
                    .string => if (!self.isProvenStringRef(rctrl))
                        self.stampProv(try self.emit(.{ .op = .guard_string, .a = rctrl }), .operand_type, .a2, .neutral),
                    .table => self.stampProv(try self.emit(.{ .op = .guard_table, .a = rctrl, .aux = metaAux(table_mod.Table.fromHeader(vctrl.asHeap())) | GUARD_TABLE_ALLOW_GRID }), .operand_type, .a2, .neutral),
                    .function => {
                        const cl = function.Closure.fromHeader(vctrl.asHeap());
                        self.stampProv(try self.emit(.{ .op = .guard_func, .a = rctrl, .aux = @bitCast(cl.proto.id) }), .operand_type, .a2, .neutral);
                    },
                    else => return self.abort(.bad_type),
                }
            }
        }

        if (peek_res == 1) {
            const eof_ref = try self.emit(.{ .op = .tnext, .a = rtab, .b = rctrl, .aux = 1, .ty = .nil });
            self.stampProv(eof_ref, .present, .a1, .neutral);
            const knil = try self.konst(Value.nil());
            var k: u16 = 0;
            while (k < want) : (k += 1) self.setReg(dst_base + k, knil);
            return;
        }

        const rpair = try self.emit(.{ .op = .tnext, .a = rtab, .b = rctrl, .aux = 0, .ty = .int });
        self.stampProv(rpair, .present, .a1, .neutral);
        var rkey: Ref = 0;
        var rval: Ref = 0;
        if (want >= 1) {
            rkey = try self.emit(.{ .op = .kvload, .a = rpair, .b = 0, .ty = obsTypeOf(obs_key) });
            self.stampProv(rkey, .field_type, .loaded, .neutral);
            try self.pinKvLoaded(rkey, obs_key);
        }
        if (want >= 2) {
            rval = try self.emit(.{ .op = .kvload, .a = rpair, .b = 1, .ty = obsTypeOf(obs_val) });
            self.stampProv(rval, .field_type, .loaded, .neutral);
            try self.pinKvLoaded(rval, obs_val);
        }
        if (want >= 1) self.setReg(dst_base, rkey);
        if (want >= 2) self.setReg(dst_base + 1, rval);
        var k: u16 = 2;
        while (k < want) : (k += 1) self.setReg(dst_base + k, try self.konst(Value.nil()));
    }

    /// Record `getmetatable(v)`:
    /// - table with no metatable → `guard_table(v, 0)` + `konst(nil)`.
    /// - table with metatable lacking `__metatable` → `guard_table(v, ANY_META)`,
    ///   `load_meta(v)`, pending-store alias check, `guard_absent(mt, "__metatable")`,
    ///   result `mt`.
    /// - number / nil / bool / closure / recorded native (types that never carry a
    ///   metatable in mahina) → type pin + `konst(nil)`.
    /// - strings, files, or protected metatables (`__metatable ~= nil`) abort so
    ///   tier-0 runs `bGetMetatable`.
    pub fn recBGetMetatable(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const arg_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const argv = regs.get(arg_slot);

        if (isTableValue(argv)) {
            const tbl = table_mod.Table.fromHeader(argv.asHeap());
            if (tbl.metatable) |mt| {
                const key_ref = (try self.foldInternedStr("__metatable")) orelse return self.abort(.has_metatable);
                if (!mt.get(self.konstValueOf(key_ref).?).isNil()) return self.abort(.has_metatable);
                try self.guardBuiltinCallee(instr.a, .getmetatable);
                const arg_ref = try self.refOf(arg_slot);
                self.stampProv(try self.emit(.{ .op = .guard_table, .a = arg_ref, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_ALLOW_GRID }), .container_type, .a1, .neutral);
                const rmt = try self.emit(.{ .op = .load_meta, .a = arg_ref, .ty = .heap });
                self.stampProv(rmt, .metamethod, .a1, .neutral);
                switch (try self.forwardHashLoadRef(rmt, key_ref, &mt.header)) {
                    .miss => {},
                    .hit => return self.abort(.store_fwd_ambiguity),
                    .stopped => return,
                }
                self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rmt, .b = key_ref }), .metamethod, .a1, .neutral);
                if (instr.c == 1) self.setReg(instr.a, rmt);
            } else {
                try self.guardBuiltinCallee(instr.a, .getmetatable);
                const arg_ref = try self.refOf(arg_slot);
                self.stampProv(try self.emit(.{ .op = .guard_table, .a = arg_ref, .aux = GUARD_TABLE_ALLOW_GRID }), .container_type, .a1, .neutral);
                if (instr.c == 1) self.setReg(instr.a, try self.konst(Value.nil()));
            }
            return;
        }

        // Strings and files carry shared/type metatables; everything else is
        // metatable-free in mahina (`Vm.metatableOf` returns null).
        if (argv.isHeap()) {
            const ht = argv.heapType();
            if (ht != .function and ht != .native) return self.abort(.bad_type);
        }
        try self.guardBuiltinCallee(instr.a, .getmetatable);
        const arg_ref = try self.refOf(arg_slot);
        if (self.konstValueOf(arg_ref) == null) {
            if (argv.isNumber()) {
                try self.guardNum(arg_ref, argv, .operand_type, .a1);
            } else if ((try self.pinPrim(arg_ref, argv, .a1)) != null or self.boolTyped(arg_ref)) {
                // Value-specialized nil/bool or proven bool producer.
            } else if (argv.isHeap()) {
                try self.pinHeapTypeOf(arg_slot, arg_ref, argv);
            } else return self.abort(.bad_type);
        }
        if (!self.active) return;
        if (instr.c == 1) self.setReg(instr.a, try self.konst(Value.nil()));
    }

    /// Record `math.deg(x)` / `math.rad(x)` as a single float `mul` by the
    /// exact comptime scale factor (`180 / pi` or `pi / 180`).
    pub fn recMathScale(self: *RecordingSession, instr: Instr, regs: RegWindow, rb: function.RecordedBuiltin, factor: f64) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const arg_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const arg = regs.get(arg_slot);
        if (!arg.isInt() and !arg.isFloat()) return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, rb);
        const arg_ref = try self.refOf(arg_slot);
        try self.guard(arg_ref, if (arg.isFloat()) .guard_float else .guard_int, .operand_type, .a1);
        const k = try self.konst(Value.float(factor));
        const r = try self.emit(.{ .op = .mul, .a = arg_ref, .b = k, .ty = .float });
        if (instr.c == 1) self.setReg(instr.a, r);
    }

    /// Record `math.tointeger(x)`:
    /// - int → identity (`guard_int` + reuse ref).
    /// - exact in-range integral float → `guard_float` + `int_of_float` (side-exits
    ///   if a later iteration supplies a fractional / out-of-range / NaN float).
    /// - konst non-integral float → folds to `nil`.
    /// - non-number scalar/heap → type pin + `konst(nil)`.
    /// - non-konst non-integral float → aborts `.bad_type` (tier-0 returns `nil`).
    pub fn recMathToInteger(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const arg_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const argv = regs.get(arg_slot);

        if (argv.isInt()) {
            try self.guardBuiltinCallee(instr.a, .tointeger);
            const arg_ref = try self.refOf(arg_slot);
            try self.guard(arg_ref, .guard_int, .operand_type, .a1);
            if (instr.c == 1) self.setReg(instr.a, arg_ref);
            return;
        }
        if (argv.isFloat()) {
            try self.guardBuiltinCallee(instr.a, .tointeger);
            const arg_ref = try self.refOf(arg_slot);
            if (value.floatAsExactInt(argv.asFloat()) != null) {
                try self.guard(arg_ref, .guard_float, .operand_type, .a1);
                const r = try self.emit(.{ .op = .int_of_float, .a = arg_ref, .ty = .int });
                if (instr.c == 1) self.setReg(instr.a, r);
            } else if (self.konstValueOf(arg_ref) != null) {
                if (instr.c == 1) self.setReg(instr.a, try self.konst(Value.nil()));
            } else {
                return self.abort(.bad_type);
            }
            return;
        }

        try self.guardBuiltinCallee(instr.a, .tointeger);
        const arg_ref = try self.refOf(arg_slot);
        if (self.konstValueOf(arg_ref) == null) {
            if ((try self.pinPrim(arg_ref, argv, .a1)) != null or self.boolTyped(arg_ref)) {
                // Value-specialized nil/bool or proven bool producer.
            } else if (argv.isHeap()) {
                try self.pinHeapTypeOf(arg_slot, arg_ref, argv);
            } else return self.abort(.bad_type);
        }
        if (!self.active) return;
        if (instr.c == 1) self.setReg(instr.a, try self.konst(Value.nil()));
    }

    /// Record `os.difftime(t2, t1)` — pure `@as(f64, @floatFromInt(t2)) - @floatFromInt(t1)`.
    /// Both inputs must be integers or exact in-range integral floats (matching
    /// `Vm.intArg`). Promotes `t2` to `.float` via `add(i_t2, 0.0)` (exact for
    /// every `i64` because `@floatFromInt` never yields `-0.0`) so `sub` satisfies
    /// the ≥1-float-operand invariant of `nativegen_prove`.
    pub fn recOsDifftime(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 2) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const s2: u16 = @intCast(@as(usize, instr.a) + 1);
        const s1: u16 = @intCast(@as(usize, instr.a) + 2);
        const v2 = regs.get(s2);
        const v1 = regs.get(s1);
        const ok2 = v2.isInt() or (v2.isFloat() and value.floatAsExactInt(v2.asFloat()) != null);
        const ok1 = v1.isInt() or (v1.isFloat() and value.floatAsExactInt(v1.asFloat()) != null);
        if (!ok2 or !ok1) return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, .difftime);
        var r2 = try self.refOf(s2);
        if (v2.isInt()) {
            try self.guard(r2, .guard_int, .operand_type, .a1);
        } else {
            try self.guard(r2, .guard_float, .operand_type, .a1);
            r2 = try self.emit(.{ .op = .int_of_float, .a = r2, .ty = .int });
        }
        var r1 = try self.refOf(s1);
        if (v1.isInt()) {
            try self.guard(r1, .guard_int, .operand_type, .a2);
        } else {
            try self.guard(r1, .guard_float, .operand_type, .a2);
            r1 = try self.emit(.{ .op = .int_of_float, .a = r1, .ty = .int });
        }
        const kzero = try self.konst(Value.float(0.0));
        const f2 = try self.emit(.{ .op = .add, .a = r2, .b = kzero, .ty = .float });
        const diff = try self.emit(.{ .op = .sub, .a = f2, .b = r1, .ty = .float });
        if (instr.c == 1) self.setReg(instr.a, diff);
    }

    /// Record `math.log(x [, base])`:
    /// - 1-arg or nil 2nd arg → `flog(x)` (`fmath.logRuntime`).
    /// - 2-arg numeric `base` → `flogb(x, base)` (`fmath.logBaseRuntime`).
    pub fn recMathLog(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const s0: u16 = @intCast(@as(usize, instr.a) + 1);
        const v0 = regs.get(s0);
        if (!v0.isInt() and !v0.isFloat()) return self.abort(.bad_type);

        if (instr.b >= 2) {
            const s1: u16 = @intCast(@as(usize, instr.a) + 2);
            const v1 = regs.get(s1);
            if (v1.isNil()) {
                try self.guardBuiltinCallee(instr.a, .log);
                const r0 = try self.refOf(s0);
                try self.guard(r0, if (v0.isFloat()) .guard_float else .guard_int, .operand_type, .a1);
                const r1 = try self.refOf(s1);
                if (self.konstValueOf(r1) == null) {
                    if ((try self.pinPrim(r1, v1, .a2)) == null) return self.abort(.bad_type);
                }
                const r = try self.emit(.{ .op = .flog, .a = r0, .ty = .float });
                if (instr.c == 1) self.setReg(instr.a, r);
                return;
            }
            if (!v1.isInt() and !v1.isFloat()) return self.abort(.bad_type);
            try self.guardBuiltinCallee(instr.a, .log);
            const r0 = try self.refOf(s0);
            const r1 = try self.refOf(s1);
            try self.guard(r0, if (v0.isFloat()) .guard_float else .guard_int, .operand_type, .a1);
            try self.guard(r1, if (v1.isFloat()) .guard_float else .guard_int, .operand_type, .a2);
            const r = try self.emit(.{ .op = .flogb, .a = r0, .b = r1, .ty = .float });
            if (instr.c == 1) self.setReg(instr.a, r);
            return;
        }

        try self.guardBuiltinCallee(instr.a, .log);
        const r0 = try self.refOf(s0);
        try self.guard(r0, if (v0.isFloat()) .guard_float else .guard_int, .operand_type, .a1);
        const r = try self.emit(.{ .op = .flog, .a = r0, .ty = .float });
        if (instr.c == 1) self.setReg(instr.a, r);
    }

    /// Record `math.atan(y [, x])` as `fatan2(y, x)` (`fmath.atan2Runtime`),
    /// defaulting an omitted or `nil` second argument to `konst(1.0)`.
    pub fn recMathAtan(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const s0: u16 = @intCast(@as(usize, instr.a) + 1);
        const v0 = regs.get(s0);
        if (!v0.isInt() and !v0.isFloat()) return self.abort(.bad_type);

        if (instr.b >= 2) {
            const s1: u16 = @intCast(@as(usize, instr.a) + 2);
            const v1 = regs.get(s1);
            if (v1.isNil()) {
                try self.guardBuiltinCallee(instr.a, .atan);
                const r0 = try self.refOf(s0);
                try self.guard(r0, if (v0.isFloat()) .guard_float else .guard_int, .operand_type, .a1);
                const r1 = try self.refOf(s1);
                if (self.konstValueOf(r1) == null) {
                    if ((try self.pinPrim(r1, v1, .a2)) == null) return self.abort(.bad_type);
                }
                const k1 = try self.konst(Value.float(1.0));
                const r = try self.emit(.{ .op = .fatan2, .a = r0, .b = k1, .ty = .float });
                if (instr.c == 1) self.setReg(instr.a, r);
                return;
            }
            if (!v1.isInt() and !v1.isFloat()) return self.abort(.bad_type);
            try self.guardBuiltinCallee(instr.a, .atan);
            const r0 = try self.refOf(s0);
            const r1 = try self.refOf(s1);
            try self.guard(r0, if (v0.isFloat()) .guard_float else .guard_int, .operand_type, .a1);
            try self.guard(r1, if (v1.isFloat()) .guard_float else .guard_int, .operand_type, .a2);
            const r = try self.emit(.{ .op = .fatan2, .a = r0, .b = r1, .ty = .float });
            if (instr.c == 1) self.setReg(instr.a, r);
            return;
        }

        try self.guardBuiltinCallee(instr.a, .atan);
        const r0 = try self.refOf(s0);
        try self.guard(r0, if (v0.isFloat()) .guard_float else .guard_int, .operand_type, .a1);
        const k1 = try self.konst(Value.float(1.0));
        const r = try self.emit(.{ .op = .fatan2, .a = r0, .b = k1, .ty = .float });
        if (instr.c == 1) self.setReg(instr.a, r);
    }

    /// Record `math.fmod(x, y)` as `rem` (`ty = .int` for int×int, `ty = .float`
    /// when at least one operand is float). Matches `stdlib/math.zig:mFmod`.
    pub fn recMathFmod(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 2) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const s0: u16 = @intCast(@as(usize, instr.a) + 1);
        const s1: u16 = @intCast(@as(usize, instr.a) + 2);
        const v0 = regs.get(s0);
        const v1 = regs.get(s1);
        if ((!v0.isInt() and !v0.isFloat()) or (!v1.isInt() and !v1.isFloat())) return self.abort(.bad_type);
        const is_int = v0.isInt() and v1.isInt();
        if (is_int and v1.asInt() == 0) return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, .fmod);
        const r0 = try self.refOf(s0);
        const r1 = try self.refOf(s1);
        try self.guard(r0, if (v0.isFloat()) .guard_float else .guard_int, .operand_type, .a1);
        try self.guard(r1, if (v1.isFloat()) .guard_float else .guard_int, .operand_type, .a2);
        const r = try self.emit(.{ .op = .rem, .a = r0, .b = r1, .ty = if (is_int) .int else .float });
        if (instr.c == 1) self.setReg(instr.a, r);
    }

    /// Record `math.ult(m, n)` as `ult` (unsigned 64-bit integer `<` → bool).
    /// Accepts integers or exact in-range integral floats (matching `Vm.intArg`).
    pub fn recMathUlt(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 2) return self.abort(.cross_frame);
        if (instr.c > 1) return self.abort(.cross_frame);
        const s0: u16 = @intCast(@as(usize, instr.a) + 1);
        const s1: u16 = @intCast(@as(usize, instr.a) + 2);
        const v0 = regs.get(s0);
        const v1 = regs.get(s1);
        const ok0 = v0.isInt() or (v0.isFloat() and value.floatAsExactInt(v0.asFloat()) != null);
        const ok1 = v1.isInt() or (v1.isFloat() and value.floatAsExactInt(v1.asFloat()) != null);
        if (!ok0 or !ok1) return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, .ult);
        var r0 = try self.refOf(s0);
        if (v0.isInt()) {
            try self.guard(r0, .guard_int, .operand_type, .a1);
        } else {
            try self.guard(r0, .guard_float, .operand_type, .a1);
            r0 = try self.emit(.{ .op = .int_of_float, .a = r0, .ty = .int });
        }
        var r1 = try self.refOf(s1);
        if (v1.isInt()) {
            try self.guard(r1, .guard_int, .operand_type, .a2);
        } else {
            try self.guard(r1, .guard_float, .operand_type, .a2);
            r1 = try self.emit(.{ .op = .int_of_float, .a = r1, .ty = .int });
        }
        const r = try self.emit(.{ .op = .ult, .a = r0, .b = r1, .ty = .boolean });
        if (instr.c == 1) self.setReg(instr.a, r);
    }

    /// Record `math.modf(x)` → `(ip, fp)` (both floats, nil-padded past 2).
    /// Integer inputs promote without any callout (`add(x, 0.0, .float)` + `0.0`);
    /// float inputs emit `ftrunc(x)` (and `fmodf_frac(x)` only when `c >= 2`).
    pub fn recMathModf(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        const s0: u16 = @intCast(@as(usize, instr.a) + 1);
        const v0 = regs.get(s0);
        if (!v0.isNumber()) return self.abort(.bad_type);
        try self.guardBuiltinCallee(instr.a, .modf);
        const r0 = try self.refOf(s0);
        try self.guardNum(r0, v0, .operand_type, .a1);
        if (instr.c == 0) return;

        var ip_ref: Ref = undefined;
        var fp_ref: ?Ref = null;
        if (v0.isInt()) {
            const k0 = try self.konst(Value.float(0.0));
            ip_ref = try self.emit(.{ .op = .add, .a = r0, .b = k0, .ty = .float });
            if (instr.c >= 2) fp_ref = k0;
        } else {
            ip_ref = try self.emit(.{ .op = .ftrunc, .a = r0, .ty = .float });
            if (instr.c >= 2) fp_ref = try self.emit(.{ .op = .fmodf_frac, .a = r0, .ty = .float });
        }
        self.setReg(instr.a, ip_ref);
        if (instr.c >= 2) self.setReg(instr.a + 1, fp_ref.?);
        var k: u16 = 2;
        while (k < instr.c) : (k += 1) {
            self.setReg(instr.a + k, try self.konst(Value.nil()));
        }
    }

    fn canPromotePrecise(self: *const RecordingSession) bool {
        return self.kind == .root and self.inline_depth == 0 and self.pending_link_close == null and
            trace_code.anchorKind(self.anchor.pc) == .loop;
    }

    fn pinAnyValRef(self: *RecordingSession, op_src: Operand, v: Value, od: OperandDesig) !?Ref {
        var r = try self.operandRef(op_src);
        if (v.isNil() or v.isBool()) {
            if (v.isNil() or !self.boolTyped(r)) {
                if (try self.pinPrim(r, v, od)) |k| {
                    r = k;
                } else if (self.konstValueOf(r) == null) {
                    return null;
                }
            }
            return r;
        }
        if (v.isNumber()) {
            try self.guardNum(r, v, .operand_type, od);
            return r;
        }
        if (v.isHeap()) {
            if (self.konstValueOf(r) == null) {
                switch (v.heapType()) {
                    .string => if (!self.isProvenStringRef(r))
                        self.stampProv(try self.emit(.{ .op = .guard_string, .a = r }), .operand_type, od, .neutral),
                    .table => {
                        self.stampProv(try self.emit(.{ .op = .guard_table, .a = r, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_ALLOW_GRID }), .operand_type, od, .neutral);
                    },
                    .function => {
                        const cl = function.Closure.fromHeader(v.asHeap());
                        self.stampProv(try self.emit(.{ .op = .guard_func, .a = r, .aux = @bitCast(cl.proto.id) }), .operand_type, od, .neutral);
                    },
                    .native => {
                        const nat = function.Native.fromHeader(v.asHeap());
                        if (nat.recorded) |rb| {
                            if (!self.guarded_refs.contains(r)) {
                                const gref = try self.emit(.{ .op = .guard_builtin, .a = r, .aux = @intFromEnum(rb) });
                                try self.guarded_refs.put(self.gpa, r, @intCast(gref));
                                self.stampProv(gref, .callee_pure, od, .neutral);
                            }
                        } else return null;
                    },
                    else => return null,
                }
            }
            return r;
        }
        return null;
    }

    /// Pin the `n` operands `R[first ..]` (`pinAnyValRef`) and return their
    /// refs, valid until the next call. Null when one cannot be pinned.
    ///
    /// Doc 89 §6.17 P0: a bytecode that stores a run of operands pins them
    /// all here, before its first effect. A pin can emit a guard, and a
    /// guard exits through the bytecode's boundary record, so tier 0 runs the
    /// whole bytecode again: after a `tnew` that replays the allocation, and
    /// the abandoned table has taken an object id `tostring` shows.
    fn pinOperandRun(self: *RecordingSession, first: usize, n: usize, regs: RegWindow) !?[]const Ref {
        self.pin_scratch.clearRetainingCapacity();
        try self.pin_scratch.ensureTotalCapacity(self.gpa, n);
        for (0..n) |idx| {
            const slot: u16 = @intCast(first + idx);
            const r = (try self.pinAnyValRef(.{ .reg = slot }, regs.get(slot), .none)) orelse return null;
            self.pin_scratch.appendAssumeCapacity(r);
        }
        return self.pin_scratch.items;
    }

    /// Doc 45 D3/D5: record a general table store `t[k] = v` via `IrOp.tset` in
    /// precise mode (handling growth, lane widening, hash inserts, heap values,
    /// and nil deletes). Promotes loop roots via `.needs_precise` when ordinary
    /// mode hits a structurally unrecordable store shape.
    fn recPreciseTset(self: *RecordingSession, regs: RegWindow, f: SetFrame, fallback_abort: AbortReason) RecordError!void {
        const vtab = frameTabValue(regs, f.tab, f.tab_in);
        const vkey = operandValue(regs, f.key);
        const vval = regs.get(f.val);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(fallback_abort);
        if (!f.own_global and self.globalsStoreBars(vtab)) return self.abort(.aliased_input);
        if (vkey.isNil() or (vkey.isFloat() and std.math.isNan(vkey.asFloat()))) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        if (tbl.isReadonly()) return self.abort(.readonly_table);
        var ni_key_ref: ?Ref = null;
        if (tbl.metatable) |mt| {
            if (!f.raw) {
                const kref = (try self.foldInternedStr("__newindex")) orelse return self.abort(fallback_abort);
                if (!mt.get(self.konstValueOf(kref).?).isNil()) return self.abort(fallback_abort);
                ni_key_ref = kref;
            }
        }
        if (!isRecordableNextVal(vkey)) return self.abort(fallback_abort);
        if (!vval.isNil() and !isRecordableNextVal(vval)) return self.abort(fallback_abort);
        if (self.kind == .glue) return self.abort(fallback_abort);
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(fallback_abort);
        }
        const rtab = try self.frameTabRef(f.tab, f.tab_in);
        if (ni_key_ref) |kref| {
            const aux: i32 = GUARD_TABLE_WRITABLE | GUARD_TABLE_ANY_META;
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = aux }), .container_type, f.tab_od, .neutral);
            const rmt = try self.emit(.{ .op = .load_meta, .a = rtab, .ty = .heap });
            self.stampProv(rmt, .container_type, f.tab_od, .neutral);
            self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rmt, .b = kref }), .present, f.tab_od, .neutral);
        } else {
            const aux: i32 = GUARD_TABLE_WRITABLE | (if (f.raw) GUARD_TABLE_ANY_META else 0);
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = aux }), .container_type, f.tab_od, .neutral);
        }
        const rkey = (try self.pinAnyValRef(f.key, vkey, f.key_od)) orelse return self.abort(.bad_type);
        const rval = (try self.pinAnyValRef(.{ .reg = f.val }, vval, f.val_od)) orelse return self.abort(.bad_type);
        if (!f.own_global and isStringKey(vkey)) {
            const konst_key: ?Value = if (self.instrs.items[@intCast(rkey)].op == .konst) vkey else null;
            if (!try self.storeClearOfGlobalSeeds(rtab, vtab, konst_key)) return;
        }
        _ = try self.emit(.{ .op = .tset, .a = rtab, .b = rkey, .aux = @intCast(rval) });
    }

    /// Record `set_list` (`{ e1, e2, ... }`): stores `R[a..a+b-1]` into table
    /// `R[c]` starting at 1-based integer key `instr.aux` via precise `tset`.
    pub fn recSetList(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (self.kind == .glue) return self.abort(.nyi_opcode);
        if (instr.b == bytecode.all_results) return self.abort(.cross_frame);
        const n: usize = instr.b;
        const vtab = regs.get(instr.c);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        if (tbl.isReadonly()) return self.abort(.readonly_table);
        if (tbl.metatable != null) return self.abort(.has_metatable);
        var idx: usize = 0;
        while (idx < n) : (idx += 1) {
            const v = regs.get(@intCast(@as(usize, instr.a) + idx));
            if (!v.isNil() and !isRecordableNextVal(v)) return self.abort(.bad_type);
        }
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(.nyi_opcode);
        }
        const rtab = try self.refOf(instr.c);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_WRITABLE }), .container_type, .c, .neutral);
        const rvals = (try self.pinOperandRun(instr.a, n, regs)) orelse return self.abort(.bad_type);
        comptime std.debug.assert(gc.stage_max >= bytecode.set_list_batch and gc.stage_max >= gc.fmt_max);
        if (n > 0 and n <= gc.stage_max and instr.aux >= 1) {
            for (rvals, 0..) |rval, vi| {
                _ = try self.emit(.{ .op = .sfmt_arg, .a = rval, .b = @intCast(vi) });
            }
            _ = try self.emit(.{ .op = .tset_run, .a = rtab, .b = @intCast(n), .aux = instr.aux });
        } else {
            const k0: i64 = instr.aux;
            for (rvals, 0..) |rval, vi| {
                const rkey = try self.konst(Value.int(k0 + @as(i64, @intCast(vi))));
                _ = try self.emit(.{ .op = .tset, .a = rtab, .b = rkey, .aux = @intCast(rval) });
            }
        }
    }

    /// Record `table.pack(...)`: allocates 1 fresh table (`tnew`, budget = 1),
    /// stores each argument at `1..n` via `tset`, and sets `t.n = n`.
    pub fn recTablePack(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (self.kind == .glue) return self.abort(.nyi_opcode);
        const n_key_ref = (try self.foldInternedStr("n")) orelse return self.abort(.host_barrier);
        var idx: usize = 0;
        while (idx < instr.b) : (idx += 1) {
            const av = regs.get(@intCast(@as(usize, instr.a) + 1 + idx));
            if (!av.isNil() and !isRecordableNextVal(av)) return self.abort(.bad_type);
        }
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(.host_barrier);
        }
        try self.guardBuiltinCallee(instr.a, .table_pack);
        const rvals = (try self.pinOperandRun(@as(usize, instr.a) + 1, instr.b, regs)) orelse return self.abort(.bad_type);
        const rtab = try self.emitAlloc(.{ .op = .tnew, .ty = .heap });
        for (rvals, 0..) |rval, vi| {
            const rkey = try self.konst(Value.int(@intCast(vi + 1)));
            _ = try self.emit(.{ .op = .tset, .a = rtab, .b = rkey, .aux = @intCast(rval) });
        }
        const rn = try self.konst(Value.int(@intCast(instr.b)));
        _ = try self.emit(.{ .op = .tset, .a = rtab, .b = n_key_ref, .aux = @intCast(rn) });
        if (instr.c >= 1) self.setReg(instr.a, rtab);
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `table.clone(t)`: shallow clone via `tclone` (budget = 1).
    pub fn recTableClone(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        if (self.kind == .glue) return self.abort(.nyi_opcode);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        var mm_key_ref: ?Ref = null;
        if (tbl.metatable) |mt| {
            const kref = (try self.foldInternedStr("__metatable")) orelse return self.abort(.has_metatable);
            if (!mt.get(self.konstValueOf(kref).?).isNil()) return self.abort(.has_metatable);
            mm_key_ref = kref;
        }
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(.host_barrier);
        }
        try self.guardBuiltinCallee(instr.a, .table_clone);
        const rtab = try self.refOf(tab_slot);
        if (mm_key_ref) |kref| {
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_ANY_META }), .container_type, .a1, .neutral);
            const rmt = try self.emit(.{ .op = .load_meta, .a = rtab, .ty = .heap });
            self.stampProv(rmt, .container_type, .a1, .neutral);
            self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rmt, .b = kref }), .present, .a1, .neutral);
        } else {
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = 0 }), .container_type, .a1, .neutral);
        }
        const rcopy = try self.emitAlloc(.{ .op = .tclone, .a = rtab, .ty = .heap });
        if (instr.c >= 1) self.setReg(instr.a, rcopy);
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `table.freeze(t)`: sets `GcFlags.readonly` via `tfreeze` and returns `t`.
    pub fn recTableFreeze(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        if (self.kind == .glue) return self.abort(.nyi_opcode);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        if (tbl.isReadonly()) return self.abort(.readonly_table);
        var mm_key_ref: ?Ref = null;
        if (tbl.metatable) |mt| {
            const kref = (try self.foldInternedStr("__metatable")) orelse return self.abort(.has_metatable);
            if (!mt.get(self.konstValueOf(kref).?).isNil()) return self.abort(.has_metatable);
            mm_key_ref = kref;
        }
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(.host_barrier);
        }
        try self.guardBuiltinCallee(instr.a, .table_freeze);
        const rtab = try self.refOf(tab_slot);
        if (mm_key_ref) |kref| {
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_WRITABLE | GUARD_TABLE_ANY_META }), .container_type, .a1, .neutral);
            const rmt = try self.emit(.{ .op = .load_meta, .a = rtab, .ty = .heap });
            self.stampProv(rmt, .container_type, .a1, .neutral);
            self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rmt, .b = kref }), .present, .a1, .neutral);
        } else {
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_WRITABLE }), .container_type, .a1, .neutral);
        }
        _ = try self.emit(.{ .op = .tfreeze, .a = rtab });
        if (instr.c >= 1) self.setReg(instr.a, rtab);
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `setmetatable(t, mt)`: sets `t.metatable` inline via `tsetmt` and returns `t`.
    pub fn recBSetMetatable(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 2) return self.abort(.cross_frame);
        if (self.kind == .glue) return self.abort(.nyi_opcode);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const mt_slot: u16 = @intCast(@as(usize, instr.a) + 2);
        const vtab = regs.get(tab_slot);
        const vmt = regs.get(mt_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        if (tbl.isReadonly()) return self.abort(.readonly_table);
        const mt_is_nil = vmt.isNil();
        if (!mt_is_nil) {
            if (!vmt.isHeap() or vmt.heapType() != .table) return self.abort(.bad_type);
            if (table_mod.Table.fromHeader(vmt.asHeap()).array.isGrid()) return self.abort(.bad_type);
        }
        var mm_key_ref: ?Ref = null;
        if (tbl.metatable) |cur| {
            const kref = (try self.foldInternedStr("__metatable")) orelse return self.abort(.has_metatable);
            if (!cur.get(self.konstValueOf(kref).?).isNil()) return self.abort(.has_metatable);
            mm_key_ref = kref;
        }
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(.host_barrier);
        }
        try self.guardBuiltinCallee(instr.a, .setmetatable);
        const rtab = try self.refOf(tab_slot);
        if (mm_key_ref) |kref| {
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_WRITABLE | GUARD_TABLE_ANY_META }), .container_type, .a1, .neutral);
            const rcur = try self.emit(.{ .op = .load_meta, .a = rtab, .ty = .heap });
            self.stampProv(rcur, .container_type, .a1, .neutral);
            self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rcur, .b = kref }), .present, .a1, .neutral);
        } else {
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_WRITABLE }), .container_type, .a1, .neutral);
        }
        var rmt = try self.refOf(mt_slot);
        if (mt_is_nil) {
            rmt = (try self.pinPrim(rmt, vmt, .a2)) orelse return self.abort(.bad_type);
        } else {
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rmt, .aux = GUARD_TABLE_ANY_META }), .operand_type, .a2, .neutral);
        }
        _ = try self.emit(.{ .op = .tsetmt, .a = rtab, .b = rmt });
        if (instr.c >= 1) self.setReg(instr.a, rtab);
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `string.codes(s)`:
    /// - `c <= 1` (`sCodes1`): returns `@codes_iter` without allocating state.
    /// - `c >= 2` (`sCodesN`): precise-only `tnew` + `tset` state `{ [1]=s, [2]=0, [3]=0 }`,
    ///   returning `(@codes_iter, state, nil, ...)`.
    pub fn recBSCodes(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        const s_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        if (!isStringValue(regs.get(s_slot))) return self.abort(.bad_type);
        if (instr.c >= 2) {
            if (self.kind == .glue) return self.abort(.nyi_opcode);
            if (!self.precise) {
                if (self.canPromotePrecise()) return self.abort(.needs_precise);
                return self.abort(.host_barrier);
            }
        }
        try self.guardBuiltinCallee(instr.a, .codes);
        const rs = (try self.stringArgRef(s_slot, regs, .a1)) orelse return;
        const riter = (try self.recLibNativeSlot(.codes_iter)) orelse return;
        if (instr.c == 0) return;
        if (instr.c == 1) {
            self.setReg(instr.a, riter);
            return;
        }
        const rstate = try self.emitAlloc(.{ .op = .tnew, .ty = .heap });
        const k1 = try self.konst(Value.int(1));
        const k2 = try self.konst(Value.int(2));
        const k3 = try self.konst(Value.int(3));
        const k0 = try self.konst(Value.int(0));
        _ = try self.emit(.{ .op = .tset, .a = rstate, .b = k1, .aux = @intCast(rs) });
        _ = try self.emit(.{ .op = .tset, .a = rstate, .b = k2, .aux = @intCast(k0) });
        _ = try self.emit(.{ .op = .tset, .a = rstate, .b = k3, .aux = @intCast(k0) });
        self.setReg(instr.a, riter);
        self.setReg(instr.a + 1, rstate);
        var k: u16 = 2;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `string.gmatch(s, pat)`:
    /// - `c <= 1` (`sGmatch1`): returns `@gmatch_iter` without allocating state.
    /// - `c >= 2` (`sGmatchN`): precise-only `tnew` + `tset` state `{ [1]=s, [2]=pat, [3]=0 }`,
    ///   returning `(@gmatch_iter, state, nil, ...)`.
    pub fn recBSGmatch(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 2) return self.abort(.cross_frame);
        const s_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const pat_slot: u16 = @intCast(@as(usize, instr.a) + 2);
        if (!isStringValue(regs.get(s_slot)) or !isStringValue(regs.get(pat_slot))) return self.abort(.bad_type);
        if (instr.c >= 2) {
            if (self.kind == .glue) return self.abort(.nyi_opcode);
            if (!self.precise) {
                if (self.canPromotePrecise()) return self.abort(.needs_precise);
                return self.abort(.host_barrier);
            }
        }
        try self.guardBuiltinCallee(instr.a, .gmatch);
        const rs = (try self.stringArgRef(s_slot, regs, .a1)) orelse return;
        const rpat = (try self.stringArgRef(pat_slot, regs, .a2)) orelse return;
        const riter = (try self.recLibNativeSlot(.gmatch_iter)) orelse return;
        if (instr.c == 0) return;
        if (instr.c == 1) {
            self.setReg(instr.a, riter);
            return;
        }
        const rstate = try self.emitAlloc(.{ .op = .tnew, .ty = .heap });
        const k1 = try self.konst(Value.int(1));
        const k2 = try self.konst(Value.int(2));
        const k3 = try self.konst(Value.int(3));
        const k0 = try self.konst(Value.int(0));
        _ = try self.emit(.{ .op = .tset, .a = rstate, .b = k1, .aux = @intCast(rs) });
        _ = try self.emit(.{ .op = .tset, .a = rstate, .b = k2, .aux = @intCast(rpat) });
        _ = try self.emit(.{ .op = .tset, .a = rstate, .b = k3, .aux = @intCast(k0) });
        self.setReg(instr.a, riter);
        self.setReg(instr.a + 1, rstate);
        var k: u16 = 2;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `string.encode(s)` via precise-only `IrOp.sencode` (allocates 1 bytes object).
    pub fn recBSEncode(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        if (self.kind == .glue) return self.abort(.nyi_opcode);
        const s_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        if (!isStringValue(regs.get(s_slot))) return self.abort(.bad_type);
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(.host_barrier);
        }
        try self.guardBuiltinCallee(instr.a, .encode);
        const rs = (try self.stringArgRef(s_slot, regs, .a1)) orelse return;
        const r = try self.emitAlloc(.{ .op = .sencode, .a = rs, .ty = .heap });
        if (instr.c >= 1) self.setReg(instr.a, r);
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Pin a supplied mode by interned identity (or a nil guard), so a
    /// dynamic change cannot dispatch to the wrong UTF-8 validation policy.
    pub fn recBSDecode(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        const slot: u16 = @intCast(@as(usize, instr.a) + 1);
        if (Bytes.asBytes(regs.get(slot)) == null) return self.abort(.bad_type);
        try self.guardBuiltinCallee(instr.a, .decode);
        const buf = try self.refOf(slot);
        try self.guardBytes(buf, .a1);
        var replace = false;
        if (instr.b >= 2) {
            const mode_slot = slot + 1;
            const mode = regs.get(mode_slot);
            if (mode.isNil()) {
                _ = (try self.pinPrim(try self.refOf(mode_slot), mode, .a2)) orelse return self.abort(.bad_type);
            } else {
                const pin = (try self.patternArgPin(mode_slot, regs, .a2)) orelse return;
                replace = std.mem.eql(u8, pin.str.bytes(), "replace");
                if (!replace and !std.mem.eql(u8, pin.str.bytes(), "strict")) return self.abort(.bad_type);
            }
        }
        const r = try self.emitAlloc(.{ .op = .sdecode, .a = buf, .aux = @intFromBool(replace), .ty = .heap });
        if (instr.c >= 1) self.setReg(instr.a, r);
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `pcall(f, ...)` (`is_xpcall = false`) and `xpcall(f, msgh, ...)`
    /// (`is_xpcall = true`) on the non-error Lua-closure fast path (LuaJIT's
    /// `recff_pcall` / `recff_xpcall`):
    /// - Guard the builtin callee, `f` as a Lua closure (`guard_func`), and for
    ///   `xpcall` validate `msgh` is a function (closure or recorded builtin).
    /// - Inline `f` with `finish = .protect_ok` (when `c >= 1`), so normal
    ///   returns write `true` to `instr.a` and `f`'s results to `instr.a + 1..`.
    /// - Any runtime guard failure or error exits coarse before any side effect,
    ///   and tier-0 runs the real protected call and catches the error.
    pub fn recBProtectedCall(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto, comptime is_xpcall: bool) !void {
        const min_args: u16 = if (is_xpcall) 2 else 1;
        if (instr.b < min_args) return self.abort(.cross_frame);
        if (self.pending_link_close != null or self.precise or self.kind == .glue) return self.abort(.nyi_opcode);
        const fn_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vfn = regs.get(fn_slot);
        if (!vfn.isHeap() or vfn.heapType() != .function) return self.abort(.host_barrier);
        if (is_xpcall) {
            const msgh_slot: u16 = @intCast(@as(usize, instr.a) + 2);
            const vmsgh = regs.get(msgh_slot);
            if (!vmsgh.isHeap()) return self.abort(.bad_type);
            switch (vmsgh.heapType()) {
                .function => {},
                .native => if (function.Native.fromHeader(vmsgh.asHeap()).recorded == null) return self.abort(.bad_type),
                else => return self.abort(.bad_type),
            }
        }
        const cl = function.Closure.fromHeader(vfn.asHeap());
        const cp = cl.proto;
        if (cp.is_vararg) return self.abort(.cross_frame);
        if (self.inline_depth >= MAX_INLINE_DEPTH) return self.abort(.too_deep);

        const callee_nargs: u32 = instr.b - min_args;
        const callee_base_off: u32 = self.base_off + proto.num_registers;
        if (@as(usize, callee_base_off) + cp.num_registers > self.reg_map.len)
            return self.abort(.frame_bounds);
        if (@as(u32, instr.a) + 1 + instr.b > proto.num_registers)
            return self.abort(.frame_bounds);

        try self.guardBuiltinCallee(instr.a, if (is_xpcall) .xpcall else .pcall);
        if (is_xpcall) {
            const msgh_slot: u16 = @intCast(@as(usize, instr.a) + 2);
            const vmsgh = regs.get(msgh_slot);
            const msgh_ref = try self.refOf(msgh_slot);
            try self.pinHeapTypeOf(msgh_slot, msgh_ref, vmsgh);
            if (!self.active) return;
        }
        const fn_ref = try self.refOf(fn_slot);
        self.stampProv(try self.emit(.{ .op = .guard_func, .a = fn_ref, .aux = @bitCast(cp.id) }), .callee_identity, .a1, .neutral);

        const first_arg_slot: usize = @as(usize, instr.a) + 1 + min_args;
        var i: u16 = 0;
        while (i < cp.num_registers) : (i += 1) {
            const seed: Ref = if (i < cp.num_params and i < callee_nargs)
                try self.refOf(@intCast(first_arg_slot + i))
            else
                try self.konst(Value.nil());
            self.defineSlotAbs(callee_base_off + i, seed);
        }

        try self.emitRoomGuard(callee_base_off, cp.num_registers);
        // Publish tier 0's protected prefix only after the room guard. The
        // call's own boundary still sees the builtin and original callee.
        if (self.options.committed_exits) {
            self.setReg(instr.a, try self.konst(Value.boolean(true)));
            if (is_xpcall) self.setReg(instr.a + 1, try self.refOf(instr.a + 2));
        }
        // Doc 89 §6.18 D1: tier 0 enters `f` through `enterCallee` with
        // shift 1 (`pcall`) or 2 (`xpcall`), so its image lands at `a + 1`
        // and marks the frame protected, for every `c`.
        self.pushInlineFrame(.{ .call = .{ .a = instr.a, .c = instr.c, .protect = if (is_xpcall) .xpcall else .pcall } }, cp, fn_ref, callee_base_off);
    }

    /// Record `table.insert(t, v)` or `table.insert(t, pos, v)` via `IrOp.tinsert`.
    pub fn recTableInsert(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b != 2 and instr.b != 3) return self.abort(.cross_frame);
        if (self.kind == .glue) return self.abort(.nyi_opcode);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        if (tbl.isReadonly()) return self.abort(.readonly_table);
        const is_pos = instr.b == 3;
        if (is_pos) {
            const pos = keyIndexOf(regs.get(@intCast(@as(usize, instr.a) + 2))) orelse return self.abort(.bad_type);
            if (pos < 1 or pos > tbl.length() + 1) return self.abort(.bad_type);
        }
        const val_slot: u16 = @intCast(@as(usize, instr.a) + (if (is_pos) @as(usize, 3) else @as(usize, 2)));
        const vval = regs.get(val_slot);
        if (!vval.isNil() and !isRecordableNextVal(vval)) return self.abort(.bad_type);
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(.host_barrier);
        }
        try self.guardBuiltinCallee(instr.a, .table_insert);
        const rtab = try self.refOf(tab_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_WRITABLE }), .container_type, .a1, .neutral);
        const rpos: Ref = if (is_pos)
            ((try self.resolveUnpackIntArg(@intCast(@as(usize, instr.a) + 2), regs, .a2)) orelse return).ref
        else
            rtab;
        const rval = (try self.pinAnyValRef(.{ .reg = val_slot }, vval, if (is_pos) .a3 else .a2)) orelse return self.abort(.bad_type);
        _ = try self.emit(.{ .op = .tinsert, .a = rtab, .b = rpos, .aux = @intCast(rval) });
        var k: u16 = 0;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `table.remove(t[, pos])` via `IrOp.tremove`.
    /// Validates bounds, writability, and expected result tag/heap-type BEFORE mutating.
    pub fn recTableRemove(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1 or instr.b > 2) return self.abort(.cross_frame);
        if (self.kind == .glue) return self.abort(.nyi_opcode);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        if (tbl.isReadonly()) return self.abort(.readonly_table);
        const pos_slot: u16 = @intCast(@as(usize, instr.a) + 2);
        const has_pos = instr.b == 2 and !regs.get(pos_slot).isNil();
        const size = tbl.length();
        const pos: i64 = if (has_pos)
            (keyIndexOf(regs.get(pos_slot)) orelse return self.abort(.bad_type))
        else
            size;
        if (pos != size and (pos < 1 or pos > size + 1)) return self.abort(.bad_type);

        const table_rt = @import("table_runtime.zig");
        const removed = tbl.getInt(pos);
        var spec: i32 = table_rt.REMOVE_DISCARD_SPEC;
        var res_ty: trace_ir.ObsType = .unknown;
        if (instr.c >= 1) {
            if (removed.isNil()) {
                spec = @as(i32, @intFromEnum(value.Tag.nil)) | (0xFF << 8);
                res_ty = .nil;
            } else if (removed.isInt() or removed.isFloat() or removed.isBool()) {
                spec = @as(i32, @intFromEnum(removed.tag)) | (0xFF << 8);
                res_ty = obsTypeOf(removed);
            } else if (removed.isHeap() and (removed.heapType() == .string or removed.heapType() == .table)) {
                spec = @as(i32, @intFromEnum(value.Tag.heap_ref)) | (@as(i32, @intFromEnum(removed.heapType())) << 8);
                res_ty = .heap;
            } else {
                return self.abort(.bad_type);
            }
        }
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(.host_barrier);
        }
        try self.guardBuiltinCallee(instr.a, .table_remove);
        const rtab = try self.refOf(tab_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_WRITABLE }), .container_type, .a1, .neutral);
        const rpos: Ref = if (has_pos)
            ((try self.resolveUnpackIntArg(pos_slot, regs, .a2)) orelse return).ref
        else blk: {
            if (instr.b == 2) {
                _ = try self.pinPrim(try self.refOf(pos_slot), regs.get(pos_slot), .a2);
            }
            break :blk rtab;
        };
        const rtrem = try self.emit(.{ .op = .tremove, .a = rtab, .b = rpos, .aux = spec, .ty = res_ty });
        if (instr.c >= 1) {
            if (removed.isNil()) {
                self.setReg(instr.a, try self.konst(Value.nil()));
            } else {
                self.setReg(instr.a, rtrem);
            }
        }
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `table.move(a1, f, e, tpos[, a2])` via `tbounds` + `tmove`.
    pub fn recTableMove(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 4 or instr.b > 5) return self.abort(.cross_frame);
        if (self.kind == .glue) return self.abort(.nyi_opcode);
        const a1_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const f_slot: u16 = @intCast(@as(usize, instr.a) + 2);
        const e_slot: u16 = @intCast(@as(usize, instr.a) + 3);
        const tpos_slot: u16 = @intCast(@as(usize, instr.a) + 4);
        const a2_slot: u16 = @intCast(@as(usize, instr.a) + 5);

        const va1 = regs.get(a1_slot);
        if (!va1.isHeap() or va1.heapType() != .table) return self.abort(.bad_type);
        const t1 = table_mod.Table.fromHeader(va1.asHeap());
        if (t1.array.isGrid()) return self.abort(.bad_type);

        const has_a2 = instr.b == 5 and !regs.get(a2_slot).isNil();
        const t2 = if (has_a2) blk: {
            const va2 = regs.get(a2_slot);
            if (!va2.isHeap() or va2.heapType() != .table) return self.abort(.bad_type);
            const tbl2 = table_mod.Table.fromHeader(va2.asHeap());
            if (tbl2.array.isGrid()) return self.abort(.bad_type);
            break :blk tbl2;
        } else t1;

        const fv = keyIndexOf(regs.get(f_slot)) orelse return self.abort(.bad_type);
        const ev = keyIndexOf(regs.get(e_slot)) orelse return self.abort(.bad_type);
        const tposv = keyIndexOf(regs.get(tpos_slot)) orelse return self.abort(.bad_type);
        if (ev >= fv) {
            if (!(fv > 0 or ev < std.math.maxInt(i64) + fv)) return self.abort(.bad_type);
            if (tposv > std.math.maxInt(i64) - (ev - fv)) return self.abort(.bad_type);
            if (t2.isReadonly()) return self.abort(.readonly_table);
        }
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(.host_barrier);
        }
        try self.guardBuiltinCallee(instr.a, .table_move);
        const ra1 = try self.refOf(a1_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = ra1, .aux = GUARD_TABLE_ANY_META }), .container_type, .a1, .neutral);
        const rf = ((try self.resolveUnpackIntArg(f_slot, regs, .a2)) orelse return).ref;
        const re = ((try self.resolveUnpackIntArg(e_slot, regs, .a3)) orelse return).ref;
        const rtpos = ((try self.resolveUnpackIntArg(tpos_slot, regs, .none)) orelse return).ref;
        const ra2: Ref = if (has_a2) blk: {
            const r2 = try self.refOf(a2_slot);
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = r2, .aux = GUARD_TABLE_ANY_META }), .container_type, .none, .neutral);
            break :blk r2;
        } else blk: {
            if (instr.b == 5) {
                _ = try self.pinPrim(try self.refOf(a2_slot), regs.get(a2_slot), .none);
            }
            break :blk ra1;
        };
        _ = try self.emit(.{ .op = .tbounds, .a = rf, .b = re, .aux = 2, .ty = .int });
        _ = try self.emit(.{ .op = .tmove, .a = ra1, .b = ra2, .aux = @intCast(rtpos) });
        if (instr.c >= 1) self.setReg(instr.a, ra2);
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `table.sort(t)` (1-arg default `<` comparator, or 2-arg with `nil`)
    /// via `IrOp.tsort`. Custom comparators stay tier-0 (`.host_barrier`).
    pub fn recTableSort(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1 or instr.b > 2) return self.abort(.cross_frame);
        if (self.kind == .glue) return self.abort(.nyi_opcode);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        if (tbl.isReadonly()) return self.abort(.readonly_table);
        const comp_slot: u16 = @intCast(@as(usize, instr.a) + 2);
        if (instr.b == 2 and !regs.get(comp_slot).isNil()) return self.abort(.host_barrier);
        if (!self.precise) {
            if (self.canPromotePrecise()) return self.abort(.needs_precise);
            return self.abort(.host_barrier);
        }
        try self.guardBuiltinCallee(instr.a, .table_sort);
        const rtab = try self.refOf(tab_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_ANY_META | GUARD_TABLE_WRITABLE }), .container_type, .a1, .neutral);
        if (instr.b == 2) {
            _ = try self.pinPrim(try self.refOf(comp_slot), regs.get(comp_slot), .a2);
        }
        _ = try self.emit(.{ .op = .tsort, .a = rtab });
        var k: u16 = 0;
        while (k < instr.c) : (k += 1) self.setReg(instr.a + k, try self.konst(Value.nil()));
    }

    /// Record `table.isfrozen(t)` → boolean (`GcFlags.readonly`).
    /// Guards non-grid table (`tableArg` deflates grids), then reads the
    /// readonly bit directly with `tis_frozen` — handles frozen, unfrozen, and
    /// mixed tables in one trace without side-exiting.
    pub fn recTableIsFrozen(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);
        try self.guardBuiltinCallee(instr.a, .table_isfrozen);
        const rtab = try self.refOf(tab_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_ANY_META }), .container_type, .a1, .neutral);
        if (instr.c >= 1) {
            const r = try self.emit(.{ .op = .tis_frozen, .a = rtab, .ty = .boolean });
            self.setReg(instr.a, r);
        }
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) {
            self.setReg(instr.a + k, try self.konst(Value.nil()));
        }
    }

    const UnpackBound = struct { val: i64, ref: Ref, is_konst: bool };

    /// Resolve an integer argument slot for `table.unpack` (exact int or exact
    /// integral float, matching `Vm.intArg`). Returns null on abort.
    fn resolveUnpackIntArg(self: *RecordingSession, slot: u16, regs: RegWindow, od: OperandDesig) !?UnpackBound {
        const v = regs.get(slot);
        const r_raw = try self.refOf(slot);
        if (self.konstValueOf(r_raw)) |kv| {
            const iv = keyIndexOf(kv) orelse {
                self.abort(.bad_type);
                return null;
            };
            const r = if (kv.isInt()) r_raw else try self.konst(Value.int(iv));
            return .{ .val = iv, .ref = r, .is_konst = true };
        }
        if (v.isInt()) {
            try self.guard(r_raw, .guard_int, .operand_type, od);
            return .{ .val = v.asInt(), .ref = r_raw, .is_konst = false };
        }
        if (v.isFloat()) {
            const iv = keyIndexOf(v) orelse {
                self.abort(.bad_type);
                return null;
            };
            try self.guard(r_raw, .guard_float, .operand_type, od);
            const ri = try self.emit(.{ .op = .int_of_float, .a = r_raw, .ty = .int });
            return .{ .val = iv, .ref = ri, .is_konst = false };
        }
        self.abort(.bad_type);
        return null;
    }

    /// Record `table.unpack(t[, i[, j]])` for fixed result count `instr.c`.
    /// Lowers to raw array loads over `t[i..i+write-1]` (respecting pending
    /// store forwarding and nil holes via `guard_absent`), with `ult`-based
    /// span/range guards whenever `i` or `j` is dynamic.
    pub fn recTableUnpack(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);

        const i_given = instr.b >= 2 and !regs.get(@intCast(@as(usize, instr.a) + 2)).isNil();
        const j_given = instr.b >= 3 and !regs.get(@intCast(@as(usize, instr.a) + 3)).isNil();

        // Pre-validate omitted-j `#t` path before emitting anything: prefer fast
        // inline `alen`, falling back to general `tlen` on trailing nils / hash.
        var alen_probe: ?trace_ir.AlenProbe = null;
        var alen_use_fast = false;
        var alen_val: i64 = 0;
        if (!j_given) {
            alen_probe = trace_ir.AlenProbe.ofLane(tbl.array.lane);
            if (alen_probe != null and tbl.lengthFast() != null) {
                alen_use_fast = true;
                alen_val = tbl.lengthFast().?;
            } else {
                if (self.pending_stores.items.len > 0) {
                    return self.abort(if (self.precise) .nyi_opcode else .needs_precise);
                }
                alen_val = tbl.length();
            }
        }

        // Pre-validate i / j observed values so we fail closed cleanly.
        const i_obs: i64 = if (i_given)
            (keyIndexOf(regs.get(@intCast(@as(usize, instr.a) + 2))) orelse return self.abort(.bad_type))
        else
            1;
        const j_obs: i64 = if (j_given)
            (keyIndexOf(regs.get(@intCast(@as(usize, instr.a) + 3))) orelse return self.abort(.bad_type))
        else
            alen_val;

        const empty = j_obs < i_obs;
        var obs_span: u64 = 0;
        if (!empty) {
            obs_span = @as(u64, @bitCast(j_obs)) -% @as(u64, @bitCast(i_obs));
            if (obs_span >= regwindow.stack_slots) return self.abort(.bad_type);
        }

        var res_refs: [256]Ref = undefined;
        const write: usize = if (empty) 0 else @intCast(@min(obs_span + 1, @as(u64, instr.c)));
        if (write > res_refs.len) return self.abort(.cross_frame);

        try self.guardBuiltinCallee(instr.a, .table_unpack);
        const rtab = try self.refOf(tab_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_ANY_META }), .container_type, .a1, .neutral);

        // Resolve i (arg 2; omitted or nil → 1).
        const ib: UnpackBound = if (i_given)
            (try self.resolveUnpackIntArg(@intCast(@as(usize, instr.a) + 2), regs, .a2)) orelse return
        else blk: {
            if (instr.b >= 2) {
                const s2: u16 = @intCast(@as(usize, instr.a) + 2);
                const r2 = try self.refOf(s2);
                _ = try self.pinPrim(r2, regs.get(s2), .a2);
            }
            break :blk .{ .val = 1, .ref = try self.konst(Value.int(1)), .is_konst = true };
        };

        // Resolve j (arg 3; omitted or nil → raw #t via alen).
        const jb: UnpackBound = if (j_given)
            (try self.resolveUnpackIntArg(@intCast(@as(usize, instr.a) + 3), regs, .a3)) orelse return
        else blk: {
            if (instr.b >= 3) {
                const s3: u16 = @intCast(@as(usize, instr.a) + 3);
                const r3 = try self.refOf(s3);
                _ = try self.pinPrim(r3, regs.get(s3), .a3);
            }
            const ra = if (alen_use_fast) blk2: {
                const fast = try self.emit(.{ .op = .alen, .a = rtab, .b = @intFromEnum(alen_probe.?), .ty = .int });
                self.stampProv(fast, .border, .a1, .neutral);
                break :blk2 fast;
            } else try self.emit(.{ .op = .tlen, .a = rtab, .ty = .int });
            break :blk .{ .val = alen_val, .ref = ra, .is_konst = false };
        };

        const both_konst = ib.is_konst and jb.is_konst;
        if (empty) {
            if (!both_konst) {
                const cmp = try self.emit(.{ .op = .lt, .a = jb.ref, .b = ib.ref, .ty = .boolean });
                self.stampProv(try self.emit(.{ .op = .guard_true, .a = cmp }), .branch_cond, .none, .taken);
            }
            const knil = try self.konst(Value.nil());
            var k: u16 = 0;
            while (k < instr.c) : (k += 1) self.setReg(instr.a + k, knil);
            return;
        }

        if (!both_konst) {
            const cmp_le = try self.emit(.{ .op = .le, .a = ib.ref, .b = jb.ref, .ty = .boolean });
            self.stampProv(try self.emit(.{ .op = .guard_true, .a = cmp_le }), .branch_cond, .none, .taken);
            const rspan = try self.emit(.{ .op = .sub, .a = jb.ref, .b = ib.ref, .ty = .int });
            const kcap = try self.konst(Value.int(@intCast(regwindow.stack_slots)));
            const cmp_cap = try self.emit(.{ .op = .ult, .a = rspan, .b = kcap, .ty = .boolean });
            self.stampProv(try self.emit(.{ .op = .guard_true, .a = cmp_cap }), .bounds, .none, .taken);
            if (obs_span + 1 >= instr.c) {
                if (instr.c > 1) {
                    const kmin = try self.konst(Value.int(@intCast(instr.c - 1)));
                    const cmp_short = try self.emit(.{ .op = .ult, .a = rspan, .b = kmin, .ty = .boolean });
                    self.stampProv(try self.emit(.{ .op = .guard_false, .a = cmp_short }), .branch_cond, .none, .fallthrough);
                }
            } else {
                const kexact = try self.konst(Value.int(@intCast(obs_span)));
                const cmp_eq = try self.emit(.{ .op = .eq, .a = rspan, .b = kexact, .ty = .boolean });
                self.stampProv(try self.emit(.{ .op = .guard_true, .a = cmp_eq }), .branch_cond, .none, .taken);
            }
        }

        // Read all `write` elements BEFORE writing destination registers (out aliases args).
        for (0..write) |k| {
            const elem_idx: i64 = ib.val +% @as(i64, @intCast(k));
            const rk: Ref = if (ib.is_konst)
                try self.konst(Value.int(elem_idx))
            else if (k == 0)
                ib.ref
            else
                try self.emit(.{ .op = .add, .a = ib.ref, .b = try self.konst(Value.int(@intCast(k))), .ty = .int });

            switch (try self.forwardArrayLoadRef(rtab, rk, elem_idx, vtab.asHeap())) {
                .hit => |fref| {
                    res_refs[k] = fref;
                    continue;
                },
                .stopped => return,
                .miss => {},
            }

            const loaded = tbl.getInt(elem_idx);
            if (loaded.isNil()) {
                self.stampProv(try self.emit(.{ .op = .guard_absent, .a = rtab, .b = rk }), .present, .loaded, .neutral);
                res_refs[k] = try self.konst(Value.nil());
                continue;
            }

            var val_ref: ?Ref = null;
            try self.arrayGetShape(regs, .{
                .dst = instr.a,
                .tab = tab_slot,
                .key = .{ .reg = if (i_given) @intCast(@as(usize, instr.a) + 2) else tab_slot },
                .key_in = Value.int(elem_idx),
                .key_ref = rk,
                .tab_od = .a1,
                .key_od = if (i_given) .a2 else .none,
                .raw = true,
                .out = &val_ref,
            });
            if (!self.active) return;
            res_refs[k] = val_ref orelse return self.abort(.bad_type);
        }

        for (0..write) |k| {
            self.setReg(instr.a + @as(u16, @intCast(k)), res_refs[k]);
        }
        var k: u16 = @intCast(write);
        while (k < instr.c) : (k += 1) {
            self.setReg(instr.a + k, try self.konst(Value.nil()));
        }
    }

    /// Record `@codes_iter(state)` — UTF-8 codepoint iterator driven by
    /// `for idx, cp in s:codes() do`. Reads `state[1..3]` (`{s, pos, emitted}`),
    /// steps one UTF-8 codepoint via `scodes_step` (exiting on EOF so tier-0
    /// finishes the loop), and sinks `state[2] = pos + len` and
    /// `state[3] = emitted + 1` into `pending_stores` so coarse deopt stays sound.
    pub fn recBCodesIter(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid() or tbl.isReadonly()) return self.abort(.bad_type);
        if (tbl.array.lane != .value or tbl.array.asize < 4) return self.abort(.bad_type);

        const vs = tbl.getInt(1);
        const vpos = tbl.getInt(2);
        const vemit = tbl.getInt(3);
        if (!isStringValue(vs) or !vpos.isInt() or vpos.asInt() < 0 or !vemit.isInt()) return self.abort(.bad_type);
        const sobj = string_mod.String.fromHeader(vs.asHeap());
        if (@as(usize, @intCast(vpos.asInt())) >= sobj.len) return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, .codes_iter);
        const rtab = try self.refOf(tab_slot);
        const lane_ord: i32 = @intFromEnum(arr.Lane.value);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_WRITABLE | GUARD_TABLE_ANY_META }), .container_type, .a1, .neutral);
        try self.emitLaneGuardPinned(rtab, lane_ord, .a1, vtab.asHeap());

        const k1 = try self.konst(Value.int(1));
        const k2 = try self.konst(Value.int(2));
        const k3 = try self.konst(Value.int(3));
        const aref1 = try self.emit(.{ .op = .aref, .a = rtab, .b = k1, .aux = lane_ord });
        self.stampProv(try self.emit(.{ .op = .guard_bounds, .a = aref1 }), .bounds, .none, .neutral);
        const aref2 = try self.emit(.{ .op = .aref, .a = rtab, .b = k2, .aux = lane_ord });
        self.stampProv(try self.emit(.{ .op = .guard_bounds, .a = aref2 }), .bounds, .none, .neutral);
        const aref3 = try self.emit(.{ .op = .aref, .a = rtab, .b = k3, .aux = lane_ord });
        self.stampProv(try self.emit(.{ .op = .guard_bounds, .a = aref3 }), .bounds, .none, .neutral);

        const rs: Ref = switch (try self.forwardArrayLoadRef(rtab, k1, 1, vtab.asHeap())) {
            .hit => |fref| fref,
            .stopped => return,
            .miss => blk: {
                const l = try self.emit(.{ .op = .aload, .a = aref1, .aux = lane_ord, .ty = .heap });
                self.stampProv(l, .element_type, .loaded, .neutral);
                break :blk l;
            },
        };
        try self.pinString(rs, .loaded);

        const rpos: Ref = switch (try self.forwardArrayLoadRef(rtab, k2, 2, vtab.asHeap())) {
            .hit => |fref| fref,
            .stopped => return,
            .miss => blk: {
                const l = try self.emit(.{ .op = .aload, .a = aref2, .aux = lane_ord, .ty = .int });
                self.stampProv(l, .element_type, .loaded, .neutral);
                break :blk l;
            },
        };
        const remit: Ref = switch (try self.forwardArrayLoadRef(rtab, k3, 3, vtab.asHeap())) {
            .hit => |fref| fref,
            .stopped => return,
            .miss => blk: {
                const l = try self.emit(.{ .op = .aload, .a = aref3, .aux = lane_ord, .ty = .int });
                self.stampProv(l, .element_type, .loaded, .neutral);
                break :blk l;
            },
        };

        const rpacked = try self.emit(.{ .op = .scodes_step, .a = rs, .b = rpos, .ty = .int });
        const kmask = try self.konst(Value.int(0x1FFFFF));
        const k32 = try self.konst(Value.int(32));
        const rcp = try self.emit(.{ .op = .band, .a = rpacked, .b = kmask, .ty = .int });
        const rdlen = try self.emit(.{ .op = .shr, .a = rpacked, .b = k32, .ty = .int });
        const rnew_pos = try self.emit(.{ .op = .add, .a = rpos, .b = rdlen, .ty = .int });
        const rnew_emit = try self.emit(.{ .op = .add, .a = remit, .b = k1, .ty = .int });

        if (self.precise) {
            _ = try self.emit(.{ .op = .tset, .a = rtab, .b = k2, .aux = @intCast(rnew_pos) });
            _ = try self.emit(.{ .op = .tset, .a = rtab, .b = k3, .aux = @intCast(rnew_emit) });
        } else {
            try self.pending_stores.append(self.gpa, .{
                .aref = aref2,
                .value = rnew_pos,
                .lane_ord = lane_ord,
                .tab_obj = objIdentity(vtab.asHeap()),
                .key_idx = 2,
                .ord = self.cur_ord,
            });
            try self.pending_stores.append(self.gpa, .{
                .aref = aref3,
                .value = rnew_emit,
                .lane_ord = lane_ord,
                .tab_obj = objIdentity(vtab.asHeap()),
                .key_idx = 3,
                .ord = self.cur_ord,
            });
        }

        if (instr.c >= 1) self.setReg(instr.a, rnew_emit);
        if (instr.c >= 2) self.setReg(instr.a + 1, rcp);
        var k: u16 = 2;
        while (k < instr.c) : (k += 1) {
            self.setReg(instr.a + k, try self.konst(Value.nil()));
        }
    }

    /// Record `table.concat(t[, sep[, lo[, hi]]])` via `tconcat` (plus optional
    /// `tbounds` when explicit bounds are given), allocating at most one
    /// interned string (`emitAlloc`, `guard_gc` budget = 1).
    pub fn recTableConcat(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        // Never read stale pre-flush array slots from a pending store.
        for (self.pending_stores.items) |ps| {
            if (ps.op != .hstore and ps.op != .ustore) return self.abort(.store_after_load);
        }
        const tab_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vtab = regs.get(tab_slot);
        if (!vtab.isHeap() or vtab.heapType() != .table) return self.abort(.bad_type);
        const tbl = table_mod.Table.fromHeader(vtab.asHeap());
        if (tbl.array.isGrid()) return self.abort(.bad_type);

        const sep_given = instr.b >= 2 and !regs.get(@intCast(@as(usize, instr.a) + 2)).isNil();
        if (sep_given and !isStringValue(regs.get(@intCast(@as(usize, instr.a) + 2))))
            return self.abort(.bad_type);
        const lo_given = instr.b >= 3 and !regs.get(@intCast(@as(usize, instr.a) + 3)).isNil();
        const hi_given = instr.b >= 4 and !regs.get(@intCast(@as(usize, instr.a) + 4)).isNil();
        if (lo_given and keyIndexOf(regs.get(@intCast(@as(usize, instr.a) + 3))) == null)
            return self.abort(.bad_type);
        if (hi_given and keyIndexOf(regs.get(@intCast(@as(usize, instr.a) + 4))) == null)
            return self.abort(.bad_type);

        try self.guardBuiltinCallee(instr.a, .table_concat);
        const rtab = try self.refOf(tab_slot);
        self.stampProv(try self.emit(.{ .op = .guard_table, .a = rtab, .aux = GUARD_TABLE_ANY_META }), .container_type, .a1, .neutral);

        const rsep: Ref = if (sep_given) blk: {
            const sep_slot: u16 = @intCast(@as(usize, instr.a) + 2);
            const r = try self.refOf(sep_slot);
            try self.pinString(r, .a2);
            break :blk r;
        } else blk: {
            if (instr.b >= 2) {
                const sep_slot: u16 = @intCast(@as(usize, instr.a) + 2);
                const r = try self.refOf(sep_slot);
                _ = try self.pinPrim(r, regs.get(sep_slot), .a2);
            }
            break :blk rtab; // `sep == tbl` sentinel encodes `""`
        };

        const mode_ref: Ref = if (!lo_given and !hi_given) blk: {
            if (instr.b >= 3) {
                const s3: u16 = @intCast(@as(usize, instr.a) + 3);
                _ = try self.pinPrim(try self.refOf(s3), regs.get(s3), .a3);
            }
            if (instr.b >= 4) {
                const s4: u16 = @intCast(@as(usize, instr.a) + 4);
                _ = try self.pinPrim(try self.refOf(s4), regs.get(s4), .none);
            }
            break :blk try self.konst(Value.int(0));
        } else blk: {
            const rlo: Ref = if (lo_given)
                ((try self.resolveUnpackIntArg(@intCast(@as(usize, instr.a) + 3), regs, .a3)) orelse return).ref
            else inner: {
                if (instr.b >= 3) {
                    const s3: u16 = @intCast(@as(usize, instr.a) + 3);
                    _ = try self.pinPrim(try self.refOf(s3), regs.get(s3), .a3);
                }
                break :inner try self.konst(Value.int(1));
            };
            const rhi: Ref = if (hi_given)
                ((try self.resolveUnpackIntArg(@intCast(@as(usize, instr.a) + 4), regs, .none)) orelse return).ref
            else inner: {
                if (instr.b >= 4) {
                    const s4: u16 = @intCast(@as(usize, instr.a) + 4);
                    _ = try self.pinPrim(try self.refOf(s4), regs.get(s4), .none);
                }
                break :inner rlo;
            };
            const mode_aux: i32 = if (hi_given) 1 else 2;
            break :blk try self.emit(.{ .op = .tbounds, .a = rlo, .b = rhi, .aux = mode_aux, .ty = .int });
        };

        const r = try self.emitAlloc(.{ .op = .tconcat, .a = rtab, .b = rsep, .aux = @intCast(mode_ref), .ty = .heap });
        if (instr.c >= 1) self.setReg(instr.a, r);
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) {
            self.setReg(instr.a + k, try self.konst(Value.nil()));
        }
    }

    /// Record `string.gsub(s, pat, repl)` (string or table replacement, 3 args
    /// or nil 4th arg) via `sgsub` + `scap_int[0]` for the match count.
    /// Allocates at most one interned string (`emitAlloc`, `guard_gc` budget = 1).
    pub fn recBSGsub(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 3) return self.abort(.cross_frame);
        if (instr.b >= 4 and !regs.get(@intCast(@as(usize, instr.a) + 4)).isNil())
            return self.abort(.cross_frame);
        const s_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const pat_slot: u16 = @intCast(@as(usize, instr.a) + 2);
        const repl_slot: u16 = @intCast(@as(usize, instr.a) + 3);
        const vs = regs.get(s_slot);
        const vpat = regs.get(pat_slot);
        const vrepl = regs.get(repl_slot);
        if (!isStringValue(vs) or !isStringValue(vpat)) return self.abort(.bad_type);

        const repl_is_str = isStringValue(vrepl);
        const repl_is_tbl = !repl_is_str and vrepl.isHeap() and vrepl.heapType() == .table;
        if (!repl_is_str and !repl_is_tbl) return self.abort(.bad_type);
        if (repl_is_tbl) {
            const tbl = table_mod.Table.fromHeader(vrepl.asHeap());
            if (tbl.array.isGrid()) return self.abort(.bad_type);
            // Never read stale pre-flush table entries from pending stores.
            for (self.pending_stores.items) |ps| {
                if (ps.op != .ustore) return self.abort(.store_after_load);
            }
        }

        try self.guardBuiltinCallee(instr.a, .gsub);
        const rs = try self.refOf(s_slot);
        try self.pinString(rs, .a1);
        const rpat = try self.refOf(pat_slot);
        try self.pinString(rpat, .a2);
        const rrepl = try self.refOf(repl_slot);
        if (repl_is_str) {
            try self.pinString(rrepl, .a3);
        } else {
            self.stampProv(try self.emit(.{ .op = .guard_table, .a = rrepl, .aux = GUARD_TABLE_ANY_META }), .container_type, .a3, .neutral);
        }
        if (instr.b >= 4) {
            const s4: u16 = @intCast(@as(usize, instr.a) + 4);
            _ = try self.pinPrim(try self.refOf(s4), regs.get(s4), .none);
        }

        const rstr = try self.emitAlloc(.{ .op = .sgsub, .a = rs, .b = rpat, .aux = @intCast(rrepl), .ty = .heap });
        var rcnt: ?Ref = null;
        if (instr.c >= 2) {
            rcnt = try self.emit(.{ .op = .scap_int, .a = rstr, .b = 0, .ty = .int });
        }
        if (instr.c >= 1) self.setReg(instr.a, rstr);
        if (instr.c >= 2) self.setReg(instr.a + 1, rcnt.?);
        var k: u16 = 2;
        while (k < instr.c) : (k += 1) {
            self.setReg(instr.a + k, try self.konst(Value.nil()));
        }
    }

    /// Record `string.format(fmt, ...)` via inline `sfmt_arg` staging + `sfmt`
    /// (`emitAlloc`, `guard_gc` budget = 1). Admits up to `gc.fmt_max` args of
    /// scalar/string types (int, float, bool, nil, string); tables/objects and
    /// format errors decline cleanly to tier-0.
    pub fn recBSFormat(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        if (instr.b < 1) return self.abort(.cross_frame);
        const nargs: usize = instr.b - 1;
        if (nargs > gc.fmt_max) return self.abort(.cross_frame);

        const fmt_slot: u16 = @intCast(@as(usize, instr.a) + 1);
        const vfmt = regs.get(fmt_slot);
        if (!isStringValue(vfmt)) return self.abort(.bad_type);

        // Pre-validate every argument's observed type before emitting anything.
        for (0..nargs) |idx| {
            const av = regs.get(@intCast(@as(usize, instr.a) + 2 + idx));
            if (!(av.isInt() or av.isFloat() or av.isBool() or av.isNil() or isStringValue(av)))
                return self.abort(.bad_type);
        }

        try self.guardBuiltinCallee(instr.a, .format);
        const rfmt = try self.refOf(fmt_slot);
        try self.pinString(rfmt, .a1);

        var arg_refs: [gc.fmt_max]Ref = undefined;
        for (0..nargs) |idx| {
            const slot: u16 = @intCast(@as(usize, instr.a) + 2 + idx);
            const av = regs.get(slot);
            var r = try self.refOf(slot);
            if (av.isInt() or av.isFloat()) {
                try self.guardNum(r, av, .operand_type, .none);
            } else if (isStringValue(av)) {
                try self.pinString(r, .none);
            } else if (av.isBool()) {
                if (!self.boolTyped(r)) try self.guard(r, .guard_bool, .operand_type, .none);
            } else if (av.isNil()) {
                r = (try self.pinPrim(r, av, .none)) orelse r;
            }
            arg_refs[idx] = r;
        }
        // Emit all `sfmt_arg` stages consecutively right before `sfmt` so no
        // guard or intervening callout can interleave with `heap.fmt_args`.
        for (0..nargs) |idx| {
            _ = try self.emit(.{ .op = .sfmt_arg, .a = arg_refs[idx], .b = @intCast(idx) });
        }
        const rn = try self.konst(Value.int(@intCast(nargs)));
        const r = try self.emitAlloc(.{ .op = .sfmt, .a = rfmt, .b = rn, .ty = .heap });
        if (instr.c >= 1) self.setReg(instr.a, r);
        var k: u16 = 1;
        while (k < instr.c) : (k += 1) {
            self.setReg(instr.a + k, try self.konst(Value.nil()));
        }
    }

    /// Cross-frame tracing — close an inlined callee (LuaJIT's `lj_record_ret`).
    /// Only reached at `inline_depth > 0` (the anchor-frame `.ret` aborts). Maps the
    /// callee's result slots back into the caller's `ret_dest..` window, nil-padding
    /// to the call site's fixed `ret_count`, then pops the recorder frame and
    /// restores `base_off`. The result writes use *absolute* `reg_map` indices (the
    /// caller region is disjoint from and below the callee source region, so a
    /// single forward pass can read source then write dest without a buffer).
    /// Whether this recording may end at an untagged host call (a
    /// `call_interp` terminal) rather than abort `host_barrier`: at depth 0
    /// only, and for
    /// - a `.head` of a natively recursing anchor (the base-case sibling in
    ///   its frame-link chains; any other proto's prefix-only trace costs
    ///   more per entry than it covers),
    /// - a `.cont` (the chain goes on: tier-0 performs the call and the
    ///   `call_interp` consumer arms the next continuation after it),
    /// - a ROOT whose loop is a numeric `for`: the stitched continuation
    ///   links back into it at the `for_loop`.
    fn mayEndAtHostCall(self: *const RecordingSession) bool {
        if (self.inline_depth != 0) return false;
        return switch (self.kind) {
            .head => self.context.anchor_recurses,
            .cont => true,
            .root => blk: {
                const ext = bytecode.loopExtentFor(self.anchor.proto, self.anchor.pc) orelse break :blk false;
                break :blk ext.back_edge_op == .for_loop and !self.precise;
            },
            .side, .continuation, .glue => false,
        };
    }

    /// Doc 44 P0: request the one-shot close of a `.head` (or, D12b, `.cont`)
    /// recording.
    /// `cur_pc` is post-increment, so the terminating instruction's own pc —
    /// where tier-0 resumes on a successful terminal exit and executes it
    /// exactly once — is `cur_pc - 1`.
    fn closeHeadTerminal(self: *RecordingSession, kind: trace_ir.TerminalKind, top: u16) void {
        std.debug.assert((isOneShotKind(self.kind) or self.kind == .root) and self.inline_depth == 0);
        if (self.cur_pc - 1 == trace_code.entryPc(self.anchor.pc)) return self.abort(.self_terminal);
        self.terminal_close = .{ .kind = kind, .resume_pc = self.cur_pc - 1, .top = top };
        self.close_requested = true;
    }

    /// `closeHeadTerminal` for a terminal instruction whose operand window is
    /// dynamic (`ret a, all_results`, or a self-call with `b = all_results`):
    /// the window's first register is `first`, its end the multret shadow's
    /// `top` (doc 27, in anchor-frame space, resolved exactly as `recReturn`
    /// does: a `null` shadow, a `top` below `first`, or a count at the
    /// sentinel fails closed). The producer's values are recorded in the
    /// anchor registers `[first, top)`, so a window past the anchor proto's
    /// register file has nowhere to be written back and is refused. The count
    /// is invariant on this trace — the producer's identity and every branch
    /// that selected it are guarded — so it rides the terminal (`top + 1`;
    /// the consumers publish it as `reg_top` before tier-0 runs the
    /// instruction), never read from VM state the trace doesn't maintain.
    fn closeDynamicTerminal(self: *RecordingSession, kind: trace_ir.TerminalKind, first: u32, multret: ?u32) void {
        const top = multret orelse return self.abort(.cross_frame);
        if (top < first) return self.abort(.cross_frame);
        if (top - first >= bytecode.all_results) return self.abort(.cross_frame);
        if (top > self.root_num_registers or top >= std.math.maxInt(u16)) return self.abort(.nyi_opcode);
        self.closeHeadTerminal(kind, @intCast(top + 1));
    }

    pub fn recReturn(self: *RecordingSession, instr: Instr, multret: ?u32) !void {
        const d = self.inline_depth - 1;
        const fr = self.frames[d];
        // Doc 27 D5: `ret a, all_results` (`return prefix..., g(...)`) resolves
        // its produced count from the multret shadow in CALLEE frame-space —
        // `top - a` counts the fixed prefix slots plus everything the trailing
        // producer left, exactly tier-0's `reg_top`-based resolution. Fails
        // closed on a `null` shadow and on the sentinel bound (§3a, u32 math).
        const produced: u32 = if (instr.b == bytecode.all_results) blk: {
            const top = multret orelse return self.abort(.cross_frame);
            if (top < instr.a) return self.abort(.cross_frame);
            const n = top - instr.a;
            if (n >= bytecode.all_results) return self.abort(.cross_frame);
            break :blk n;
        } else instr.b;
        // Doc 27 D4: a caller that wanted a dynamic window (`call … c =
        // all_results`) takes exactly `produced` values — no nil-fill, tier-0's
        // `wants_all` arm — and re-exports the shadow for ITS caller's next
        // instruction, in caller frame-space (after `base_off` is restored).
        const wants_all = fr.ret_count == bytecode.all_results;
        const want: u32 = if (wants_all) produced else fr.ret_count;
        // The dynamic shapes can write above the caller's fixed window (tier-0
        // does the same into slab scratch); bound them against the reg_map
        // reservation like `recCall` bounds callee windows.
        if (@as(usize, fr.base_off) + fr.ret_dest + want > self.reg_map.len)
            return self.abort(.frame_bounds);
        var k: u32 = 0;
        while (k < want) : (k += 1) {
            // `base_off` is still the callee window here, so `refOf` reads the
            // callee's result slots `instr.a + k`.
            const ref: Ref = if (k < produced)
                try self.refOf(@intCast(@as(usize, instr.a) + k))
            else
                try self.konst(Value.nil());
            // Whole-RegSlot write → `defineSlotAbs` (doc 39): return values can
            // land back in the ANCHOR window (`fr.base_off == 0`), where the
            // write must both preserve `entry_kind` and mark a peel rebound.
            self.defineSlotAbs(@as(usize, fr.base_off) + fr.ret_dest + k, ref);
        }
        self.base_off = fr.base_off;
        self.inline_depth = d;
        if (wants_all) self.multret_top = @as(u32, fr.ret_dest) + produced;
    }

    /// Cluster sub-lever 1 — record a `get_upval`/`get_global` as a synthetic entry
    /// input. The read's loop-invariant value (`resolved`, pre-resolved by the
    /// dispatch loop since the executor has no `*Vm`/closure) is snapshotted into a
    /// dead slab slot above the anchor window: emit a `slot_load` from that slot,
    /// register the (`kind`, `source`→`slot`) seeding recipe on the trace, and — for
    /// a function callee — pin its identity with `guard_func`. The dispatch loop
    /// re-seeds the slot every entry (so a cross-entry change deopts via the guard
    /// or a downstream type guard); a `set_upval`/`set_global` *inside* the traced
    /// region is not in the record switch, so it aborts — the snapshot can never go
    /// stale mid-run.
    ///
    /// Inlined-callee upvalues: reads inside inlined callees (inline_depth > 0) create a
    /// `callee_upvalue` seed that resolves through the callee's closure at entry.
    /// The callee's closure is in a slab slot that was itself seeded earlier (as an
    /// anchor-frame `upvalue`/`global` or regular `slot_load` input), so seed
    /// ordering is correct by construction. Global reads at inline_depth > 0 still
    /// abort — globals use proto-specific constant pool indices.
    pub fn recInputGet(self: *RecordingSession, comptime kind: InputKind, dest: u16, source: u16, resolved: Value, proto: *const Proto, regs: RegWindow) !void {
        // Doc 43 §3.1 (P0a): fail closed on an OPEN upvalue cell that aliases the
        // trace-writable window. The per-entry snapshot is a copy; an on-trace
        // write to the backing register leaves it stale (confirmed tier-1a
        // miscompile). `context.upval_open` carries the cell's `loc.open` slab
        // index (null for globals / closed cells); the trace writes every slot
        // at or above the anchor base, so an index there is an alias. A cell open
        // over a frame BELOW the anchor (an outer scope the trace never writes —
        // the `local cfg; hot loop reads cfg` idiom) is index < base → safe, and
        // keeps recording. Covers both the anchor-frame and inlined-callee reads
        // (both route through here before the depth split below).
        // Doc 43 P5 read routing (any depth — recUpvalLoad splits the access
        // path itself): a read of a cell that already has an alias class (a
        // store was recorded — the read MUST see the pending value) or of a
        // scalar closed cell under the anchor's `upvalue_mutable` memo goes
        // through the per-iteration `uload` path instead of the per-entry
        // snapshot. Function/table-valued reads always stay snapshots.
        if (kind == .upvalue) {
            if (self.context.upval_cell) |cell| {
                const scalar = resolved.isInt() or resolved.isFloat() or resolved.isBool();
                // A computed callee (no access path) reads per iteration
                // anyway (`recComputedCalleeUpval`), so the memo has nothing
                // to route for it; a cell with a class still goes to
                // `recUpvalLoad`, which aborts it.
                if (self.upvalue_cell_classes.contains(objIdentity(&cell.header)) or
                    (self.route_upvalue_reads and scalar and !cell.isOpen() and self.upvalAccessPathSlot() != null))
                    return self.recUpvalLoad(dest, source, cell, resolved);
            }
        }
        if (kind == .upvalue) {
            if (self.context.upval_open) |open_idx| {
                // Doc 53: an open cell over the trace-writable window cannot be
                // a snapshot (the P0a staleness argument stands) — but when it
                // aliases the ANCHOR frame's own window, the cell IS a tracked
                // slot and the read canonicalizes to that slot's SSA value.
                if (open_idx >= self.writableAbsBase())
                    return self.recUpvalSlotAlias(dest, source, open_idx);
                if (self.kind == .glue) {
                    self.glue_max_open_upval_slot = if (self.glue_max_open_upval_slot) |m| @max(m, open_idx) else open_idx;
                }
            }
        }
        // Doc 81 §7: a global this recording stores to, or (under the
        // anchor's `global_mutable_memo`) any scalar global, loads from the
        // globals table per iteration, so it sees the trace's own stores.
        // Every other read is a snapshot, and its name is remembered so a
        // later `set_global` to it aborts `.global_mutable`. Depth-free: the
        // name is the reading frame's constant.
        if (kind == .global) {
            const name = proto.constants[source];
            if (!name.isHeap()) return self.abort(.bad_type);
            const id = objIdentity(name.asHeap());
            const scalar = resolved.isInt() or resolved.isFloat() or resolved.isBool();
            if (self.global_store_keys.contains(id) or (self.route_global_reads and scalar))
                return self.recGlobalLoad(regs, dest, name);
            if (!try self.guardAliasStoresOf(id)) return;
            try self.global_seed_keys.put(self.gpa, id, {});
        }
        // Doc 43 §3.2 (P0b): a global snapshot cannot coexist with a store
        // into the globals table through a `_G` handle (the store stales the
        // snapshot). If such a store already landed this recording, fail
        // closed; otherwise remember the seed so a later one aborts
        // symmetrically. A `set_global` checks its own name instead.
        if (kind == .global) {
            if (self.recorded_global_store) return self.abort(.aliased_input);
            self.recorded_global_seed = true;
        }
        // Inlined-callee reads resolve through the callee's closure: an upvalue
        // via `closure.upvalues[source]` (callee_upvalue), a global via the
        // CALLEE proto's constant pool — `globals.get(callee.proto.constants
        // [source])` (callee_global, doc 43 P4; the anchor proto's pool is a
        // different key set, which is why the plain `global` recipe can't be
        // reused at depth).
        if (self.inline_depth != 0) {
            // The reading frame's proto is the CALLEE's here (tier-0 executes
            // the callee), so its constant pool holds the global's key value.
            if (kind == .global) return self.recCalleeGlobal(dest, proto.constants[source], resolved);
            // kind == .upvalue at inline_depth > 0 → callee_upvalue seed.
            return self.recCalleeUpval(dest, source, resolved);
        }
        // Doc 87 Phase 1: after a glue trace returned into its caller, `proto`
        // is `caller_proto`, not `anchor.proto`, so globals use the proto-free
        // `callee_global` recipe and upvalues resolve from the caller closure.
        if (self.glue_pops_used > 0 and kind == .global)
            return self.recCalleeGlobal(dest, proto.constants[source], resolved);
        const eff_kind: InputKind = if (self.glue_pops_used > 0 and kind == .upvalue) .caller_upvalue else kind;
        const cdepth: u8 = if (eff_kind == .caller_upvalue) self.glue_pops_used else 1;

        const key = (@as(u64, @intFromEnum(eff_kind)) << 40) | (@as(u64, cdepth) << 32) | source;
        if (self.input_dedup.get(key)) |ref| {
            // A repeat read of the same upvalue/global reuses the one snapshot.
            self.setReg(dest, ref);
            return;
        }
        // Cap the number of synthetic inputs a single trace may carry. The hard
        // limit is the executor window the dispatch loop must widen (checked against
        // `regCapacity` at entry); this cap bounds it cheaply and keeps a
        // pathological loop from growing the entry snapshot without bound.
        if (self.input_seeds.items.len >= MAX_TRACE_INPUTS) return self.abort(.input_cap);

        // Defensive: the synthetic slot counter is a `u16` seeded at
        // `anchor_num_registers`. A function with a near-`u16`-max register window
        // could push it to the wrap boundary; an `@intCast`-wrapped slot would fold
        // back *into* the live anchor window as a plausible in-window `slot_load`
        // that `assertWellFormed` (bound `anchor_num_registers + n_inputs`) cannot
        // catch — and `seedTraceInputs` would then clobber a live caller register.
        // Abort rather than wrap. (MAX_TRACE_INPUTS already bounds the count; this
        // bounds the *index*.)
        if (self.next_input_slot == std.math.maxInt(u16)) return self.abort(.input_cap);

        const slot = self.next_input_slot;
        self.next_input_slot += 1;
        const ref = try self.emit(.{ .op = .slot_load, .aux = @intCast(slot), .ty = .unknown });
        try self.entry_slots.append(self.gpa, slot);
        const global_hrefk_aux: i32 = if (eff_kind == .global)
            (if (self.context.globals_header) |gh| hrefkAuxOf(table_mod.Table.fromHeaderConst(gh), proto.constants[source]) else -1)
        else
            -1;
        try self.input_seeds.append(self.gpa, .{
            .kind = eff_kind,
            .source = source,
            .slot = slot,
            .hrefk_aux = global_hrefk_aux,
            .caller_depth = cdepth,
        });
        try self.input_dedup.put(self.gpa, key, ref);
        // Doc 43 P5: remember which CELL this snapshot baked, so a later
        // `set_upval` to it aborts `.upvalue_mutable` (and memoizes the anchor)
        // instead of silently staling the read.
        if (kind == .upvalue) {
            if (self.context.upval_cell) |cell|
                try self.snapshot_read_cells.put(self.gpa, objIdentity(&cell.header), {});
        }
        // Pin a *function* callee's identity so a different proto — or a value that
        // is no longer a function — side-exits. A non-function heap invariant (e.g.
        // an upvalue table) needs no identity guard: its *type* is pinned by the
        // ordinary operand guard wherever the trace consumes it. An observed
        // SCALAR (int/float) is type-pinned right here (doc 43 P4 — LuaJIT's
        // typed-SLOAD discipline): a pure pass-through read (a value copied to a
        // φ without any computation) has no consuming guard, and native cannot
        // re-box a kind-unproven value at the φ commit. `guard()` dedups, so a
        // consumer's later guardNum on the same ref emits nothing.
        if (resolved.isHeap() and resolved.heapType() == .function) {
            const cl = function.Closure.fromHeader(resolved.asHeap());
            // Operand is the destination register `dest` (H-1c: `(callee_identity, dest)`),
            // which `recInputGet` receives as `instr.a` of the get_upval/get_global.
            self.stampProv(try self.emit(.{ .op = .guard_func, .a = ref, .aux = @bitCast(cl.proto.id) }), .callee_identity, .a, .neutral);
        } else if (resolved.isInt() or resolved.isFloat()) {
            try self.guardNum(ref, resolved, .operand_type, .a);
        }
        self.setReg(dest, ref);
    }

    /// Doc 81 §7: the globals table as a trace value, a `slot_load` of a
    /// `.globals` seed (the dispatch loop writes `vm.globals` into it at every
    /// entry), so the hash shapes can root `href` on it and native can seed
    /// its cells (`seedHashCell` needs a `slot_load` root). One per recording.
    fn globalsTableRef(self: *RecordingSession) !?Ref {
        if (self.globals_ref) |r| return r;
        if (self.context.globals_header == null) {
            self.abort(.nyi_opcode);
            return null;
        }
        if (self.input_seeds.items.len >= MAX_TRACE_INPUTS or self.next_input_slot == std.math.maxInt(u16)) {
            self.abort(.input_cap);
            return null;
        }
        const slot = self.next_input_slot;
        self.next_input_slot += 1;
        const ref = try self.emit(.{ .op = .slot_load, .aux = @intCast(slot), .ty = .unknown });
        try self.entry_slots.append(self.gpa, slot);
        try self.input_seeds.append(self.gpa, .{ .kind = .globals, .source = 0, .slot = slot });
        self.globals_ref = ref;
        return ref;
    }

    /// The VM-lifetime `string_metatable` as a trace value (`slot_load` of a
    /// `.string_metatable` seed). One per recording.
    fn stringMetatableRef(self: *RecordingSession) !?Ref {
        if (self.string_mt_ref) |r| return r;
        const heap = self.context.heap orelse {
            self.abort(.nyi_opcode);
            return null;
        };
        if (heap.string_metatable == null) {
            self.abort(.nyi_opcode);
            return null;
        }
        if (self.input_seeds.items.len >= MAX_TRACE_INPUTS or self.next_input_slot == std.math.maxInt(u16)) {
            self.abort(.input_cap);
            return null;
        }
        const slot = self.next_input_slot;
        self.next_input_slot += 1;
        const ref = try self.emit(.{ .op = .slot_load, .aux = @intCast(slot), .ty = .unknown });
        try self.entry_slots.append(self.gpa, slot);
        try self.input_seeds.append(self.gpa, .{ .kind = .string_metatable, .source = 0, .slot = slot });
        self.string_mt_ref = ref;
        return ref;
    }

    /// Doc 81 §7: `get_global` as a per-iteration load from the globals
    /// table: `hashGetShape` rooted on the `.globals` seed, so a pending
    /// `set_global` of the same name forwards and an emitted one is read back.
    /// A raw read, as tier 0's `get_global` is: a metatable on the globals
    /// table is never consulted.
    fn recGlobalLoad(self: *RecordingSession, regs: RegWindow, dest: u16, name: Value) !void {
        const rtab = (try self.globalsTableRef()) orelse return;
        const gh = self.context.globals_header.?;
        return self.hashGetShape(regs, .{
            .dst = dest,
            .tab_in = .{ .ref = rtab, .value = Value.heap(@constCast(gh)) },
            .key = .{ .konst = name },
            .tab_od = .none,
            .key_od = .b,
            .raw = true,
        });
    }

    /// Doc 81 §7: record `set_global` (`a` = value register, `K[b]` = name)
    /// as a store into the globals table, `hashSetShape` rooted on the
    /// `.globals` seed: a present name, a scalar or bool value, no metatable,
    /// not frozen. A name this recording already snapshotted aborts
    /// `.global_mutable` and memoizes the anchor, so the retry loads that read
    /// per iteration instead (`route_global_reads`).
    pub fn recSetGlobal(self: *RecordingSession, instr: Instr, regs: RegWindow, proto: *const Proto) !void {
        const name = proto.constants[instr.b];
        if (!name.isHeap()) return self.abort(.bad_type);
        const id = objIdentity(name.asHeap());
        if (self.global_seed_keys.contains(id)) return self.abort(.global_mutable);
        const rtab = (try self.globalsTableRef()) orelse return;
        const gh = self.context.globals_header.?;
        try self.hashSetShape(regs, .{
            .tab_in = .{ .ref = rtab, .value = Value.heap(@constCast(gh)) },
            .key = .{ .konst = name },
            .val = instr.a,
            .tab_od = .none,
            .key_od = .b,
            .val_od = .a,
            // Tier 0's `set_global` is a raw store.
            .raw = true,
            .own_global = true,
        });
        if (self.active) try self.global_store_keys.put(self.gpa, id, {});
    }

    /// Doc 53: canonicalize a `get_upval` whose OPEN cell aliases the ANCHOR
    /// frame's own window to the aliased slot's SSA value (the mahina flavor of
    /// LuaJIT `rec_upvalue`'s SSA redirect). Within one recording the cell and
    /// the slot are the same storage, so the lazy `refOfAbs` machinery is exact
    /// by construction — reads see prior anchor-frame stores in order, no
    /// snapshot, no IR guard. Cross-entry soundness comes from a
    /// VALIDATION-ONLY `.upvalue_slot_alias` seed: `guard_func` pins only proto
    /// id, so a same-proto closure from another live activation (whose cell
    /// aliases a DIFFERENT frame) must be caught at entry — the seed re-proves
    /// `closure_in(callee_slot).upvalues[source].loc.open == base + rel` and
    /// declines the candidate otherwise. Mid-episode the relation cannot
    /// change: the anchor never returns mid-trace, and a scope-exit close of
    /// an anchor-window cell would need an on-trace closure creation, which
    /// aborts.
    ///
    /// Fail-closed aborts (all keep the pre-doc-53 `.aliased_input` verdict):
    /// a cell over an INLINED frame's window (`rel >= root_num_registers` —
    /// unreachable today without on-trace closures, doc 24), and depth 0
    /// (lexically impossible: a function cannot capture its own locals as
    /// upvalues). A computed callee, which has no slab slot for the seed,
    /// proves the alias on trace instead (`recComputedUpvalSlotAlias`, doc 77
    /// §6.6).
    fn recUpvalSlotAlias(self: *RecordingSession, dest: u16, source: u16, open_idx: usize) !void {
        const rel_usize = open_idx - self.anchor_abs_base;
        if (rel_usize >= self.root_num_registers) return self.abort(.aliased_input);
        if (self.inline_depth == 0) return self.abort(.aliased_input);
        const rel: u16 = @intCast(rel_usize);
        const path_slot = self.upvalAccessPathSlot() orelse return self.recComputedUpvalSlotAlias(dest, source, rel);
        // path_slot is a real slab slot here — the depth-0 sentinel case was
        // excluded above.
        std.debug.assert(path_slot != UPVALUE_CELL_ANCHOR);

        // Dedup the SEED only — the read itself must always re-resolve through
        // `refOfAbs` so a repeat read after an anchor-frame store to the slot
        // sees the current def (the cell IS the slot), never a cached first ref.
        const key = (@as(u64, @intFromEnum(InputKind.upvalue_slot_alias)) << 32) |
            (@as(u64, path_slot) << 16) | source;
        if (!self.input_dedup.contains(key)) {
            if (self.input_seeds.items.len >= MAX_TRACE_INPUTS) return self.abort(.input_cap);
            try self.input_seeds.append(self.gpa, .{
                .kind = .upvalue_slot_alias,
                .source = source,
                .slot = rel,
                .callee_slot = path_slot,
            });
            // The stored ref is never read back (see above); the map is used as
            // a set keyed on (kind, path, source).
            try self.input_dedup.put(self.gpa, key, 0);
        } else if (std.debug.runtime_safety) {
            // The dedup key excludes `rel`, so a repeat hit MUST re-derive the
            // same aliased slot. Today that's guaranteed by the access-path
            // invariant (same `slot_load` callee ⇒ same closure ⇒ same open
            // cell); assert it so any future widening of callee resolution or
            // on-trace closure support fails loudly here instead of silently
            // entry-validating the wrong slot (codex doc 53 review, item 1).
            for (self.input_seeds.items) |s| {
                if (s.kind == .upvalue_slot_alias and
                    s.callee_slot == path_slot and s.source == source)
                {
                    std.debug.assert(s.slot == rel);
                    break;
                }
            }
        }
        const ref = try self.refOfAbs(rel);
        self.setReg(dest, ref);
    }

    /// Doc 77 §6.6: `recUpvalSlotAlias` for a callee the trace computed (a
    /// method or a metamethod loaded from a table), which has no slab slot
    /// for an entry seed to re-prove the alias from. The trace proves it
    /// itself: `guard_uvslot` exits unless the closure's cell is open over
    /// anchor slot `rel` of the running activation, once per (callee,
    /// upvalue). The read is then that slot's current SSA value, as in doc
    /// 53, so it sees the anchor frame's stores in order.
    fn recComputedUpvalSlotAlias(self: *RecordingSession, dest: u16, source: u16, rel: u16) !void {
        const callee_ref = self.frames[self.inline_depth - 1].callee orelse return self.abort(.cross_frame);
        if (rel > std.math.maxInt(u15)) return self.abort(.input_cap);
        // The `uvload` map, tagged so a guard key never meets a load's.
        const key = (@as(u64, 1) << 48) | (@as(u64, @intCast(callee_ref)) << 16) | source;
        if (!self.uvload_dedup.contains(key)) {
            const aux: trace_ir.UvslotAux = .{ .index = source, .slot = @intCast(rel) };
            self.stampProv(try self.emit(.{ .op = .guard_uvslot, .a = callee_ref, .aux = aux.encode() }), .callee_identity, .loaded, .neutral);
            try self.uvload_dedup.put(self.gpa, key, callee_ref);
        }
        self.setReg(dest, try self.refOfAbs(rel));
    }

    /// Record a `get_upval` inside an inlined callee. A callee reachable as a
    /// `slot_load` in the anchor slab (loaded from an upvalue/global/local of
    /// the anchor frame) gets a per-entry `callee_upvalue` seed, below. A
    /// computed callee (an `hload`ed method, doc 77 §6.6) reads the cell per
    /// iteration instead (`recComputedCalleeUpval`).
    ///
    /// The seed resolves at entry by reading the callee closure from its slab slot
    /// and then resolving `closure.upvalues[source]` through `upvalGet`. The
    /// callee's own seed was appended earlier (when the anchor-frame `get_upval`
    /// that loaded the callee ran), so seed ordering is correct by construction.
    pub fn recCalleeUpval(self: *RecordingSession, dest: u16, source: u16, resolved: Value) !void {
        // The closure running in this frame, as its push recorded it.
        const callee_ref = self.frames[self.inline_depth - 1].callee orelse return self.abort(.cross_frame);

        // A `slot_load` callee's closure is in a known slab slot at entry
        // time, so the cell resolves once per entry. A computed callee (aload,
        // hload, etc.) can't be re-resolved at entry: it loads through the
        // closure the trace holds.
        const callee_ir = self.instrs.items[callee_ref];
        if (callee_ir.op != .slot_load) return self.recComputedCalleeUpval(dest, source, callee_ref, resolved);
        const callee_slot: u16 = @intCast(callee_ir.aux);
        if (self.carried_callee_slots.contains(callee_slot)) return self.recComputedCalleeUpval(dest, source, callee_ref, resolved);

        // Dedup: (callee_upvalue << 32) | (callee_slot << 16) | source.
        // Two different inlined callees might both read upvalue index 0, so the
        // key must incorporate which callee.
        const key = (@as(u64, @intFromEnum(InputKind.callee_upvalue)) << 32) |
            (@as(u64, callee_slot) << 16) | source;
        if (self.input_dedup.get(key)) |ref| {
            self.setReg(dest, ref);
            return;
        }

        if (self.input_seeds.items.len >= MAX_TRACE_INPUTS) return self.abort(.input_cap);
        if (self.next_input_slot == std.math.maxInt(u16)) return self.abort(.input_cap);

        const slot = self.next_input_slot;
        self.next_input_slot += 1;
        const ref = try self.emit(.{ .op = .slot_load, .aux = @intCast(slot), .ty = .unknown });
        try self.entry_slots.append(self.gpa, slot);
        try self.input_seeds.append(self.gpa, .{
            .kind = .callee_upvalue,
            .source = source,
            .slot = slot,
            .callee_slot = callee_slot,
        });
        try self.input_dedup.put(self.gpa, key, ref);
        // Doc 43 P5: the snapshot-vs-store staleness bar, exactly as in
        // `recInputGet`'s depth-0 arm — the context cell is the CALLEE's here
        // (tier-0 executes the callee, so `st.closure` is its closure).
        if (self.context.upval_cell) |cell|
            try self.snapshot_read_cells.put(self.gpa, objIdentity(&cell.header), {});

        // Pin a function callee's identity, or an observed scalar's type (the
        // typed-SLOAD discipline — see recInputGet; pass-through reads feeding
        // φs have no consuming guard, and the array3d iterator's y/z are
        // exactly this shape).
        if (resolved.isHeap() and resolved.heapType() == .function) {
            const cl = function.Closure.fromHeader(resolved.asHeap());
            self.stampProv(try self.emit(.{ .op = .guard_func, .a = ref, .aux = @bitCast(cl.proto.id) }), .callee_identity, .a, .neutral);
        } else if (resolved.isInt() or resolved.isFloat()) {
            try self.guardNum(ref, resolved, .operand_type, .a);
        }
        self.setReg(dest, ref);
    }

    /// Doc 77 §6.6: a `get_upval` in an inlined callee the trace computed (a
    /// method an `__index` chain or a field load returned). `uvload` reads
    /// the cell through the callee ref every time it runs, so nothing about
    /// the cell is seeded or baked, and the callee's `guard_func` pins only
    /// its proto (which fixes the cell count): two closures of one proto read
    /// their own cells. Bart decided proto-only (2026-11-11); doc 77 §6.6
    /// has the soundness argument.
    ///
    /// Aborts:
    ///   * the cell is open over the trace's window (the anchor's or an
    ///     inlined frame's; normally caught earlier by the doc 53 route) →
    ///     `.aliased_input`. A cell open below the anchor stays live and
    ///     unwritten for the whole run, so it reads like a closed one;
    ///   * nil, userdata or another untraced value → `.bad_type`;
    ///   * an anchor window wider than `UvloadAux` holds → `.input_cap`;
    ///   * an upvalue store is pending → `.store_fwd_ambiguity`. The store is
    ///     sunk below the read, and a closure of the same proto can reach the
    ///     stored cell at run time, whatever cell the recording observed. The
    ///     check comes before the dedup, so a repeat read after the store is
    ///     refused too.
    /// A cell that already has an alias class (a recorded store) never
    /// reaches here: `recInputGet` sends it to `recUpvalLoad`, which aborts a
    /// computed callee `.cross_frame`, as does a `set_upval` through one.
    fn recComputedCalleeUpval(self: *RecordingSession, dest: u16, source: u16, callee_ref: Ref, resolved: Value) !void {
        if (self.context.upval_cell == null) return self.abort(.nyi_opcode);
        for (self.pending_stores.items) |ps| {
            if (ps.op != .ustore) continue;
            self.dbg("uvload: an upvalue store is pending; the computed callee's cell may be it", .{});
            return self.abort(.store_fwd_ambiguity);
        }
        if (self.context.upval_open) |open_idx| {
            if (open_idx >= self.writableAbsBase()) return self.abort(.aliased_input);
            if (self.kind == .glue) {
                self.glue_max_open_upval_slot = if (self.glue_max_open_upval_slot) |m| @max(m, open_idx) else open_idx;
            }
        }
        if (self.anchor_num_registers > std.math.maxInt(u15)) return self.abort(.input_cap);
        const key = (@as(u64, @intCast(callee_ref)) << 16) | source;
        if (self.uvload_dedup.get(key)) |ref| {
            self.setReg(dest, ref);
            return;
        }
        const heap_type: ?object.ObjectType = if (resolved.isHeap()) resolved.heapType() else null;
        if (heap_type) |ht| switch (ht) {
            .function, .table, .string, .bytes, .native => {},
            else => return self.abort(.bad_type),
        } else if (!(resolved.isInt() or resolved.isFloat() or resolved.isBool())) return self.abort(.bad_type);
        const aux: trace_ir.UvloadAux = .{ .index = source, .window = @intCast(self.anchor_num_registers) };
        const rload = try self.emit(.{ .op = .uvload, .a = callee_ref, .aux = aux.encode(), .ty = obsTypeOf(resolved) });
        // The fused tag exit, like `hload`'s; the subtype pin follows.
        self.stampProv(rload, .field_type, .loaded, .neutral);
        try self.uvload_dedup.put(self.gpa, key, rload);
        self.setReg(dest, rload);
        if (heap_type) |ht| switch (ht) {
            .function => {
                const cl = function.Closure.fromHeader(resolved.asHeap());
                self.stampProv(try self.emit(.{ .op = .guard_func, .a = rload, .aux = @bitCast(cl.proto.id) }), .callee_identity, .loaded, .neutral);
            },
            .table => {
                const tbl = table_mod.Table.fromHeader(resolved.asHeap());
                self.stampProv(try self.emit(.{ .op = .guard_table, .a = rload, .aux = metaAux(tbl) | GUARD_TABLE_ALLOW_GRID }), .field_type, .loaded, .neutral);
            },
            .bytes => try self.guardBytes(rload, .loaded),
            .string => self.stampProv(try self.emit(.{ .op = .guard_string, .a = rload }), .field_type, .loaded, .neutral),
            // Pinned by its consumer, as for an `hload`ed native.
            .native => {},
            else => unreachable,
        } else if (!resolved.isBool()) try self.guardNum(rload, resolved, .field_type, .loaded);
    }

    /// Record a `get_global` inside an inlined callee (doc 43 P4 — unblocks
    /// `assert(...)` and every other global read in an inlined body). The
    /// bytecode's constant-pool index refers to the CALLEE's proto — a key set
    /// the entry seeder cannot reach — so the seed carries the key VALUE
    /// itself: the interned name string is copied into the TRACE's const pool
    /// (`ct.consts`, the `hash_cell` precedent) and `source` is its index;
    /// entry resolution is proto-free (`globals.get(ct.consts[source])`).
    /// Works for computed callees (an hload'd method) as well as slab-slot
    /// ones — the name is fixed at record time, and callee identity is pinned
    /// independently (`recCall`'s guard_func / the arm's guard_builtin). The
    /// P0b store-bar discipline already ran in `recInputGet` (kind was
    /// `.global` there). Dedup keys on the interned name's address (interned
    /// strings are VM-deduped, so two protos naming one global share it).
    pub fn recCalleeGlobal(self: *RecordingSession, dest: u16, key: Value, resolved: Value) !void {
        if (!key.isHeap() or key.heapType() != .string) return self.abort(.bad_type);
        const dkey = objIdentity(key.asHeap());
        if (self.callee_global_dedup.get(dkey)) |ref| {
            self.setReg(dest, ref);
            return;
        }

        if (self.input_seeds.items.len >= MAX_TRACE_INPUTS) return self.abort(.input_cap);
        if (self.next_input_slot == std.math.maxInt(u16)) return self.abort(.input_cap);

        // Intern the key into the trace const pool WITHOUT emitting a `konst`
        // IR instruction (nothing on the trace reads the name; a dangling heap
        // konst would only complicate native proving).
        const const_idx: u32 = @intCast(self.consts.items.len);
        try self.consts.append(self.gpa, key);

        const slot = self.next_input_slot;
        self.next_input_slot += 1;
        const ref = try self.emit(.{ .op = .slot_load, .aux = @intCast(slot), .ty = .unknown });
        try self.entry_slots.append(self.gpa, slot);
        const global_hrefk_aux: i32 = if (self.context.globals_header) |gh|
            hrefkAuxOf(table_mod.Table.fromHeaderConst(gh), key)
        else
            -1;
        try self.input_seeds.append(self.gpa, .{
            .kind = .callee_global,
            .source = const_idx,
            .slot = slot,
            .hrefk_aux = global_hrefk_aux,
        });
        try self.callee_global_dedup.put(self.gpa, dkey, ref);

        // Pin a function value's identity, or an observed scalar's type (the
        // typed-SLOAD discipline — see recInputGet).
        if (resolved.isHeap() and resolved.heapType() == .function) {
            const cl = function.Closure.fromHeader(resolved.asHeap());
            self.stampProv(try self.emit(.{ .op = .guard_func, .a = ref, .aux = @bitCast(cl.proto.id) }), .callee_identity, .a, .neutral);
        } else if (resolved.isInt() or resolved.isFloat()) {
            try self.guardNum(ref, resolved, .operand_type, .a);
        }
        self.setReg(dest, ref);
    }

    // --- closed-cell upvalue access (doc 43 P5) -----------------------------

    /// Resolve the CURRENT frame's closure access path for an upvalue op:
    /// depth 0 → the anchor closure (`UPVALUE_CELL_ANCHOR` sentinel); depth > 0
    /// → the inlined callee's slab slot, requiring the callee ref to be a
    /// `slot_load` — the P2×P5 invariant inherited verbatim from
    /// `recCalleeUpval`: `guard_func` pins only `Proto.id`, so a COMPUTED
    /// (hload'd) callee's cells cannot be re-resolved at entry and two
    /// same-proto closures would silently swap cells. Null → caller aborts
    /// `.cross_frame`.
    fn upvalAccessPathSlot(self: *const RecordingSession) ?u16 {
        if (self.inline_depth == 0) return if (self.glue_pops_used > 0) null else UPVALUE_CELL_ANCHOR;
        const callee_ref = self.frames[self.inline_depth - 1].callee orelse return null;
        const callee_ir = self.instrs.items[callee_ref];
        if (callee_ir.op != .slot_load) return null;
        const slot: u16 = @intCast(callee_ir.aux);
        if (self.carried_callee_slots.contains(slot)) return null;
        return slot;
    }

    /// Get-or-create the alias class for an observed closed cell, seen through
    /// access path `(path_slot, source)`. One `uref` (and one synthetic slab
    /// slot) per distinct `*Upvalue`; a NEW path onto an EXISTING class appends
    /// a VERIFIER seed (entry re-proves the record-time MUST-alias relation),
    /// and an already-seen path appends nothing. Returns null after aborting
    /// (budget exhaustion, or the defensive same-path/different-cell case).
    fn ensureUpvalClass(self: *RecordingSession, cell: *function.Upvalue, path_slot: u16, source: u16) !?Ref {
        const addr = objIdentity(&cell.header);
        const existing = self.upvalue_cell_classes.get(addr);
        const pkey = (@as(u64, path_slot) << 16) | source;
        if (self.upvalue_path_dedup.contains(pkey)) {
            // A path is (slab slot, upvalue index); the closure in that slot is
            // fixed for the whole recording (slot_load = the entry value, and a
            // body overwrite re-maps the register to a non-slot_load ref that
            // fails the gate above), so a seen path re-resolving to a DIFFERENT
            // cell is a recorder invariant break — fail closed.
            if (existing) |uref| return uref;
            self.abort(.bad_type);
            return null;
        }
        if (self.input_seeds.items.len >= MAX_TRACE_INPUTS) {
            self.abort(.input_cap);
            return null;
        }
        if (existing) |uref| {
            // New verifier path for an existing class: same slab slot, no write.
            const slot: u16 = @intCast(self.instrs.items[@intCast(uref)].aux);
            try self.input_seeds.append(self.gpa, .{
                .kind = .upvalue_cell,
                .source = source,
                .slot = slot,
                .callee_slot = path_slot,
                .verify = true,
            });
            try self.upvalue_path_dedup.put(self.gpa, pkey, {});
            return uref;
        }
        if (self.next_input_slot == std.math.maxInt(u16)) {
            self.abort(.input_cap);
            return null;
        }
        const slot = self.next_input_slot;
        self.next_input_slot += 1;
        const uref = try self.emit(.{ .op = .uref, .aux = @intCast(slot), .ty = .unknown });
        try self.entry_slots.append(self.gpa, slot);
        try self.input_seeds.append(self.gpa, .{
            .kind = .upvalue_cell,
            .source = source,
            .slot = slot,
            .callee_slot = path_slot,
            .verify = false,
        });
        try self.upvalue_cell_classes.put(self.gpa, addr, uref);
        try self.upvalue_path_dedup.put(self.gpa, pkey, {});
        return uref;
    }

    /// Resolve a closed-cell read against the deferred-store buffer. Class
    /// identity IS cell identity (one `uref` per observed `*Upvalue`), so the
    /// alias lattice is exact: same token → MUST (forward the newest pending
    /// value), different token → NO (distinct observed cells), and there is no
    /// MAY case. Table-part stores can never alias a cell's owned `Value`.
    /// Walks newest→oldest (last-writer-wins); fail-closed on unknown store ops.
    fn forwardPendingUload(self: *RecordingSession, dst: u16, uref: Ref) bool {
        var n = self.pending_stores.items.len;
        while (n > 0) {
            n -= 1;
            const ps = self.pending_stores.items[n];
            switch (ps.op) {
                .astore, .hstore => continue,
                .ustore => {},
                else => {
                    self.abort(.bad_type);
                    return true;
                },
            }
            if (ps.aref != uref) continue;
            self.setReg(dst, ps.value);
            return true;
        }
        return false;
    }

    /// Record a closed-cell upvalue READ through the per-iteration `uload`
    /// path (instead of the per-entry snapshot). Reached when the cell's alias
    /// class already exists (a read after a recorded store MUST see the
    /// pending value), or when the anchor's `upvalue_mutable` memo routed all
    /// scalar reads here so a later `set_upval` can record. Mirrors
    /// `hashGetShape`'s load discipline: `uload ty=obs` is the fused tag pin
    /// (a bool's ONLY pin); int/float additionally get the consumer `guardNum`.
    fn recUpvalLoad(self: *RecordingSession, dest: u16, source: u16, cell: *function.Upvalue, resolved: Value) !void {
        if (cell.isOpen()) return self.abort(.nyi_opcode); // v1: closed cells only
        if (!(resolved.isInt() or resolved.isFloat() or resolved.isBool())) return self.abort(.bad_type);
        const path_slot = self.upvalAccessPathSlot() orelse return self.abort(.cross_frame);
        const uref = (try self.ensureUpvalClass(cell, path_slot, source)) orelse return;
        if (self.forwardPendingUload(dest, uref)) return;
        const rload = try self.emit(.{ .op = .uload, .a = uref, .ty = obsTypeOf(resolved) });
        self.stampProv(rload, .field_type, .loaded, .neutral);
        self.setReg(dest, rload);
        // The consumer type pin, exactly the hload discipline: int/float get a
        // deduped guardNum; a bool's strict pin IS the uload tag exit.
        if (!resolved.isBool()) try self.guardNum(rload, resolved, .field_type, .loaded);
    }

    /// Record `set_upval` — a write through a CLOSED upvalue cell (doc 43 P5,
    /// scalar values only in v1). The store follows the C1 sink discipline of
    /// `hashSetShape` (deferred below every guard when the trace has a prior
    /// heap load, so any side-exit leaves it un-executed and deopt-replay
    /// applies it exactly once), and the value-type pin is `hashSetShape`'s
    /// verbatim (guardNum for scalars, static proof for bools). Aborts:
    ///   * no resolved cell (defensive) / OPEN cell (the LuaJIT SSA-redirect
    ///     case, deferred) → `.nyi_opcode`;
    ///   * non-scalar or nil value → `.bad_type` (heap-valued stores need the
    ///     native write-barrier ABI, deferred with its own doc 43 bullet);
    ///   * the cell was already SNAPSHOT-read this recording →
    ///     `.upvalue_mutable`, memoizing the anchor so the retry routes reads
    ///     through `uload` (see the AbortReason doc);
    ///   * computed callee at depth > 0 → `.cross_frame` (the P2×P5 gate).
    pub fn recSetUpval(self: *RecordingSession, instr: Instr, regs: RegWindow) !void {
        const cell = self.context.upval_cell orelse return self.abort(.nyi_opcode);
        const vval = regs.get(instr.a);
        if (!(vval.isInt() or vval.isFloat() or vval.isBool())) return self.abort(.bad_type);
        if (cell.isOpen()) return self.abort(.nyi_opcode);
        if (self.snapshot_read_cells.contains(objIdentity(&cell.header))) return self.abort(.upvalue_mutable);
        const path_slot = self.upvalAccessPathSlot() orelse return self.abort(.cross_frame);
        var rval = try self.refOf(instr.a);
        if (vval.isBool()) {
            // Doc 57: pin an untyped input, then require a proven bool (the
            // same rule as `recHashSet`).
            if (try self.pinPrim(rval, vval, .a)) |k| rval = k;
            if (!self.boolTyped(rval)) return self.abort(.nyi_opcode);
        } else {
            try self.guardNum(rval, vval, .value_type, .a);
        }
        const uref = (try self.ensureUpvalClass(cell, path_slot, instr.b)) orelse return;
        if (self.traceHasHeapLoad()) {
            // Doc 45 D3: no sunk stores on a precise candidate (see astore).
            if (self.precise) return self.abort(.nyi_opcode);
            try self.pending_stores.append(self.gpa, .{
                .aref = uref,
                .value = rval,
                .lane_ord = 0,
                .op = .ustore,
                .ord = self.cur_ord,
            });
        } else {
            _ = try self.emit(.{ .op = .ustore, .a = uref, .b = rval });
        }
    }

    /// Doc 39: `pc` anchors a *plain while* loop — at least one plain backward
    /// `jmp` targets it, and no conditional backward jump (a repeat-until
    /// back-edge) or loop-op back-edge (`for_loop`/`tfor_loop`/`jfor_loop`)
    /// does. Pure bytecode geometry as a standalone predicate. Unmemoized: it
    /// runs at most once per anchor-return of an otherwise-eligible root
    /// recording, never on the dispatch hot path.
    /// Doc 39: ops admissible inside a type-stabilizing peel (the register-only
    /// rule, enforced over BOTH passes). A WHITELIST, fail-closed: any op not
    /// listed — stores (`astore`/`astore_append`/`hstore`/`gstore`), allocating
    /// producers (the `.alloc` class), match-scratch writers
    /// (`smatch`/`sfindp`/`sgmatch`/`scap_*`), the gmatch cursor
    /// (`sgm_setpos`), grid ops, `guard_gc`, and anything added later —
    /// declines the peel at pass 1 or aborts it at pass 2. Heap READS are
    /// admitted: effect-free, guarded, and their run-once values persist under
    /// the E1 executor contract.
    fn peelAdmissibleOp(op: IrOp) bool {
        return switch (op) {
            .konst,
            .slot_load,
            .phi,
            .preheader,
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
            .eq,
            .ne,
            .lt,
            .le,
            .ult,
            .neg,
            .not,
            .bnot,
            .int_of_float,
            .guard_int,
            .guard_float,
            .guard_number,
            .guard_true,
            .guard_false,
            .guard_is_nil,
            .guard_is_false,
            .guard_is_true,
            .guard_bool,
            .guard_func,
            .guard_room,
            .guard_builtin,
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
            .iabs,
            .fabs,
            .imin,
            .imax,
            .fmin,
            .fmax,
            .aref,
            .aload,
            .href,
            .hload,
            .load_meta,
            .tis_frozen,
            .uvload,
            .guard_uvslot,
            .alen,
            .tlen,
            .guard_table,
            .guard_lane,
            .guard_bounds,
            .guard_present,
            .guard_hash,
            .blen,
            .bload,
            .guard_bytes,
            .slen,
            .guard_string,
            .scp,
            .scodes_step,
            => true,
            else => false,
        };
    }

    /// Doc 39 Phase 0/1 entry decision, called at the FIRST anchor-return of a
    /// recording (from `closeTrace`, before `commit` — never an error out of
    /// commit, which would gate `.commit_failure`). Returns true when
    /// `closeTrace` should return WITHOUT committing: either the peel was
    /// entered (marker emitted, recording continues into iteration 2), or a
    /// mid-entry OOM aborted the recording.
    ///
    /// Eligibility (doc 40 Phase 2 lifts the doc-39 `.root`-only gate): any
    /// recording kind closing as `.loop` at its own plain-while anchor — the
    /// reset-to-int glue records exclusively through the side / continuation
    /// channels (LLEAVE aborts a root on its anchor loop's own exit edge), so
    /// a `.root`-only peel fires on neither fft DOA shape. Side recordings
    /// that link elsewhere stay out (`link_target` below). The rest of the
    /// gate is unchanged: anchor frame closed (no inlining / multret shadow
    /// open), register-only iteration 1 (no pending stores, no allocations,
    /// whitelist-pure IR).
    ///
    /// The instability sweep (doc 40 Phase 3, bidirectional) covers the
    /// anchor window `[0, anchor_num_registers)` only, per-slot: a `.def`
    /// slot whose proven entry kind contradicts the numeric kind its carried
    /// value actually delivers at this anchor return. int-entry/float-carry
    /// is doc 39's RV-3-bailing forward shape; float-entry/int-carry is the
    /// F1-reverse reset-to-int shape (fft_bitreverse's `k = n`). The carried
    /// side reads the LIVE anchor-return register, not the ref's IR `ty` —
    /// an unguarded `slot_load` carries `.ty = .unknown` (exactly the `k = n`
    /// store), while recording is concrete execution, so the live value IS
    /// what the back-edge φ would deliver.
    fn maybeEnterPeel(self: *RecordingSession, regs: RegWindow) bool {
        if (!self.options.peel) return false;
        // Doc 45 D3: no peeling on a precise candidate (snapshots assume one
        // guest-ordered stream; allocations-in-peels are an explicit deferral).
        if (self.precise) return false;
        const rec = self;
        if (rec.link_target != null) return false;
        if (rec.inline_depth != 0) return false;
        if (rec.multret_top != null) return false;
        if (rec.pending_stores.items.len != 0) return false;
        if (rec.guard_gc_ref != null or rec.alloc_count != 0) return false;
        if (!isPlainWhileAnchor(rec.anchor.proto, rec.anchor.pc)) return false;
        // Instability sweep before the (linear) purity scan: the sweep is the
        // rarer pass condition, so most closes stop here. Bidirectional
        // (doc 40 Phase 3), per-slot — one recording may widen one slot and
        // narrow another; any single mismatch makes the close unstable.
        var unstable = false;
        for (rec.reg_map[0..rec.anchor_num_registers], 0..) |s, slot| {
            if (s.state != .def or s.entry_kind == .none) continue;
            const v = regs.get(@intCast(slot));
            unstable = switch (s.entry_kind) {
                .int => v.isFloat(),
                .float => v.isInt(),
                .none => unreachable,
            };
            if (unstable) break;
        }
        if (!unstable) return false;
        for (rec.instrs.items) |ins| {
            if (!peelAdmissibleOp(ins.op)) return false;
        }
        // Enter. Snapshot allocation first — a failure here declines cleanly
        // with the stream untouched (ordinary close proceeds).
        const slots = self.gpa.alloc(PeelSlot, rec.anchor_num_registers) catch return false;
        for (slots, rec.reg_map[0..rec.anchor_num_registers]) |*ps, s| {
            ps.* = .{ .ref = s.ref, .state = s.state };
        }
        _ = self.emit(.{ .op = .preheader }) catch {
            // The stream may hold a half-appended marker (instrs vs exit_prov
            // skew) — the recording cannot continue OR commit. Abort; `reset`
            // restores the invariant, exactly as any mid-recording emit OOM.
            self.gpa.free(slots);
            self.abort(.alloc);
            return true;
        };
        rec.peel = .{ .mark_len = rec.instrs.items.len, .slots = slots };
        self.peel_notice = .{ .enter = .{ .anchor_pc = self.anchor.pc, .marker = rec.instrs.items.len - 1 } };
        return true;
    }

    /// Doc 39 Phase 1 close, at the SECOND anchor-return of a peeled recording:
    /// verify the body pass stayed register-only (a forbidden effect means
    /// iteration 2 took a path iteration 1 didn't — abort, ordinary strikes)
    /// and type-stable, then patch every internal φ's back-edge `b` from the
    /// slot's body-final ref (or `a` — a constant carry — when the body only
    /// read it). Returns false when the recording must abort
    /// `.type_instability` instead of committing.
    fn finishPeel(self: *RecordingSession, p: *PeelState) bool {
        const rec = self;
        if (rec.link_target != null) return false; // a peeled root never link-closes
        if (rec.pending_stores.items.len != 0) return false;
        if (rec.guard_gc_ref != null or rec.alloc_count != 0) return false;
        for (rec.instrs.items[p.mark_len..]) |ins| {
            if (!peelAdmissibleOp(ins.op)) return false;
        }
        for (p.slots, 0..) |*ps, slot| {
            const pr = ps.phi_ref orelse continue;
            const phi_ins = &rec.instrs.items[@intCast(pr)];
            const cur = rec.reg_map[slot].ref;
            // Body redefined the slot → carry the body-final def; body only
            // read it → constant carry (`b = a`; the init is a run-once value
            // whose executor slot persists, so re-carrying it is exact).
            const b: Ref = if (cur != pr) cur else phi_ins.a;
            // Stability recheck against the φ's carried type (stamped from the
            // iteration-1 def at creation): a mismatch is a genuine
            // per-iteration flip-flop — uncompilable before the peel, stays so.
            // Doc 89 §6.14: unless only exit records named the φ (no body
            // read): then the records go (the trace keeps entry replay, as
            // before records named φs) and the φ becomes an inert constant
            // carry that nothing reads.
            if (rec.instrs.items[@intCast(b)].ty != phi_ins.ty) {
                if (ps.phi_read) return false;
                p.records_ok = false;
                phi_ins.b = phi_ins.a;
                continue;
            }
            phi_ins.b = b;
        }
        // Doc 89 §6.14: a body record that named a slot's iteration-1
        // binding is exact only if the body never replaced it (its final
        // binding is still that, or the internal φ, a constant carry when
        // nothing wrote it). Otherwise from the third trip on the slot holds
        // the previous trip's value, which the record cannot name: keep no
        // records (LuaJIT would give the slot a PHI).
        for (p.slots, rec.reg_map[0..p.slots.len]) |ps, s| {
            if (!ps.record_named) continue;
            if (s.ref == ps.ref) continue;
            if (ps.phi_ref) |pr| if (s.ref == pr) continue;
            p.records_ok = false;
            break;
        }
        self.peel_notice = .{ .close = .{ .anchor_pc = self.anchor.pc, .begin = p.mark_len, .end = rec.instrs.items.len } };
        return true;
    }

    /// Doc 57 P3: which kind of contradiction `loopCloseDefeat` found —
    /// `.numeric` if any int/float one (never fixable by another iteration,
    /// so it wins), else `.pins` if only value pins are contradicted (the
    /// close may unroll), else `.none`.
    const CloseDefeat = enum { none, pins, numeric };

    /// LuaJIT's typed SLOAD for a loop-carried copy. A slot the body sets to
    /// another slot's entry value (`a, b = b, a + i` sets `a` to `b`'s) carries
    /// that load around the back-edge, and if nothing in the body inspected
    /// it, the load has no type: the φ is untyped and native refuses the
    /// trace. Guard such a load with the type it delivers, which is the live
    /// value of the slot it was copied into (the same `Value`). A number gets
    /// `guard_int`/`guard_float`, which native hoists to an entry tag check
    /// like any guard on a `slot_load`. A table with no metatable gets
    /// `guard_table` and a string `guard_string`, the guards the body would
    /// have emitted had it used the value; native carries either as a heap
    /// φ. A bool gets `guard_bool`, either value: a pin (`guard_is_*`) would
    /// fail every time the copy changes. `loopCloseDefeat`, run next, sees
    /// these like the others.
    fn typeCarriedLoads(self: *RecordingSession, regs: RegWindow) !void {
        if (self.inline_depth != 0) return;
        const finalizer = @import("trace_finalize.zig");
        var live_buf: [finalizer.PHI_LIVE_WORDS]u64 = undefined;
        const live = finalizer.phiLiveRow(self, &live_buf);
        var slot: u16 = 0;
        while (slot < self.anchor_num_registers) : (slot += 1) {
            const s = self.reg_map[slot];
            if (s.state != .def) continue;
            const ins = self.instrs.items[@intCast(s.ref)];
            if (ins.op != .slot_load or ins.aux < 0 or ins.aux >= self.anchor_num_registers) continue;
            if (self.guarded_refs.contains(s.ref)) continue;
            if (!finalizer.phiWritebackKept(self, slot, live)) continue;
            const v = regs.get(slot);
            if (v.isInt()) {
                try self.guard(s.ref, .guard_int, .operand_type, .none);
            } else if (v.isFloat()) {
                try self.guard(s.ref, .guard_float, .operand_type, .none);
            } else if (v.isBool()) {
                try self.guard(s.ref, .guard_bool, .operand_type, .none);
            } else if (v.isHeap()) {
                const op: IrOp = switch (v.heapType()) {
                    .table => if (table_mod.Table.fromHeader(v.asHeap()).metatable == null) .guard_table else continue,
                    .string => .guard_string,
                    .bytes => .guard_bytes,
                    else => continue,
                };
                // The body's own heap guards are emitted raw, not through
                // `guard`, so `guarded_refs` does not see them.
                if (self.hasGuardOn(s.ref, op)) continue;
                self.stampProv(try self.emit(.{ .op = op, .a = s.ref, .aux = if (op == .guard_table) GUARD_TABLE_ALLOW_GRID else 0 }), .operand_type, .none, .neutral);
            }
        }
    }

    fn hasGuardOn(self: *const RecordingSession, ref: Ref, op: IrOp) bool {
        for (self.instrs.items[@intCast(ref + 1)..]) |g| {
            if (g.op == op and g.a == ref) return true;
        }
        return false;
    }

    /// Doc 40 Phase 1 — commit preflight: would this `.loop` close be
    /// self-defeating? A trace whose entry fingerprint pins a carried slot to
    /// one numeric kind while its back-edge φ would store the other can never
    /// take its own back-edge: every entry runs exactly one iteration, exits
    /// on the entry guard, and the accounting machinery mistakes it for
    /// healthy forever (`completed > 0` clears the anchor penalty each entry;
    /// no want channel fires — the doc 40 "failure loop"). Such a close is
    /// refused BEFORE `commit` mutates anything (codex finding 4), keeping the
    /// anchor's accounting live and the producing channel retrying under the
    /// record gate.
    ///
    /// Scope (codex finding 6): proven int↔float contradictions —
    /// `guard_number` matches both numeric kinds and non-numeric carried slots
    /// have legitimate specialized load/store relationships — plus doc 57's
    /// value pins, where any carried value other than the pin contradicts
    /// (the pin is also an entry-fingerprint guard). The ENTRY side
    /// mirrors the fingerprint-extraction criteria exactly (a guard over a
    /// `slot_load` of an anchor-window slot — `matchesFingerprint` is what
    /// makes the contradiction fatal at re-entry); the STORE side reads the
    /// live anchor-return registers. Commit's φ-emission slot filter is
    /// mirrored too: a slot that gets no φ is never written at the back-edge,
    /// so its entry guard cannot be contradicted.
    fn loopCloseDefeat(self: *const RecordingSession, regs: RegWindow) CloseDefeat {
        // The live-value read below indexes the ANCHOR frame; at inline depth
        // the window belongs to a callee. Depth-0 covers every channel the
        // reset-to-int shape records through (glue side / continuation).
        if (self.inline_depth != 0) return .none;
        const finalizer = @import("trace_finalize.zig");
        var live_buf: [finalizer.PHI_LIVE_WORDS]u64 = undefined;
        const live = finalizer.phiLiveRow(self, &live_buf);
        var found: CloseDefeat = .none;
        const instrs = self.instrs.items;
        for (instrs, 0..) |ins, i| {
            switch (ins.op) {
                .guard_int, .guard_float, .guard_is_nil, .guard_is_false, .guard_is_true, .guard_bool => {},
                else => continue,
            }
            const ref: usize = @intCast(ins.a);
            if (ref >= i or instrs[ref].op != .slot_load) continue;
            const slot: usize = @intCast(instrs[ref].aux);
            if (slot >= self.anchor_num_registers) continue;
            const s = self.reg_map[slot];
            if (s.state != .def) continue; // read-only slot: no φ, no back-edge write
            if (!finalizer.phiWritebackKept(self, @intCast(slot), live)) continue;
            // STORE side: the LIVE value at this anchor return. Recording is
            // concrete execution, so this is exactly what the φ delivers on
            // the recorded path. (The IR `ty` is useless here: an unguarded
            // `slot_load` store — the fft `k = n` reset — is `.unknown`.)
            const v = regs.get(@intCast(slot));
            switch (ins.op) {
                .guard_int => if (v.isFloat()) return .numeric,
                .guard_float => if (v.isInt()) return .numeric,
                // Doc 57 §4.3 (LuaJIT GFAIL/TYPEINS): a value-specialized input
                // must carry exactly its pin around the back-edge, or iteration
                // 2 fails the pin every time — the flipped bool (`b = not b`).
                // Whatever produced the carried value, only strict equality
                // with the pin is stable. P3 unrolls on this kind alone.
                .guard_is_nil, .guard_is_false, .guard_is_true => if (!trace_ir.primPinPasses(ins.op, v) or !self.pinCarried(@intCast(ref), ins.op, s.ref)) {
                    found = .pins;
                },
                // Doc 63 §5.10.7: a bool copy that comes back as something
                // else (`a, b = b, a` over a bool and a number) is periodic,
                // like a flipped pin, so it may unroll too.
                .guard_bool => if (!v.isBool()) {
                    found = .pins;
                },
                else => unreachable,
            }
        }
        return found;
    }

    /// Doc 63 §5.10.7: does the pinned load `ref` get its pin back at the
    /// back-edge on every iteration, not just the recorded one? The live value
    /// matching says only the latter. A write-back that is another slot's
    /// load (a rotation, `a, b, c = b, c, a`) carries whatever that slot held,
    /// so the pin holds only if that load is pinned to the same value (or is
    /// `ref` itself). Typed carried loads make such loads `guard_bool`, not
    /// pins: a period-3 bool rotation otherwise matched on the recorded
    /// iteration, closed, and failed its pin every third iteration.
    fn pinCarried(self: *const RecordingSession, ref: Ref, pin: IrOp, writeback: Ref) bool {
        if (writeback == ref) return true;
        if (self.instrs.items[@intCast(writeback)].op != .slot_load) return true;
        const g = self.guarded_refs.get(writeback) orelse return false;
        return self.instrs.items[g].op == pin;
    }

    pub fn deinit(self: *RecordingSession, gpa: std.mem.Allocator) void {
        // A pending peel exists only after `reset`, which set `self.gpa`.
        self.clearPendingLinkClose(.deinit);
        if (self.peel) |p| gpa.free(p.slots);
        self.pending_stores.deinit(gpa);
        self.input_seeds.deinit(gpa);
        self.input_dedup.deinit(gpa);
        self.hash_cell_dedup.deinit(gpa);
        self.callee_global_dedup.deinit(gpa);
        self.uvload_dedup.deinit(gpa);
        self.upvalue_cell_classes.deinit(gpa);
        self.upvalue_path_dedup.deinit(gpa);
        self.snapshot_read_cells.deinit(gpa);
        self.global_seed_keys.deinit(gpa);
        self.global_store_keys.deinit(gpa);
        self.alias_stores.deinit(gpa);
        self.instrs.deinit(gpa);
        self.consts.deinit(gpa);
        self.entry_slots.deinit(gpa);
        self.exit_prov.deinit(gpa);
        self.rec_path.deinit(gpa);
        self.guarded_refs.deinit(gpa);
        self.lane_pins.deinit(gpa);
        self.konst_map.deinit(gpa);
        self.contract_scratch.deinit(gpa);
        self.pin_scratch.deinit(gpa);
        if (self.reg_map.len != 0) gpa.free(self.reg_map);
        if (self.snap_scratch.len != 0) gpa.free(self.snap_scratch);
        if (self.snap_builder_init) self.snap_builder.deinit();
        self.host_sites.deinit(gpa);
        self.exit_snap_by_ord.deinit(gpa);
        self.src_by_ord.deinit(gpa);
        if (self.exit_undo_prev.len != 0) gpa.free(self.exit_undo_prev);
        if (self.exit_undo_stamp.len != 0) gpa.free(self.exit_undo_stamp);
        if (self.exit_def_bits.len != 0) gpa.free(self.exit_def_bits);
    }

    /// The production entry: `reset` for a VM whose `Config.debug_log` is
    /// `debug_log` (the `dbg` gate). Every `TraceState` arming path goes
    /// through here, so no recording runs with a stale gate; hand-driven
    /// recorder tests call `reset` and stay silent (the field's default).
    pub fn start(self: *RecordingSession, gpa: std.mem.Allocator, anchor: AnchorKey, num_registers: u16, debug_log: bool) !void {
        self.debug_log = debug_log;
        return self.reset(gpa, anchor, num_registers);
    }

    /// Doc 89 §6.19 E3: open the inlined frames `frames` this just-started
    /// recording begins in, as though it had inlined their calls itself
    /// (LuaJIT's `lj_snap_replay` seeds a side trace's frames the same way).
    /// The slab holds every slot of their windows, so their registers stay
    /// `.undef` and load lazily like the root's. Their closures it does not
    /// hold: each is an entry seed of its own (`InputKind.entry_closure`),
    /// which is what an upvalue read in the frame goes through. The recording
    /// was started with `frames.window()` registers.
    ///
    /// Each frame returns as `returnWiring` says, like one it pushed.
    pub fn openEntryFrames(self: *RecordingSession, frames: *const trace_snapshot.EntryFrames) std.mem.Allocator.Error!void {
        std.debug.assert(self.active and self.inline_depth == 0 and self.instrs.items.len == 0);
        std.debug.assert(trace_code.isFramedAnchor(self.anchor.pc) and self.anchor_num_registers == frames.window());
        std.debug.assert(frames.fitsSlots()); // `internExitAnchor` refused the rest
        self.root_num_registers = self.anchor.proto.num_registers;
        self.entry_frames = frames.*;
        var caller = self.anchor.proto;
        var caller_off: u32 = 0;
        for (frames.items(), 0..) |f, i| {
            const slot = self.next_input_slot;
            self.next_input_slot += 1;
            const closure = try self.emit(.{ .op = .slot_load, .aux = @intCast(slot), .ty = .unknown });
            try self.entry_slots.append(self.gpa, slot);
            try self.input_seeds.append(self.gpa, .{ .kind = .entry_closure, .source = @intCast(i), .slot = slot });
            self.frame_images[i] = f;
            self.frame_images[i].closure = closure;
            self.frames[i] = inlineFrameOf(caller, caller_off, self.frame_images[i]);
            caller = f.proto.?;
            caller_off = f.base_off;
        }
        self.inline_depth = frames.len;
        self.base_off = caller_off;
    }

    /// Clear the buffer and arm a fresh recording for `anchor` over a frame with
    /// `num_registers` registers. Reuses retained capacity; only (re)allocates
    /// `reg_map` when the register count changes.
    pub fn reset(self: *RecordingSession, gpa: std.mem.Allocator, anchor: AnchorKey, num_registers: u16) !void {
        self.gpa = gpa;
        self.context = .{};
        self.peel_notice = null;
        self.abort_notice = null;
        self.close_requested = false;
        self.active = false;
        self.side_src = null;
        self.multret_top = null; // doc 27 §3a: never inherit a stale shadow
        self.link_target = null;
        self.link_kind = .inner_root;
        self.link_root = null;
        self.glue_avail_pop_count = 0;
        self.glue_reserved_shift = 0;
        self.glue_pops_used = 0;
        self.glue_unused_shift = 0;
        self.glue_meta = null;
        self.glue_untraced_for = null;
        self.glue_max_open_upval_slot = null;
        self.terminal_close = null;
        self.pending_link_provenance = null;
        self.clearPendingLinkClose(.reset);
        self.no_link_peel = false; // doc 47 A: `startRecording` seeds the anchor memo after reset
        self.inline_depth = 0;
        if (self.peel) |p| gpa.free(p.slots);
        self.peel = null;
        self.unroll_used = 0;
        self.unroll_mark_len = 0;
        self.loop_iterations = 0;
        self.instrs.clearRetainingCapacity();
        self.consts.clearRetainingCapacity();
        self.entry_slots.clearRetainingCapacity();
        self.exit_prov.clearRetainingCapacity();
        self.rec_path.clearRetainingCapacity();
        self.rec_path_ok = true;
        self.guarded_refs.clearRetainingCapacity();
        self.lane_pins.clearRetainingCapacity();
        self.konst_map.clearRetainingCapacity();
        self.input_seeds.clearRetainingCapacity();
        self.input_dedup.clearRetainingCapacity();
        self.hash_cell_dedup.clearRetainingCapacity();
        self.callee_global_dedup.clearRetainingCapacity();
        self.uvload_dedup.clearRetainingCapacity();
        self.upvalue_cell_classes.clearRetainingCapacity();
        self.upvalue_path_dedup.clearRetainingCapacity();
        self.snapshot_read_cells.clearRetainingCapacity();
        self.global_seed_keys.clearRetainingCapacity();
        self.global_store_keys.clearRetainingCapacity();
        self.alias_stores.clearRetainingCapacity();
        self.globals_ref = null;
        self.string_mt_ref = null;
        self.route_global_reads = false; // doc 81 §7: arm() seeds the anchor memo after reset
        self.route_upvalue_reads = false; // doc 43 P5: arm() seeds the anchor memo after reset
        self.carried_callee_slots = .{};
        self.pending_carried_callees = .{};
        self.precise = false; // doc 45 D2: arm() seeds the anchor memo after reset
        self.force_ordinary = false; // A1' (task 27): arm() sets it from the pending's policy
        self.host_snap = 0;
        self.host_sites.clearRetainingCapacity(); // doc 63 §5.1
        self.pending_host = null;
        self.entry_state = .unbound;
        self.cur_ord = 0; // doc 56 §4.2: first body bytecode opens ordinal 1
        self.exit_ord_overflow = false;
        self.exit_snap_exhausted = false;
        self.exit_snap_pending = false;
        self.exit_snap_by_ord.clearRetainingCapacity();
        self.src_by_ord.clearRetainingCapacity();
        self.src_by_ord_ok = true;
        self.pending_stores.clearRetainingCapacity();
        self.alloc_count = 0;
        self.guard_gc_ref = null;
        self.anchor_abs_base = 0; // doc 43 P0a: arm() seeds the real base after reset
        self.recorded_global_seed = false; // doc 43 P0b
        self.recorded_global_store = false;

        // Size the register map for the anchor frame **plus** reserved windows for
        // inlined callee frames (cross-frame tracing). The executor only ever
        // touches `[0, anchor_num_registers)`; the tail is scratch the recorder
        // uses to hold callee SSA temporaries while inlining.
        const wanted: usize = @as(usize, num_registers) + MAX_INLINE_DEPTH * MAX_CALLEE_REGS;
        if (self.reg_map.len != wanted) {
            const replacement = try gpa.alloc(RegSlot, wanted);
            if (self.reg_map.len != 0) gpa.free(self.reg_map);
            self.reg_map = replacement;
        }
        @memset(self.reg_map, .{});
        self.anchor = anchor;
        self.abort_reason = null;
        self.kind = .root;
        self.anchor_num_registers = num_registers;
        self.root_num_registers = num_registers;
        self.entry_frames = .{};
        self.base_off = 0;
        self.unrolled_while = false;
        self.next_input_slot = num_registers;
        self.active = true;
    }
};

test "recorder failed resize stays inactive and retains valid storage" {
    const testing = std.testing;
    var rec: RecordingSession = .{};
    defer rec.deinit(testing.allocator);
    const anchor: AnchorKey = .{ .proto = undefined, .pc = 0, .proto_id = 0 };
    try rec.reset(testing.allocator, anchor, 2);
    const old_map = rec.reg_map;
    var storage: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&storage);
    try testing.expectError(error.OutOfMemory, rec.reset(failing.allocator(), anchor, 3));
    try testing.expect(!rec.active);
    try testing.expectEqual(old_map.ptr, rec.reg_map.ptr);
    try rec.reset(testing.allocator, anchor, 3);
    try testing.expect(rec.active);
}

test "doc 56 §4.2: lazy exit capture snapshots the BOUNDARY binding of a slot rebound before the first guard" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // Three bytecodes, every register live everywhere (a hand-built table).
    const bits = [_]u64{ 0b11, 0b11, 0b11 };
    const proto = Proto{
        .code = &.{ Instr.op0(.halt), Instr.op0(.halt), Instr.op0(.halt) },
        .name = "lazy",
        .num_registers = 2,
        .reg_live = .{ .words = 1, .bits = &bits },
    };
    var rec: RecordingSession = .{};
    defer rec.deinit(gpa);
    try rec.reset(gpa, .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, 2);

    // Bytecode 1 (pc 0): binds r0 = A. No guard, so no snapshot.
    try rec.exitBoundary(&proto, 1);
    const a = try rec.emit(.{ .op = .slot_load, .aux = 0 });
    rec.defineSlotAbs(0, a);
    // Bytecode 2 (pc 1): rebinds r0 = B, THEN guards. The exit resumes at
    // pc 1, where tier-0 still expects r0 = A.
    try rec.exitBoundary(&proto, 2);
    const b = try rec.emit(.{ .op = .slot_load, .aux = 1 });
    rec.defineSlotAbs(0, b);
    rec.defineSlotAbs(0, a); // a second write must not overwrite the saved binding
    rec.defineSlotAbs(0, b);
    _ = try rec.emit(.{ .op = .guard_int, .a = b });
    _ = try rec.emit(.{ .op = .guard_int, .a = b }); // same bytecode: one snapshot
    // Bytecode 3 (pc 2): no writes; guards see r0 = B.
    try rec.exitBoundary(&proto, 3);
    _ = try rec.emit(.{ .op = .guard_int, .a = b });

    try testing.expectEqual(@as(usize, 4), rec.exit_snap_by_ord.items.len);
    try testing.expectEqual(@as(trace_ir.SnapIdx, 0), rec.exit_snap_by_ord.items[1]);
    try testing.expectEqual(@as(trace_ir.SnapIdx, 1), rec.exit_snap_by_ord.items[2]);
    try testing.expectEqual(@as(trace_ir.SnapIdx, 2), rec.exit_snap_by_ord.items[3]);
    const recs = rec.snap_builder.records.items;
    try testing.expectEqual(@as(usize, 2), recs.len);
    const slots = rec.snap_builder.slots.items;
    try testing.expectEqual(@as(u32, 1), recs[0].resume_pc);
    try testing.expectEqual(@as(u32, 1), recs[0].slots_len);
    try testing.expectEqual(a, slots[recs[0].slots_begin].ref);
    try testing.expectEqual(@as(u32, 2), recs[1].resume_pc);
    try testing.expectEqual(b, slots[recs[1].slots_begin].ref);
    // Every op carries its bytecode's ordinal.
    try testing.expectEqual(@as(u16, 1), rec.instrs.items[@intCast(a)].ord);
    try testing.expectEqual(@as(u16, 2), rec.instrs.items[@intCast(b)].ord);
}

test "doc 56 §4.2: a dead slot stays out of the snapshot; no liveness table means no snapshots" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // r1 is dead at pc 1 (bit clear), r0 live.
    const bits = [_]u64{ 0b11, 0b01 };
    const proto = Proto{
        .code = &.{ Instr.op0(.halt), Instr.op0(.halt) },
        .name = "dead",
        .num_registers = 2,
        .reg_live = .{ .words = 1, .bits = &bits },
        .maskable = true,
    };
    var rec: RecordingSession = .{};
    defer rec.deinit(gpa);
    try rec.reset(gpa, .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, 2);
    try rec.exitBoundary(&proto, 1);
    const x = try rec.emit(.{ .op = .slot_load, .aux = 0 });
    rec.defineSlotAbs(0, x);
    rec.defineSlotAbs(1, x);
    try rec.exitBoundary(&proto, 2);
    _ = try rec.emit(.{ .op = .guard_int, .a = x });
    const recs = rec.snap_builder.records.items;
    try testing.expectEqual(@as(usize, 1), recs.len);
    try testing.expectEqual(@as(u32, 1), recs[0].slots_len);
    try testing.expectEqual(@as(u16, 0), rec.snap_builder.slots.items[recs[0].slots_begin].slot);

    // Doc 61 §5 (site 3): the same table on a proto that is not maskable.
    // The collector roots its frames whole, so the snapshot must keep the
    // dead `.def` slot r1 too.
    var unmasked = proto;
    unmasked.maskable = false;
    try rec.reset(gpa, .{ .proto = &unmasked, .pc = 0, .proto_id = unmasked.id }, 2);
    try rec.exitBoundary(&unmasked, 1);
    const w = try rec.emit(.{ .op = .slot_load, .aux = 0 });
    rec.defineSlotAbs(0, w);
    rec.defineSlotAbs(1, w);
    try rec.exitBoundary(&unmasked, 2);
    _ = try rec.emit(.{ .op = .guard_int, .a = w });
    const all = rec.snap_builder.records.items;
    try testing.expectEqual(@as(usize, 1), all.len);
    try testing.expectEqual(@as(u32, 2), all[0].slots_len);
    try testing.expectEqual(@as(u16, 1), rec.snap_builder.slots.items[all[0].slots_begin + 1].slot);

    // A budget-refused commit latches: later guarded bytecodes skip capture.
    try rec.reset(gpa, .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, 2);
    rec.options.snapshot_budget = .{ .max_records = 1 };
    try rec.exitBoundary(&proto, 1);
    const z = try rec.emit(.{ .op = .slot_load, .aux = 0 });
    rec.defineSlotAbs(0, z);
    _ = try rec.emit(.{ .op = .guard_int, .a = z }); // record 1: fits
    try rec.exitBoundary(&proto, 2);
    _ = try rec.emit(.{ .op = .guard_int, .a = z }); // refused → latch
    try testing.expect(rec.exit_snap_exhausted);
    try rec.exitBoundary(&proto, 2);
    try testing.expect(!rec.exit_snap_pending);
    try testing.expectEqual(@as(usize, 1), rec.snap_builder.records.items.len);

    // The same shape on a proto without a table: ordinals, but no snapshot.
    rec.options.snapshot_budget = .{};
    const bare = Proto{ .code = proto.code, .name = "bare", .num_registers = 2 };
    try rec.reset(gpa, .{ .proto = &bare, .pc = 0, .proto_id = bare.id }, 2);
    try rec.exitBoundary(&bare, 1);
    const y = try rec.emit(.{ .op = .slot_load, .aux = 0 });
    rec.defineSlotAbs(0, y);
    _ = try rec.emit(.{ .op = .guard_int, .a = y });
    try testing.expectEqual(@as(usize, 0), rec.snap_builder.records.items.len);
    try testing.expectEqual(@as(u16, 1), rec.cur_ord);
}

test "doc 57 P3: enterUnroll spends its budget and refuses precise or inlined recordings" {
    const testing = std.testing;
    var s: RecordingSession = .{};
    defer s.deinit(testing.allocator);
    const proto = Proto{ .code = &.{}, .id = 1, .name = "unroll", .num_registers = 1 };
    const key: AnchorKey = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };

    try s.reset(testing.allocator, key, 1);
    s.options.instunroll = 2;
    s.cur_op = .jmp; // a `while` arrival: nothing to re-mark
    try testing.expect(s.enterUnroll());
    try testing.expectEqual(@as(u8, 1), s.unroll_used);
    _ = try s.emit(.{ .op = .konst }); // the next iteration records something
    try testing.expect(s.enterUnroll());
    try testing.expectEqual(s.instrs.items.len, s.unroll_mark_len);
    try testing.expect(!s.enterUnroll()); // budget spent
    try testing.expectEqual(@as(u8, 2), s.unroll_used);

    // `reset` starts every recording with a fresh budget.
    try s.reset(testing.allocator, key, 1);
    try testing.expectEqual(@as(u8, 0), s.unroll_used);
    try testing.expectEqual(@as(usize, 0), s.unroll_mark_len);

    // Budget 0 = the pre-P3 abort.
    s.options.instunroll = 0;
    try testing.expect(!s.enterUnroll());

    // A precise recording keeps its one-iteration snapshot contract.
    try s.reset(testing.allocator, key, 1);
    s.options.instunroll = 4;
    s.precise = true;
    try testing.expect(!s.enterUnroll());

    // A close inside an inlined frame never unrolls.
    try s.reset(testing.allocator, key, 1);
    s.inline_depth = 1;
    try testing.expect(!s.enterUnroll());
    s.inline_depth = 0;
    try testing.expect(s.enterUnroll());
}

test "doc 89 §6.18 D1: a call's image is enterCallee's, with shift 0" {
    const testing = std.testing;
    const callee = Proto{ .code = &.{}, .id = 7, .name = "callee", .num_registers = 2 };
    const img = frameImage(.{ .call = .{ .a = 3, .c = 2 } }, 10, &callee, 41, 12);
    try testing.expectEqual(@as(u32, 7), img.proto_id);
    try testing.expectEqual(@as(?*const Proto, &callee), img.proto);
    try testing.expectEqual(@as(u32, 12), img.base_off);
    // The caller is frozen one past the call.
    try testing.expectEqual(@as(u32, 11), img.caller_pc);
    try testing.expectEqual(@as(Ref, 41), img.closure);
    try testing.expectEqual(@as(u16, 3), img.ret_dest);
    try testing.expectEqual(@as(u16, 2), img.ret_count);
    try testing.expectEqual(FrameProtect.none, img.protect);
    try testing.expectEqual(FrameCont.none, img.cont);
    try testing.expectEqual(@as(u1, 0), img.phase);
    // `c` is stored verbatim, a zero count and `all_results` included.
    for ([_]u16{ 0, 1, bytecode.all_results }) |c| {
        const im = frameImage(.{ .call = .{ .a = 3, .c = c } }, 10, &callee, 41, 12);
        try testing.expectEqual(@as(u16, 3), im.ret_dest);
        try testing.expectEqual(c, im.ret_count);
    }
}

test "doc 89 §6.18 D1: a protected call's image lands past pcall's true and drops it from the count" {
    const testing = std.testing;
    const callee = Proto{ .code = &.{}, .id = 9, .name = "callee", .num_registers = 2 };
    // `enterCallee` with shift 1 or 2: `ret_dest = call_a + 1`, and
    // `ret_count = c -| 1` unless `c` is `all_results`.
    const cases = [_][2]u16{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 1 }, .{ 5, 4 }, .{ bytecode.all_results, bytecode.all_results } };
    for ([_]FrameProtect{ .pcall, .xpcall }) |protect| {
        for (cases) |cs| {
            const img = frameImage(.{ .call = .{ .a = 4, .c = cs[0], .protect = protect } }, 20, &callee, 5, 30);
            try testing.expectEqual(@as(u16, 5), img.ret_dest);
            try testing.expectEqual(cs[1], img.ret_count);
            try testing.expectEqual(protect, img.protect);
            try testing.expectEqual(@as(u32, 21), img.caller_pc);
            try testing.expectEqual(FrameCont.none, img.cont);
        }
    }
}

test "doc 89 §6.18 D1: a finish_op image keeps the caller at the pending pc with the site's payload" {
    const testing = std.testing;
    const handler = Proto{ .code = &.{}, .id = 3, .name = "handler", .num_registers = 2 };
    // `metaCall`: phase 0, cursor and span 0, whatever the recording's
    // landing (`InlineFrame.ret_dest`/`ret_count`) is.
    const plain = frameImage(.{ .finish_op = .{} }, 14, &handler, 8, 6);
    try testing.expectEqual(@as(u32, 14), plain.caller_pc);
    try testing.expectEqual(@as(u32, 3), plain.proto_id);
    try testing.expectEqual(@as(u16, 0), plain.ret_dest);
    try testing.expectEqual(@as(u16, 0), plain.ret_count);
    try testing.expectEqual(FrameCont.finish_op, plain.cont);
    try testing.expectEqual(FrameProtect.none, plain.protect);
    try testing.expectEqual(@as(u1, 0), plain.phase);
    // A fused op's second call: phase 1.
    const second = frameImage(.{ .finish_op = .{ .phase = 1 } }, 14, &handler, 8, 6);
    try testing.expectEqual(@as(u1, 1), second.phase);
    try testing.expectEqual(@as(u16, 0), second.ret_dest);
    // `closeStep`: the variable's register is the cursor.
    const close = frameImage(.{ .finish_op = .{ .cursor = 2, .span = 0 } }, 14, &handler, 8, 6);
    try testing.expectEqual(@as(u16, 2), close.ret_dest);
    try testing.expectEqual(@as(u16, 0), close.ret_count);
    try testing.expectEqual(@as(u1, 0), close.phase);
}

test "doc 89 §6.19 F4b: a frame returns as tier 0's finishOp completes its instruction" {
    const testing = std.testing;
    const callee = Proto{ .code = &.{}, .id = 2, .name = "callee", .num_registers = 2 };

    // A call's return is its image's, protected or not.
    for (std.enums.values(FrameProtect)) |protect| {
        for ([_]u16{ 0, 1, 2, 5, bytecode.all_results }) |c| {
            const img = frameImage(.{ .call = .{ .a = 4, .c = c, .protect = protect } }, 0, &callee, 5, 30);
            const caller = Proto{ .code = &.{Instr.opABC(.call, 4, 1, c)}, .id = 1, .name = "caller", .num_registers = 8 };
            try testing.expectEqual(ReturnWiring{
                .ret_dest = if (protect == .none) 4 else 5,
                .ret_count = if (protect == .none or c == bytecode.all_results) c else c -| 1,
                .finish = if (protect == .none) .result else .protect_ok,
            }, returnWiring(&caller, img));
            try testing.expectEqual(@as(u32, 0), pendingPc(img));
        }
    }

    // A metamethod's, for every instruction one is called for. The cursor
    // and span are a `close`'s only.
    const vm_ops = @import("interp.zig").Vm;
    var seen: usize = 0;
    for (std.enums.values(bytecode.OpCode)) |op| {
        if (!vm_ops.finishesOp(op)) continue;
        seen += 1;
        const code = [_]Instr{ Instr.op0(.halt), Instr.opABC(op, 6, 1, 2) };
        const caller = Proto{ .code = &code, .id = 1, .name = "caller", .num_registers = 8 };
        for ([_]u1{ 0, 1 }) |phase| {
            const img = frameImage(.{ .finish_op = .{ .phase = phase, .cursor = 3, .span = 9 } }, 1, &callee, 5, 30);
            try testing.expectEqual(@as(u32, 1), pendingPc(img));
            const got = returnWiring(&caller, img);
            const want: ReturnWiring = switch (op) {
                .tostr => .{ .ret_dest = 6, .ret_count = 1, .tostr_answer = true },
                .eq, .lt, .le, .gt, .ge => .{ .ret_dest = 6, .ret_count = 0, .finish = .truthy },
                .ne => .{ .ret_dest = 6, .ret_count = 0, .finish = .truthy_not },
                .set_index, .set_field => .{ .ret_dest = 0, .ret_count = 0 },
                .get_index2 => if (phase == 0)
                    .{ .ret_dest = 6, .ret_count = 0, .finish = .index2_mid }
                else
                    .{ .ret_dest = 6, .ret_count = 1 },
                .set_index2 => if (phase == 0)
                    .{ .ret_dest = 6, .ret_count = 0, .finish = .index2_set_mid }
                else
                    .{ .ret_dest = 0, .ret_count = 0 },
                .close, .ret_close => .{ .ret_dest = 3, .ret_count = 0, .finish = .close },
                .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => .{ .ret_dest = 0, .ret_count = 0, .finish = .branch },
                else => .{ .ret_dest = 6, .ret_count = 1 },
            };
            errdefer std.debug.print("op: {s}, phase {d}\n", .{ @tagName(op), phase });
            try testing.expectEqual(want, got);
        }
    }
    try testing.expect(seen >= 40);
}

test "doc 89 §6.18 D2: a __call span shift leaves a gap slot only when it reaches the window end" {
    const testing = std.testing;
    // `call 2, nargs=1` in a 4-register window: `[obj, x]` moves to 3..4,
    // and 4 is past the window.
    try testing.expectEqual(@as(?u32, 4), callMetaGapSlot(2, 1, 4));
    // The same span in a wider window stays inside it.
    try testing.expectEqual(@as(?u32, null), callMetaGapSlot(2, 1, 5));
    // No arguments: the object itself is shifted to the window end.
    try testing.expectEqual(@as(?u32, 3), callMetaGapSlot(2, 0, 3));
}

test "doc 89 §6.18 D1: every push fills its image next to its frame, outermost first" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const anchor = Proto{ .code = &.{}, .id = 1, .name = "anchor", .num_registers = 4 };
    const get2 = Instr{ .op = .get_index2, .a = 1, .b = 0, .c = 2, .aux = 0 };
    const f = Proto{ .code = &.{ Instr.op0(.halt), Instr.op0(.halt), get2 }, .id = 2, .name = "f", .num_registers = 3 };
    const h = Proto{ .code = &.{}, .id = 3, .name = "h", .num_registers = 2 };
    var s: RecordingSession = .{};
    defer s.deinit(gpa);
    try s.reset(gpa, .{ .proto = &anchor, .pc = 0, .proto_id = anchor.id }, 4);
    try testing.expectEqual(@as(usize, 0), s.liveFrameImages().len);

    // `call 1, 2, 2` at pc 5 of the anchor.
    s.cur_pc = 6;
    s.pushInlineFrame(.{ .call = .{ .a = 1, .c = 2 } }, &f, 11, 4);
    try testing.expectEqual(@as(u8, 1), s.inline_depth);
    try testing.expectEqual(@as(u32, 4), s.base_off);
    // The second `__index` handler of `f`'s `get_index2` at pc 2: the
    // recording lands its result at 1 (`InlineFrame`), tier 0's image holds
    // cursor 0, span 0.
    s.cur_pc = 3;
    s.pushInlineFrame(.{ .finish_op = .{ .phase = 1 } }, &h, 17, 7);

    const imgs = s.liveFrameImages();
    try testing.expectEqual(@as(usize, 2), imgs.len);
    try testing.expectEqual(@as(u32, 2), imgs[0].proto_id);
    try testing.expectEqual(@as(u32, 4), imgs[0].base_off);
    try testing.expectEqual(@as(u32, 6), imgs[0].caller_pc);
    try testing.expectEqual(@as(Ref, 11), imgs[0].closure);
    try testing.expectEqual(@as(u16, 1), imgs[0].ret_dest);
    try testing.expectEqual(@as(u16, 2), imgs[0].ret_count);
    try testing.expectEqual(FrameCont.none, imgs[0].cont);
    try testing.expectEqual(@as(?*const Proto, &f), imgs[0].proto);
    try testing.expectEqual(@as(u32, 3), imgs[1].proto_id);
    try testing.expectEqual(@as(?*const Proto, &h), imgs[1].proto);
    try testing.expectEqual(@as(u32, 7), imgs[1].base_off);
    try testing.expectEqual(@as(u32, 2), imgs[1].caller_pc);
    try testing.expectEqual(@as(Ref, 17), imgs[1].closure);
    try testing.expectEqual(@as(u16, 0), imgs[1].ret_dest);
    try testing.expectEqual(@as(u16, 0), imgs[1].ret_count);
    try testing.expectEqual(FrameCont.finish_op, imgs[1].cont);
    try testing.expectEqual(@as(u1, 1), imgs[1].phase);
    // The frames themselves are untouched by the images.
    try testing.expectEqual(@as(u16, 1), s.frames[1].ret_count);
    try testing.expectEqual(@as(u32, 7), s.base_off);
}

test "doc 87: a glue pushes a plain call's frame, at its image's base, and no other" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const inner = Proto{ .code = &.{}, .id = 1, .name = "inner", .num_registers = 3 };
    const code = [_]Instr{ Instr.op0(.halt), Instr.opABC(.get_index, 1, 0, 2) };
    const caller = Proto{ .code = &code, .id = 2, .name = "caller", .num_registers = 4 };
    const h = Proto{ .code = &.{}, .id = 3, .name = "h", .num_registers = 2 };
    const closure: Ref = 11;
    var s: RecordingSession = .{};
    defer s.deinit(gpa);

    const Case = struct { push: FramePush, slot: u16, base: u16 = 4, pushed: bool };
    for ([_]Case{
        .{ .push = .{ .call = .{ .a = 1, .c = 2 } }, .slot = 1, .pushed = true },
        // A `__call` whose shifted span passes the caller's window.
        .{ .push = .{ .call = .{ .a = 1, .c = 2 } }, .slot = 1, .base = 5, .pushed = true },
        .{ .push = .{ .call = .{ .a = 1, .c = 0, .protect = .pcall } }, .slot = 2, .pushed = false },
        .{ .push = .{ .call = .{ .a = 1, .c = 2, .protect = .xpcall } }, .slot = 2, .pushed = false },
        .{ .push = .{ .finish_op = .{} }, .slot = 0, .pushed = false },
    }) |c| {
        try s.reset(gpa, .{ .proto = &inner, .pc = 0, .proto_id = inner.id }, 8);
        // The recording left `inner` for `caller`, whose window is its own now.
        s.glue_avail_pops[0] = .{ .parent_proto = &caller, .parent_resume_pc = 1, .ret_dest = 0, .ret_count = 1, .shift = 4 };
        s.glue_avail_pop_count = 1;
        s.glue_reserved_shift = 4;
        s.glue_pops_used = 1;
        s.cur_pc = 2;
        s.pushInlineFrame(c.push, &h, closure, c.base);
        s.reg_map[c.slot] = .{ .ref = closure, .state = .def };
        const gm = s.buildGlueMeta(&h);
        try testing.expectEqual(c.pushed, gm != null);
        if (gm) |g| {
            try testing.expectEqual(@as(u8, 1), g.push_count);
            try testing.expectEqual(trace_code.GlueCall{
                .callee_proto = &h,
                .call_pc = 1,
                .callee_slot = 1,
                .ret_dest = 1,
                .ret_count = 2,
                .base_off = c.base,
            }, g.pushes[0]);
            try testing.expectEqual(c.base, g.target_base_shift);
        }
    }
}

test "session abort snapshot is consumed exactly once" {
    const testing = std.testing;
    var session: RecordingSession = .{};
    defer session.deinit(testing.allocator);
    try session.reset(testing.allocator, .{ .proto = undefined, .pc = 19, .proto_id = 0 }, 0);
    session.abort(.type_instability);
    session.anchor.pc = 27;
    const notice = session.takeAbortNotice().?;
    try testing.expectEqual(@as(u32, 19), notice.anchor.pc);
    try testing.expectEqual(AbortReason.type_instability, notice.reason);
    try testing.expect(session.takeAbortNotice() == null);
    try testing.expect(!session.active);
    try testing.expectError(error.InactiveRecording, session.finalize());
}

test "session candidate survives reset and session teardown" {
    const testing = std.testing;
    var session: RecordingSession = .{};
    const proto = Proto{ .code = &.{}, .id = 1, .name = "session", .num_registers = 0 };
    try session.reset(testing.allocator, .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, 0);
    session.options.optimize = false;
    var candidate = try session.finalize();
    defer candidate.deinit(testing.allocator);
    try testing.expectError(error.InactiveRecording, session.finalize());
    try session.reset(testing.allocator, .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, 1);
    session.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), candidate.getCode().?.instrs.len);
}

test "session failed finalization rejects recording until reset" {
    const testing = std.testing;
    var session: RecordingSession = .{};
    defer session.deinit(testing.allocator);
    const proto = Proto{ .code = &.{}, .id = 1, .name = "oom", .num_registers = 0 };
    try session.reset(testing.allocator, .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, 0);
    var storage: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&storage);
    session.gpa = failing.allocator();
    try testing.expectError(error.OutOfMemory, session.finalize());
    const count = session.instrs.items.len;
    session.recordInstr(undefined, undefined, undefined, 0, undefined);
    try testing.expect(!session.close(undefined));
    try testing.expectEqual(count, session.instrs.items.len);
    try testing.expectError(error.InactiveRecording, session.finalize());
    session.context.inner_root_count = 1;
    session.context.unroll_while = true;
    try session.reset(testing.allocator, .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, 0);
    try testing.expect(!session.context.hasInnerRoot() and !session.context.unroll_while);
}

test "doc 58 B2 review: a continuation links into a while root only under its entry contract" {
    // `recLoopLink` must check the inner root's entry contract exactly as
    // `recForLoop`'s link close does: never into a peeled root, and only when
    // the live registers satisfy its entry guards. (It used to discard the
    // registers and link unconditionally — a hop the root's prologue then
    // refuses on every run.)
    const testing = std.testing;
    const bc = @import("bytecode.zig");
    const marker: Instr = .{ .op = .loop, .b = @intFromEnum(bc.LoopKind.while_loop), .aux = 2 };
    // `C: load_bool; jmp_if_false → E; loop; body (header 3); jmp → C; E: ret`.
    const code = [_]Instr{
        Instr.opA(.load_bool, 0),    Instr.opAx(.jmp_if_false, 0, 3), marker,
        Instr.opAx(.load_int, 1, 0), Instr.opAx(.jmp, 0, -5),          Instr.op0(.ret),
    };
    const proto = Proto{ .code = &code, .id = 1, .name = "while", .num_registers = 2 };
    const header: u32 = 3;
    // The root wants slot 1 float (it recorded a later, floated trip).
    const guards = [_]trace_code.EntryGuard{.{ .slot = 1, .ty = .float }};

    var tags = [_]u8{ 0, 0 };
    var payloads = [_]u64{ 0, 0 };
    const regs = RegWindow.of(&tags, &payloads);

    const Case = struct { slot1: Value, peeled: bool, links: bool };
    const cases = [_]Case{
        .{ .slot1 = Value.int(8), .peeled = false, .links = false }, // reset int
        .{ .slot1 = Value.float(0.5), .peeled = false, .links = true }, // compatible
        .{ .slot1 = Value.float(0.5), .peeled = true, .links = false }, // peeled root
    };
    for (cases) |cs| {
        var session: RecordingSession = .{};
        defer session.deinit(testing.allocator);
        // A continuation anchored past the loop (the post-loop pc).
        try session.reset(testing.allocator, .{ .proto = &proto, .pc = 5, .proto_id = proto.id }, 2);
        session.kind = .continuation;
        session.context.inner_roots[0] = .{ .id = 1, .guards = &guards, .peeled = cs.peeled };
        session.context.inner_root_count = 1;
        regs.set(1, cs.slot1);
        try session.recLoopLink(marker, regs, &proto, header);
        try testing.expectEqual(cs.links, session.close_requested);
        try testing.expectEqual(if (cs.links) @as(?u32, header) else null, session.link_target);
    }
}

test "doc 89 §6.15 item 8: a link closes into any sibling root the live state fits, not only the most-hit one" {
    // An anchor can hold an int and a float root of one loop; the runtime
    // enters the one that fits. A continuation whose state fits only the
    // less-hit sibling used to see the most-hit root alone, unroll to
    // `loop_unroll` and abort, and its exit gave up.
    const testing = std.testing;
    const bc = @import("bytecode.zig");
    const marker: Instr = .{ .op = .loop, .b = @intFromEnum(bc.LoopKind.while_loop), .aux = 2 };
    const code = [_]Instr{
        Instr.opA(.load_bool, 0),    Instr.opAx(.jmp_if_false, 0, 3), marker,
        Instr.opAx(.load_int, 1, 0), Instr.opAx(.jmp, 0, -5),          Instr.op0(.ret),
    };
    const proto = Proto{ .code = &code, .id = 1, .name = "while", .num_registers = 2 };
    const header: u32 = 3;
    const int_guards = [_]trace_code.EntryGuard{.{ .slot = 1, .ty = .int }};
    const float_guards = [_]trace_code.EntryGuard{.{ .slot = 1, .ty = .float }};
    const R = RecordingSession.InnerRoot;
    const int_root: R = .{ .id = 1, .guards = &int_guards, .peeled = false };
    const both = [_]R{ int_root, .{ .id = 2, .guards = &float_guards, .peeled = false } };
    const float_peeled = [_]R{ int_root, .{ .id = 2, .guards = &float_guards, .peeled = true } };
    const int_only = [_]R{int_root};

    var tags = [_]u8{ 0, 0 };
    var payloads = [_]u64{ 0, 0 };
    const regs = RegWindow.of(&tags, &payloads);

    // `root`: the id the close records (`link_root`), the arm's target.
    const Case = struct { roots: []const R, slot1: Value, links: bool, root: ?u32 };
    const cases = [_]Case{
        .{ .roots = &both, .slot1 = Value.float(0.5), .links = true, .root = 2 }, // the second sibling
        .{ .roots = &both, .slot1 = Value.int(8), .links = true, .root = 1 }, // the most-hit one
        .{ .roots = &float_peeled, .slot1 = Value.float(0.5), .links = false, .root = null }, // only a peeled one fits
        .{ .roots = &int_only, .slot1 = Value.float(0.5), .links = false, .root = null }, // none fits
    };
    for (cases) |cs| {
        var session: RecordingSession = .{};
        defer session.deinit(testing.allocator);
        try session.reset(testing.allocator, .{ .proto = &proto, .pc = 5, .proto_id = proto.id }, 2);
        session.kind = .continuation;
        for (cs.roots, 0..) |r, i| session.context.inner_roots[i] = r;
        session.context.inner_root_count = @intCast(cs.roots.len);
        regs.set(1, cs.slot1);
        try session.recLoopLink(marker, regs, &proto, header);
        try testing.expectEqual(cs.links, session.close_requested);
        try testing.expectEqual(if (cs.links) @as(?u32, header) else null, session.link_target);
        try testing.expectEqual(cs.root, session.link_root);
        // No link: the loop goes round, one unrolled iteration.
        try testing.expectEqual(@as(u8, if (cs.links) 0 else 1), session.loop_iterations);
    }
}

test "doc 89 §6.15 item 8 (round 14): a for_prep peels only when no sibling root takes its first trip" {
    // `peelContract`: a sibling that takes the state means the `for_prep`
    // links at once (null), even when the most-hit root would promote; with
    // none, the peel promotes toward the most-hit promotable root and the
    // close it validates records that root's id.
    const testing = std.testing;
    const int_guards = [_]trace_code.EntryGuard{.{ .slot = 1, .ty = .int }};
    const float_guards = [_]trace_code.EntryGuard{.{ .slot = 1, .ty = .float }};
    const str_guards = [_]trace_code.EntryGuard{.{ .slot = 1, .ty = .string }};
    const R = RecordingSession.InnerRoot;
    const float_root: R = .{ .id = 1, .guards = &float_guards, .peeled = false };
    const int_root: R = .{ .id = 2, .guards = &int_guards, .peeled = false };
    const str_root: R = .{ .id = 3, .guards = &str_guards, .peeled = false };

    var tags = [_]u8{ 0, 0 };
    var payloads = [_]u64{ 0, 0 };
    const regs = RegWindow.of(&tags, &payloads);

    const Case = struct { roots: []const R, slot1: Value, toward: ?u32 };
    const cases = [_]Case{
        // The most-hit float root would promote an int, but the int sibling
        // takes it: no peel.
        .{ .roots = &.{ float_root, int_root }, .slot1 = Value.int(3), .toward = null },
        .{ .roots = &.{ float_root, int_root }, .slot1 = Value.float(0.5), .toward = null },
        // No sibling takes the int: promote toward the float root, past a
        // root no promotion reaches.
        .{ .roots = &.{ str_root, float_root }, .slot1 = Value.int(3), .toward = 1 },
        .{ .roots = &.{str_root}, .slot1 = Value.int(3), .toward = null },
    };
    for (cases) |cs| {
        var session: RecordingSession = .{};
        for (cs.roots, 0..) |r, i| session.context.inner_roots[i] = r;
        session.context.inner_root_count = @intCast(cs.roots.len);
        regs.set(1, cs.slot1);
        const got = session.peelContract(regs);
        try testing.expectEqual(cs.toward, if (got) |r| r.id else null);
    }
}

test "doc 89 §6.15 round 14: contract predicates lower and imply without weakening" {
    const testing = std.testing;
    const S = RecordingSession;
    // `.number` lowers by the observed value (no native `guard_number`);
    // `.table` allows a metatable; the rest map one to one.
    try testing.expectEqual(IrOp.guard_int, S.lowerContractGuard(.number, Value.int(1)).op);
    try testing.expectEqual(IrOp.guard_float, S.lowerContractGuard(.number, Value.float(0.5)).op);
    const tl = S.lowerContractGuard(.table, Value.nil());
    try testing.expectEqual(IrOp.guard_table, tl.op);
    try testing.expectEqual(GUARD_TABLE_ANY_META | GUARD_TABLE_ALLOW_GRID, tl.aux);
    try testing.expectEqual(IrOp.guard_is_true, S.lowerContractGuard(.true_, Value.boolean(true)).op);
    try testing.expectEqual(IrOp.guard_bool, S.lowerContractGuard(.boolean, Value.boolean(false)).op);
    try testing.expectEqual(IrOp.guard_is_nil, S.lowerContractGuard(.nil, Value.nil()).op);
    // Implication: a weaker guard never proves a stronger predicate.
    try testing.expect(S.contractGuardImplies(.guard_int, .number));
    try testing.expect(!S.contractGuardImplies(.guard_number, .int));
    try testing.expect(S.contractGuardImplies(.guard_is_true, .boolean));
    try testing.expect(!S.contractGuardImplies(.guard_bool, .true_));
    try testing.expect(S.contractGuardImplies(.guard_table, .table));
    try testing.expect(!S.contractGuardImplies(.guard_table, .string));
    // A computed value: its static type, or a body pin over a proven
    // boolean; a φ proves nothing.
    const add_int: IrInstr = .{ .op = .add, .ty = .int };
    try testing.expectEqual(S.ComputedContract.holds, S.computedContract(add_int, .number, false));
    try testing.expectEqual(S.ComputedContract.refuse, S.computedContract(add_int, .float, false));
    try testing.expectEqual(S.ComputedContract.pin, S.computedContract(.{ .op = .lt, .ty = .boolean }, .true_, true));
    try testing.expectEqual(S.ComputedContract.refuse, S.computedContract(.{ .op = .phi, .ty = .int }, .int, false));
    try testing.expectEqual(S.ComputedContract.refuse, S.computedContract(.{ .op = .hload, .ty = .heap }, .table, false));
}

test "doc 89 §6.15 round 14: a validated close carries its root's contract, or refuses without a trace" {
    const testing = std.testing;
    const code = [_]Instr{Instr.op0(.ret)};
    const proto = Proto{ .code = &code, .id = 1, .name = "c", .num_registers = 6 };
    var tags = [_]u8{ 0, 0, 0, 0, 0, 0 };
    var payloads = [_]u64{ 0, 0, 0, 0, 0, 0 };
    const regs = RegWindow.of(&tags, &payloads);
    regs.set(0, Value.int(1));
    regs.set(1, Value.int(2));
    regs.set(2, Value.boolean(true));
    regs.set(3, Value.int(4));
    regs.set(4, Value.float(0.5));
    regs.set(5, Value.boolean(false));

    var session: RecordingSession = .{};
    defer session.deinit(testing.allocator);
    try session.reset(testing.allocator, .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, 6);
    // Slot 0 never read. Slot 1 an entry load already `guard_int`. Slot 2
    // an entry load under the weaker `guard_bool`. Slot 3 a konst. Slot 4
    // a float add. Slot 5 a compare.
    const l1 = try session.refOf(1);
    try session.guard(l1, .guard_int, .operand_type, .a);
    const l2 = try session.refOf(2);
    try session.guard(l2, .guard_bool, .operand_type, .a);
    session.setReg(3, try session.konst(Value.int(4)));
    session.setReg(4, try session.emit(.{ .op = .add, .a = l1, .b = l1, .ty = .float }));
    const cmp = try session.emit(.{ .op = .lt, .a = l1, .b = l1, .ty = .boolean });
    session.setReg(5, cmp);
    const before = session.instrs.items.len;
    const contract = [_]trace_code.EntryGuard{
        .{ .slot = 0, .ty = .int },     .{ .slot = 1, .ty = .number },
        .{ .slot = 2, .ty = .true_ },   .{ .slot = 3, .ty = .int },
        .{ .slot = 4, .ty = .float },   .{ .slot = 5, .ty = .false_ },
    };
    try testing.expect(try session.transferLinkContract(&contract, regs));
    // Emitted: slot 0's load and `guard_int`, slot 2's `guard_is_true`
    // (the `guard_bool` does not imply it), slot 5's body `guard_is_false`.
    const emitted = session.instrs.items[before..];
    try testing.expectEqual(@as(usize, 4), emitted.len);
    var load0: ?Ref = null;
    for (emitted, before..) |ins, i| {
        if (ins.op == .slot_load and ins.aux == 0) load0 = @intCast(i);
    }
    var saw_int = false;
    var saw_true = false;
    var saw_false = false;
    for (emitted) |ins| {
        if (ins.op == .guard_int and ins.a == load0.?) saw_int = true;
        if (ins.op == .guard_is_true and ins.a == l2) saw_true = true;
        if (ins.op == .guard_is_false and ins.a == cmp) saw_false = true;
    }
    try testing.expect(saw_int and saw_true and saw_false);

    // A slot holding a value no guard can carry (an untyped computed
    // value under `.int`) refuses the whole close, after slots that would
    // have needed guards: nothing is emitted.
    session.setReg(4, try session.emit(.{ .op = .add, .a = l1, .b = l1 }));
    const before2 = session.instrs.items.len;
    regs.set(4, Value.int(9));
    const refused = [_]trace_code.EntryGuard{ .{ .slot = 2, .ty = .false_ }, .{ .slot = 4, .ty = .int } };
    regs.set(2, Value.boolean(false));
    try testing.expect(!try session.transferLinkContract(&refused, regs));
    try testing.expectEqual(before2, session.instrs.items.len);
}

/// `for r0 = 1, 10 do <load_int r4> end` after a prologue, then `ret`:
/// `for_prep` at 3, header 4, `for_loop` at 5, post-loop pc 6.
const g6_for_code = [_]Instr{
    Instr.opAx(.load_int, 0, 1), Instr.opAx(.load_int, 1, 10), Instr.opAx(.load_int, 2, 1),
    Instr.opAx(.for_prep, 0, 1), Instr.opAx(.load_int, 4, 0),  Instr.opAx(.for_loop, 0, -2),
    Instr.op0(.ret),
};
const g6_for_loop = g6_for_code[5];
const g6_for_header: u32 = 4;

fn g6ForRegs(tags: *[5]u8, payloads: *[5]u64) RegWindow {
    const regs = RegWindow.of(tags, payloads);
    regs.set(0, Value.int(1)); // idx: 1 + 1 <= 10, the loop goes round
    regs.set(1, Value.int(10));
    regs.set(2, Value.int(1));
    return regs;
}

test "doc 56 G6-Q1(a): a side recording links into a for root at its back-edge, like a continuation" {
    const testing = std.testing;
    const proto = Proto{ .code = &g6_for_code, .id = 1, .name = "for", .num_registers = 5 };
    var tags = [_]u8{ 0, 0, 0, 0, 0 };
    var payloads = [_]u64{ 0, 0, 0, 0, 0 };
    const regs = g6ForRegs(&tags, &payloads);
    const Case = struct { kind: TraceKind, links: bool };
    for ([_]Case{ .{ .kind = .side, .links = true }, .{ .kind = .continuation, .links = true } }) |cs| {
        var session: RecordingSession = .{};
        defer session.deinit(testing.allocator);
        try session.reset(testing.allocator, .{ .proto = &proto, .pc = 6, .proto_id = proto.id }, 5);
        session.kind = cs.kind;
        session.context.inner_roots[0] = .{ .id = 1, .guards = &.{}, .peeled = false };
        session.context.inner_root_count = 1;
        // `pc` is the post-increment cursor, as in `recordInstr`.
        try session.recForLoop(g6_for_loop, regs, 6);
        try testing.expectEqual(cs.links, session.close_requested);
        try testing.expectEqual(@as(?u32, g6_for_header), session.link_target);
        try testing.expectEqual(@as(u8, 0), session.loop_iterations); // a link unrolls nothing
    }
}

test "doc 56 G6-Q1(d): a recording unrolls at most loopunroll iterations of loops it cannot link, inlined ones and root escapes included" {
    const testing = std.testing;
    const bc = @import("bytecode.zig");
    const for_proto = Proto{ .code = &g6_for_code, .id = 1, .name = "for", .num_registers = 5 };
    const marker: Instr = .{ .op = .loop, .b = @intFromEnum(bc.LoopKind.while_loop), .aux = 2 };
    const while_code = [_]Instr{
        Instr.opA(.load_bool, 0),    Instr.opAx(.jmp_if_false, 0, 3), marker,
        Instr.opAx(.load_int, 1, 0), Instr.opAx(.jmp, 0, -5),          Instr.op0(.ret),
    };
    const while_proto = Proto{ .code = &while_code, .id = 2, .name = "while", .num_registers = 5 };
    var tags = [_]u8{ 0, 0, 0, 0, 0 };
    var payloads = [_]u64{ 0, 0, 0, 0, 0 };
    const regs = g6ForRegs(&tags, &payloads);

    // `inlined`: the marker sits in an inlined callee (no link is possible
    // there) — counted for every kind, roots included (codex re-review
    // should-fix 1: it used to be skipped, and a side recording unrolled an
    // inlined `while` until `too_long`). The callee is the anchor's own proto at
    // the anchor pc — a recursive instance, so the depth-0 own-anchor exemption
    // must not apply. `unroll_root`: a root on the `innerloopleft` escape
    // (`unroll_while`), LuaJIT's root-arm `LUNROLL`.
    const Shape = enum { for_loop, marker, inlined, unroll_root };
    const Case = struct { kind: TraceKind, shape: Shape };
    const cases = [_]Case{
        .{ .kind = .side, .shape = .for_loop },         .{ .kind = .continuation, .shape = .for_loop },
        .{ .kind = .side, .shape = .marker },           .{ .kind = .continuation, .shape = .marker },
        .{ .kind = .side, .shape = .inlined },          .{ .kind = .continuation, .shape = .inlined },
        .{ .kind = .root, .shape = .inlined },          .{ .kind = .root, .shape = .unroll_root },
        .{ .kind = .head, .shape = .unroll_root },
    };
    for (cases) |cs| {
        var session: RecordingSession = .{};
        defer session.deinit(testing.allocator);
        const proto = if (cs.shape == .for_loop) &for_proto else &while_proto;
        const anchor_pc: u32 = if (cs.shape == .inlined) 3 else @intCast(proto.code.len - 1);
        try session.reset(testing.allocator, .{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id }, 5);
        session.kind = cs.kind;
        session.options.loopunroll = 3;
        if (cs.shape == .inlined) session.inline_depth = 1;
        if (cs.shape == .unroll_root) session.context.unroll_while = true;
        // No root at the loop: every crossing unrolls one iteration.
        for (0..3) |_| {
            switch (cs.shape) {
                .for_loop => try session.recForLoop(g6_for_loop, regs, 6),
                .marker, .inlined, .unroll_root => try session.recLoopLink(marker, regs, &while_proto, 3),
            }
            try testing.expect(session.active);
        }
        try testing.expectEqual(@as(u8, 3), session.loop_iterations);
        switch (cs.shape) {
            .for_loop => try session.recForLoop(g6_for_loop, regs, 6),
            .marker, .inlined, .unroll_root => try session.recLoopLink(marker, regs, &while_proto, 3),
        }
        try testing.expect(!session.active);
        try testing.expectEqual(@as(?AbortReason, .loop_unroll), session.abort_reason);
        if (cs.shape == .unroll_root) try testing.expect(session.unrolled_while);
    }

    // A root without the escape still aborts LINNER at the marker, uncounted.
    var linner: RecordingSession = .{};
    defer linner.deinit(testing.allocator);
    try linner.reset(testing.allocator, .{ .proto = &while_proto, .pc = 5, .proto_id = while_proto.id }, 5);
    linner.kind = .root;
    try linner.recLoopLink(marker, regs, &while_proto, 3);
    try testing.expectEqual(@as(?AbortReason, .nyi_opcode), linner.abort_reason);
    try testing.expectEqual(@as(u8, 0), linner.loop_iterations);

    // A recording's own anchor back-edge closes the trace; it is never an
    // unrolled iteration. (A `.side` recording anchored at the loop header.)
    var own: RecordingSession = .{};
    defer own.deinit(testing.allocator);
    try own.reset(testing.allocator, .{ .proto = &for_proto, .pc = g6_for_header, .proto_id = for_proto.id }, 5);
    own.kind = .side;
    own.options.loopunroll = 0;
    try own.recForLoop(g6_for_loop, regs, 6);
    try testing.expect(own.active);
    try testing.expectEqual(@as(u8, 0), own.loop_iterations);
}
test "F1 lazy capture retains the boundary frame after a pop and a register overwrite" {
    const a = std.testing.allocator;
    const anchor = Proto{ .code = &.{ Instr.op0(.halt), Instr.op0(.halt) }, .name = "outer", .num_registers = 2, .maskable = true, .reg_live = .{ .words = 1, .bits = &.{ 0, 3 } } };
    const leaf = Proto{ .code = &.{Instr.op0(.halt)}, .id = 1, .name = "inner", .num_registers = 2, .maskable = true, .reg_live = .{ .words = 1, .bits = &.{2} } };
    var s: RecordingSession = .{};
    defer s.deinit(a);
    try s.reset(a, .{ .proto = &anchor, .pc = 0, .proto_id = anchor.id }, 2);
    s.options.committed_exits = true;
    try s.exitBoundary(&anchor, 1);
    const old = try s.emit(.{ .op = .slot_load, .aux = 0 });
    const closure = try s.emit(.{ .op = .slot_load, .aux = 1 });
    for (0..4) |slot| s.defineSlotAbs(slot, old);
    s.cur_pc = 1;
    s.pushInlineFrame(.{ .call = .{ .a = 1, .c = 1 } }, &leaf, closure, 2);
    try s.exitBoundary(&leaf, 1);
    s.inline_depth = 0;
    s.base_off = 0;
    s.defineSlotAbs(3, closure);
    _ = try s.emit(.{ .op = .guard_int, .a = old });
    const b = &s.snap_builder;
    try std.testing.expect(b.frames.items.len == 1 and b.frames.items[0].closure == closure);
    try std.testing.expect(b.slots.items.len == 2);
    try std.testing.expect(b.slots.items[0].slot == 0 and b.slots.items[1].slot == 3 and b.slots.items[1].ref == old);
}

test "F3 top: a lazy guard sees the consumer boundary, not its next result span" {
    const a = std.testing.allocator;
    const root = Proto{ .code = &.{Instr.opABC(.call, 0, bytecode.all_results, bytecode.all_results)}, .name = "both", .num_registers = 2, .maskable = true, .reg_live = .{ .words = 1, .bits = &.{3} } };
    var s: RecordingSession = .{};
    defer s.deinit(a);
    try s.reset(a, .{ .proto = &root, .pc = 0, .proto_id = root.id }, 2);
    s.options.committed_exits = true;
    const old = try s.emit(.{ .op = .slot_load, .aux = 0 });
    const new = try s.emit(.{ .op = .slot_load, .aux = 1 });
    s.defineSlotAbs(2, old);
    s.multret_top = 3;
    try s.exitBoundary(&root, 1);
    s.multret_top = 1;
    s.defineSlotAbs(2, new);
    _ = try s.emit(.{ .op = .guard_int, .a = old });
    const b = &s.snap_builder;
    try std.testing.expect(b.records.items.len == 1 and b.records.items[0].top == 4);
    try std.testing.expect(b.slots.items.len == 1 and b.slots.items[0].slot == 2 and b.slots.items[0].ref == old);
    // The scratch reservation runs out before the wire encoding does.
    s.multret_top = @intCast(s.reg_map.len);
    try s.exitBoundary(&root, 1);
    try std.testing.expect(s.exit_snap_pending);
    s.multret_top = @intCast(s.reg_map.len + 1);
    try s.exitBoundary(&root, 1);
    try std.testing.expect(!s.exit_snap_pending);
}

test "F3 top: the largest slab end fits the map but not the biased encoding" {
    const a = std.testing.allocator;
    const live: [1024]u64 = @splat(~@as(u64, 0));
    const root = Proto{ .code = &.{Instr.opABC(.call, 0, bytecode.all_results, 1)}, .name = "full", .num_registers = 65535, .maskable = true, .reg_live = .{ .words = live.len, .bits = &live } };
    var s: RecordingSession = .{};
    defer s.deinit(a);
    try s.reset(a, .{ .proto = &root, .pc = 0, .proto_id = root.id }, root.num_registers);
    s.options.committed_exits = true;
    s.multret_top = 65534;
    try s.exitBoundary(&root, 1);
    try std.testing.expect(s.exit_snap_pending and s.exit_top == 65535);
    s.multret_top = 65535;
    try s.exitBoundary(&root, 1);
    try std.testing.expect(!s.exit_snap_pending);
}

test "doc 89 F2: a lazy exit captures the producer frame after inline depth is reused" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const callee = Proto{ .code = &.{Instr.op0(.halt)}, .id = 1, .name = "callee", .num_registers = 4 };
    const caller = Proto{
        .code = &.{ Instr.opABC(.call, 0, 0, 1), Instr.op0(.halt) },
        .id = 2,
        .name = "caller",
        .num_registers = 4,
        .reg_live = .{ .words = 1, .bits = &.{ 15, 15 } },
    };
    const producer = Proto{
        .code = &.{Instr.opAB(.ret, 0, 1)},
        .id = 3,
        .name = "producer",
        .num_registers = 2,
        .reg_live = .{ .words = 1, .bits = &.{3} },
    };
    const replacement = Proto{
        .code = &.{Instr.op0(.halt)},
        .id = 4,
        .name = "replacement",
        .num_registers = 3,
        .reg_live = .{ .words = 1, .bits = &.{7} },
    };
    var s: RecordingSession = .{};
    defer s.deinit(gpa);
    try s.reset(gpa, .{ .proto = &callee, .pc = 0, .proto_id = callee.id }, 8);
    s.kind = .glue;
    s.options.committed_exits = true;
    s.glue_reserved_shift = 4;
    s.glue_pops_used = 1;
    s.glue_avail_pop_count = 1;
    s.glue_avail_pops[0] = .{ .parent_proto = &caller, .parent_resume_pc = 1, .shift = 4, .ret_dest = 0, .ret_count = 1 };
    const closure = try s.konst(Value.int(1));
    const replacement_closure = try s.konst(Value.int(2));
    const result = try s.konst(Value.int(42));
    s.cur_pc = 1;
    s.pushInlineFrame(.{ .call = .{ .a = 0, .c = 1 } }, &producer, closure, 4);
    s.defineSlotAbs(4, result);
    try s.exitBoundary(&producer, 1);
    try testing.expect(s.exit_snap_pending);

    // Drive the otherwise unobservable interval between freezing and lazy
    // capture, without a VM switch or a second guest-bytecode boundary.
    try s.recReturn(producer.code[0], null);
    s.pushInlineFrame(.{ .call = .{ .a = 0, .c = 1 } }, &replacement, replacement_closure, 4);
    try testing.expectEqual(&replacement, s.liveFrameImages()[0].proto.?);
    try s.commitExitSnap();
    const id = s.exit_snap_by_ord.items[s.cur_ord];
    try testing.expect(id != 0);
    const snap = s.snap_builder.records.items[id - 1];
    try testing.expectEqual(@as(u8, 1), snap.pops);
    try testing.expectEqual(@as(u8, 1), snap.frames_len);
    try testing.expectEqual(@as(u16, 2), snap.register_count);
    const image = s.snap_builder.frames.items[snap.frames_begin];
    try testing.expectEqual(&producer, image.proto.?);
    try testing.expectEqual(closure, image.closure);
    try testing.expectEqual(@as(u32, 1), image.caller_pc);
}
