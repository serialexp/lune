//! Trace optimizer (Phase 6b) — rewrite passes over a recorded trace's linear
//! SSA IR, run **once at commit time** (never in the executor hot loop). It
//! shrinks the per-iteration instruction count the tier-1a IR-interpreter
//! (`irinterp.zig`) walks, without changing observable output.
//!
//! Passes (this increment): **constant folding** (+ elimination of guards that
//! provably always pass and of exact-duplicate guards). CSE and general dead-code
//! elimination land next; the compaction/ref-remap core here already supports
//! them. Type narrowing/unboxing and LICM are deferred (they cross the
//! no-executor-change line — see docs/design/00-architecture.md Phase 6b).
//!
//! ## Why these rewrites are sound (the deopt-reconstruction rule)
//!
//! Under **loop-header re-entry deopt** the executor writes tier-0 registers only
//! at the `loop` close (`exit_stores`), and any side-exit makes tier-0 re-run the
//! whole partial iteration. So deopt reconstruction is independent of the
//! optimized body — it is just "tier-0 reruns the iteration." A rewrite is
//! therefore sound iff (a) every *completed* iteration produces byte-identical
//! `exit_store` values, and (b) it never removes a guard a *type-specialized*
//! instruction relies on. These hold here only while ALL of the following do
//! (Phase 6c fast paths / richer side exits will break several — re-derive then):
//!   1. committed traces have **no side effects** (enforced at record time);
//!   2. every side exit resumes at the **loop header** (no mid-iteration restore
//!      / snapshot observability), so guard *order* doesn't affect output;
//!   3. the executor has **no type-specialized semantics** — every op
//!      re-dispatches on the actual type via `arith.zig`, so dropping a redundant
//!      *type* guard cannot corrupt a fast path (there are none);
//!   4. the shared evaluator (`ir_eval.evalBinary`/`evalUnary`) is **total**
//!      (never traps: `arith.zig` wraps integer ops and masks shift counts) and
//!      **reports every runtime error**, so a fold either matches runtime
//!      bit-for-bit or is refused;
//!   5. we **never remove an always-*fail* guard** — only always-*pass* ones and
//!      exact duplicates.
//!
//! Constant folding computes with the *same* evaluator the executor uses, so a
//! folded constant has the exact bits the executor would produce at runtime. A
//! fold that would error (integer `//`/`%` by zero) is **left as a runtime op**
//! so it side-exits and tier-0 raises the identical error — never deleted.

const std = @import("std");
const trace = @import("trace_ir.zig");
const value = @import("value.zig");
const RegWindow = @import("regwindow.zig").RegWindow;
const ir_eval = @import("ir_eval.zig");
const arr = @import("array.zig");
const trace_snapshot = @import("trace_snapshot.zig");

const Value = value.Value;
const IrInstr = trace.IrInstr;
const IrOp = trace.IrOp;
const Ref = trace.Ref;
const ObsType = trace.ObsType;
const SlotStore = trace.SlotStore;

/// The owned, rewritten trace arrays the optimizer (or `dupe`) hands back to
/// `trace.zig`'s `commit`, which stores them in the cached `Trace`. The
/// loop-carried writebacks live in the instruction stream as slot-bound `phi`
/// nodes (they used to be a separate `exit_stores` list).
pub const Optimized = struct {
    instrs: []IrInstr,
    consts: []Value,
    entry_slots: []u16,
    /// Compaction map from *emission* instruction index → *committed* index, for
    /// remapping the recorder's dense exit-provenance side table at commit (doc 17,
    /// A-i.1). `optimize` fills it: `new_index[i]` for each emitted survivor, `null`
    /// for any instr dropped by DCE / guard-dedup / const-fold / CSE-merge. `dupe`
    /// (link + unoptimized traces) leaves it `null`, which `commit` reads as the
    /// identity map (indices preserved 1:1). Owned by the caller (`commit`), which
    /// frees it via `freeMap` after remapping — it is never stored in the `Trace`.
    old_to_new: ?[]?Ref = null,

    /// Free the transient compaction map, if any. Idempotent-safe on the `dupe`
    /// (null) case.
    pub fn freeMap(self: Optimized, gpa: std.mem.Allocator) void {
        if (self.old_to_new) |m| gpa.free(m);
    }
};

const OpKind = enum { konst, slot_load, binary, unary, cvt, guard, aref, aload, astore, loop, phi, preheader, alloc, gcguard, roomguard, pure3, scratch3, scratch1k, proj, alloc_proj, parse, setpos };

/// The `.cvt` ops that read `b` as well as `a`. Every `.cvt` arm below
/// (invariance, liveness, the preheader cone, the remap) consults it.
fn cvtReadsB(op: IrOp) bool {
    return op == .guard_for_nov or op == .scodes_step;
}

fn kindOf(op: IrOp) OpKind {
    return switch (op) {
        .konst => .konst,
        .slot_load => .slot_load,
        .add, .sub, .mul, .div, .idiv, .mod, .rem, .pow, .flogb, .fatan2, .band, .bor, .bxor, .shl, .shr, .sar, .eq, .ne, .lt, .le, .ult, .imin, .imax, .fmin, .fmax => .binary,
        .neg, .not, .bnot, .iabs, .fabs => .unary,
        // `int_of_float`: a value producer that ALSO side-exits. Its own `cvt` kind
        // so it is a liveness root (its side-exit must survive DCE) yet still emits
        // a value (the int limit) the body's compare consumes — and is invariant-
        // hoistable (its result depends only on the loop-invariant float limit).
        .int_of_float => .cvt,
        // The numeric-for step-direction guards: no value, but `.cvt` for the
        // same reason — a side-exiting root whose outcome depends only on the
        // step, so LICM hoists it to run once per entry (LuaJIT hoists its
        // `rec_for_check` guard the same way). See the `.cvt` LICM note.
        .guard_step_up, .guard_step_down => .cvt,
        // The numeric-for overflow guard likewise: its outcome depends only on
        // its bound and step, so on the (invariant) limit it hoists to once
        // per entry, LuaJIT's hoisted ADDOV. On the index it stays put.
        .guard_for_nov, .scodes_step => .cvt,
        .guard_int, .guard_float, .guard_number, .guard_true, .guard_false => .guard,
        // Doc 57: the primitive pins are ordinary one-operand type guards.
        .guard_is_nil, .guard_is_false, .guard_is_true => .guard,
        // Doc 63 §5.10.7: the type-only bool guard, likewise.
        .guard_bool => .guard,
        // Cross-frame tracing: `guard_func` pins the runtime callee to the recorded
        // `Proto.id`. A side-effecting (side-exiting) root, deduped by (op, callee
        // ref), never folded away — `guardConstPasses` defaults to keep. Reads `a`.
        .guard_func => .guard,
        // Doc 77 §6.6: where a closure's cell lives; hoists with the closure.
        .guard_uvslot => .guard,
        // Array-access guards reuse the guard machinery: kept as side-effecting
        // roots, deduped by (op, operand-ref), operand marked/remapped via `a`.
        // `guard_append` is the grow analogue of `guard_bounds`; it reads `len`/`cap`
        // (which `astore_append` writes), so classifying it `.guard` keeps it a
        // side-effecting root that is never hoisted above the store.
        .guard_table, .guard_lane, .guard_bounds, .guard_present, .guard_fits, .guard_append => .guard,
        // Grid-cell guards (doc 14, Phase 8): the flattened-grid analogues of the
        // array guards. All side-effecting roots, never hoisted past the `gstore`
        // they protect. `guard_grid`/`guard_stride` read the table (`a`) and
        // `guard_gpresent` reads the `gcell` address (`a`). `guard_gcol` ALSO
        // carries the live column ref in `b` for native lowering, so it must use
        // the ordered two-operand effect class below; treating it as unary left
        // `b` unremapped after compaction (a repeated grid body exposed the
        // resulting forward/wrong reference).
        .guard_grid, .guard_stride, .guard_gpresent => .guard,
        // Hash-field structural guard (doc 11): the grow/rehash analogue of the array
        // guards. A side-effecting root, deduped by (op, href ref, count-aux); reads
        // the `href` (`a`). Never hoisted above the `hstore` it protects.
        .guard_hash => .guard,
        // Pure-builtin inlining (doc 12). `guard_builtin` is the callee-identity guard
        // (side-effecting root, deduped by (op, callee ref); the `aux` is the
        // `RecordedBuiltin` ordinal, folded into the GuardKey via `guardKeyAux`). `fsqrt`
        // is a pure unary producer — hoistable iff its operand is invariant, DCE'd
        // if dead — but deliberately NEVER constant-folded (the fold arm skips it).
        .guard_builtin => .guard,
        // `fsin`/`fcos` share `fsqrt`'s contract exactly (leaf pure float
        // producers, never constant-folded — the `.unary` fold arm skips all
        // three).
        .fsqrt, .fsin, .fcos, .fexp, .flog, .ftan, .fasin, .facos, .ffloor, .fceil, .ftrunc, .fmodf_frac => .unary,
        // Packed-array address + load: memory ops, conservatively canonical to
        // themselves (never folded, never CSE'd) so a later store can't be
        // reordered past them. DCE'd if not reachable from a live root.
        // `href`/`hload` are the hash-field analogues — same memory-op treatment.
        // `uref` (doc 43 P5) is the closed-upvalue-cell token: no operands (the
        // seeded slab slot rides `aux`), but the same canonical-to-self
        // memory-op treatment so `uload`/`ustore` can never be reordered
        // around it and repeated emission is impossible (the recorder's class
        // map already guarantees one per alias class).
        .aref, .href, .uref => .aref,
        // Two-operand memory guard: effect root, never CSE/hoisted. Reuse
        // the ordered two-operand effect class, not unary guard dedup.
        .guard_absent, .guard_gcol => .astore,
        // Grid-cell address chain (doc 14, Phase 8): `garow` (table+row → row base)
        // and `gcell` (row base+col → cell) are memory-address producers, same
        // canonical-to-self memory-op treatment as `aref` so a later `gstore` can't
        // be reordered past them. DCE'd if not reachable from a live root.
        .garow, .gcell => .aref,
        // `uload` (doc 43 P5) joins the load class: never folded/CSE'd/hoisted
        // across the store class (`ustore` mutates what it reads), DCE'd only
        // when dead (its fused tag exit protects nothing then — deopt replay
        // re-reads the cell in tier-0).
        .aload, .hload, .uload, .kvload => .aload,
        // `uvload` (doc 77 §6.6) reads a closure's upvalue cell: the load
        // class, like `uload`. LICM may hoist it (`hoistableRead`).
        .uvload => .aload,
        // `load_meta` (doc 77 §5.1) reads the table's metatable field: the
        // load class, never folded/CSE'd/hoisted, DCE'd when dead (its
        // fused exit then protects nothing — no live use reads the result).
        .load_meta, .tis_frozen => .aload,
        // Grid-cell load (doc 14, Phase 8): the hash/array-load analogue. Reads the
        // `gcell` address (`a`).
        .gload => .aload,
        // `alen` (doc 23 D3): a guarded producer reading the table's border state.
        // Classified `.aload` — the conservative "load with table-alias effects":
        // never folded/CSE'd/hoisted across the store class (`astore`/
        // `astore_append`/`hstore`/`gstore` all mutate what it reads), DCE'd only
        // when dead (a dead border read's side-exit protects nothing — deopt
        // replay recomputes `#t` in tier-0). Reads the table value (`a`).
        .alen, .tlen, .blen => .aload,
        // Two live refs, no CSE or motion: the bounds exit is observable.
        .bload => .astore,
        // `astore_append` is the grow analogue of `astore`: an effectful, never-DCE'd
        // alias/CSE barrier. Same `.astore` kind (reads `a`=aref + `b`=value).
        // `hstore` is the hash-field store — same effectful never-DCE'd treatment.
        // `ustore` (doc 43 P5) is the closed-cell store — same effectful
        // never-DCE'd alias/CSE-barrier treatment (reads `a`=uref + `b`=value).
        .astore, .astore_append, .hstore, .ustore => .astore,
        // Grid-cell store (doc 14, Phase 8): effectful, never-DCE'd alias/CSE barrier.
        // Reads `a`=gcell address + `b`=value, same as `astore`.
        .gstore => .astore,
        .loop => .loop,
        // `.link` (doc 15): a terminal hand-off to an inner root trace. Continuation
        // (link) traces are cached *unoptimized* via `dupe` — `optimize` is never run
        // on them — so this arm exists only for switch-exhaustiveness. Classified as
        // the `.loop` terminal kind: structurally identical (sole terminal, last op,
        // no value), so any terminal-leave-alone logic does the right thing.
        .link => .loop,
        // `.terminal` (doc 44): the one-shot head-trace close. Same terminal
        // class as `.link` — sole terminal, last op, no value, `a`/`aux` are
        // a kind tag + resume pc (not refs) — so terminal-leave-alone logic
        // is inherited.
        .terminal => .loop,
        // Loop-carried value: a root (the carry); canonical to itself (never
        // folded/CSE'd). Keeps both operands live; `b` is a forward (back-edge)
        // ref, remapped by a fixup after compaction.
        .phi => .phi,
        // Preheader marker (Phase E1): a structural boundary. Never present in a
        // freshly-recorded trace (the recorder emits none); the LICM pass below
        // *synthesizes* it during compaction. Mapped for switch-exhaustiveness.
        .preheader => .preheader,
        // Doc 45 D3: `tnew`/`tset` live only in PRECISE traces, which are
        // cached unoptimized via `dupe` — `finalize` routes `rec.precise`
        // around `optimize`, so this pass can never see them. Fail closed
        // rather than invent an optimization class for ops whose entire
        // contract (ordered effect roots, no CSE/DCE/hoist/sink) is "the
        // optimizer must not touch me". Doc 63's host-call ops are
        // precise-only for the same reason.
        .tnew, .tset, .tset_run, .tclone, .tfreeze, .tinsert, .tremove, .tmove, .tsort, .tsetmt, .sencode, .bstore => unreachable,
        .guard_native, .call_host, .guard_host_epoch, .host_result => unreachable,
        // Doc 24 D4: allocating interned-string producers. `.alloc` is a
        // side-effecting VALUE-PRODUCING root class: allocation events are
        // effects on the serialized id stream (`next_obj_id` is byte-compared),
        // so a dead `tostr_*` is still executed (never DCE'd — tier-0 executes
        // its call unconditionally), never hoisted (the first-burst-after-
        // restore argument is unproven, D2), never folded, never reordered
        // across `guard_gc` or each other (allocation order IS the id stream).
        // CSE of a repeated `tostr_*` is id-neutral (the repeat is a guaranteed
        // intern hit) and admitted by doc 24 D4/codex #8, but deliberately NOT
        // implemented in this first cut — a root-class CSE needs its own
        // dead-second-instance story; the demand table has no repeat calls.
        .tostr_int, .tostr_num => .alloc,
        // The snew class (doc 24 c3): same `.alloc` discipline; additionally
        // NEVER CSE'd (codex #8 — host scratch precedes the intern, so a
        // repeat is a fallible operation tier-0 performs; `.alloc` ops are
        // canonical-to-themselves already, so no extra work). ssub's third
        // operand rides `aux` as a ref — every operand walk below handles it.
        .ssub, .srev, .schar1, .srep2 => .alloc,
        // Doc 82 §5: the template join, `srep2`-shaped (a string, b a konst
        // count/index). `.alloc` keeps the parts in order and never CSE'd.
        .sjpart, .sjoin, .sconcat, .tbounds, .tconcat, .sgsub, .sfmt_arg, .sfmt, .tnext => .alloc,
        // Doc 26 D2: the case-mapping pair joins the snew `.alloc` discipline
        // wholesale (never DCE'd/CSE'd/hoisted/reordered; scratch precedes the
        // intern, so a repeat is a fallible operation — codex #8's rule).
        .supper, .slower, .sdecode => .alloc,
        // Doc 26 D3: `scp` is the one PURE THREE-operand producer (`aux` rides
        // the end ref, the ssub encoding) — its own kind rather than `.binary`
        // plus scattered op-keyed exceptions (review M4: liveness, LICM and
        // the preheader cone walk only a/b for `.binary`; a missed `aux` is a
        // silent wrong-ref). The `.pure3` contract, each property pinned by a
        // test: all three operands covered in liveness + compaction; CSE and
        // LICM deliberately EXCLUDED in v1 (CSE would be sound — CseKey covers
        // `aux` — but a root-class admission needs its own story; fail
        // closed); DCE admitted (pure).
        .scp => .pure3,
        // `slen` is a pure leaf producer over an interned string (allocates
        // nothing): ordinary `.unary` — CSE'd, DCE'd if dead, hoisted iff its
        // operand is invariant. Deliberately never constant-folded (the fold
        // arm skips it): its operand is never a konst in an honest trace (the
        // recorder folds `#` of a konst string at record time).
        .slen => .unary,
        // `guard_string`: the string-type pin — an ordinary side-effecting
        // guard root, deduped by (op, operand ref) like `guard_table`.
        .guard_string, .guard_bytes => .guard,
        // `guard_gc` (doc 24 D3): the allocation-budget entry guard. Its OWN
        // kind, NOT `.guard`: it is operand-free (`a` is unused — the `.guard`
        // machinery would misread instr 0 as its operand), never deduped (one
        // per body, placed by the recorder), never folded, never hoisted (it
        // must re-check the live heap counters EVERY iteration — a preheader
        // placement would leave iterations 2..n unprotected).
        .guard_gc => .gcguard,
        // `guard_room` (doc 89 §6.12): operand-free like `guard_gc` (`aux`
        // is a `RoomAux`, never a ref), but it reads only the entry depth and
        // base, which no trace op moves inside an iteration, so it is always
        // invariant and LICM hoists it to once per entry. A side-exiting
        // root, never folded. All of a trace's meet in the preheader, so
        // they fold into the first (`room_first`).
        .guard_room => .roomguard,
        // Doc 30: the pattern/str2num callout ops. Policies (each pinned by a
        // test; op doc comments in trace.zig carry the full contracts):
        // sfindp is scp-shaped pure3. smatch is a side-effecting scratch
        // producer with three ref operands; sgmatch the same policy with an
        // honest one-ref-plus-konst-id-immediate shape (round-2 B02 — not a
        // three-ref lie). scap_int is a DCE-able projection (a=ref, b=slot
        // imm); scap_str is BOTH an alloc root and proj-shaped (round-2 M02's
        // dedicated kind). str2num_* is a unary pure producer that may
        // side-exit: DCE admitted (dropping a dead parse drops only its
        // kind-honesty exit — sound), CSE/LICM excluded fail-closed.
        // sgm_setpos is the deferred gmatch-cursor store: an ordered,
        // never-DCE'd effect root. guard_sid rides the guard machinery
        // (dedup key includes its konst-id aux via guardKeyAux).
        .sfindp => .pure3,
        .smatch => .scratch3,
        .sgmatch => .scratch1k,
        .scap_int => .proj,
        .scap_str => .alloc_proj,
        .str2num_i, .str2num_f => .parse,
        .sgm_setpos => .setpos,
        .guard_sid => .guard,
    };
}

/// Doc 77 §5.5: what a trace writes to table memory. On trace a hash store
/// overwrites a present key in place (`hstore` never inserts, deletes or
/// rehashes) and an array store touches only the array part
/// (`astore_append` requires an empty hash part), so a store can change
/// only the values of the keys it names.
const TableWrites = struct {
    /// The canonical konst refs of every key an `hstore` names. Konsts
    /// canonicalize by value, so equal keys share one ref.
    hash_keys: std.AutoHashMapUnmanaged(Ref, void) = .empty,
    /// An `hstore` whose key is not a konst: it may name any key.
    hash_any: bool = false,
    /// Any array-part or grid store.
    array: bool = false,
    /// A `ustore`: an upvalue cell changes. Cells are not tables, but
    /// `uvload` hoisting (doc 77 §6.6) asks the same question of them.
    upvalue: bool = false,

    fn deinit(self: *TableWrites, gpa: std.mem.Allocator) void {
        self.hash_keys.deinit(gpa);
    }

    /// May a hash store in the trace write the cell of canonical ref `key`,
    /// in some table? Two refs prove two keys different only when both are
    /// konsts: a key held in a slot can equal any key a store names.
    fn mayWriteHashKey(self: *const TableWrites, instrs: []const IrInstr, key: Ref) bool {
        if (self.hash_any) return true;
        if (instrs[key].op != .konst) return self.hash_keys.count() != 0;
        return self.hash_keys.contains(key);
    }
};

const TableWrite = enum { none, hash, array, upvalue };

/// Which part of a table `op` writes. Only the `.astore` kind writes table
/// memory; a new op there must say what it writes.
fn tableWriteOf(op: IrOp) TableWrite {
    return switch (kindOf(op)) {
        .astore => switch (op) {
            .hstore => .hash,
            .astore, .astore_append, .gstore => .array,
            .ustore => .upvalue,
            // Read-only memory guards (including the fused byte load).
            .guard_absent, .guard_gcol, .bload => .none,
            else => unreachable,
        },
        else => .none,
    };
}

fn tableWrites(gpa: std.mem.Allocator, instrs: []const IrInstr, canon: []const Ref) !TableWrites {
    var w: TableWrites = .{};
    errdefer w.deinit(gpa);
    for (instrs) |ins| switch (tableWriteOf(ins.op)) {
        .none => {},
        .array => w.array = true,
        .upvalue => w.upvalue = true,
        .hash => {
            const href = instrs[canon[ins.a]];
            std.debug.assert(href.op == .href);
            const key = canon[href.b];
            if (instrs[key].op == .konst) {
                try w.hash_keys.put(gpa, key, {});
            } else w.hash_any = true;
        },
    };
    return w;
}

/// Does `op` read the table in its `a` operand (the memory reads LICM
/// hoists)?
fn readsTableOperand(op: IrOp) bool {
    return switch (op) {
        .load_meta, .tis_frozen, .href, .guard_absent => true,
        else => false,
    };
}

/// Doc 77 §5.5: is `ins`, a canonical survivor, a table read (or a guard
/// over one) whose result is the same on every iteration of a native run?
///
/// - `load_meta` of an invariant table: only `setmetatable` writes a
///   metatable, and no trace calls it (§4.2).
/// - an unseeded `href` (table, constant key) and its `guard_hash`: no
///   trace store changes a hash part's layout or population (`TableWrites`).
///   A seeded `href` is already resolved once per entry by the prologue.
/// - `hload` through a hoisted `href`: unless a store in the trace may name
///   the same key (`TableWrites.mayWriteHashKey`). Keys are compared, not
///   tables, so for a constant key a store to any other constant key, in any
///   table, leaves the read invariant (LuaJIT's `aa_ahref` rule for constant
///   keys). A key that is not a constant may equal every stored one.
/// - `guard_absent` of an invariant table and key: a string key always (no
///   store inserts or deletes); another key only when the trace stores to
///   no array part.
/// - `uvload` (doc 77 §6.6) of a hoisted closure, when the trace has no
///   `ustore`. The cell a closure holds never changes, and neither does
///   where it lives during a run: a closed cell stays closed, and an open
///   one is over a frame below the anchor, which stays live and which the
///   trace never writes (a cell over the anchor window exits). An optimized
///   trace calls no host code that could set the cell.
/// - a type guard on a hoisted value.
///
/// Nothing a trace runs can free a table or the value a hoisted read
/// returned while it stays in the table, so a hoisted heap result stays
/// valid for the run.
fn hoistableRead(
    instrs: []const IrInstr,
    canon: []const Ref,
    const_val: []const ?Value,
    inv: []const bool,
    hoist: []const bool,
    writes: *const TableWrites,
    ins: IrInstr,
) bool {
    return switch (ins.op) {
        .load_meta, .tis_frozen => inv[canon[ins.a]],
        .href => ins.aux < 0 and inv[canon[ins.a]] and inv[canon[ins.b]],
        .guard_hash => hoist[canon[ins.a]],
        .hload => blk: {
            const ha = canon[ins.a];
            if (!hoist[ha] or instrs[ha].op != .href) break :blk false;
            break :blk !writes.mayWriteHashKey(instrs, canon[instrs[ha].b]);
        },
        .guard_absent => blk: {
            if (!inv[canon[ins.a]] or !inv[canon[ins.b]]) break :blk false;
            const key = const_val[canon[ins.b]];
            const string_key = if (key) |k| k.isHeap() and k.heapType() == .string else false;
            break :blk string_key or !writes.array;
        },
        .uvload => hoist[canon[ins.a]] and !writes.upvalue,
        .guard_table, .guard_func, .guard_int, .guard_float, .guard_number, .guard_bool, .guard_string, .guard_bytes, .guard_builtin => hoist[canon[ins.a]],
        // Doc 77 §6.6: a cell open over an anchor slot at entry stays that
        // slot for the run: no trace op closes or moves a cell (closing one
        // needs a closure made inside the loop, which no recording admits).
        .guard_uvslot => hoist[canon[ins.a]],
        else => false,
    };
}

/// Does the guard `ins` provably pass when its operand is the constant `v`?
/// (Used to drop always-pass guards. An always-*fail* guard returns false and is
/// kept — never silently removed.) `guard_fits` is lane-dependent, so it reads
/// `ins.aux` (the recorded lane ordinal). The remaining array-access guards
/// (`guard_table`/`guard_lane`/`guard_bounds`/`guard_present`) only ever guard a
/// table value or an `aref` — never a constant — so a constant operand can't
/// reach them in an honest trace; we conservatively return `false` (keep the
/// guard) rather than reasoning about it.
fn guardConstPasses(ins: IrInstr, v: Value) bool {
    return switch (ins.op) {
        .guard_int => v.isInt(),
        .guard_float => v.isFloat(),
        .guard_number => v.isNumber(),
        .guard_true => v.isTruthy(),
        .guard_false => !v.isTruthy(),
        .guard_is_nil, .guard_is_false, .guard_is_true => trace.primPinPasses(ins.op, v),
        .guard_bool => v.isBool(),
        // The value still fits the recorded narrow lane (a const value here is
        // the bool lane's `astore` constant, e.g. `false`). Lane from `aux`.
        .guard_fits => arr.ArrayPart.laneFits(@enumFromInt(ins.aux), v),
        else => false,
    };
}

/// CSE key for a pure value-producing op (konst is excluded — not CSE'd here;
/// konsts canonicalize by VALUE via `KonstCanonKey` below, doc 51 Fix B).
/// Operand-order sensitive (no commutative canonicalization) and includes `ty`
/// so a future type-sensitive executor can't be tricked by a merge.
const CseKey = struct { op: IrOp, a: Ref, b: Ref, aux: i32, ty: ObsType };
const GuardKey = struct { op: IrOp, a: Ref, aux: i32 };

/// Doc 51 Fix B (F3): the by-value canonicalization key for konst-valued refs
/// (recorded konst instrs and fold results alike). Scalars key on exact
/// `(tag, bits)` — deterministic including `-0` and NaN payloads; heap
/// constants key on object identity via `konstKey`'s `@intFromPtr`, the same
/// precedent the recorder uses: consts are GC roots for the trace's lifetime,
/// so no address is reused, and pointer identity never falsely conflates two
/// distinct objects (keying by `GcHeader.id` would — raw test-created tables
/// share id 0). The pointer never enters the emitted trace; it only picks a
/// canonical SSA ref, and that choice is deterministic because object
/// identity is replay-stable. `ty` is included for the same reason as
/// `CseKey`'s: two equal-valued konsts under different IR types must not merge.
const KonstCanonKey = struct { k: trace.KonstKey, ty: ObsType };

/// Doc 51 Fix B: resolve a fold result `res` at instruction `i` to a canonical
/// konst. If an earlier canonical konst-valued ref carries the same
/// `(value, ty)`, instruction `i` canonicalizes to it — no new instruction, no
/// pool growth. Otherwise the value is interned into the pool (reusing an
/// existing equal-valued entry when present — existing entries are NEVER
/// renumbered or pruned: `sgmatch.aux`, `guard_sid.aux`, and
/// `InputSeed.source` are pool indices that ride verbatim through compaction)
/// and `i` becomes the canonical konst for that value.
fn resolveFold(
    gpa: std.mem.Allocator,
    out_consts: *std.ArrayListUnmanaged(Value),
    pool_map: *std.AutoHashMapUnmanaged(trace.KonstKey, i32),
    kcanon: *std.AutoHashMapUnmanaged(KonstCanonKey, Ref),
    canon: []Ref,
    fold_aux: []?i32,
    i: usize,
    res: Value,
    ty: ObsType,
) !void {
    const kk = trace.konstKey(res);
    if (kcanon.get(.{ .k = kk, .ty = ty })) |c| {
        canon[i] = c; // an equal konst already exists → this fold is dead
        return;
    }
    const gop = try pool_map.getOrPut(gpa, kk);
    if (!gop.found_existing) {
        gop.value_ptr.* = @intCast(out_consts.items.len);
        try out_consts.append(gpa, res);
    }
    fold_aux[i] = gop.value_ptr.*;
    try kcanon.put(gpa, .{ .k = kk, .ty = ty }, @intCast(i));
}

/// The part of a guard's `aux` that is *semantic identity* — what distinguishes
/// two otherwise-identical guards on the same operand — as opposed to the
/// side-metadata the type guards stash there. The type guards
/// (`guard_int`/`guard_float`/`guard_number`/`guard_true`/`guard_false`) put the
/// exit/bytecode PC in `aux` for exit chaining; two of those on the same value
/// at different PCs are still redundant (the earlier dominates), so PC must NOT
/// be part of the dedup key. But `guard_lane`/`guard_fits` put a *lane ordinal*
/// in `aux` and `guard_func` puts a *proto id*, and those genuinely change what
/// the guard checks — `a[i]=v` then `b[i]=v` into two arrays of different narrow
/// lanes emits two `guard_fits` on the same value `v` with different lanes, and
/// dropping the second silently truncates the wider value into the narrower lane.
/// So those auxes ARE part of the key. The remaining array guards
/// (`guard_bounds`/`guard_present`/`guard_append`) carry no `aux`.
fn guardKeyAux(op: IrOp, aux: i32) i32 {
    return switch (op) {
        // `guard_hash` stashes the recorded hash population in `aux` — genuine
        // semantic identity (two guards expecting different counts differ), so it
        // joins the lane/proto auxes in the dedup key rather than the PC-bearing ones.
        // `guard_builtin` stashes the `RecordedBuiltin` ordinal in `aux` — semantic identity
        // (a guard for `sqrt` differs from one for a future `floor`), so it joins the
        // dedup-key auxes rather than the PC-bearing ones.
        // `guard_grid` stashes the grid element-lane ordinal and `guard_stride` the
        // pinned stride — both genuine semantic identity (a guard expecting an i32
        // lane differs from one expecting i8; a stride-200 guard differs from
        // stride-100), so they join the lane/proto auxes in the dedup key.
        // `guard_gcol`/`guard_gpresent` carry no aux (fall through to 0).
        // `guard_sid` stashes the expected string's konst-pool id — semantic
        // identity (two pins expecting DIFFERENT strings must never be
        // deduplicated: doc 30 round-2 M01), so it joins the dedup-key auxes.
        // `guard_table` dedups per table instead (`table_guard`): its aux
        // merges into the first guard on the table (`mergeTableGuardAux`).
        .guard_lane, .guard_fits, .guard_func, .guard_hash, .guard_builtin, .guard_grid, .guard_stride, .guard_sid, .guard_uvslot => aux,
        else => 0,
    };
}

/// The aux of one `guard_table` standing for two on the same table (the
/// earlier `kept`, the later `folded`). It checks what either checked:
/// unfrozen if either wanted it (`GUARD_TABLE_WRITABLE`, OR), and a
/// metatable allowed only if both allowed one (`GUARD_TABLE_ANY_META`,
/// AND), so a trace with any access that relies on "no metatable" still
/// checks for one (doc 77 §4.1, Q4), marked `no_grid` if either wanted
/// it (`GUARD_TABLE_NO_GRID`, OR), and a `.grid` table allowed only if both
/// allowed one (`GUARD_TABLE_ALLOW_GRID`, AND), so any op requiring deflation
/// still rejects `.grid` after deduplication.
pub fn mergeTableGuardAux(kept: i32, folded: i32) i32 {
    const or_bits = (kept | folded) & (trace.GUARD_TABLE_WRITABLE | trace.GUARD_TABLE_NO_GRID);
    const and_bits = kept & folded & (trace.GUARD_TABLE_ANY_META | trace.GUARD_TABLE_ALLOW_GRID);
    return or_bits | and_bits;
}

/// The unoptimized path: dupe the recorder's arrays verbatim into owned slices
/// (the `config.optimize == false` case, and the fallback if `optimize` OOMs).
pub fn dupe(
    gpa: std.mem.Allocator,
    instrs: []const IrInstr,
    consts: []const Value,
    entry_slots: []const u16,
) !Optimized {
    const out_instrs = try gpa.dupe(IrInstr, instrs);
    errdefer gpa.free(out_instrs);
    const out_consts = try gpa.dupe(Value, consts);
    errdefer gpa.free(out_consts);
    const out_entry = try gpa.dupe(u16, entry_slots);
    return .{ .instrs = out_instrs, .consts = out_consts, .entry_slots = out_entry };
}

/// Rewrite a freshly-recorded trace body (terminated by `loop`) into a smaller,
/// behaviourally-identical one. Borrows the inputs; returns freshly-allocated
/// owned slices. Runs one forward fold/CSE-tagging stage, one backward liveness
/// stage, and one compaction (which *is* the ref-remap — refs are instruction
/// indices, so removal/replacement renumbers).
///
/// Doc 56 §4.2: a trace's sparse exit snapshots, as `optimize` sees them.
/// `by_ord[ord]` is the one-based record of boundary `ord` (0 = none).
/// Doc 89 §6.6: a recording made with committed exits also names a record on
/// every exit op itself (`IrInstr.snap`); a branch or numeric-`for` exit's
/// record shares or extends its bytecode's boundary record. Records may share
/// a vector anywhere (`Builder.addShared`), so vectors are identified by
/// their start.
pub const ExitSnaps = struct {
    snapshots: []const trace_snapshot.Snapshot = &.{},
    slots: []trace_snapshot.SnapshotSlot = &.{},
    frames: []trace_snapshot.FrameRecord = &.{},
    by_ord: []trace.SnapIdx = &.{},
};

/// Doc 56 §4.2: root record `si` (one-based; 0 = none) for the exit at index
/// `i`, and mark it rooted. Every captured ref must precede `i` (a boundary
/// binding is bound before its bytecode's first op, and a post record's
/// refs before its guard), or the descending liveness sweep would never
/// propagate its operands; a snapshot that breaks that (a recorder bug) is
/// left unrooted, so it is dropped rather than committed with a dangling ref
/// — its exits then have no snapshot (doc 56: anchor-coherent only; doc 89:
/// the trace is not commit-eligible). O(vector length), once per record.
fn rootExitSnap(exit: ExitSnaps, si: trace.SnapIdx, i: usize, canon: []const Ref, live: []bool, rec_rooted: []bool) void {
    if (si == 0 or si > exit.snapshots.len or rec_rooted[si - 1]) return;
    const rec = exit.snapshots[si - 1];
    const vec = exit.slots[rec.slots_begin..][0..rec.slots_len];
    for (vec) |s| {
        if (s.ref >= i or canon[s.ref] >= i) return;
    }
    const frames = exit.frames[rec.frames_begin..][0..rec.frames_len];
    for (frames) |f| if (f.closure >= i or canon[f.closure] >= i) return;
    for (frames) |f| live[canon[f.closure]] = true;
    for (vec) |s| live[canon[s.ref]] = true;
    rec_rooted[si - 1] = true;
}

/// `exit` (doc 56 §4.2) is the trace's sparse exit snapshots. A snapshot's
/// refs are liveness roots (LuaJIT's `dce_marksnap`: an exit may need to
/// write a value the body no longer reads) only while an EXIT still uses it:
/// a live, unfolded side-exit op with that ordinal. A snapshot whose every
/// exit was folded or proven redundant (e.g. the type guard on a konst
/// operand) roots nothing — otherwise it would keep dead values alive in
/// every trace. On success, `exit.by_ord` loses every ordinal with no
/// surviving body exit (set to 0; the caller compacts the store), and the
/// kept snapshots' refs are rewritten IN PLACE through `canon`/`new_index`
/// to name committed instructions. Untouched on error. Every op's `ord` is
/// copied verbatim, except that an op hoisted into the preheader loses it
/// (`ord = 0`): its failure there happens before the body, where no
/// boundary snapshot describes the state. Doc 89 §6.6: the same holds for
/// an exit's own `snap`, which a preheader op loses (an entry-state exit),
/// as does an exit whose record could not be rooted. Records that no
/// emitted exit names keep stale refs; the caller drops them.
pub fn optimize(
    gpa: std.mem.Allocator,
    instrs: []const IrInstr,
    consts: []const Value,
    exit: ExitSnaps,
) !Optimized {
    const n = instrs.len;
    std.debug.assert(n >= 1 and instrs[n - 1].op == .loop);

    // --- per-ref working tables (freed after; not in the executor hot path) ---
    const const_val = try gpa.alloc(?Value, n);
    defer gpa.free(const_val);
    @memset(const_val, null);
    const canon = try gpa.alloc(Ref, n); // the canonical ref each value resolves to
    defer gpa.free(canon);
    const fold_aux = try gpa.alloc(?i32, n); // if folded: the new konst's const-pool index
    defer gpa.free(fold_aux);
    @memset(fold_aux, null);
    const dead = try gpa.alloc(bool, n); // a guard proven redundant (dropped)
    defer gpa.free(dead);
    @memset(dead, false);
    for (0..n) |i| canon[i] = @intCast(i);

    // The const pool grows as folds intern new constants; start from the input.
    var out_consts: std.ArrayListUnmanaged(Value) = .empty;
    defer out_consts.deinit(gpa);
    try out_consts.appendSlice(gpa, consts);

    var cse: std.AutoHashMapUnmanaged(CseKey, Ref) = .empty;
    defer cse.deinit(gpa);
    var guards: std.AutoHashMapUnmanaged(GuardKey, void) = .empty;
    defer guards.deinit(gpa);
    // Doc 76 §5: the first `guard_table` on each table, which the later ones
    // on it fold into. A later store's `GUARD_TABLE_WRITABLE` moves up to
    // it (`table_guard_aux`), so a table read then stored is checked once.
    // Checking frozenness earlier is exact: nothing a trace runs can freeze
    // a table (`table.freeze` is not a recorded builtin, and a host call
    // that re-enters the VM ends at `guard_host_epoch`), the fact the entry
    // prologue's hoisted check rests on too. Doc 77 §4.1 does the same for
    // the metatable, with `setmetatable` in `table.freeze`'s place. The
    // slot of a first guard holds its merged aux; -1 marks every other ref.
    var table_guard: std.AutoHashMapUnmanaged(Ref, Ref) = .empty;
    defer table_guard.deinit(gpa);
    const table_guard_aux = try gpa.alloc(i32, n);
    defer gpa.free(table_guard_aux);
    @memset(table_guard_aux, -1);

    // Doc 89 §6.12: the first `guard_room`, which the later ones fold into.
    // LICM puts each of them in the preheader, where any one failing is the
    // same entry exit, so one check of the deepest push and the furthest
    // window end stands for all of them.
    var room_first: ?usize = null;
    var room: trace.RoomAux = .{ .frames = 0, .extent = 0 };

    // Doc 51 Fix B (F3): value-keyed konst canonicalization state. `pool_map`
    // interns fold results against the pool (first occurrence of each value
    // wins; existing entries are never renumbered); `kcanon` holds the
    // canonical SSA ref per distinct `(value, ty)`.
    var pool_map: std.AutoHashMapUnmanaged(trace.KonstKey, i32) = .empty;
    defer pool_map.deinit(gpa);
    for (consts, 0..) |cv, ci| {
        const gop = try pool_map.getOrPut(gpa, trace.konstKey(cv));
        if (!gop.found_existing) gop.value_ptr.* = @intCast(ci);
    }
    var kcanon: std.AutoHashMapUnmanaged(KonstCanonKey, Ref) = .empty;
    defer kcanon.deinit(gpa);

    // --- forward: fold + CSE-tagging + guard elimination ---
    for (instrs, 0..) |ins, i| {
        switch (kindOf(ins.op)) {
            .konst => {
                const v = consts[@intCast(ins.aux)];
                const_val[i] = v;
                // Doc 51 Fix B: canonicalize equal-valued konsts to one SSA
                // ref so downstream CSE keys (which hash canonical operand
                // refs) see them as the same operand. The later duplicate
                // becomes non-canonical → dead → not emitted; its pool entry
                // stays (never renumbered).
                const ckey = KonstCanonKey{ .k = trace.konstKey(v), .ty = ins.ty };
                if (kcanon.get(ckey)) |c| {
                    canon[i] = c;
                } else try kcanon.put(gpa, ckey, @intCast(i));
            },
            .slot_load => {}, // a loop-variant input: not constant, canonical to itself
            .binary => {
                const a2 = canon[ins.a];
                const b2 = canon[ins.b];
                if (const_val[a2]) |va| if (const_val[b2]) |vb| {
                    if (ir_eval.evalBinary(ins.op, va, vb)) |res| {
                        const_val[i] = res;
                        try resolveFold(gpa, &out_consts, &pool_map, &kcanon, canon, fold_aux, i, res, ins.ty);
                        continue; // becomes a konst (or an earlier one); never CSE'd as a binary op
                    } else |_| {} // fold would error → leave as a runtime op
                };
                const key = CseKey{ .op = ins.op, .a = a2, .b = b2, .aux = ins.aux, .ty = ins.ty };
                if (cse.get(key)) |c| {
                    canon[i] = c;
                } else try cse.put(gpa, key, @intCast(i));
            },
            .unary => {
                const a2 = canon[ins.a];
                // `fsqrt` is deliberately left unfoldable (doc 12): we never compute
                // `@sqrt` at compile time — that avoids any fold-vs-runtime sign/NaN
                // divergence, exactly like `int_of_float`. It still CSEs below. (And
                // `evalUnary` is `unreachable` for it — it never folds a constant.)
                if (ins.op != .fsqrt and ins.op != .fsin and ins.op != .fcos and ins.op != .fexp and ins.op != .flog and ins.op != .ftan and ins.op != .fasin and ins.op != .facos and ins.op != .ffloor and ins.op != .fceil and ins.op != .ftrunc and ins.op != .fmodf_frac and ins.op != .slen) {
                    if (const_val[a2]) |va| {
                        if (ir_eval.evalUnary(ins.op, va)) |res| {
                            const_val[i] = res;
                            try resolveFold(gpa, &out_consts, &pool_map, &kcanon, canon, fold_aux, i, res, ins.ty);
                            continue;
                        } else |_| {}
                    }
                }
                const key = CseKey{ .op = ins.op, .a = a2, .b = 0, .aux = ins.aux, .ty = ins.ty };
                if (cse.get(key)) |c| {
                    canon[i] = c;
                } else try cse.put(gpa, key, @intCast(i));
            },
            .guard => {
                const a2 = canon[ins.a];
                if (const_val[a2]) |cv| {
                    if (guardConstPasses(ins, cv)) {
                        dead[i] = true; // always-passes on a constant → drop
                        continue;
                    }
                    // always-fails: keep it (defensive; honest recording never
                    // produces this since the guard pins the observed type).
                }
                if (ins.op == .guard_table) {
                    const gop = try table_guard.getOrPut(gpa, a2);
                    if (gop.found_existing) {
                        dead[i] = true;
                        const first = gop.value_ptr.*;
                        table_guard_aux[first] = mergeTableGuardAux(table_guard_aux[first], ins.aux);
                    } else {
                        gop.value_ptr.* = @intCast(i);
                        table_guard_aux[i] = ins.aux;
                    }
                    continue;
                }
                const gk = GuardKey{ .op = ins.op, .a = a2, .aux = guardKeyAux(ins.op, ins.aux) };
                if (guards.contains(gk)) {
                    dead[i] = true; // exact-duplicate guard, earlier copy dominates
                } else try guards.put(gpa, gk, {});
            },
            // `int_of_float`: canonical to itself — never folded (its operand is the
            // loop-invariant float limit slot_load, never a constant) and never CSE'd
            // (at most one per trace). Kept as a side-effecting root by the liveness
            // pass below, like a guard, since it can side-exit.
            .cvt => {},
            // Memory ops are left verbatim: canonical to themselves, no fold/CSE.
            // `aload` is never CSE'd (each is its own canonical ref), so an
            // `astore` between two reads of the same slot cannot let the later
            // read reuse the earlier (pre-store) value — the alias-barrier
            // property holds for free. `astore` is effectful: never folded, never
            // CSE'd, kept as a root by the liveness pass below (I1).
            //
            // The one exception is `aref` itself (LuaJIT's AREF CSE): it is the
            // index, `idx0 = key`, and reads no memory — its consumers do. Two
            // arefs on the same (table, key, lane) are the same address, so the
            // later one canonicalizes to the earlier, and its guard_bounds /
            // guard_present then dedup as exact-duplicate guards. That dedup is
            // sound because a table's array facts only grow within a trace:
            // `asize` is bumped by `astore_append` and never shrinks (no on-trace
            // store writes nil), presence is never cleared (I5), the lane widens
            // only off-trace (`guard_fits` exits first), and a host call that
            // could touch a table moves the epoch, whose guard exits. `href`,
            // `uref`, `garow` and `gcell` share the kind and stay uncombined.
            .aref => if (ins.op == .aref) {
                const key = CseKey{ .op = ins.op, .a = canon[ins.a], .b = canon[ins.b], .aux = ins.aux, .ty = ins.ty };
                if (cse.get(key)) |c| {
                    canon[i] = c;
                } else try cse.put(gpa, key, @intCast(i));
            },
            // `load_meta` (doc 77 §5.5) is the one load that CSEs: its only
            // writer is `setmetatable`, which no trace calls (§4.2), so two
            // reads of one table's metatable are the same value, and the
            // first one's fused exit covers the second.
            .aload => if (ins.op == .load_meta or ins.op == .tis_frozen) {
                const key = CseKey{ .op = ins.op, .a = canon[ins.a], .b = 0, .aux = ins.aux, .ty = ins.ty };
                if (cse.get(key)) |c| {
                    canon[i] = c;
                } else try cse.put(gpa, key, @intCast(i));
            },
            .astore => {},
            // `.alloc` ops are effectful roots: canonical to themselves, never
            // folded, never CSE'd (see kindOf). `.gcguard` likewise — and its
            // `a` is NOT an operand, so it must not touch the guard tables.
            .alloc, .gcguard => {},
            .roomguard => {
                const r = trace.RoomAux.decode(ins.aux);
                room = .{ .frames = @max(room.frames, r.frames), .extent = @max(room.extent, r.extent) };
                if (room_first != null) dead[i] = true else room_first = i;
            },
            // `.pure3` (scp): canonical to itself; CSE deliberately excluded
            // (kindOf's contract note) and no fold arm exists for it.
            .pure3 => {},
            // Doc 30 kinds: ALL canonical to themselves — no fold, no CSE.
            // The scratch producers and setpos are effect-ordered; the
            // projections' identity IS their (match ref, slot); a repeated
            // str2num CSE would need a root-class story (fail closed).
            .scratch3, .scratch1k, .proj, .alloc_proj, .parse, .setpos => {},
            .loop => {},
            // φ is a loop-carried root: canonical to itself, never folded/CSE'd.
            .phi => {},
            // Never present in the recorder's input (synthesized at compaction).
            .preheader => {},
        }
    }

    // --- LICM (Phase E1): mark the loop-invariant computation to hoist ---
    //
    // A tier-0 slot is *carried* iff some φ flushes to it (`aux >= 0`): its
    // register changes across iterations, so its `slot_load` is loop-variant.
    // Every *other* slot_load reads a value fixed for the whole loop. A value is
    // **invariant** iff it is a `konst`, an invariant `slot_load`, a folded
    // constant, or a pure op (binary/unary) over invariant operands. An invariant
    // *computed* op (`hoist[i]`) is worth moving into a run-once preheader region;
    // its invariant operand cone moves with it. φ is never hoisted. Memory reads
    // and guards hoist only on the table-lookup path doc 77 §5.5 proves invariant
    // (`hoistableRead`), plus the receiver `guard_table` such a read needs; every
    // other guard and memory op stays in the body.
    //
    // Marked BEFORE liveness (it reads only canon/dead/fold_aux and the φs): a
    // hoisted side exit (`int_of_float`) leaves the body, so the liveness sweep
    // must not root its boundary snapshot (doc 56 §4.2). A live op lands in the
    // preheader exactly when `hoist[i]` (the cone below only pulls in operands).
    //
    // Soundness: a preheader value is computed once and reused. Because it is pure
    // and depends only on invariants, the iteration-1 value is bit-identical to
    // what re-evaluating it each iteration would yield. A preheader op that would
    // *error* (e.g. a type mismatch the body's guard catches) is evaluated before
    // that guard, but the executor side-exits on the error with the SAME
    // `completed` count tier-0 reaches, and tier-0 re-runs the partial iteration —
    // so the observable result is unchanged (see `irinterp.zig`'s deopt contract).
    var carried_slots: std.AutoHashMapUnmanaged(i32, void) = .empty;
    defer carried_slots.deinit(gpa);
    for (instrs) |ins| {
        if (ins.op == .phi and ins.aux >= 0) try carried_slots.put(gpa, ins.aux, {});
    }

    // Doc 77 §5.5: what the trace writes to table memory, for the memory
    // reads below. A store decides which reads stay in the body.
    var writes = try tableWrites(gpa, instrs, canon);
    defer writes.deinit(gpa);

    const inv = try gpa.alloc(bool, n);
    defer gpa.free(inv);
    @memset(inv, false);
    const hoist = try gpa.alloc(bool, n);
    defer gpa.free(hoist);
    @memset(hoist, false);
    for (instrs, 0..) |ins, i| {
        if (canon[i] != i or dead[i]) continue; // only canonical survivors carry inv
        // Doc 77 §5.5: invariant table reads, and the guards over them.
        if (hoistableRead(instrs, canon, const_val, inv, hoist, &writes, ins)) {
            inv[i] = true;
            hoist[i] = true;
            continue;
        }
        if (fold_aux[i] != null) {
            inv[i] = true; // folded → becomes a konst → invariant (not a hoist target)
            continue;
        }
        switch (kindOf(ins.op)) {
            .konst => inv[i] = true,
            .slot_load => inv[i] = !carried_slots.contains(ins.aux),
            .binary => {
                // `idiv`/`mod` can raise DivisionByZero mid-iteration. Treat them
                // (and therefore anything that consumes them) as NON-invariant, so
                // they stay in the body and side-exit at the exact point tier-0
                // re-raises — never hoisted into the run-once preheader. (Mirrors
                // the folder's "evalBinary error → leave as a runtime op" rule.)
                // Every other binary op is total (wraps/masks) or only TypeErrors
                // on a wrong-typed operand the body's guard catches first, so
                // hoisting it preserves the deopt outcome.
                if (ins.op == .idiv or ins.op == .mod or ins.op == .rem) {
                    inv[i] = false;
                } else {
                    inv[i] = inv[canon[ins.a]] and inv[canon[ins.b]];
                    hoist[i] = inv[i];
                }
            },
            .unary => {
                inv[i] = inv[canon[ins.a]];
                hoist[i] = inv[i];
            },
            // `int_of_float`: invariant iff its float-limit operand is (it always is —
            // a guard_float-covered loop-invariant slot_load). Hoisting moves its single
            // side-exit to the run-once preheader; sound because the OUTCOME is loop-
            // invariant — pass or side-exit at completed=0 is identical whether the op
            // runs once in the preheader or every iteration in the body (same deopt
            // outcome, per the LICM soundness note above). Hoisting it (and its operand
            // cone) means one conversion per entry instead of per iteration.
            .cvt => {
                inv[i] = inv[canon[ins.a]] and (!cvtReadsB(ins.op) or inv[canon[ins.b]]);
                hoist[i] = inv[i];
            },
            // Guards, memory ops, the loop terminator, φ, `.alloc` (id-stream
            // effects), `.gcguard` (must re-check per iteration), and `.pure3`
            // (scp — LICM deliberately excluded in v1, doc 26 D3): not
            // invariant-hoistable.
            .guard, .aref, .aload, .astore, .loop, .phi, .preheader, .alloc, .gcguard, .pure3 => {},
            // `guard_room`: reads nothing the loop changes (kindOf's note).
            .roomguard => {
                inv[i] = true;
                hoist[i] = true;
            },
            // Doc 30: all excluded from LICM/hoisting fail-closed (scratch
            // effect order; alloc id stream; per-iteration status exits).
            .scratch3, .scratch1k, .proj, .alloc_proj, .parse, .setpos => {},
        }
    }

    // Doc 77 §5.5: a hoisted read of a table that is an invariant slot
    // takes the table's guard with it. The read assumes a table (tier-1a
    // dereferences it) and `trace_finalize` asserts a `guard_table` comes
    // before it; compaction keeps index order inside the preheader, and the
    // surviving `guard_table` on a table is its first one.
    {
        var read_tables = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
        defer read_tables.deinit(gpa);
        for (instrs, 0..) |ins, i| {
            if (hoist[i] and readsTableOperand(ins.op)) read_tables.set(canon[ins.a]);
        }
        for (instrs, 0..) |ins, i| {
            if (canon[i] != i or dead[i] or ins.op != .guard_table) continue;
            const t = canon[ins.a];
            if (instrs[t].op != .slot_load or !inv[t] or !read_tables.isSet(t)) continue;
            hoist[i] = true;
            inv[i] = true;
        }
    }

    // --- backward liveness from explicit roots ---
    // Roots: the `loop` terminator, every kept guard (side-effecting), and every
    // `phi` (the loop carry / deopt writeback — forgetting one would strip the
    // loop-carried computation and resume tier-0 with stale registers).
    const live = try gpa.alloc(bool, n);
    defer gpa.free(live);
    @memset(live, false);
    live[n - 1] = true; // loop
    for (instrs, 0..) |ins, i| {
        const k = kindOf(ins.op);
        // Kept guards and every `astore` are side-effecting roots (I1: an
        // `astore` and its feeding `aref` must never be DCE'd). Every φ is a root:
        // it is the loop carry / the deopt writeback, never dead.
        // `.cvt` (int_of_float) is a side-effecting root: it can side-exit, so it must
        // never be DCE'd even if its value looked dead — exactly like a kept guard.
        if ((k == .guard and !dead[i]) or k == .astore or k == .phi or k == .cvt or k == .alloc or k == .gcguard or (k == .roomguard and !dead[i])) live[i] = true;
        // Doc 30 roots: the scratch producers (the projections' data source,
        // and their status side-exit), scap_str (an ALLOC root — a dead
        // capture is still executed, the id stream is the observable, B02),
        // and sgm_setpos (the deferred store). scap_int and str2num_* are
        // deliberately NOT roots: DCE admitted (kindOf's contract).
        if (k == .scratch3 or k == .scratch1k or k == .alloc_proj or k == .setpos) live[i] = true;
        // A φ's back-edge update `b` may be a FORWARD ref (`b > i`) —
        // `assertWellFormed` permits it (only φ.b may point past its own index),
        // and an internal SR φ's `update = add(φ, Δ)` necessarily does. The single
        // backward propagation pass below sweeps high→low, so it would pass `b`
        // *before* the φ marks it live and never revisit `b`'s operands, dropping
        // them as dead → wild refs after compaction. Pre-mark every φ.b live here
        // (canon is final) so the backward pass propagates `b`'s operands when it
        // reaches `b`. For a backward `b` (every E0 φ) this is a redundant no-op.
        if (ins.op == .phi) live[canon[ins.b]] = true;
    }
    // Doc 56 §4.2: `rec_rooted[si - 1]` — record `si` is rooted, because a
    // live, unfolded exit that uses it survives: a side-exit op of its
    // bytecode (through `by_ord`), or a committed exit naming it (`snap`).
    // Set by the backward sweep at the record's LAST such op; a snapshot ref
    // is bound before the exit that carries it, so it precedes the op and the
    // same descending sweep propagates its operands.
    const rec_rooted = try gpa.alloc(bool, exit.snapshots.len);
    defer gpa.free(rec_rooted);
    @memset(rec_rooted, false);
    {
        var i = n;
        while (i > 0) {
            i -= 1;
            if (!live[i]) continue;
            const ins = instrs[i];
            // Only canonical, emittable instrs are ever marked live (roots use
            // `canon[...]`; propagation marks `canon[operand]`), so canon[i]==i.
            if (fold_aux[i] != null) continue; // now a konst: no operands to keep alive
            // A hoisted side exit fails in the preheader, before any
            // boundary: it roots nothing (its ordinal is dropped below).
            if (!dead[i] and !hoist[i] and ins.ord != 0) {
                if (ins.ord < exit.by_ord.len and trace.isSideExitInstr(ins))
                    rootExitSnap(exit, exit.by_ord[ins.ord], i, canon, live, rec_rooted);
                rootExitSnap(exit, ins.snap, i, canon, live, rec_rooted);
            }
            switch (kindOf(ins.op)) {
                .binary => {
                    live[canon[ins.a]] = true;
                    live[canon[ins.b]] = true;
                },
                .unary, .guard, .aload => live[canon[ins.a]] = true,
                .cvt => {
                    live[canon[ins.a]] = true;
                    if (cvtReadsB(ins.op)) live[canon[ins.b]] = true;
                },
                // `.alloc` reads its single guarded operand `a`. `.gcguard`
                // reads nothing (`a` unused).
                .alloc => {
                    live[canon[ins.a]] = true;
                    if (ins.op == .ssub or ins.op == .srep2 or ins.op == .sjpart or ins.op == .sjoin or ins.op == .sconcat or ins.op == .tbounds or ins.op == .tconcat or ins.op == .sgsub or ins.op == .sfmt or ins.op == .tnext) live[canon[ins.b]] = true;
                    if (ins.op == .ssub or ins.op == .tconcat or ins.op == .sgsub) live[canon[@intCast(ins.aux)]] = true;
                },
                .gcguard, .roomguard => {},
                // `aref` (table+index) and `astore` (aref+value) both keep two
                // operands alive.
                .aref, .astore => {
                    live[canon[ins.a]] = true;
                    live[canon[ins.b]] = true;
                },
                // `.pure3` (scp): ALL THREE operands stay alive — `aux` is the
                // end ref (the reason this kind exists; review M4).
                .pure3 => {
                    live[canon[ins.a]] = true;
                    live[canon[ins.b]] = true;
                    live[canon[@intCast(ins.aux)]] = true;
                },
                // Doc 30: `smatch` has three ref operands (subject, init,
                // pattern-in-aux — the scp encoding).
                .scratch3 => {
                    live[canon[ins.a]] = true;
                    live[canon[ins.b]] = true;
                    live[canon[@intCast(ins.aux)]] = true;
                },
                // `sgmatch`: ONE ref (`a` = state); `aux` is a konst-pool id
                // IMMEDIATE — never treated as a ref (round-2 B02).
                // Projections and str2num read `a` only (`b`/slot is imm).
                .scratch1k, .proj, .alloc_proj, .parse => live[canon[ins.a]] = true,
                // `sgm_setpos` keeps both the state ref and the pos ref alive.
                .setpos => {
                    live[canon[ins.a]] = true;
                    live[canon[ins.b]] = true;
                },
                // φ always keeps its back-edge update `b` alive. The init `a` is a
                // real ref only for an *internal* φ (the preheader value); a
                // slot-bound φ's init is implicit (`regs[slot]`), so `a` is 0/unused.
                .phi => {
                    live[canon[ins.b]] = true;
                    if (ins.aux == trace.PHI_INTERNAL) live[canon[ins.a]] = true;
                },
                .konst, .slot_load, .loop, .preheader => {},
            }
        }
    }

    // Preheader membership = every `hoist` op plus its transitive invariant operand
    // cone. One backward pass suffices (operands precede their use): seed `hoist`,
    // then pull each preheader op's operands (all invariant by construction) in.
    const in_pre = try gpa.alloc(bool, n);
    defer gpa.free(in_pre);
    @memset(in_pre, false);
    {
        var i = n;
        while (i > 0) {
            i -= 1;
            if (canon[i] != i or dead[i] or !live[i]) continue;
            if (hoist[i]) in_pre[i] = true;
            if (!in_pre[i]) continue;
            switch (kindOf(instrs[i].op)) {
                .binary => {
                    in_pre[canon[instrs[i].a]] = true;
                    in_pre[canon[instrs[i].b]] = true;
                },
                .unary, .guard, .aload => in_pre[canon[instrs[i].a]] = true,
                .cvt => {
                    in_pre[canon[instrs[i].a]] = true;
                    if (cvtReadsB(instrs[i].op)) in_pre[canon[instrs[i].b]] = true;
                },
                // Doc 77 §5.5: `href` (table, key) and `guard_absent`
                // (table, key), the only `.aref`/`.astore` ops that hoist.
                .aref, .astore => {
                    in_pre[canon[instrs[i].a]] = true;
                    in_pre[canon[instrs[i].b]] = true;
                },
                else => {}, // konst / invariant slot_load: leaf of the cone
            }
        }
    }

    // --- compaction (== the ref-remap) ---
    const new_index = try gpa.alloc(Ref, n);
    defer gpa.free(new_index);

    // Exit-provenance compaction map (A-i.1): emission index → committed index, or
    // `null` for any instr not emitted (dead/deduped/folded/CSE-merged). Filled in
    // the emit loop below; returned to `commit`, which frees it after remapping the
    // provenance side table. Freed here on any failure before the struct is returned.
    const old_to_new = try gpa.alloc(?Ref, n);
    errdefer gpa.free(old_to_new);
    @memset(old_to_new, null);

    var out_instrs: std.ArrayListUnmanaged(IrInstr) = .empty;
    defer out_instrs.deinit(gpa);
    var out_entry: std.ArrayListUnmanaged(u16) = .empty;
    defer out_entry.deinit(gpa);
    // φ `b` is a back-edge (forward) ref: its target's `new_index` is not yet known
    // when the φ is emitted. Record (emitted-position, old-canonical-b) pairs and
    // patch them once every `new_index` is assigned.
    var phi_fixups: std.ArrayListUnmanaged(struct { pos: usize, b: Ref }) = .empty;
    defer phi_fixups.deinit(gpa);

    // Emit order: every preheader survivor first (in index order, so SSA holds
    // within the region), then the synthesized `preheader` marker, then the body.
    // A body op may reference a preheader op (assigned a lower `new_index` in the
    // first pass) or an earlier body op — both are emitted before it, so the
    // ref-remap stays valid. The marker is emitted only when the preheader is
    // non-empty, keeping a no-invariant trace byte-identical to pre-E1.
    const MARKER = std.math.maxInt(usize);
    var order: std.ArrayListUnmanaged(usize) = .empty;
    defer order.deinit(gpa);
    var n_pre: usize = 0;
    for (0..n) |i| {
        if (canon[i] != i or dead[i] or !live[i]) continue;
        if (in_pre[i]) {
            try order.append(gpa, i);
            n_pre += 1;
        }
    }
    if (n_pre > 0) try order.append(gpa, MARKER);
    for (0..n) |i| {
        if (canon[i] != i or dead[i] or !live[i]) continue;
        if (!in_pre[i]) try order.append(gpa, i);
    }

    const ord_kept = try gpa.alloc(bool, exit.by_ord.len);
    defer gpa.free(ord_kept);
    @memset(ord_kept, false);
    // Doc 89 §6.6: records an emitted committed exit still names.
    const rec_kept = try gpa.alloc(bool, exit.snapshots.len);
    defer gpa.free(rec_kept);
    @memset(rec_kept, false);
    // Vector starts already remapped (records may share a vector anywhere).
    const vec_done = try gpa.alloc(bool, exit.slots.len + exit.frames.len);
    defer gpa.free(vec_done);
    @memset(vec_done, false);

    for (order.items) |entry| {
        if (entry == MARKER) {
            try out_instrs.append(gpa, .{ .op = .preheader });
            continue;
        }
        const i = entry;
        const ins = instrs[i];
        new_index[i] = @intCast(out_instrs.items.len);
        old_to_new[i] = @intCast(out_instrs.items.len); // A-i.1: emitted survivor
        var out = ins;
        // Doc 56 §4.2: a hoisted op (e.g. a hoisted `int_of_float`, which can
        // side-exit) runs before the body; no boundary snapshot describes the
        // state there, so it must never look attachable.
        // Doc 89 §6.6: so does its own snapshot — a preheader exit is an
        // entry-state exit (`snap == 0`, resume at the anchor), which is exact
        // because the preheader runs before any of the iteration.
        if (in_pre[i]) {
            out.ord = 0;
            out.snap = 0;
        }
        // Doc 56 §4.2: an emitted, unfolded BODY side exit keeps its rooted
        // boundary snapshot.
        if (!in_pre[i] and fold_aux[i] == null and ins.ord != 0 and ins.ord < ord_kept.len and trace.isSideExitInstr(ins)) {
            const si = exit.by_ord[ins.ord];
            if (si != 0 and si <= rec_rooted.len and rec_rooted[si - 1]) ord_kept[ins.ord] = true;
        }
        // Doc 89 §6.6: a committed exit keeps its own record when it was
        // rooted; otherwise the exit has none (the trace is then not
        // commit-eligible).
        if (out.snap != 0) {
            if (fold_aux[i] == null and out.snap <= rec_rooted.len and rec_rooted[out.snap - 1]) {
                rec_kept[out.snap - 1] = true;
            } else out.snap = 0;
        }
        if (fold_aux[i]) |aux| {
            out = .{ .op = .konst, .aux = aux, .ty = ins.ty };
        } else switch (kindOf(ins.op)) {
            .binary => {
                out.a = new_index[canon[ins.a]];
                out.b = new_index[canon[ins.b]];
            },
            .unary, .aload => out.a = new_index[canon[ins.a]],
            .guard => {
                out.a = new_index[canon[ins.a]];
                if (ins.op == .guard_table and table_guard_aux[i] >= 0) out.aux = table_guard_aux[i];
            },
            .cvt => {
                out.a = new_index[canon[ins.a]];
                if (cvtReadsB(ins.op)) out.b = new_index[canon[ins.b]];
            },
            .alloc => {
                out.a = new_index[canon[ins.a]];
                if (ins.op == .ssub or ins.op == .srep2 or ins.op == .sjpart or ins.op == .sjoin or ins.op == .sconcat or ins.op == .tbounds or ins.op == .tconcat or ins.op == .sgsub or ins.op == .sfmt or ins.op == .tnext) out.b = new_index[canon[ins.b]];
                if (ins.op == .ssub or ins.op == .tconcat or ins.op == .sgsub) out.aux = @intCast(new_index[canon[@intCast(ins.aux)]]);
            },
            // `.pure3` (scp): remap all three — a missed `aux` here is a wild
            // ref after compaction (review M4's exact hazard).
            .pure3 => {
                out.a = new_index[canon[ins.a]];
                out.b = new_index[canon[ins.b]];
                out.aux = @intCast(new_index[canon[@intCast(ins.aux)]]);
            },
            // Doc 30 `smatch`: the scp remap shape (all three are refs).
            .scratch3 => {
                out.a = new_index[canon[ins.a]];
                out.b = new_index[canon[ins.b]];
                out.aux = @intCast(new_index[canon[@intCast(ins.aux)]]);
            },
            // `sgmatch`/projections/str2num: remap `a` ONLY — `aux` (konst
            // id) and `b` (slot immediate) ride verbatim; remapping either
            // would corrupt them into wild refs (round-2 B02/M02).
            .scratch1k, .proj, .alloc_proj, .parse => out.a = new_index[canon[ins.a]],
            .setpos => {
                out.a = new_index[canon[ins.a]];
                out.b = new_index[canon[ins.b]];
            },
            .gcguard => {}, // operand-free; aux (the bound A) rides verbatim
            .roomguard => out.aux = room.encode(), // operand-free; one stands for all
            .aref, .astore => {
                out.a = new_index[canon[ins.a]];
                out.b = new_index[canon[ins.b]];
            },
            .phi => {
                // init `a` is a real backward ref only for an internal φ (remap
                // now); a slot-bound φ's `a` is unused (kept 0). Update `b` is the
                // forward back-edge → defer to the fixup pass below.
                out.a = if (ins.aux == trace.PHI_INTERNAL) new_index[canon[ins.a]] else 0;
                try phi_fixups.append(gpa, .{ .pos = out_instrs.items.len, .b = canon[ins.b] });
            },
            .slot_load => try out_entry.append(gpa, @intCast(ins.aux)),
            // `.preheader` is never an input op (the MARKER sentinel emits the
            // marker above); kept for switch-exhaustiveness.
            .konst, .loop, .preheader => {},
        }
        try out_instrs.append(gpa, out);
    }
    // Patch each φ's back-edge ref now that every survivor has a `new_index`.
    for (phi_fixups.items) |f| out_instrs.items[f.pos].b = new_index[f.b];

    // Transfer ownership; errdefer frees the already-owned slices if a later
    // toOwnedSlice OOMs, so we never leak on the failure path.
    const final_instrs = try out_instrs.toOwnedSlice(gpa);
    errdefer gpa.free(final_instrs);
    const final_consts = try out_consts.toOwnedSlice(gpa);
    errdefer gpa.free(final_consts);
    const final_entry = try out_entry.toOwnedSlice(gpa);
    // Doc 56 §4.2: drop every snapshot with no surviving body exit and
    // rewrite the kept ones' refs into the committed index space. After the
    // last fallible call, so an error leaves `exit` untouched (the caller's
    // `dupe` fallback keeps the identity map). Every kept ref was rooted (a
    // live canonical survivor), so `new_index` is defined there. A vector
    // shared by several kept records is remapped once.
    for (exit.by_ord, 0..) |*si, ord| {
        if (si.* == 0) continue;
        if (!ord_kept[ord]) {
            si.* = 0;
            continue;
        }
        rec_kept[si.* - 1] = true;
    }
    for (exit.snapshots, rec_kept) |rec, kept| {
        if (!kept) continue;
        if (rec.frames_len != 0 and !vec_done[exit.slots.len + rec.frames_begin]) {
            vec_done[exit.slots.len + rec.frames_begin] = true;
            for (exit.frames[rec.frames_begin..][0..rec.frames_len]) |*f| {
                f.closure = new_index[canon[f.closure]];
            }
        }
        if (rec.slots_len == 0 or vec_done[rec.slots_begin]) continue;
        vec_done[rec.slots_begin] = true;
        const vec = exit.slots[rec.slots_begin..][0..rec.slots_len];
        for (vec) |s| std.debug.assert(old_to_new[canon[s.ref]] != null);
        trace_snapshot.remapRefs(vec, canon, new_index);
    }
    return .{ .instrs = final_instrs, .consts = final_consts, .entry_slots = final_entry, .old_to_new = old_to_new };
}

/// Facts known about a table SSA ref at the current program point.
///
/// Single rule shared across fresh (`tnew`/`tclone`) and non-fresh
/// tables: birth facts hold only until an op that can mutate the property
/// directly or through an alias (`tfreeze`, `tsetmt`, `call_host`). A table
/// carried across a back-edge enters via `slot_load`, which starts empty and
/// escaped (never fresh).
pub const TableFacts = packed struct(u8) {
    is_table: bool = false,
    writable: bool = false,
    no_meta: bool = false,
    not_grid: bool = false,
    no_grid: bool = false,
    _pad: u3 = 0,

    pub fn ofGuardAux(aux: i32) TableFacts {
        const no_grid = (aux & trace.GUARD_TABLE_NO_GRID) != 0;
        return .{
            .is_table = true,
            .writable = (aux & trace.GUARD_TABLE_WRITABLE) != 0,
            .no_meta = (aux & trace.GUARD_TABLE_ANY_META) == 0,
            .not_grid = no_grid or (aux & trace.GUARD_TABLE_ALLOW_GRID) == 0,
            .no_grid = no_grid,
        };
    }

    pub fn covers(self: TableFacts, req: TableFacts) bool {
        const s: u8 = @bitCast(self);
        const r: u8 = @bitCast(req);
        return (s & r) == r;
    }

    pub fn merge(self: TableFacts, other: TableFacts) TableFacts {
        const s: u8 = @bitCast(self);
        const o: u8 = @bitCast(other);
        return @bitCast(s | o);
    }
};

/// Remap every SSA ref operand of `ins` through `new_index`. Exhaustive over
/// `IrOp` so any new ref-bearing op is caught at compile time.
fn remapInstrRefs(ins: IrInstr, new_index: []const Ref) IrInstr {
    var out = ins;
    switch (ins.op) {
        .slot_load, .konst, .uref, .loop, .link, .terminal, .preheader,
        .guard_gc, .guard_room, .tnew, .call_host, .guard_host_epoch, .host_result,
        => {},

        .neg, .not, .bnot, .iabs, .fabs, .int_of_float,
        .fsqrt, .fsin, .fcos, .fexp, .flog, .ftan, .fasin, .facos, .ffloor, .fceil, .ftrunc, .fmodf_frac,
        .alen, .tlen, .slen, .blen, .guard_bytes,
        .tostr_int, .tostr_num, .srev, .schar1, .supper, .slower, .sdecode, .str2num_i, .str2num_f,
        .guard_int, .guard_float, .guard_number, .guard_true, .guard_false,
        .guard_is_nil, .guard_is_false, .guard_is_true, .guard_bool,
        .guard_step_up, .guard_step_down, .guard_func, .guard_builtin, .guard_string, .guard_sid,
        .guard_table, .guard_lane, .guard_bounds, .guard_present, .guard_fits, .guard_append,
        .guard_hash, .guard_grid, .guard_stride, .guard_gpresent, .guard_uvslot, .guard_native,
        .aload, .hload, .uload, .gload, .load_meta, .tis_frozen, .uvload, .kvload,
        .sgmatch, .scap_int, .scap_str, .sfmt_arg, .tset_run, .tclone, .tfreeze, .tsort, .sencode,
        => {
            out.a = new_index[ins.a];
        },

        .add, .sub, .mul, .div, .idiv, .mod, .rem, .pow, .flogb, .fatan2,
        .band, .bor, .bxor, .shl, .shr, .sar,
        .eq, .ne, .lt, .le, .ult, .imin, .imax, .fmin, .fmax,
        .guard_for_nov, .guard_absent, .guard_gcol, .bload,
        .aref, .astore, .astore_append, .href, .hstore, .ustore,
        .garow, .gcell, .gstore, .sgm_setpos,
        .srep2, .sjpart, .sjoin, .sconcat, .sfmt, .scodes_step, .tbounds, .tnext, .tremove, .tsetmt,
        => {
            out.a = new_index[ins.a];
            out.b = new_index[ins.b];
        },

        .ssub, .scp, .sfindp, .smatch, .tconcat, .sgsub, .tset, .tinsert, .tmove, .bstore => {
            out.a = new_index[ins.a];
            out.b = new_index[ins.b];
            out.aux = @intCast(new_index[@intCast(ins.aux)]);
        },

        .phi => {
            if (ins.aux == trace.PHI_INTERNAL or ins.a != 0) out.a = new_index[ins.a];
            out.b = new_index[ins.b];
        },
    }
    return out;
}

/// Remove redundant `guard_table` ops on a precise trace using forward
/// `TableFacts` and alias/escape tracking, preserving every effect, snapshot,
/// and non-redundant guard in exact order.
///
/// A fresh table (`tnew`, `tclone`) starts unescaped with its birth
/// facts (`tclone` inherits `no_meta`/`no_grid` from its source). Any store
/// into a table/upvalue/host/stage buffer marks the stored ref escaped; a
/// `slot_load` (including loop-carried back-edge values) and any loaded heap
/// ref start escaped with empty facts. `tfreeze` clears `.writable` on its
/// target and, if the target is escaped, on all escaped refs; `tsetmt` does the
/// same for `.no_meta`; `call_host` conservatively marks all prior refs escaped
/// and clears all mutable facts.
pub fn elideTableGuards(
    gpa: std.mem.Allocator,
    instrs: []const IrInstr,
    consts: []const Value,
    entry: []const u16,
    exit: ExitSnaps,
) !Optimized {
    const n = instrs.len;
    const facts = try gpa.alloc(TableFacts, n);
    defer gpa.free(facts);
    @memset(facts, .{});

    const escaped = try gpa.alloc(bool, n);
    defer gpa.free(escaped);
    @memset(escaped, true);

    const dead = try gpa.alloc(bool, n);
    defer gpa.free(dead);
    @memset(dead, false);

    var dropped: usize = 0;
    for (instrs, 0..) |ins, i| {
        switch (ins.op) {
            .tnew => {
                facts[i] = .{ .is_table = true, .writable = true, .no_meta = true, .not_grid = true };
                escaped[i] = false;
            },
            .tclone => {
                facts[i] = .{
                    .is_table = true,
                    .writable = true,
                    .no_meta = facts[ins.a].no_meta,
                    .not_grid = true,
                    .no_grid = facts[ins.a].no_grid,
                };
                escaped[i] = false;
            },
            .load_meta => {
                facts[i] = .{ .is_table = true };
            },

            // Escape points: any op that stores a ref where another ref can load it.
            .astore, .astore_append, .hstore, .gstore, .ustore => {
                escaped[ins.b] = true;
            },
            .tset => {
                escaped[ins.b] = true;
                escaped[@intCast(ins.aux)] = true;
            },
            .sfmt_arg => {
                escaped[ins.a] = true;
            },
            .tinsert => {
                escaped[@intCast(ins.aux)] = true;
            },

            // Property invalidators (direct target always; aliased escaped refs if target escaped).
            .tfreeze => {
                facts[ins.a].writable = false;
                if (escaped[ins.a]) {
                    for (0..i) |r| {
                        if (escaped[r]) facts[r].writable = false;
                    }
                }
            },
            .tsetmt => {
                escaped[ins.b] = true;
                facts[ins.a].no_meta = false;
                if (escaped[ins.a]) {
                    for (0..i) |r| {
                        if (escaped[r]) facts[r].no_meta = false;
                    }
                }
            },
            .call_host => {
                for (0..i) |r| {
                    escaped[r] = true;
                    facts[r].writable = false;
                    facts[r].no_meta = false;
                    facts[r].not_grid = false;
                    facts[r].no_grid = false;
                }
            },

            .guard_table => {
                const req = TableFacts.ofGuardAux(ins.aux);
                if (facts[ins.a].covers(req)) {
                    dead[i] = true;
                    dropped += 1;
                } else {
                    facts[ins.a] = facts[ins.a].merge(req);
                }
            },

            else => {},
        }
    }

    if (dropped == 0) return dupe(gpa, instrs, consts, entry);

    const kept_n = n - dropped;
    const old_to_new = try gpa.alloc(?Ref, n);
    errdefer gpa.free(old_to_new);
    const new_index = try gpa.alloc(Ref, n);
    defer gpa.free(new_index);

    var next_ref: Ref = 0;
    for (0..n) |i| {
        if (dead[i]) {
            old_to_new[i] = null;
            new_index[i] = 0;
        } else {
            old_to_new[i] = next_ref;
            new_index[i] = next_ref;
            next_ref += 1;
        }
    }
    std.debug.assert(next_ref == kept_n);

    const out_instrs = try gpa.alloc(IrInstr, kept_n);
    errdefer gpa.free(out_instrs);
    const out_consts = try gpa.dupe(Value, consts);
    errdefer gpa.free(out_consts);
    const out_entry = try gpa.dupe(u16, entry);
    errdefer gpa.free(out_entry);

    var w: usize = 0;
    for (instrs, 0..) |ins, i| {
        if (dead[i]) continue;
        out_instrs[w] = remapInstrRefs(ins, new_index);
        w += 1;
    }
    std.debug.assert(w == kept_n);

    // After the last fallible allocation: every value-producing ref survived
    // compaction (only `guard_table` was dropped), so every snapshot slot ref
    // and frame closure ref remaps cleanly in-place.
    for (exit.slots) |*s| {
        std.debug.assert(old_to_new[s.ref] != null);
        s.ref = new_index[s.ref];
    }
    for (exit.frames) |*f| {
        std.debug.assert(old_to_new[f.closure] != null);
        f.closure = new_index[f.closure];
    }

    return .{
        .instrs = out_instrs,
        .consts = out_consts,
        .entry_slots = out_entry,
        .old_to_new = old_to_new,
    };
}

// ---------------------------------------------------------------------------
// Tests — hand-built IR (compiler-independent: the source compiler already
// constant-folds literal subexpressions, so a real program never feeds the
// trace recorder a `konst op konst`; we exercise the passes directly here).
// The end-to-end *transparency* of the optimizer — that optimized output equals
// unoptimized output equals tier-0 on real programs — is the 8-way `expectProgram`
// matrix in interp.zig. These tests pin the structural rewrites instead.
// ---------------------------------------------------------------------------

const testing = std.testing;

fn freeOpt(gpa: std.mem.Allocator, o: *Optimized) void {
    gpa.free(o.instrs);
    gpa.free(o.consts);
    gpa.free(o.entry_slots);
    o.freeMap(gpa);
}

fn countOp(instrs: []const IrInstr, op: IrOp) usize {
    var c: usize = 0;
    for (instrs) |ins| {
        if (ins.op == op) c += 1;
    }
    return c;
}

test "tropt: old_to_new compaction map — survivors mapped, dropped instrs null (A-i.1)" {
    // A duplicate guard is DCE-dropped and a CSE'd binary is merged; the compaction
    // map must map every emitted survivor to its committed index and null out both
    // kinds of drop. This is the exact map `commit` remaps exit provenance through.
    const gpa = testing.allocator;
    const instrs = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0 (loop-variant input)
        .{ .op = .guard_int, .a = 0 }, // %1 kept
        .{ .op = .guard_int, .a = 0 }, // %2 duplicate guard → dead, dropped
        .{ .op = .add, .a = 0, .b = 0, .ty = .int }, // %3 = r0 + r0
        .{ .op = .add, .a = 0, .b = 0, .ty = .int }, // %4 = r0 + r0 → CSE-merged onto %3
        .{ .op = .phi, .a = 0, .b = 3, .aux = 0, .ty = .int }, // %5 slot-bound φ → r0
        .{ .op = .loop }, // %6
    };
    var opt = try optimize(gpa, &instrs, &.{}, .{});
    defer freeOpt(gpa, &opt);

    const m = opt.old_to_new orelse return error.TestUnexpectedResult;
    try testing.expectEqual(instrs.len, m.len);
    // Survivors: slot_load, guard_int, add, φ, loop (5 instrs).
    try testing.expectEqual(@as(usize, 5), opt.instrs.len);
    try testing.expect(m[0] != null); // slot_load survives
    try testing.expect(m[1] != null); // kept guard survives
    try testing.expectEqual(@as(?Ref, null), m[2]); // duplicate guard dropped
    try testing.expect(m[3] != null); // canonical add survives
    try testing.expectEqual(@as(?Ref, null), m[4]); // CSE-merged add dropped
    try testing.expect(m[6] != null); // loop survives
    // Every non-null target names a real committed instruction of the matching op.
    try testing.expectEqual(IrOp.guard_int, opt.instrs[m[1].?].op);
    try testing.expectEqual(IrOp.add, opt.instrs[m[3].?].op);
    try testing.expectEqual(IrOp.loop, opt.instrs[m[6].?].op);
}

test "tropt: dupe leaves a null compaction map (identity) (A-i.1)" {
    const gpa = testing.allocator;
    const instrs = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .guard_int, .a = 0 },
        .{ .op = .loop },
    };
    var opt = try dupe(gpa, &instrs, &.{}, &.{});
    defer freeOpt(gpa, &opt);
    try testing.expectEqual(@as(?[]?Ref, null), opt.old_to_new); // identity
    try testing.expectEqual(instrs.len, opt.instrs.len); // 1:1 preserved
}

test "tropt: a constant subexpression folds to one konst and its operands die" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .konst, .aux = 0 }, // %0 = 2
        .{ .op = .konst, .aux = 1 }, // %1 = 3
        .{ .op = .add, .a = 0, .b = 1 }, // %2 = 2 + 3  → folds to 5
        .{ .op = .slot_load, .aux = 0 }, // %3 = r0      (loop-variant input)
        .{ .op = .add, .a = 3, .b = 2 }, // %4 = r0 + 5
        .{ .op = .loop }, // %5
    }, &[_]SlotStore{.{ .slot = 0, .ref = 4 }});
    const consts = [_]Value{ Value.int(2), Value.int(3) };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    // %2 folded to a konst; %0 and %1 fed only the fold, so DCE drops them.
    // Survivors: konst(5), slot_load r0, add, φ(r0), loop.
    try testing.expectEqual(@as(usize, 5), opt.instrs.len);
    try testing.expectEqual(IrOp.konst, opt.instrs[0].op);
    try testing.expectEqual(@as(i64, 5), opt.consts[@intCast(opt.instrs[0].aux)].asInt());
    try testing.expectEqual(IrOp.loop, opt.instrs[4].op);
    // The loop-carried writeback (slot-bound φ) still tracks the live `add` (now %2).
    try testing.expectEqual(IrOp.phi, opt.instrs[3].op);
    try testing.expectEqual(@as(Ref, 2), opt.instrs[3].b);
}

test "tropt: a φ with a FORWARD back-edge update keeps the update's operands live" {
    // Regression (E0 review, Codex+Antigravity): an internal φ placed *before* its
    // `update = add(φ, Δ)` has a forward `b` (`b > i`), which `assertWellFormed`
    // permits. The single backward liveness pass must not sweep past the update and
    // drop its operands. Here `konst 2` (%3) feeds ONLY the internal φ's update
    // (%5); with the bug it is dropped and %5.b points at a wild ref.
    const gpa = testing.allocator;
    const instrs = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0 (basic IV input)
        .{ .op = .phi, .a = 0, .b = 5, .aux = trace.PHI_INTERNAL, .ty = .int }, // %1 internal φ, FORWARD b=%5
        .{ .op = .konst, .aux = 0 }, // %2 = 1  (feeds the r0 carry)
        .{ .op = .konst, .aux = 1 }, // %3 = 2  (feeds ONLY the internal φ update)
        .{ .op = .add, .a = 0, .b = 2 }, // %4 = r0 + 1   (slot-bound carry update)
        .{ .op = .add, .a = 1, .b = 3 }, // %5 = φ  + 2   (internal φ update; %1.b target)
        .{ .op = .phi, .a = 0, .b = 4, .aux = 0, .ty = .int }, // %6 slot-bound φ → r0
        .{ .op = .loop }, // %7
    };
    const consts = [_]Value{ Value.int(1), Value.int(2) };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    // Both konsts survive (the bug would drop konst 2), both adds survive, both φs.
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .konst));
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .add));
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .phi));
    // The internal φ's forward update `b` resolves to a live `add` whose operands
    // are both in range (no wild ref from a dropped operand).
    for (opt.instrs, 0..) |ins, i| {
        if (ins.op != .phi or ins.aux != trace.PHI_INTERNAL) continue;
        try testing.expect(ins.b < opt.instrs.len - 1); // forward, < loop
        const upd = opt.instrs[ins.b];
        try testing.expectEqual(IrOp.add, upd.op);
        try testing.expect(upd.a < ins.b and upd.b < ins.b); // operands backward & valid
        try testing.expectEqual(IrOp.konst, opt.instrs[upd.b].op); // konst 2 alive
        try testing.expectEqual(@as(i64, 2), opt.consts[@intCast(opt.instrs[upd.b].aux)].asInt());
        _ = i;
    }
}

test "tropt: a guard on a proven-constant value is dropped; a guard on a live value is kept" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .konst, .aux = 0 }, // %0 = 5 (int)
        .{ .op = .guard_int, .a = 0 }, // %1 — always passes on a const int → drop
        .{ .op = .slot_load, .aux = 0 }, // %2 = r0
        .{ .op = .guard_int, .a = 2 }, // %3 — guards a runtime value → keep
        .{ .op = .add, .a = 0, .b = 2 }, // %4
        .{ .op = .loop }, // %5
    }, &[_]SlotStore{.{ .slot = 0, .ref = 4 }});
    const consts = [_]Value{Value.int(5)};
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    // Survivors: konst(5), slot_load r0, guard_int, add, φ(r0), loop.
    try testing.expectEqual(@as(usize, 6), opt.instrs.len);
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .guard_int));
}

test "tropt: an exact-duplicate guard is dropped (the earlier copy dominates)" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0
        .{ .op = .guard_int, .a = 0 }, // %1
        .{ .op = .guard_int, .a = 0 }, // %2 — duplicate → drop
        .{ .op = .add, .a = 0, .b = 0 }, // %3
        .{ .op = .loop }, // %4
    }, &[_]SlotStore{.{ .slot = 0, .ref = 3 }});
    var opt = try optimize(gpa, &instrs, &.{}, .{});
    defer freeOpt(gpa, &opt);

    // Survivors: slot_load r0, guard_int, add, φ(r0), loop.
    try testing.expectEqual(@as(usize, 5), opt.instrs.len);
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .guard_int));
}

test "tropt: the guard_rooms of a trace fold into the first, which holds every one's deepest push and furthest window" {
    const gpa = testing.allocator;
    // The deepest push and the furthest window end belong to different
    // guards, neither of them the first.
    const aux = [_]trace.RoomAux{ .{ .frames = 1, .extent = 20 }, .{ .frames = 3, .extent = 30 }, .{ .frames = 2, .extent = 90 } };
    const instrs = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .guard_room, .aux = aux[0].encode() },
        .{ .op = .guard_int, .a = 0 },
        .{ .op = .guard_room, .aux = aux[1].encode() },
        .{ .op = .add, .a = 0, .b = 0 },
        .{ .op = .guard_room, .aux = aux[2].encode() },
        .{ .op = .phi, .a = 0, .b = 4, .aux = 0 },
        .{ .op = .loop },
    };
    var opt = try optimize(gpa, &instrs, &.{}, .{});
    defer freeOpt(gpa, &opt);
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .guard_room));
    for (opt.instrs) |ins| {
        if (ins.op != .guard_room) continue;
        try testing.expectEqual(trace.RoomAux{ .frames = 3, .extent = 90 }, trace.RoomAux.decode(ins.aux));
    }

    // One alone keeps what it asks for.
    const single = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .guard_room, .aux = aux[0].encode() },
        .{ .op = .add, .a = 0, .b = 0 },
        .{ .op = .phi, .a = 0, .b = 2, .aux = 0 },
        .{ .op = .loop },
    };
    var one = try optimize(gpa, &single, &.{}, .{});
    defer freeOpt(gpa, &one);
    try testing.expectEqual(@as(usize, 1), countOp(one.instrs, .guard_room));
    for (one.instrs) |ins| {
        if (ins.op == .guard_room) try testing.expectEqual(aux[0].encode(), ins.aux);
    }
}

test "doc 94: byte load bounds exits remain ordered roots and both operands remap" {
    const instrs = [_]IrInstr{
        .{ .op = .konst, .aux = 0 }, // dead, forces compaction
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .guard_bytes, .a = 1 },
        .{ .op = .slot_load, .aux = 1 },
        .{ .op = .guard_int, .a = 3 },
        .{ .op = .bload, .a = 1, .b = 3, .ty = .int }, // unused but can exit
        .{ .op = .bload, .a = 1, .b = 3, .ty = .int },
        .{ .op = .phi, .b = 6, .aux = 2 },
        .{ .op = .loop },
    };
    var opt = try optimize(testing.allocator, &instrs, &.{Value.int(42)}, .{});
    defer freeOpt(testing.allocator, &opt);
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .bload));
    for (opt.instrs) |ins| {
        if (ins.op != .bload) continue;
        try testing.expectEqual(IrOp.slot_load, opt.instrs[ins.a].op);
        try testing.expectEqual(@as(i32, 0), opt.instrs[ins.a].aux);
        try testing.expectEqual(IrOp.slot_load, opt.instrs[ins.b].op);
        try testing.expectEqual(@as(i32, 1), opt.instrs[ins.b].aux);
    }
}

test "tropt: guard_gcol keeps and remaps its explicit column operand" {
    // A repeated grid body exposed this latent optimizer bug by making it appear
    // several times in one outer trace. `guard_gcol.b` is a real ref consumed
    // by native lowering, not spare metadata. A dead op before the column makes
    // compaction renumber it; classifying the guard as unary left the old index
    // behind, producing a wrong/occasionally-forward ref at commit.
    const gpa = testing.allocator;
    const instrs = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 table
        .{ .op = .konst, .aux = 0 }, // %1 dead — forces ref compaction
        .{ .op = .slot_load, .aux = 1 }, // %2 row
        .{ .op = .slot_load, .aux = 2 }, // %3 col
        .{ .op = .garow, .a = 0, .b = 2 }, // %4
        .{ .op = .gcell, .a = 4, .b = 3 }, // %5
        .{ .op = .guard_gcol, .a = 5, .b = 3 }, // %6
        .{ .op = .loop }, // %7
    };
    const consts = [_]Value{Value.int(99)};
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    try testing.expectEqual(@as(usize, 0), countOp(opt.instrs, .konst));
    var checked = false;
    for (opt.instrs) |ins| {
        if (ins.op != .guard_gcol) continue;
        try testing.expect(ins.a < opt.instrs.len);
        try testing.expect(ins.b < opt.instrs.len);
        try testing.expectEqual(IrOp.gcell, opt.instrs[ins.a].op);
        try testing.expectEqual(IrOp.slot_load, opt.instrs[ins.b].op);
        try testing.expectEqual(@as(i32, 2), opt.instrs[ins.b].aux);
        try testing.expectEqual(ins.b, opt.instrs[ins.a].b);
        checked = true;
    }
    try testing.expect(checked);
}

test "tropt: a guard_fits on a constant value uses laneFits (never the type-guard table)" {
    // Regression: the bool-lane `astore` value is the *constant* `false`, so its
    // `guard_fits` is the first guard whose operand is constant. The forward pass
    // must evaluate it via `laneFits(lane, v)` — routing it through the type-guard
    // `guardSatisfied` table (guard_int/…) hit `else => unreachable` and crashed
    // the optimizer at commit time. A fitting const drops the guard; a non-fitting
    // one is kept (always-fail, defensively retained).
    const gpa = testing.allocator;
    const bool_lane: i32 = @intFromEnum(arr.Lane.boolean);

    // false fits the bool lane → guard_fits is proven-pass → dropped.
    {
        const instrs = trace.withPhis(&[_]IrInstr{
            .{ .op = .konst, .aux = 0 }, // %0 = false
            .{ .op = .guard_fits, .a = 0, .aux = bool_lane }, // %1 — always passes → drop
            .{ .op = .slot_load, .aux = 0 }, // %2 = r0 (keep something live)
            .{ .op = .loop }, // %3
        }, &[_]SlotStore{.{ .slot = 0, .ref = 2 }});
        const consts = [_]Value{Value.boolean(false)};
        var opt = try optimize(gpa, &instrs, &consts, .{});
        defer freeOpt(gpa, &opt);
        try testing.expectEqual(@as(usize, 0), countOp(opt.instrs, .guard_fits));
    }

    // An int into the bool lane does NOT fit → guard_fits is kept (it would
    // side-exit at runtime; honest recording never emits this, but the optimizer
    // must not silently drop a possibly-failing guard).
    {
        const instrs = trace.withPhis(&[_]IrInstr{
            .{ .op = .konst, .aux = 0 }, // %0 = 5
            .{ .op = .guard_fits, .a = 0, .aux = bool_lane }, // %1 — always fails → keep
            .{ .op = .loop }, // %2
        }, &[_]SlotStore{.{ .slot = 0, .ref = 0 }});
        const consts = [_]Value{Value.int(5)};
        var opt = try optimize(gpa, &instrs, &consts, .{});
        defer freeOpt(gpa, &opt);
        try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .guard_fits));
    }
}

test "tropt: two guard_fits on one value but different lanes are both kept" {
    // Regression (Antigravity find): `GuardKey` keyed only on `{op, a}`, so two
    // `guard_fits` on the *same* value ref with *different* lane ordinals (e.g.
    // `a[i]=v; b[i]=v` into two arrays of different narrow lanes) deduped — the
    // second was dropped. If the wider lane is guarded first, dropping the
    // narrower fit-check silently truncates `v` into the narrow lane. The dedup
    // key must include the *semantic* part of `aux` (the lane ordinal here).
    const gpa = testing.allocator;
    const i64_lane: i32 = @intFromEnum(arr.Lane.i64);
    const i32_lane: i32 = @intFromEnum(arr.Lane.i32);

    // Two distinct lanes on a non-constant value → both fit-checks must survive.
    {
        const instrs = trace.withPhis(&[_]IrInstr{
            .{ .op = .slot_load, .aux = 0 }, // %0 = r0 (the value v, non-constant)
            .{ .op = .guard_fits, .a = 0, .aux = i64_lane }, // %1 — wide lane, first
            .{ .op = .guard_fits, .a = 0, .aux = i32_lane }, // %2 — narrow lane (was dropped)
            .{ .op = .loop }, // %3
        }, &[_]SlotStore{.{ .slot = 0, .ref = 0 }});
        var opt = try optimize(gpa, &instrs, &.{}, .{});
        defer freeOpt(gpa, &opt);
        try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .guard_fits));
    }

    // Same lane twice on one value → still deduped (the fix must not over-keep).
    {
        const instrs = trace.withPhis(&[_]IrInstr{
            .{ .op = .slot_load, .aux = 0 }, // %0 = r0
            .{ .op = .guard_fits, .a = 0, .aux = i64_lane }, // %1
            .{ .op = .guard_fits, .a = 0, .aux = i64_lane }, // %2 — exact dup → drop
            .{ .op = .loop }, // %3
        }, &[_]SlotStore{.{ .slot = 0, .ref = 0 }});
        var opt = try optimize(gpa, &instrs, &.{}, .{});
        defer freeOpt(gpa, &opt);
        try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .guard_fits));
    }

    // Two `guard_int` on one value at *different PCs* (aux = exit PC, not a lane)
    // must STILL dedup — PC is side-metadata, not guard identity.
    {
        const instrs = trace.withPhis(&[_]IrInstr{
            .{ .op = .slot_load, .aux = 0 }, // %0 = r0
            .{ .op = .guard_int, .a = 0, .aux = 10 }, // %1 — PC 10
            .{ .op = .guard_int, .a = 0, .aux = 20 }, // %2 — PC 20, redundant → drop
            .{ .op = .loop }, // %3
        }, &[_]SlotStore{.{ .slot = 0, .ref = 0 }});
        var opt = try optimize(gpa, &instrs, &.{}, .{});
        defer freeOpt(gpa, &opt);
        try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .guard_int));
    }
}

test "tropt: a repeated subexpression is CSE'd to a single instruction" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0
        .{ .op = .slot_load, .aux = 1 }, // %1 = r1
        .{ .op = .add, .a = 0, .b = 1 }, // %2 = r0 + r1
        .{ .op = .add, .a = 0, .b = 1 }, // %3 = r0 + r1  → canon to %2
        .{ .op = .add, .a = 2, .b = 3 }, // %4 = %2 + %3
        .{ .op = .loop }, // %5
    }, &[_]SlotStore{.{ .slot = 0, .ref = 4 }});
    var opt = try optimize(gpa, &instrs, &.{}, .{});
    defer freeOpt(gpa, &opt);

    // %3 vanishes; %4's two operands now both resolve to the surviving add.
    // Survivors: slot_load r0, slot_load r1, add, add, φ(r0), loop.
    try testing.expectEqual(@as(usize, 6), opt.instrs.len);
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .add));
    const last_add = opt.instrs[3];
    try testing.expectEqual(IrOp.add, last_add.op);
    try testing.expectEqual(last_add.a, last_add.b);
}

test "tropt: an aref on the same (table, key, lane) is CSE'd and its guards dedup; other keys and lanes are kept" {
    const gpa = testing.allocator;
    // `t[k] = t[k] + 1` records two arefs on (t, k): the read's and the
    // store's. A third aref on another key and a fourth on another lane stay.
    const l: i32 = @intFromEnum(arr.Lane.i64);
    const l2: i32 = @intFromEnum(arr.Lane.f64);
    const instrs = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = t
        .{ .op = .slot_load, .aux = 1 }, // %1 = k
        .{ .op = .slot_load, .aux = 2 }, // %2 = j
        .{ .op = .aref, .a = 0, .b = 1, .aux = l }, // %3
        .{ .op = .guard_bounds, .a = 3 }, // %4
        .{ .op = .guard_present, .a = 3 }, // %5
        .{ .op = .aload, .a = 3, .aux = l, .ty = .int }, // %6 = t[k]
        .{ .op = .aref, .a = 0, .b = 1, .aux = l }, // %7 → canon to %3
        .{ .op = .guard_bounds, .a = 7 }, // %8 → duplicate of %4
        .{ .op = .astore, .a = 7, .b = 6, .aux = l }, // %9: t[k] = t[k]
        .{ .op = .aref, .a = 0, .b = 2, .aux = l }, // %10: another key — kept
        .{ .op = .guard_bounds, .a = 10 }, // %11
        .{ .op = .astore, .a = 10, .b = 6, .aux = l }, // %12
        .{ .op = .aref, .a = 0, .b = 1, .aux = l2 }, // %13: another lane — kept
        .{ .op = .guard_bounds, .a = 13 }, // %14
        .{ .op = .astore, .a = 13, .b = 6, .aux = l2 }, // %15
        .{ .op = .loop }, // %16
    };
    var opt = try optimize(gpa, &instrs, &.{}, .{});
    defer freeOpt(gpa, &opt);

    try testing.expectEqual(@as(usize, 3), countOp(opt.instrs, .aref));
    try testing.expectEqual(@as(usize, 3), countOp(opt.instrs, .guard_bounds));
    try testing.expectEqual(@as(usize, 3), countOp(opt.instrs, .astore));
    // The first store now addresses the read's aref.
    const ar = indexOfOp(opt.instrs, .aref).?;
    const st = indexOfOp(opt.instrs, .astore).?;
    try testing.expectEqual(@as(Ref, @intCast(ar)), opt.instrs[st].a);
}

test "tropt doc 51 F3: equal-valued konsts canonicalize to one ref and unlock CSE" {
    const gpa = testing.allocator;
    // Two konst instrs read DISTINCT pool slots holding the same value 7; the
    // two `r0 + 7` adds differ only in which duplicate they reference. Without
    // value canonicalization their CSE keys differ (distinct operand refs) and
    // both survive.
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0
        .{ .op = .konst, .aux = 0 }, // %1 = 7
        .{ .op = .konst, .aux = 1 }, // %2 = 7 (duplicate pool slot)
        .{ .op = .add, .a = 0, .b = 1 }, // %3 = r0 + 7
        .{ .op = .add, .a = 0, .b = 2 }, // %4 = r0 + 7 → CSE with %3 post-canon
        .{ .op = .add, .a = 3, .b = 4 }, // %5 = %3 + %4
        .{ .op = .loop }, // %6
    }, &[_]SlotStore{.{ .slot = 0, .ref = 5 }});
    const consts = [_]Value{ Value.int(7), Value.int(7) };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    // One konst survives (the duplicate is non-canonical → dead) and the two
    // r0+7 adds merge; the final add reads the merged ref twice.
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .konst));
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .add));
    // The pool itself is never renumbered or pruned — both entries remain.
    try testing.expectEqual(consts.len, opt.consts.len);
}

test "tropt doc 51 F3: a fold result reuses an equal-valued pool entry and an equal konst ref" {
    const gpa = testing.allocator;
    // %3 folds 2+3 → 5, which already exists BOTH as pool slot 2 and as konst
    // instr %0. The fold must add no pool entry and no konst instr — it
    // canonicalizes to %0, letting the two `r0 + 5` adds CSE.
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .konst, .aux = 2 }, // %0 = 5
        .{ .op = .konst, .aux = 0 }, // %1 = 2
        .{ .op = .konst, .aux = 1 }, // %2 = 3
        .{ .op = .add, .a = 1, .b = 2 }, // %3 = 2 + 3 → folds to 5 ≡ %0
        .{ .op = .slot_load, .aux = 0 }, // %4 = r0
        .{ .op = .add, .a = 4, .b = 0 }, // %5 = r0 + %0
        .{ .op = .add, .a = 4, .b = 3 }, // %6 = r0 + %3 → CSE with %5 post-canon
        .{ .op = .add, .a = 5, .b = 6 }, // %7 = %5 + %6
        .{ .op = .loop }, // %8
    }, &[_]SlotStore{.{ .slot = 0, .ref = 7 }});
    const consts = [_]Value{ Value.int(2), Value.int(3), Value.int(5) };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    try testing.expectEqual(consts.len, opt.consts.len); // no pool growth
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .konst)); // one 5
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .add)); // %5≡%6, plus %7
}

test "tropt doc 51 F3: two folds producing the same value share one konst and one pool entry" {
    const gpa = testing.allocator;
    // 2+3 and 1+4 both fold to 5: exactly one new pool entry and one konst
    // instr, and the downstream `r0 + 5` adds CSE. (This is the unrolled
    // for_prep/for_loop arithmetic shape that bloated t3's pool 5 → 37.)
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .konst, .aux = 0 }, // %0 = 2
        .{ .op = .konst, .aux = 1 }, // %1 = 3
        .{ .op = .konst, .aux = 2 }, // %2 = 1
        .{ .op = .konst, .aux = 3 }, // %3 = 4
        .{ .op = .add, .a = 0, .b = 1 }, // %4 → 5 (new konst)
        .{ .op = .add, .a = 2, .b = 3 }, // %5 → 5 ≡ %4
        .{ .op = .slot_load, .aux = 0 }, // %6 = r0
        .{ .op = .add, .a = 6, .b = 4 }, // %7 = r0 + 5
        .{ .op = .add, .a = 6, .b = 5 }, // %8 = r0 + 5 → CSE with %7
        .{ .op = .add, .a = 7, .b = 8 }, // %9
        .{ .op = .loop }, // %10
    }, &[_]SlotStore{.{ .slot = 0, .ref = 9 }});
    const consts = [_]Value{ Value.int(2), Value.int(3), Value.int(1), Value.int(4) };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    try testing.expectEqual(consts.len + 1, opt.consts.len); // exactly one new entry (5)
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .konst));
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .add));
}

test "tropt doc 51 F3: distinct heap konsts with identical ids never canonicalize (pointer identity)" {
    const gpa = testing.allocator;
    const object = @import("object.zig");
    // Two RAW headers, both id 0 — the exact trap keying by `GcHeader.id`
    // would fall into (Fix A's recorded gotcha). Pointer identity keeps them
    // distinct: the two `eq` compares against them must NOT CSE.
    var h1 = object.GcHeader.init(.table);
    var h2 = object.GcHeader.init(.table);
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0
        .{ .op = .konst, .aux = 0 }, // %1 = table A
        .{ .op = .konst, .aux = 1 }, // %2 = table B (same id, different object)
        .{ .op = .eq, .a = 0, .b = 1, .ty = .boolean }, // %3 = r0 == A
        .{ .op = .eq, .a = 0, .b = 2, .ty = .boolean }, // %4 = r0 == B — must survive
        .{ .op = .band, .a = 3, .b = 4 }, // %5 keeps both alive
        .{ .op = .loop }, // %6
    }, &[_]SlotStore{.{ .slot = 0, .ref = 5 }});
    const consts = [_]Value{ Value.heap(&h1), Value.heap(&h2) };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .konst));
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .eq));
}

test "tropt: a dead computation (and its now-unused input) is eliminated" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0
        .{ .op = .slot_load, .aux = 1 }, // %1 = r1  (feeds only the dead add)
        .{ .op = .add, .a = 0, .b = 1 }, // %2 — result never used → dead
        .{ .op = .mul, .a = 0, .b = 0 }, // %3 = r0 * r0  (the live result)
        .{ .op = .loop }, // %4
    }, &[_]SlotStore{.{ .slot = 0, .ref = 3 }});
    var opt = try optimize(gpa, &instrs, &.{}, .{});
    defer freeOpt(gpa, &opt);

    // Survivors: slot_load r0, mul, φ(r0), loop. r1's slot_load dies with the dead
    // add, so the rebuilt entry snapshot loses it too.
    try testing.expectEqual(@as(usize, 4), opt.instrs.len);
    try testing.expectEqual(@as(usize, 1), opt.entry_slots.len);
    try testing.expectEqual(@as(u16, 0), opt.entry_slots[0]);
}

test "tropt: a fold that would error (int //-by-zero) is left as a runtime op, never deleted" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .konst, .aux = 0 }, // %0 = 1
        .{ .op = .konst, .aux = 1 }, // %1 = 0
        .{ .op = .idiv, .a = 0, .b = 1 }, // %2 = 1 // 0  → DivisionByZero, NOT folded
        .{ .op = .loop }, // %3
    }, &[_]SlotStore{.{ .slot = 0, .ref = 2 }});
    const consts = [_]Value{ Value.int(1), Value.int(0) };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    // The idiv stays (so it side-exits at runtime and tier-0 re-raises); its const
    // operands stay live to feed it. Survivors: konst, konst, idiv, φ(r0), loop.
    try testing.expectEqual(@as(usize, 5), opt.instrs.len);
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .idiv));
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .konst));
}

/// Build `konst a; konst b; <op> 0 1; loop` (exit r0 ← the op) and return the
/// folded constant. Asserts the op folded to exactly one konst.
fn foldBinaryConst(gpa: std.mem.Allocator, op: IrOp, a: Value, b: Value) !Value {
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .konst, .aux = 0 },
        .{ .op = .konst, .aux = 1 },
        .{ .op = op, .a = 0, .b = 1 },
        .{ .op = .loop },
    }, &[_]SlotStore{.{ .slot = 0, .ref = 2 }});
    const consts = [_]Value{ a, b };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);
    try testing.expectEqual(@as(usize, 3), opt.instrs.len); // konst + φ + loop
    try testing.expectEqual(IrOp.konst, opt.instrs[0].op);
    return opt.consts[@intCast(opt.instrs[0].aux)];
}

test "tropt: folding poison constants matches the shared evaluator and never traps" {
    const gpa = testing.allocator;

    // Shift count |n| >= 64 masks to 0 in arith.zig — not UB, not a trap.
    {
        const got = try foldBinaryConst(gpa, .shl, Value.int(1), Value.int(100));
        const want = try ir_eval.evalBinary(.shl, Value.int(1), Value.int(100));
        try testing.expect(got.eql(want));
    }
    // NaN == NaN: folds to whatever arith.eq decides, bit-identical to runtime.
    {
        const nan = Value.float(std.math.nan(f64));
        const got = try foldBinaryConst(gpa, .eq, nan, nan);
        const want = try ir_eval.evalBinary(.eq, nan, nan);
        try testing.expect(got.eql(want));
    }
    // INT64_MIN // -1 wraps (no SIGFPE); the fold must match the evaluator.
    {
        const lo = Value.int(std.math.minInt(i64));
        const got = try foldBinaryConst(gpa, .idiv, lo, Value.int(-1));
        const want = try ir_eval.evalBinary(.idiv, lo, Value.int(-1));
        try testing.expect(got.eql(want));
    }
}

// ---------------------------------------------------------------------------
// E1 — preheader region + LICM. The structural test pins the rewrite (an
// invariant subexpression moves before a `preheader` marker); the differential
// test is the *behavioural* gate (optimized vs unoptimized execute byte-
// identically over a bounded loop). The end-to-end tier-0-vs-optimized gate
// lives in interp.zig's `expectProgram` matrix; this is the committable,
// compiler-independent IR-level proof that hoisting is value-preserving.
// ---------------------------------------------------------------------------

/// `acc = acc + a*b; counter -= 1` with `a`(r0), `b`(r1) invariant; `acc`(r2),
/// `counter`(r3) carried; `1 // counter` (r4 = junk) side-exits via DivByZero
/// when the counter reaches 0, giving a bounded loop. The `a*b` (`mul`) is the
/// sole loop invariant — LICM must hoist it into a preheader. Returns the
/// `withPhis`-shaped *unoptimized* IR plus its const pool.
fn licmInvariantMulTrace() struct { instrs: [13]IrInstr, consts: [1]Value } {
    return .{
        .instrs = trace.withPhis(&[_]IrInstr{
            .{ .op = .slot_load, .aux = 0, .ty = .int }, // %0 = r0 (a)   invariant
            .{ .op = .slot_load, .aux = 1, .ty = .int }, // %1 = r1 (b)   invariant
            .{ .op = .slot_load, .aux = 2, .ty = .int }, // %2 = r2 (acc) carried
            .{ .op = .slot_load, .aux = 3, .ty = .int }, // %3 = r3 (cnt) carried
            .{ .op = .konst, .aux = 0, .ty = .int }, // %4 = 1
            .{ .op = .mul, .a = 0, .b = 1, .ty = .int }, // %5 = a*b   INVARIANT → hoist
            .{ .op = .idiv, .a = 4, .b = 3, .ty = .int }, // %6 = 1 // cnt (exits at cnt==0)
            .{ .op = .add, .a = 2, .b = 5, .ty = .int }, // %7 = acc + a*b
            .{ .op = .sub, .a = 3, .b = 4, .ty = .int }, // %8 = cnt - 1
            .{ .op = .loop }, // %9
        }, &[_]SlotStore{
            .{ .slot = 2, .ref = 7 }, // acc   ← %7
            .{ .slot = 3, .ref = 8 }, // cnt   ← %8
            .{ .slot = 4, .ref = 6 }, // r4    ← %6 (keeps the idiv live)
        }),
        .consts = [_]Value{Value.int(1)},
    };
}

test "tropt E1: a loop-invariant subexpression is hoisted before a preheader marker" {
    const gpa = testing.allocator;
    var t = licmInvariantMulTrace();
    var opt = try optimize(gpa, &t.instrs, &t.consts, .{});
    defer freeOpt(gpa, &opt);

    // Exactly one preheader marker and one `mul`, and the `mul` precedes the
    // marker — i.e. it now runs once in the preheader region, not per-iteration.
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .preheader));
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .mul));
    var marker: ?usize = null;
    var mul_idx: ?usize = null;
    for (opt.instrs, 0..) |ins, i| {
        if (ins.op == .preheader) marker = i;
        if (ins.op == .mul) mul_idx = i;
    }
    try testing.expect(mul_idx.? < marker.?);
    // Nothing was deleted — LICM is pure motion, so the only structural change
    // vs the unoptimized trace is the added marker (one extra instruction).
    try testing.expectEqual(t.instrs.len + 1, opt.instrs.len);
}

test "tropt E1: hoisting preserves behaviour (optimized ≡ unoptimized over a bounded loop)" {
    const trace_runtime = @import("trace.zig");
    const irinterp = @import("irinterp.zig");
    const gpa = testing.allocator;
    var t = licmInvariantMulTrace();
    var opt = try optimize(gpa, &t.instrs, &t.consts, .{});
    defer freeOpt(gpa, &opt);

    // Drive both traces from the same entry state. a=3, b=4, acc=0, cnt=5, r4=0.
    // Each clean iteration: acc += 12, cnt -= 1; the 6th reads cnt==0 → DivByZero
    // side-exit. Expect 5 commits, acc=60, cnt=0 in BOTH the unoptimized and the
    // LICM-optimized run — a divergence would mean the hoist changed a value.
    const unopt = trace_runtime.Trace{
        .code = .{
            .anchor = undefined,
            .instrs = &t.instrs,
            .consts = &t.consts,
            .entry_slots = &.{},
            .entry_guards = &.{},
        },
    };
    const opted = trace_runtime.Trace{
        .code = .{
            .anchor = undefined,
            .instrs = opt.instrs,
            .consts = opt.consts,
            .entry_slots = opt.entry_slots,
            .entry_guards = &.{},
        },
    };

    var regs_u = [5]Value{ Value.int(3), Value.int(4), Value.int(0), Value.int(5), Value.int(0) };
    var regs_o = regs_u;
    var vals_u: [16]Value = undefined;
    var vals_o: [16]Value = undefined;
    const done_u = irinterp.executeValues(&unopt.code, &regs_u, &vals_u).completed;
    const done_o = irinterp.executeValues(&opted.code, &regs_o, &vals_o).completed;

    try testing.expectEqual(@as(usize, 5), done_u);
    try testing.expectEqual(done_u, done_o);
    try testing.expectEqual(@as(i64, 60), regs_u[2].asInt());
    try testing.expectEqual(@as(i64, 0), regs_u[3].asInt());
    for (regs_u, regs_o) |u, o| try testing.expect(u.eql(o));
}

// ---------------------------------------------------------------------------
// Doc 30 c2 — kind-policy pins for the pattern/str2num callout ops.
// ---------------------------------------------------------------------------

test "doc 30: smatch/scap_str/setpos are roots; unused scap_int and str2num are DCE'd" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 subject (loop-carried)
        .{ .op = .konst, .aux = 0 }, // %1 init
        .{ .op = .konst, .aux = 1 }, // %2 pattern
        .{ .op = .smatch, .a = 0, .b = 1, .aux = 2, .ty = .int }, // %3 root
        .{ .op = .scap_int, .a = 3, .b = 0, .ty = .int }, // %4 UNUSED -> DCE
        .{ .op = .scap_str, .a = 3, .b = 4, .ty = .heap }, // %5 unused but ALLOC root -> kept (B02)
        .{ .op = .str2num_i, .a = 5, .ty = .int }, // %6 UNUSED parse -> DCE (named stance)
        .{ .op = .loop }, // %7
    }, &[_]SlotStore{.{ .slot = 0, .ref = 0 }});
    const consts = [_]Value{ Value.int(1), Value.int(2) };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .smatch));
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .scap_str));
    try testing.expectEqual(@as(usize, 0), countOp(opt.instrs, .scap_int));
    try testing.expectEqual(@as(usize, 0), countOp(opt.instrs, .str2num_i));
    // smatch's three operands survived with it (the .scratch3 liveness walk).
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .konst));
}

test "doc 30: sgmatch chain is kept; its aux rides verbatim as a konst id through compaction" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 state
        .{ .op = .konst, .aux = 0 }, // %1 DEAD konst -> DCE'd (shifts indices)
        .{ .op = .sgmatch, .a = 0, .aux = 1, .ty = .int }, // %2 aux = konst-pool id 1 (IMMEDIATE)
        .{ .op = .scap_int, .a = 2, .b = 35, .ty = .int }, // %3 next_pos (used by setpos -> kept)
        .{ .op = .sgm_setpos, .a = 0, .b = 3 }, // %4 the deferred store root
        .{ .op = .loop }, // %5
    }, &[_]SlotStore{.{ .slot = 0, .ref = 0 }});
    const consts = [_]Value{ Value.int(99), Value.int(42) };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);

    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .sgmatch));
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .scap_int));
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .sgm_setpos));
    try testing.expectEqual(@as(usize, 0), countOp(opt.instrs, .konst)); // dead konst dropped...
    for (opt.instrs) |ins| {
        // ...but the POOL is preserved (tropt never compacts consts), so the
        // sgmatch aux still names pool id 1. Had the remap treated aux as a
        // ref, the dead %1 would have corrupted it (round-2 B02's hazard).
        if (ins.op == .sgmatch) try testing.expectEqual(@as(i32, 1), ins.aux);
        // The slot immediate likewise rides verbatim (never a ref).
        if (ins.op == .scap_int) try testing.expectEqual(@as(Ref, 35), ins.b);
    }
    try testing.expectEqual(@as(usize, 2), opt.consts.len);
}

test "doc 76: a store's writable table guard folds into the table's first guard" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 a table read, then stored
        .{ .op = .slot_load, .aux = 1 }, // %1 a table only read
        .{ .op = .guard_table, .a = 0 }, // %2 the read's guard: takes the bit
        .{ .op = .guard_table, .a = 1 }, // %3 stays plain
        .{ .op = .guard_table, .a = 0, .aux = trace.GUARD_TABLE_WRITABLE }, // %4 → dropped
        .{ .op = .guard_table, .a = 0 }, // %5 → dropped
        .{ .op = .loop }, // %6
    }, &[_]SlotStore{ .{ .slot = 0, .ref = 0 }, .{ .slot = 1, .ref = 1 } });
    var opt = try optimize(gpa, &instrs, &.{}, .{});
    defer freeOpt(gpa, &opt);
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .guard_table));
    var writable: usize = 0;
    for (opt.instrs) |ins| {
        if (ins.op != .guard_table) continue;
        if (ins.aux & trace.GUARD_TABLE_WRITABLE != 0) {
            writable += 1;
            try testing.expectEqual(opt.instrs[ins.a].aux, 0); // r0's table
        }
    }
    try testing.expectEqual(@as(usize, 1), writable);
}

test "doc 77 Q4: guard_table auxes merge writable by OR and any-metatable by AND" {
    const W = trace.GUARD_TABLE_WRITABLE;
    const M = trace.GUARD_TABLE_ANY_META;
    try testing.expectEqual(@as(i32, M), mergeTableGuardAux(M, M));
    try testing.expectEqual(@as(i32, 0), mergeTableGuardAux(M, 0));
    try testing.expectEqual(@as(i32, 0), mergeTableGuardAux(0, M));
    try testing.expectEqual(@as(i32, W), mergeTableGuardAux(M, W));
    try testing.expectEqual(@as(i32, W), mergeTableGuardAux(W | M, 0));
    try testing.expectEqual(@as(i32, W | M), mergeTableGuardAux(W | M, M));
    const G = trace.GUARD_TABLE_ALLOW_GRID;
    try testing.expectEqual(@as(i32, G), mergeTableGuardAux(G, G));
    try testing.expectEqual(@as(i32, 0), mergeTableGuardAux(G, 0));
    try testing.expectEqual(@as(i32, 0), mergeTableGuardAux(0, G));
    try testing.expectEqual(@as(i32, W), mergeTableGuardAux(G, W));
    try testing.expectEqual(@as(i32, W | M | G), mergeTableGuardAux(W | M | G, M | G));
    try testing.expectEqual(@as(i32, W | M), mergeTableGuardAux(W | M | G, M));
}

/// Doc 77 Q4: the one guard left on a table after tropt merges `first`
/// then `second`, both on the same slot.
fn mergedTableGuardAux(first: i32, second: i32) !i32 {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0
        .{ .op = .guard_table, .a = 0, .aux = first }, // %1 kept
        .{ .op = .guard_table, .a = 0, .aux = second }, // %2 folds into %1
        .{ .op = .loop }, // %3
    }, &[_]SlotStore{.{ .slot = 0, .ref = 0 }});
    var opt = try optimize(gpa, &instrs, &.{}, .{});
    defer freeOpt(gpa, &opt);
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .guard_table));
    for (opt.instrs) |ins| if (ins.op == .guard_table) return ins.aux;
    unreachable;
}

test "doc 77 Q4: a table guard allows a metatable only if every merged guard did, in either order" {
    const M = trace.GUARD_TABLE_ANY_META;
    const W = trace.GUARD_TABLE_WRITABLE;
    try testing.expectEqual(@as(i32, M), try mergedTableGuardAux(M, M));
    try testing.expectEqual(@as(i32, 0), try mergedTableGuardAux(M, 0));
    try testing.expectEqual(@as(i32, 0), try mergedTableGuardAux(0, M));
    // The writable bit still moves up whichever guard carries it.
    try testing.expectEqual(@as(i32, W | M), try mergedTableGuardAux(M, W | M));
    try testing.expectEqual(@as(i32, W), try mergedTableGuardAux(W | M, 0));
}

test "doc 30: guard_sid dedup keys on its konst id — same id dropped, different ids both kept" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 the observed pattern string
        .{ .op = .guard_sid, .a = 0, .aux = 0 }, // %1
        .{ .op = .guard_sid, .a = 0, .aux = 0 }, // %2 exact duplicate -> dropped
        .{ .op = .guard_sid, .a = 0, .aux = 1 }, // %3 DIFFERENT expected string -> kept (round-2 M01)
        .{ .op = .loop }, // %4
    }, &[_]SlotStore{.{ .slot = 0, .ref = 0 }});
    const consts = [_]Value{ Value.int(7), Value.int(8) };
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);
    try testing.expectEqual(@as(usize, 2), countOp(opt.instrs, .guard_sid));
}

test "doc 30: exit provenance — no callout op carries a PC or joins the side-exit guard set" {
    const ops = [_]IrOp{ .sfindp, .smatch, .sgmatch, .scap_int, .scap_str, .str2num_i, .str2num_f, .sgm_setpos, .guard_sid };
    for (ops) |op| {
        // aux holds an operand ref / konst id / slot — NEVER a PC (doc 30
        // M02): the exit-PC accessors must refuse, and none of these are
        // hotguard / side-trace predicates.
        try testing.expectEqual(@as(?u32, null), trace.guardExitPc(.{ .op = op, .a = 0, .aux = 5 }));
        try testing.expectEqual(@as(?u32, null), trace.guardSourcePc(.{ .op = op, .a = 0, .aux = 5 }));
        try testing.expect(!trace.isSideExitGuardOp(op));
    }
}

/// Doc 56 §4.2 test fixture: one exit snapshot record per `(begin, len)`.
fn snapRec(begin: u32, len: u32) trace_snapshot.Snapshot {
    return .{ .resume_pc = 1, .slots_begin = begin, .slots_len = len, .register_count = 8 };
}

fn indexOfOp(instrs: []const IrInstr, op: IrOp) ?usize {
    for (instrs, 0..) |ins, i| if (ins.op == op) return i;
    return null;
}

test "doc 56: a snapshot roots its refs only while a body exit uses it; a folded guard's snapshot is dropped" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0
        .{ .op = .slot_load, .aux = 1 }, // %1 = r1
        .{ .op = .mul, .a = 1, .b = 1, .ord = 1 }, // %2 — read only by ord 2's snapshot
        .{ .op = .add, .a = 1, .b = 1, .ord = 1 }, // %3 — read only by ord 3's snapshot
        .{ .op = .konst, .aux = 0, .ord = 2 }, // %4 = 5
        .{ .op = .guard_int, .a = 0, .ord = 2 }, // %5 — a runtime guard: kept
        .{ .op = .guard_int, .a = 4, .ord = 3 }, // %6 — guards a konst: dropped
        .{ .op = .loop }, // %7
    }, &[_]SlotStore{.{ .slot = 0, .ref = 0 }});
    const consts = [_]Value{Value.int(5)};
    const snaps = [_]trace_snapshot.Snapshot{ snapRec(0, 1), snapRec(1, 1) };
    var slots = [_]trace_snapshot.SnapshotSlot{ .{ .slot = 2, .ref = 2 }, .{ .slot = 3, .ref = 3 } };
    var by_ord = [_]trace.SnapIdx{ 0, 0, 1, 2 };
    var opt = try optimize(gpa, &instrs, &consts, .{ .snapshots = &snaps, .slots = &slots, .by_ord = &by_ord });
    defer freeOpt(gpa, &opt);

    // Ord 2 keeps its snapshot, which keeps the mul alive and names its
    // committed index; ord 3 lost its only exit, so its snapshot roots
    // nothing (the add and the konst die) and its ordinal is cleared.
    try testing.expectEqual(@as(usize, 1), countOp(opt.instrs, .mul));
    try testing.expectEqual(@as(usize, 0), countOp(opt.instrs, .add));
    try testing.expectEqual(@as(usize, 0), countOp(opt.instrs, .konst));
    try testing.expectEqual(@as(trace.SnapIdx, 1), by_ord[2]);
    try testing.expectEqual(@as(trace.SnapIdx, 0), by_ord[3]);
    try testing.expectEqual(@as(u32, @intCast(indexOfOp(opt.instrs, .mul).?)), slots[0].ref);
}

test "doc 56: a hoisted side exit (int_of_float) roots nothing and drops its snapshot" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0: invariant float limit
        .{ .op = .slot_load, .aux = 1 }, // %1 = r1: carried
        .{ .op = .mul, .a = 1, .b = 1, .ord = 1 }, // %2 — read only by ord 2's snapshot
        .{ .op = .int_of_float, .a = 0, .ord = 2 }, // %3 — invariant → hoisted
        .{ .op = .konst, .aux = 0, .ord = 3 }, // %4 = 1
        .{ .op = .add, .a = 1, .b = 4, .ord = 3 }, // %5 — r1's carry
        .{ .op = .loop }, // %6
    }, &[_]SlotStore{.{ .slot = 1, .ref = 5 }});
    const consts = [_]Value{Value.int(1)};
    const snaps = [_]trace_snapshot.Snapshot{snapRec(0, 1)};
    var slots = [_]trace_snapshot.SnapshotSlot{.{ .slot = 2, .ref = 2 }};
    var by_ord = [_]trace.SnapIdx{ 0, 0, 1, 0 };
    var opt = try optimize(gpa, &instrs, &consts, .{ .snapshots = &snaps, .slots = &slots, .by_ord = &by_ord });
    defer freeOpt(gpa, &opt);

    // The conversion moved to the preheader (it keeps no ordinal there), so
    // its boundary snapshot is dropped and never kept the mul alive.
    const cvt = indexOfOp(opt.instrs, .int_of_float).?;
    try testing.expect(cvt < indexOfOp(opt.instrs, .preheader).?);
    try testing.expectEqual(@as(u16, 0), opt.instrs[cvt].ord);
    try testing.expectEqual(@as(usize, 0), countOp(opt.instrs, .mul));
    try testing.expectEqual(@as(trace.SnapIdx, 0), by_ord[2]);
}

test "doc 56: a vector shared by two kept snapshots is remapped exactly once" {
    const gpa = testing.allocator;
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0
        .{ .op = .slot_load, .aux = 1 }, // %1 = r1: dead → compaction shifts refs
        .{ .op = .slot_load, .aux = 2 }, // %2 = r2: carried
        .{ .op = .mul, .a = 2, .b = 2, .ord = 1 }, // %3 — both snapshots capture it
        .{ .op = .guard_int, .a = 0, .ord = 2 }, // %4
        .{ .op = .guard_int, .a = 2, .ord = 3 }, // %5
        .{ .op = .loop }, // %6
    }, &[_]SlotStore{ .{ .slot = 0, .ref = 0 }, .{ .slot = 2, .ref = 3 } });
    const snaps = [_]trace_snapshot.Snapshot{ snapRec(0, 1), snapRec(0, 1) };
    var slots = [_]trace_snapshot.SnapshotSlot{.{ .slot = 4, .ref = 3 }};
    var by_ord = [_]trace.SnapIdx{ 0, 0, 1, 2 };
    var opt = try optimize(gpa, &instrs, &.{}, .{ .snapshots = &snaps, .slots = &slots, .by_ord = &by_ord });
    defer freeOpt(gpa, &opt);

    // Remapping the shared vector twice would push the ref through
    // `new_index` a second time (3 → 2 → 1, a slot_load). Once is the mul.
    try testing.expectEqual(@as(trace.SnapIdx, 1), by_ord[2]);
    try testing.expectEqual(@as(trace.SnapIdx, 2), by_ord[3]);
    try testing.expectEqual(IrOp.mul, opt.instrs[slots[0].ref].op);
}

/// The doc 77 §5.5 loop `u[stored] = v; x = t[read]` over hash fields: is its
/// `hload` hoisted? A key is a konst-pool index, or null for a loop-invariant
/// slot. A null `stored` leaves the store out.
fn hashReadHoisted(read: ?i32, stored: ?struct { key: ?i32 }) !bool {
    const gpa = testing.allocator;
    const keyInstr = struct {
        fn of(key: ?i32, slot: i32) IrInstr {
            return if (key) |k| .{ .op = .konst, .aux = k, .ty = .heap } else .{ .op = .slot_load, .aux = slot };
        }
    }.of;
    var headers = [_]@import("object.zig").GcHeader{ .init(.string), .init(.string) };
    const consts = [_]Value{ Value.heap(&headers[0]), Value.heap(&headers[1]) };
    const store: IrInstr = if (stored != null) .{ .op = .hstore, .a = 8, .b = 4 } else .{ .op = .guard_hash, .a = 8 };
    const instrs = trace.withPhis(&[_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0 t
        .{ .op = .slot_load, .aux = 1 }, // %1 u, which may be t
        keyInstr(read, 2), // %2
        keyInstr(if (stored) |s| s.key else null, 3), // %3
        .{ .op = .slot_load, .aux = 4 }, // %4 v, carried
        .{ .op = .guard_int, .a = 4 }, // %5
        .{ .op = .guard_table, .a = 0 }, // %6
        .{ .op = .guard_table, .a = 1 }, // %7
        .{ .op = .href, .a = 1, .b = 3, .aux = -1 }, // %8
        .{ .op = .guard_hash, .a = 8 }, // %9
        store, // %10
        .{ .op = .href, .a = 0, .b = 2, .aux = -1 }, // %11
        .{ .op = .guard_hash, .a = 11 }, // %12
        .{ .op = .hload, .a = 11, .ty = .int }, // %13
        .{ .op = .loop }, // %14
    }, &[_]SlotStore{.{ .slot = 4, .ref = 13 }});
    var opt = try optimize(gpa, &instrs, &consts, .{});
    defer freeOpt(gpa, &opt);
    const marker = indexOfOp(opt.instrs, .preheader) orelse return false;
    return indexOfOp(opt.instrs, .hload).? < marker;
}

test "doc 77 §5.5: a hash read is hoisted only over stores that cannot name its key" {
    // Two constant keys are the same key or they are not.
    try testing.expect(try hashReadHoisted(0, .{ .key = 1 }));
    try testing.expect(!try hashReadHoisted(0, .{ .key = 0 }));
    // A key in a slot may equal any stored key, constant or not.
    try testing.expect(!try hashReadHoisted(null, .{ .key = 1 }));
    try testing.expect(!try hashReadHoisted(null, .{ .key = null }));
    try testing.expect(!try hashReadHoisted(0, .{ .key = null }));
    // With no hash store in the trace, either kind of key hoists.
    try testing.expect(try hashReadHoisted(0, null));
    try testing.expect(try hashReadHoisted(null, null));
}

test "elideTableGuards: fresh tnew drops redundant guards, even across unaliased tfreeze/tsetmt" {
    const gpa = testing.allocator;
    const consts = [_]Value{ Value.int(1), Value.int(99) };
    // %0 = slot_load 0 (other), %1 = tnew (unescaped), %2 = guard_table %1 (WRITABLE),
    // %3 = guard_table %0 (ANY_META), %4 = tfreeze %0, %5 = guard_table %1 (WRITABLE),
    // %6 = konst 1, %7 = konst 99, %8 = tset %1, %6, %7, %9 = loop
    const instrs = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .tnew, .ty = .heap },
        .{ .op = .guard_table, .a = 1, .aux = trace.GUARD_TABLE_WRITABLE },
        .{ .op = .guard_table, .a = 0, .aux = trace.GUARD_TABLE_ANY_META },
        .{ .op = .tfreeze, .a = 0 },
        .{ .op = .guard_table, .a = 1, .aux = trace.GUARD_TABLE_WRITABLE },
        .{ .op = .konst, .aux = 0, .ty = .int },
        .{ .op = .konst, .aux = 1, .ty = .int },
        .{ .op = .tset, .a = 1, .b = 6, .aux = 7 },
        .{ .op = .loop },
    };
    const entry = [_]u16{0};
    var opt = try elideTableGuards(gpa, &instrs, &consts, &entry, .{});
    defer freeOpt(gpa, &opt);
    // Both guards on unescaped %1 dropped; guard on %0 kept.
    try testing.expectEqual(@as(usize, instrs.len - 2), opt.instrs.len);
    var gt_count: usize = 0;
    for (opt.instrs) |ins| if (ins.op == .guard_table) {
        gt_count += 1;
        try testing.expectEqual(@as(Ref, 0), ins.a);
    };
    try testing.expectEqual(@as(usize, 1), gt_count);
    // Check ternary tset operands were remapped cleanly.
    const tset_idx = indexOfOp(opt.instrs, .tset).?;
    try testing.expectEqual(@as(Ref, 1), opt.instrs[tset_idx].a);
    try testing.expectEqual(@as(Ref, 4), opt.instrs[tset_idx].b);
    try testing.expectEqual(@as(i32, 5), opt.instrs[tset_idx].aux);
}

test "elideTableGuards: direct tfreeze/tsetmt invalidates unescaped fresh table" {
    const gpa = testing.allocator;
    const consts = [_]Value{ Value.int(1), Value.int(99) };
    // %0 = tnew, %1 = tfreeze %0, %2 = guard_table %0 (WRITABLE) -> MUST BE KEPT
    // %3 = slot_load 0 (mt), %4 = tsetmt %0, %3, %5 = guard_table %0 (no_meta) -> MUST BE KEPT
    const instrs = [_]IrInstr{
        .{ .op = .tnew, .ty = .heap },
        .{ .op = .tfreeze, .a = 0 },
        .{ .op = .guard_table, .a = 0, .aux = trace.GUARD_TABLE_WRITABLE },
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .tsetmt, .a = 0, .b = 3 },
        .{ .op = .guard_table, .a = 0, .aux = 0 },
        .{ .op = .loop },
    };
    const entry = [_]u16{0};
    var opt = try elideTableGuards(gpa, &instrs, &consts, &entry, .{});
    defer freeOpt(gpa, &opt);
    try testing.expectEqual(instrs.len, opt.instrs.len);
}

test "elideTableGuards: escaped fresh table is invalidated by aliased tfreeze and tsetmt" {
    const gpa = testing.allocator;
    const consts = [_]Value{ Value.int(2) };
    const instrs = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .slot_load, .aux = 1 },
        .{ .op = .konst, .aux = 0, .ty = .int },
        .{ .op = .tnew, .ty = .heap },
        .{ .op = .guard_table, .a = 3, .aux = trace.GUARD_TABLE_ANY_META | trace.GUARD_TABLE_ALLOW_GRID },
        .{ .op = .guard_table, .a = 0, .aux = trace.GUARD_TABLE_WRITABLE },
        .{ .op = .tset, .a = 0, .b = 2, .aux = 3 },
        .{ .op = .guard_table, .a = 1, .aux = trace.GUARD_TABLE_ANY_META },
        .{ .op = .tfreeze, .a = 1 },
        .{ .op = .guard_table, .a = 3, .aux = trace.GUARD_TABLE_WRITABLE | trace.GUARD_TABLE_ANY_META },
        .{ .op = .tsetmt, .a = 1, .b = 0 },
        .{ .op = .guard_table, .a = 3, .aux = 0 },
        .{ .op = .loop },
    };
    const entry = [_]u16{ 0, 1 };
    var opt = try elideTableGuards(gpa, &instrs, &consts, &entry, .{});
    defer freeOpt(gpa, &opt);
    // Only %4 (pre-escape is_table guard) is dropped; %5, %7, %9, %11 all survive!
    try testing.expectEqual(@as(usize, instrs.len - 1), opt.instrs.len);
    var gt_on_tnew: usize = 0;
    for (opt.instrs) |ins| {
        if (ins.op == .guard_table and ins.a == 3) gt_on_tnew += 1;
    }
    try testing.expectEqual(@as(usize, 2), gt_on_tnew);
}

test "elideTableGuards: sfmt_arg escapes fresh table for tset_run and tclone inherits no_meta" {
    const gpa = testing.allocator;
    const consts = [_]Value{};
    const instrs = [_]IrInstr{
        .{ .op = .tnew, .ty = .heap },
        .{ .op = .tnew, .ty = .heap },
        .{ .op = .sfmt_arg, .a = 0, .b = 0 },
        .{ .op = .tset_run, .a = 1, .b = 1, .aux = 1 },
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .tfreeze, .a = 4 },
        .{ .op = .guard_table, .a = 0, .aux = trace.GUARD_TABLE_WRITABLE },
        .{ .op = .guard_table, .a = 1, .aux = trace.GUARD_TABLE_WRITABLE },
        .{ .op = .loop },
    };
    const entry = [_]u16{0};
    var opt = try elideTableGuards(gpa, &instrs, &consts, &entry, .{});
    defer freeOpt(gpa, &opt);
    try testing.expectEqual(@as(usize, instrs.len - 1), opt.instrs.len);
    var gt_a: ?Ref = null;
    for (opt.instrs) |ins| if (ins.op == .guard_table) {
        try testing.expect(gt_a == null);
        gt_a = ins.a;
    };
    try testing.expectEqual(@as(?Ref, 0), gt_a);

    // tclone of a table with only ANY_META does NOT inherit no_meta.
    const instrs_clone = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .guard_table, .a = 0, .aux = trace.GUARD_TABLE_ANY_META },
        .{ .op = .tclone, .a = 0, .ty = .heap },
        .{ .op = .guard_table, .a = 2, .aux = trace.GUARD_TABLE_WRITABLE | trace.GUARD_TABLE_ANY_META },
        .{ .op = .guard_table, .a = 2, .aux = 0 },
        .{ .op = .loop },
    };
    var opt_c = try elideTableGuards(gpa, &instrs_clone, &consts, &entry, .{});
    defer freeOpt(gpa, &opt_c);
    try testing.expectEqual(@as(usize, instrs_clone.len - 1), opt_c.instrs.len);
    var kept_no_meta = false;
    for (opt_c.instrs) |ins| {
        if (ins.op == .guard_table and ins.a == 2 and ins.aux == 0) kept_no_meta = true;
    }
    try testing.expect(kept_no_meta);
}

test "elideTableGuards: back-edge carried slot_load is never fresh and exit snapshots remap" {
    const gpa = testing.allocator;
    const consts = [_]Value{};
    const instrs = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .guard_table, .a = 0, .aux = trace.GUARD_TABLE_WRITABLE },
        .{ .op = .tnew, .ty = .heap },
        .{ .op = .guard_table, .a = 2, .aux = trace.GUARD_TABLE_WRITABLE },
        .{ .op = .phi, .a = 0, .b = 2, .aux = 0 },
        .{ .op = .loop },
    };
    const entry = [_]u16{0};
    var slots = [_]trace_snapshot.SnapshotSlot{.{ .slot = 0, .ref = 2 }};
    var frames = [_]trace_snapshot.FrameRecord{.{ .proto_id = 0, .base_off = 0, .caller_pc = 0, .closure = 0, .ret_dest = 0, .ret_count = 0 }};
    var snaps = [_]trace_snapshot.Snapshot{.{ .resume_pc = 0, .register_count = 1, .slots_begin = 0, .slots_len = 1, .frames_begin = 0, .frames_len = 1 }};
    var by_ord = [_]trace.SnapIdx{ 0, 1 };
    var opt = try elideTableGuards(gpa, &instrs, &consts, &entry, .{
        .snapshots = &snaps,
        .slots = &slots,
        .frames = &frames,
        .by_ord = &by_ord,
    });
    defer freeOpt(gpa, &opt);
    try testing.expectEqual(@as(usize, 5), opt.instrs.len);
    try testing.expectEqual(IrOp.guard_table, opt.instrs[1].op);
    try testing.expectEqual(IrOp.phi, opt.instrs[3].op);
    try testing.expectEqual(@as(Ref, 2), opt.instrs[3].b);
    try testing.expectEqual(@as(Ref, 2), slots[0].ref);
    try testing.expectEqual(@as(Ref, 0), frames[0].closure);
}
