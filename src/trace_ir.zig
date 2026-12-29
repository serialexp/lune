//! Trace IR — the shared, leaf representation of a recorded trace.
//!
//! Carved out of `trace.zig` (the file-split pass): the SSA instruction set
//! (`IrOp`/`IrInstr`), its guard-PC accessors, the loop-carried `SlotStore`,
//! the instruction disassembler, and the `withPhis` test helper. This is the
//! surface every IR consumer shares (`nativegen.zig`, `irinterp.zig`,
//! `tropt.zig`, `troptdiag.zig`, `traceser.zig`, and the nativegen tests).
//!
//! LEAF MODULE: must not import `trace.zig` (or anything that cycles back to
//! it) so the IR definition stays dependency-free. `trace.zig` re-exports
//! every name here, so external importers keep spelling `trace.IrOp` etc.

const std = @import("std");
const io = @import("io.zig");
const function = @import("function.zig");
const value_mod = @import("value.zig");
const arith = @import("arith.zig");
const array = @import("array.zig");

/// An SSA value reference: an index into a trace's `instrs` array. Every IR
/// instruction defines exactly one value, named by its position.
pub const Ref = u16;

/// The dedup key for a trace-constant `Value`: the tag plus the meaningful
/// payload bits — NOT the raw 16-byte `Value`, which has uninitialised padding
/// between `tag` and `payload`. Immediates compare by value; a `heap_ref`
/// const compares by object identity, which is conservative and sufficient:
/// the same pooled literal is the same heap object, and consts are GC roots
/// for the recording's lifetime, so no address is reused mid-recording. Owned
/// here (not by the recorder) because the pool it describes is trace IR's:
/// both the recorder's `konst()` dedup and the optimizer's konst
/// canonicalization (doc 51 Fix B) key on it.
pub const KonstKey = struct { tag: u8, bits: u64 };

pub fn konstKey(v: value_mod.Value) KonstKey {
    return .{
        .tag = @intFromEnum(v.tag),
        .bits = switch (v.tag) {
            .nil => 0,
            .boolean => @as(u64, @intFromBool(v.asBool())),
            .int => @bitCast(v.asInt()),
            .float => @bitCast(v.asFloat()),
            .heap_ref => @intFromPtr(v.asHeap()),
            // Never a trace constant (runtime transient).
            .row_view => unreachable,
        },
    };
}

/// One-based index into `TraceCode.exit_snapshots`, the record an exit of a
/// trace that restores records names (doc 89 §6.6, §6.17); 0 = none (an
/// entry-state exit). Entry-replay traces keep it 0 and find their boundary
/// records through `ord` instead (doc 56). Serialized as-is by traceser.
pub const SnapIdx = u32;

/// The type the recorder *observed* for a value, and therefore the type a guard
/// pins / the result type the recorder inferred. Drives guard insertion now and
/// type-narrowing in the Phase 6 optimizer.
pub const ObsType = enum(u8) { unknown, int, float, boolean, nil, heap };

/// Trace IR opcode. Mirrors the arithmetic/compare subset of the tier-0 ISA
/// (`bytecode.OpCode`) plus the constructs unique to a linear trace: value
/// *inputs* (`slot_load`/`konst`), *guards* (the runtime checks that keep the
/// straight-line trace valid), and the `loop` back-edge marker.
/// `guard_table`'s `aux` on a store's guard: the table must not be frozen
/// (`GcFlags.readonly`, doc 76 §5). Freezing is a library call, never
/// recorded, and a host call's epoch guard catches any re-entry that could
/// freeze, so the bit holds for a whole native run: native code checks it
/// once per entry for an invariant table.
pub const GUARD_TABLE_WRITABLE: i32 = 1;

/// `guard_table`'s `aux` bit for a table that may carry a metatable (doc 77
/// §4.1): the guard then proves only "a heap table". The recorder sets it on
/// paths that do not consult the metatable or that read it (`load_meta`);
/// every other guard keeps the metatable-free meaning, so a trace that never
/// sees a metatable is byte-identical to one built before the bit existed.
/// Guards on one table merge by AND on this bit (tropt): the merged guard
/// allows a metatable only if every guard it absorbed did. Sound for a whole
/// native run for the reason `GUARD_TABLE_WRITABLE` is: nothing on trace sets
/// a metatable (`setmetatable` is not a recorded builtin, doc 77 §4.2).
pub const GUARD_TABLE_ANY_META: i32 = 2;

/// `guard_table`'s `aux` bit for the container of a fused store into a
/// plain table (`set_index2`, doc 14): the table is marked `no_grid`, so
/// tier 0 would not try to inflate it into a grid (`fusedStoreGrid`) and
/// the store is the two steps the trace recorded. Nothing ever clears the
/// mark (a deflated grid and a table that failed to inflate both keep it),
/// so a pass holds for a whole native run: native code checks it once per
/// entry for an invariant table. Guards on one table merge by OR on it.
pub const GUARD_TABLE_NO_GRID: i32 = 4;

/// `guard_table`'s `aux` bit for a table that may still be in the `.grid`
/// array lane: by default (bit unset), `guard_table` rejects `.grid` tables
/// (`!tbl.array.isGrid()`) so any recorded op whose tier-0 counterpart calls
/// `deflateGrid` (reads, `rawget`, `ipairs`/`pairs`/`next`, `table.*`, stores,
/// etc.) cannot silently skip deflation and shift later object ids. Ops that
/// do not deflate a grid on tier 0 (`#t`, `rawlen`, `type`, `getmetatable`,
/// `rawequal`, `==`, loading/carrying a table reference) or are immediately
/// followed by a stricter guard that already rejects `.grid` (`guard_lane`,
/// `guard_hash`/`href`, `load_meta`, `GUARD_TABLE_NO_GRID`) explicitly opt in
/// with `GUARD_TABLE_ALLOW_GRID`. Guards on one table merge by AND on this bit
/// (tropt): the merged guard allows a grid only if every guard it absorbed did.
pub const GUARD_TABLE_ALLOW_GRID: i32 = 8;

/// `array.Lane.grid` ordinal. Scalar array IR ops (`guard_lane`, `aref`,
/// `aload`, `astore`, `astore_append`) must never carry this lane, because
/// reading a grid element yields a raw `row_view`.
pub const GRID_LANE: i32 = @intFromEnum(array.Lane.grid);

pub const IrOp = enum(u8) {
    // ---- inputs ----
    /// `aux` = tier-0 register read at trace entry (a loop-variant input).
    slot_load,
    /// `aux` = index into the trace's `consts` pool.
    konst,

    // ---- arithmetic / bitwise (R = a op b) ----
    add,
    sub,
    mul,
    div,
    idiv,
    mod,
    pow,
    band,
    bor,
    bxor,
    shl,
    shr,

    // ---- unary (R = op a) ----
    neg,
    not,
    bnot,

    // ---- comparisons (R = a cmp b → boolean). gt/ge normalise to lt/le with
    //      swapped operands, exactly as tier-0 does. ----
    eq,
    ne,
    lt,
    le,

    // ---- guards (check `a`; on failure the future executor side-exits to
    //      tier-0 via the snapshot). ----
    guard_int,
    guard_float,
    guard_number,
    guard_true,
    guard_false,

    // ---- lane-aware packed-array access (Phase B) ----
    //
    // These reach a table's dense array part (`array.zig`) directly, at its
    // current lane. The 3-input store (table, index, value) won't fit a 16-byte
    // `IrInstr`, so `aref` *pairs* the (table, index) addressing into one node and
    // `aload`/`astore` reference it plus at most one more operand. `aux` on every
    // op below is the `array.Lane` ordinal the access was recorded against.
    //
    /// `a`=table value ref, `b`=index ref → element address descriptor. Carries no
    /// usable `Value` (its operands are what `aload`/`astore` read); native kind
    /// is a raw pointer (`Kind.ptr`).
    aref,
    /// `a`=`aref` ref → decode the packed slot to a `Value` (int/boolean per lane).
    aload,
    /// `a`=`aref` ref, `b`=value ref → encode `b` into the packed slot (the FIRST
    /// mid-iteration heap mutation; see `02-determinism.md`). Effectful: never DCE'd
    /// and a CSE/alias barrier for later `aload`s. The recorder only emits it when
    /// the store is in-lane + in-bounds and its value does NOT depend on any prior
    /// `aload` (C1 deopt-replay idempotence), so re-running the iteration on a
    /// side-exit reproduces the same heap.
    astore,

    // ---- array-access guards (check via the referenced node; side-exit on miss) ----
    /// `a`=table value ref → the value is a heap table **with no metatable**.
    /// The no-metatable half catches a `setmetatable` that lands between
    /// trace entries (chunk 2a) and side-exits to tier-0, which does full
    /// `__index`/`__newindex` dispatch. It is the one place a trace checks
    /// that a table has no metatable: `guard_absent`, `guard_hash` and the
    /// hash-cell seeds rely on it (doc 77 §4.1), and `trace_finalize`
    /// asserts every table they reach is guarded first.
    /// `aux` bits: `GUARD_TABLE_WRITABLE` on a guard ahead of a store, the
    /// table must also not be frozen (doc 76 §5), or tier-0 raises;
    /// `GUARD_TABLE_ANY_META`, a metatable is allowed (doc 77 §4.1);
    /// `GUARD_TABLE_NO_GRID`, the table is marked `no_grid` (a fused store's
    /// container, doc 14); `GUARD_TABLE_ALLOW_GRID`, a `.grid` table is allowed
    /// (by default `.grid` side-exits so tier-0 `deflateGrid` is never skipped).
    /// 0 means a metatable-free, non-grid table, frozen or not.
    guard_table,
    /// `a`=table value ref, `aux`=lane → the table's array lane equals `aux`
    /// (bails if a monotonic widen moved it past the recorded lane).
    guard_lane,
    /// `a`=`aref` ref → the index is in the array part: `(index-1) <u len`.
    guard_bounds,
    /// `a`=`aref` ref → the slot is present (narrow-lane presence bit set); a hole
    /// would read as `nil`, which the native int/boolean path can't represent.
    guard_present,
    /// `a`=value ref, `aux`=lane → the int value fits the narrow int lane's signed
    /// range (i8/i16/i32). Emitted before an int-lane `astore` so that a value
    /// which would force a tier-0 lane WIDEN (an alloc+relayout native can't do
    /// mid-run) side-exits to tier-1a instead of being silently truncated. The
    /// bool lane and the i64 lane need no such guard — every value fits.
    guard_fits,

    // ---- close ----
    /// Loop back-edge: the end of the straight-line trace. Carries no operands;
    /// the loop-carried register writes are the slot-bound `phi` nodes (each
    /// `phi` with `aux >= 0` flushes its update to that register at the back-edge).
    loop,

    // ---- loop-carried value (Phase E) ----
    /// A first-class loop-carried value (a φ at the loop header). `b` = the value
    /// carried to the next iteration (the *update*; the body def — what an
    /// `exit_store.ref` used to name), `aux` = the tier-0 register `slot` this φ
    /// flushes to at commit/deopt (a *slot-bound* φ, `aux >= 0`), or **-1** for an
    /// *internal* φ that backs no register (strength-reduction's running
    /// accumulator). `ty` = carried scalar type.
    ///
    /// The *init* (the value on loop entry) differs by kind: a **slot-bound** φ's
    /// init is implicit — it is `regs[aux]`, read fresh each entry exactly as the
    /// matching `slot_load` does — so `a` is unused (kept 0). An **internal** φ has
    /// no register, so its init is an explicit ref: `a` = the preheader value
    /// (Phase E1's hoisted region), seeded once on the first iteration.
    ///
    /// A φ whose value is read in the body is *carried* (gets a home + the back-edge
    /// shuffle); a slot-bound φ never read is *write-only* (just flushed). `b` is the
    /// one operand allowed to reference a *later* node (the back-edge), exactly as
    /// `exit_store.ref` always could — well-formedness validates `b < last`, not
    /// `b < i`. Replaces the implicit `slot_load`+`exit_store` carry (a slot-bound φ
    /// + its `slot_load` is what an `exit_store`/`slot_load` pair was). Appended at
    /// the enum's end so `loop`'s ordinal stays stable for the wire format.
    phi,

    // ---- loop region boundary (Phase E1: LICM) ----
    /// Marks the end of the **preheader** region. Every instruction *before* this
    /// marker runs exactly **once** (on loop entry); every instruction *after* it
    /// (up to and including `loop`) runs **every iteration**. Carries no operands
    /// and produces no value — a pure structural boundary, the run-once analogue of
    /// the terminal `loop` marker. Synthesized only by the LICM pass (`tropt.zig`):
    /// a freshly-recorded trace has none, so its absence is the common case and the
    /// executor's `body_start == 0` fast path is byte-identical to pre-E1 behaviour.
    ///
    /// Linear SSA already guarantees a preheader instruction (index < marker) can
    /// only reference earlier instructions (all in the preheader) — the hoisted
    /// region is self-contained by construction. A `phi` never sits in the
    /// preheader (loop-carried values run every iteration); `assertWellFormed`
    /// enforces both that and the at-most-one-marker rule. Appended last so every
    /// prior ordinal (incl. `loop`/`phi`) stays stable for the wire format.
    preheader,

    // ---- float→int loop-limit specialization (numeric-for) ----
    /// `a` = a float value ref → its **exact integer value** (`ty == .int`), OR a
    /// side-exit if the float is not an integer representable in `[-2^63, 2^63)`
    /// (`value.floatAsExactInt` returns null). Both a value producer AND a guard.
    ///
    /// Emitted by `recForLoop` when a numeric-`for` has an int index+step but a
    /// **float** limit whose observed value is an exact integer: tier-0 compares the
    /// int index against the float limit EXACTLY (`compareIntFloat`), and for an
    /// integral limit `L` in range `idx <= L ⟺ idx <= (i64)L`, so converting the
    /// loop-invariant limit to an int once makes the body compare int-vs-int — which
    /// the native backend can lower (a mixed int/float compare bails). If a later
    /// entry's limit is non-integral the op side-exits at the loop header (completed
    /// unchanged) and tier-0 runs the loop with the exact mixed compare. `aux` carries
    /// the recording PC for exit-PC chaining, like the other side-exiting guards.
    /// Appended last so every prior op's wire ordinal stays stable.
    int_of_float,

    // ---- array-growth (append) store path (capacity-bounded grow) -------------
    /// `a` = `aref` ref → the append precondition guard, the grow analogue of
    /// `guard_bounds`. Side-exits to tier-0 unless ALL hold for the `aref`'s table
    /// at runtime: (1) the hash part is empty (so `Table.set`'s `migrateFromHash`
    /// would be a no-op — native/oracle skip it), (2) `idx == len+1` (the key is the
    /// exact append successor — the store lands at `data[len]`), and (3) `len < cap`
    /// (room to grow *without* a realloc). On a side-exit tier-0 runs the iteration:
    /// it `append`s — doubling `cap` via `ensureCapacity` when (3) fails, or absorbing
    /// a hash successor when (1) fails — then the loop re-enters. Because the realloc
    /// only ever happens on this side-exit (never on-trace), `len`/`cap`/`data` stay
    /// byte-identical across tier-0 / tier-1a / native (the B5 invariant, extended to
    /// growth: the array is never reallocated *on-trace*). Marks the `aref`
    /// bounds-checked (the store at `data[len]` is in-cap), like `guard_bounds`.
    /// Appended last so every prior op's wire ordinal stays stable.
    guard_append,
    /// `a` = `aref` ref, `b` = value ref → append the value as the new key `len+1`,
    /// writing `data[len]` in the lane encoding and bumping `len` by one. The grow
    /// analogue of `astore`: the FIRST mid-iteration *length-changing* heap mutation.
    /// Behind a dominating `guard_append` (room + shape + empty hash proven) and a
    /// `guard_fits` (value in-lane), so it neither reallocs, widens, nor migrates —
    /// `irinterp` lowers it to `ArrayPart.appendInCap`. Effectful (never DCE'd, an
    /// alias/CSE barrier, and — unlike `astore` — it *writes* `len`, so `guard_append`
    /// can never be hoisted above it). Produces no value. Boolean lane only in Phase A.
    /// Appended last so every prior op's wire ordinal stays stable.
    astore_append,

    // ---- cross-frame call identity guard (cross-frame tracing) ----------------
    /// `a` = SSA ref of the callee value at the inlined `.call` slot; `aux` =
    /// the recorded `Proto.id` (`@bitCast(u32↔i32)`, a stable id, NEVER a raw
    /// pointer — replay restores a closure with the same id but a new address,
    /// doc 02). Side-exits to tier-0 unless the runtime value is a heap Lua
    /// closure whose `proto.id == aux`. Fails **closed**: a non-closure, a
    /// native function, or a different proto all deopt, and tier-0 re-runs the
    /// iteration from the loop header — re-executing the real `.call`, which
    /// reconstructs the callee frame for free (the replay-from-header model, so
    /// no multi-frame snapshot is needed). Proto-id identity is sound because
    /// nothing about a closure's cells is recorded from the closure the
    /// recorder saw: a slab-slot callee's cells are seeded from the slot at
    /// every entry, and a computed callee's are read through the closure itself
    /// (`uvload`, doc 77 §6.6). A path that bakes a computed callee's cells must
    /// first tighten this to the closure's `GcHeader.id`. Produces no value
    /// (`ty == .none`); never DCE'd (it is a `.guard` in `tropt.kindOf`).
    /// Appended last so every prior op's wire ordinal stays stable.
    guard_func,

    // ---- hash-part (string-keyed) field access (doc 11) -----------------------
    //
    // The mirror of `aref`/`aload`/`astore` for a table's HASH part, reached by a
    // *constant* key (an `obj.field` access — the compiler lowers `.field` to a
    // `load_const <name>` + `get_index`, so the key ref is always a `konst`). The
    // value cell for a constant key is loop-invariant (stable across iterations
    // unless the map rehashes), so — like the array base pointer and the
    // `.ptr`/`.func` snapshots — it hoists to the native prologue (H1). A computed
    // string key (`t[expr]`) records as a non-`konst` ref and aborts (v1 scope).
    //
    /// `a` = table value ref, `b` = the key `konst` ref (an interned string) →
    /// the hash value-cell address descriptor. The hash analogue of `aref`:
    /// carries no usable `Value` (its operands are what `hload`/`hstore` read);
    /// native kind is a raw pointer (`Kind.href`, the re-resolved `getPtr` cell).
    /// Classified `.aref` in `tropt.kindOf` (same (a=table, b=key) operand shape).
    ///
    /// `aux` (doc 49) is one of three disjoint encodings, shared through
    /// `HrefAux` (never open-coded):
    ///   * `aux >= 0`  — entry-seed slab slot (invariant `slot_load` root).
    ///   * `aux == -1` — no seed, no slot: native resolves per iteration via
    ///     the `resolveHashCell` callout.
    ///   * `aux <= -2` — **hrefk** (`HrefAux.encode(slot, mask)`): the
    ///     observed live node slot + hash mask for a dynamic root; native
    ///     guards mask/live/key inline and uses the cell with NO callout.
    /// The tier-1a oracle ignores `aux` entirely (it re-resolves via
    /// `fieldPtr`), so all three run identically at tier-1a.
    href,
    /// `a` = `href` ref → load the full tagged `Value` from the cell. The hash
    /// analogue of `aload`: the oracle returns `Table.get(key)`; native loads the
    /// cell's tag+payload (a following consumer guard — `guard_int`/`guard_number`,
    /// exactly as for a `slot_load` — narrows it, and native declines a
    /// heap-valued field). Classified `.aload`.
    hload,
    /// `a` = `href` ref, `b` = value ref → store the value into the cell in place
    /// (`hash.getPtr(key).?.* = v`). The hash analogue of `astore`: present-key
    /// overwrite only (the recorder rejects an absent key — an insert could grow /
    /// rehash and dangle every hoisted cell — and a `nil` value, a delete). Follows
    /// the same C1 store-sink discipline as `astore` (deferred below every guard
    /// when it follows a load). Effectful; never DCE'd. Classified `.astore`.
    hstore,
    /// `a` = `href` ref → the hash-part structural-stability guard. Side-exits to
    /// tier-0 unless, for the `href`'s table: the recorded key is still **present**
    /// AND the hash part is structurally unchanged since the cell was resolved
    /// (`hash.size == aux`, the recorded population — native additionally pins the
    /// `metadata` pointer to catch a same-size realloc). Pinning `size` catches
    /// insert/delete/grow; pinning `metadata` (H1) catches realloc-grow — together
    /// they prove the hoisted cell pointer (re-resolved per entry, NEVER a
    /// serialized pointer) is still valid. `aux` = recorded `hash.count()` (a small
    /// count, not a PC — so NOT in `guardExitPc`, like `guard_lane`/`guard_fits`).
    /// The no-metatable / is-table half is owned by the `guard_table` emitted on
    /// the raw table ref just before `href`. Produces no value; never DCE'd
    /// (a `.guard`). Classified `.guard`.
    guard_hash,

    // ---- pure-builtin inlining (doc 12) ---------------------------------------
    //
    // A `recCall` to a native flagged `RecordedBuiltin` (e.g. `math.sqrt`) is inlined
    // as a dedicated leaf producer instead of aborting `.host_barrier`. The trace
    // bakes in "callee is this builtin"; `guard_builtin` re-proves that identity, and
    // the producer (`fsqrt`) computes the result directly from its float operand.
    //
    /// `a` = the callee value ref (a once-seeded loop-invariant upvalue/global),
    /// `aux` = `@intFromEnum(RecordedBuiltin)`. Side-exits to tier-0 unless the runtime
    /// callee is still a `.native` carrying exactly this `pure` tag — so a reassigned
    /// `sqrt` upvalue deopts on the same iteration in both the oracle and native.
    /// The callee is a once-seeded synthetic input, so the value is loop-invariant
    /// and the guard is a candidate for LICM (like `guard_func`); the current pass
    /// does NOT hoist guards (re-checking an invariant value each iteration is cheap
    /// — see `tropt`'s LICM note), so today it re-checks per iteration. Produces no
    /// value; never DCE'd. Classified `.guard`.
    guard_builtin,
    /// `a` = the float argument ref → the pure-builtin result. v1 is `sqrt` only:
    /// the oracle computes `Value.float(@sqrt(arg))` and native lowers to a single
    /// `sqrtsd` (both IEEE correctly-rounded, bit-identical under the default MXCSR).
    /// A leaf unary producer: it cannot itself side-exit — its operand's preceding
    /// `guard_float` pins the arg type. `ty` is always `.float`. Classified `.unary`
    /// (NOT a constant-folder input — see doc 12 / `tropt`).
    fsqrt,

    // ---- arithmetic right shift (`~>>`, mahina syntax extension) ----------------
    /// `a` = value ref, `b` = count ref → arithmetic (sign-extending) right shift,
    /// the `~>>` operator. The bitwise-group analogue of `shr`/`shl`: both operands
    /// guarded `.int` upstream, 64-bit width like the rest of mahina's integer
    /// bitwise set, oracle is `arith.sar`. Classified `.binary` (a pure two-int
    /// producer). Appended last so every prior op's wire ordinal stays stable
    /// (the traceser ordinal-pinning convention — NEW ops go at the enum end).
    sar,

    // ---- flattened-grid cell access (doc 14, Phase 8) -------------------------
    //
    // The mirror of `aref`/`aload`/`astore` for a table whose array part is a
    // **flattened grid** (`lane == .grid`): a contiguous row-major buffer of
    // `cap*stride` cells at the fixed-width `grid_elem` lane (i8/u8/i16/i32/i64;
    // f64 deferred), with a per-cell presence bitmap. Reached ONLY by a fused
    // `get_index2`/`set_index2` (`a[i][j]`) — the gate (doc 14 §Escape) keeps a
    // grid from ever materialising a bare `row_view`, so these are the only grid
    // accessors and the scalar `aref`/`aload`/`astore` (which go through the
    // grid-hostile `tbl.getInt`/`setInLane`) never touch one.
    //
    // A cell needs (table, row, col) = three refs, which won't fit one 16-byte
    // `IrInstr`, so the address is a **two-op chain**: `garow` pairs (table,row)
    // and `gcell` pairs (garow,col). `aux` on every op below is the `grid_elem`
    // `array.Lane` ordinal (a real fixed-width lane, so `nativegen.laneKind`/
    // `intLaneWidth` classify it exactly like a scalar int lane).
    //
    /// `a`=table value ref, `b`=row index ref → grid row descriptor; carries no
    /// usable `Value` (its operands are what `gcell` reads). Tier-1b materialises
    /// `row0 = row-1`. The grid analogue of `aref`; classified `.aref` in
    /// `tropt.kindOf` (same (a,b) operand shape). Bounds-checked by a `guard_bounds`
    /// (a grid's `len == rows`, so the existing `1<=index<=len` body is the row
    /// bound). Appended last so every prior op's wire ordinal stays stable.
    garow,
    /// `a`=`garow` ref, `b`=column index ref → the full grid cell descriptor.
    /// Tier-1b materialises the flat row-major index `flat = row0*stride + (col-1)`
    /// (the table is reached through `garow.a`, `stride` loaded live). Carries no
    /// usable `Value`. Classified `.aref`. Appended last.
    gcell,
    /// `a`=`gcell` ref → decode the addressed grid cell to a `Value`. Tier-1a runs
    /// the exact tier-0 reader `array.gridGet(row-1, col-1)` (byte-identical);
    /// tier-1b loads `data + flat*width` at the `grid_elem` width. `aux`=grid_elem,
    /// `ty`=observed scalar type. The grid analogue of `aload`; classified `.aload`.
    /// Appended last.
    gload,
    /// `a`=`gcell` ref, `b`=value ref → encode `b` into the addressed grid cell.
    /// Tier-1a runs `array.gridSet(row-1, col-1, v)`; tier-1b stores at the lane
    /// width and sets the presence bit. Behind a dominating `guard_fits` (value in
    /// `grid_elem`) and the cell's row/col bound guards. The recorder emits it only
    /// for an in-grid, in-bounds, in-lane store (a grow/widen aborts to tier-0), so
    /// it never reshapes/reallocs. Effectful (never DCE'd, an alias/CSE barrier).
    /// The grid analogue of `astore`; classified `.astore`. Appended last.
    gstore,
    /// `a`=table value ref, `aux`=grid_elem ordinal → the table's array part is
    /// still a grid at the recorded element lane (`lane == .grid && grid_elem ==
    /// aux`). The grid's deflation + element-widen guard: a bare access deflates the
    /// grid (lane flips off `.grid`) and `gridWidenElem` changes `grid_elem`; either
    /// side-exits to tier-0. Produces no value; never DCE'd. Classified `.guard`.
    /// `aux` is the recorded lane (semantic identity, like `guard_lane`). Appended last.
    guard_grid,
    /// `a`=table value ref, `aux`=recorded stride → the grid's column count is
    /// unchanged (`stride == aux`). Pins stride so `gcell`'s `row0*stride` math
    /// stays valid AND a `gridGrowStride` (which **reallocates** `data`/`present`)
    /// side-exits before any hoisted base pointer dangles. Produces no value; never
    /// DCE'd. Classified `.guard`; `aux` (the stride) is semantic identity. The
    /// recorder aborts if the live stride exceeds `i32` (absurd for a real grid).
    /// Appended last.
    guard_stride,
    /// `a`=`gcell` ref → the column index is in the grid's column extent
    /// (`1 <= col <= stride`). The column-dimension analogue of `guard_bounds`
    /// (which, on the `garow`, covers the row dimension). Reads `col` from `gcell.b`
    /// and the table through `gcell.a`→`garow.a`. Together with the row bound this
    /// proves the flat index lands in the correct cell (not merely `< cells`, which
    /// would alias across rows). Produces no value; never DCE'd. Classified `.guard`.
    /// Appended last.
    guard_gcol,
    /// `a`=`gcell` ref → the addressed grid cell is present (a hole reads as `nil`,
    /// which the narrow int path can't represent). The grid analogue of
    /// `guard_present` — but distinct because `guard_present`'s tier-1a body calls
    /// the scalar `tbl.getInt`, which asserts `lane != .grid`. Tier-1a checks
    /// `!array.gridGet(row-1,col-1).isNil()`; tier-1b `bt`s the presence bitmap at
    /// the flat index. Produces no value; never DCE'd. Classified `.guard`. Appended last.
    guard_gpresent,
    // ---- nested-loop trace linking (doc 15, Phase 2) --------------------------
    /// Terminal **link** to an inner root trace — the mahina analogue of LuaJIT's
    /// `LJ_TRLINK_ROOT`. Emitted *instead of* `.loop` to close a *continuation*
    /// trace (one anchored at a non-header exit pc, recording the outer body) when,
    /// going forward, it re-reaches an inner numeric-`for`'s `for_prep` whose loop
    /// header **already has a root trace**. The recorder records `for_prep`'s
    /// entry state (`R[a] = init`, `R[a+3] = init`) as the final hand-off snapshot,
    /// then this terminator hands control to the inner root anchored at `aux` (a
    /// bytecode pc in the *same* proto — replay-safe, never a pointer). Carries no
    /// operand refs: `a` is a `LinkKind` tag (doc 56 Phase 3), `b` is unused.
    /// Structurally a terminal exactly like `.loop`:
    /// exactly one, last in the trace, with the φ block immediately preceding it as
    /// the register hand-off snapshot.
    ///
    /// Phase 3 tier-1a flushes the snapshot and follows the link through
    /// `driveChain`; Phase 4 lowers it to a native-to-native chain. Appended last
    /// so every prior op's wire ordinal stays stable.
    link,

    // ---- builtin recording breadth (doc 23, arc A) ----------------------------
    /// `a`=table value ref, `b`=an `AlenProbe` (an immediate, not a ref) →
    /// the table's `#t` border via the exact fast case (doc 23 D3,
    /// `Table.lengthFast`): produces `max(asize − 1, 0)` (`.int`), side-exiting
    /// unless *hash.count == 0 ∧ the array lane is in the probe's class ∧
    /// (asize ≤ 1 ∨ slot asize−1 is present)* — under exactly those premises
    /// `Table.length()` returns `asize − 1` with no trim/hash search (key 0
    /// never participates, doc 18), so the fast case is exact, not
    /// approximate. "Present" is the probe: the presence bit of a scalar
    /// lane, a non-nil tag in the `.value` lane, a non-zero byte in the
    /// `.boolean` lane. A **guarded producer** like `int_of_float`: it stamps
    /// its exit PC in `aux` (see `emit`) and appears in
    /// `guardExitPc`/`isSideExitGuardOp`. The general border search (trailing
    /// holes, hash borders, grids) stays tier-0 behind the side-exit. Alias
    /// discipline is `aload`-like — never CSE'd/hoisted across stores. Pending
    /// SUNK stores are fine to record past (doc 24 D7): sunk stores are
    /// in-bounds-only (`asize` invariant) and never write nil, so presence
    /// only goes false→true in every lane, and `alen` side-exits with the
    /// stores un-executed — so a pre-flush read either matches the post-flush
    /// border or exits cleanly. Appended last (wire ordinal 57).
    alen,
    /// `a`=float operand ref → `sin(a)` (`.float`). A leaf pure producer like
    /// `fsqrt` — hoistable iff invariant, CSE'd, DCE'd if dead, deliberately
    /// NEVER constant-folded (no compile-time transcendental: fold-vs-runtime
    /// last-ulp divergence is exactly what the shared kernel exists to kill).
    /// All tiers evaluate it through the ONE `fmath.sinRuntime` body — tier-1a
    /// calls it, native calls out to the same pointer (doc 23 D4) — so the op
    /// is bit-identical everywhere by construction. Wire ordinal 58.
    fsin,
    /// `a`=float operand ref → `cos(a)` (`.float`). Exactly `fsin`'s contract
    /// with `fmath.cosRuntime`. Wire ordinal 59.
    fcos,

    // ---- deterministic on-trace allocation (doc 24, arc B) --------------------
    //
    // The first ops that ALLOCATE on trace: interned-string producers. Allocation
    // events are effects on the serialized id stream (`next_obj_id` is a
    // byte-compared keyframe field), so `.alloc`-kind ops are never DCE'd, never
    // hoisted, and never reordered across each other or across `guard_gc` — see
    // doc 24 D2/D4 and `tropt.kindOf`. Every allocating body is protected by ONE
    // `guard_gc` entry guard emitted before its first `.alloc` op.
    //
    /// `a`=proven-int operand ref → the interned decimal rendering of the int
    /// (`ty = .heap`, an interned `String`). All tiers run the ONE
    /// `stralloc.tostrIntRuntime` body (`io.writeValue` render + `Heap.intern`)
    /// — the exact pair tier-0's `bToString` composes — so the result is
    /// byte-identical everywhere by construction. `__tostring` is statically
    /// impossible (non-heap values carry no metatable). Fallible: on OOM the
    /// helper performed NO `Heap.link` (intern is transactional), the trace
    /// side-exits at the header, and tier-0's replay re-raises the same OOM at
    /// the same logical point (doc 24 D5). Wire ordinal 60.
    tostr_int,
    /// `a`=proven-float operand ref → the interned rendering of the float.
    /// Exactly `tostr_int`'s contract over `Value.float`. Wire ordinal 61.
    tostr_num,
    /// `a`=proven-string ref → `#s` (`.int`): the string's cached `cp_len`
    /// (code points, NOT bytes — the `#s` semantic, distinct from `rawlen`).
    /// A pure leaf producer (allocates nothing): CSE/DCE fine, deliberately
    /// never constant-folded (its operand is never a konst in an honest trace —
    /// the recorder folds `#` of a konst string directly). Wire ordinal 62.
    slen,
    /// `a`=value ref → the value is a heap string. Pins an *observed* string
    /// operand (a loaded slot) where the producer doesn't already prove it
    /// (`tostr_*`/future snew-class results are proven by construction and skip
    /// this). Produces no value; never DCE'd. Classified `.guard`; carries no
    /// `aux` (NOT exit-PC-chaining — like `guard_table`, and like it a member
    /// of `isSideExitGuardOp`: doc 85 §5.2). Wire ordinal 63.
    guard_string,
    /// The doc 24 D3 allocation-budget entry guard; `aux` = the trace's static
    /// allocation bound `A` (each `.alloc` op performs at most one `Heap.link` —
    /// the D5 audit rule). Passes ⇔ `!gc_stress ∧ object_count + A < next_gc`
    /// (saturating): passing makes a mid-burst collection arithmetically
    /// impossible in every mode, so loop-header re-entry deopt stays sound and
    /// the tier-0 id stream is reproduced exactly (D2). Failing exits at the
    /// coherent loop header with ZERO allocations performed this iteration.
    /// Emitted ONCE per allocating body, before its first `.alloc` op; `aux` is
    /// stamped by `commit()`. Deliberately NOT in `guardExitPc` /
    /// `isSideExitGuardOp` (`aux` is a bound, not a PC): every exit-PC-keyed
    /// consumer — side-trace hotguard counting, exit chaining, Option-A
    /// headroom — therefore ignores it, which is exactly the doc 24 D3 chaining
    /// discipline (a side trace anchored at a budget failure would just be the
    /// same loop again). Produces no value; never DCE'd/deduped/hoisted.
    /// Wire ordinal 64.
    guard_gc,
    /// The snew class (doc 24 D4, c3): allocating string TRANSFORMS. Each is a
    /// callout to the ONE heap-only core in `stdlib/string.zig`
    /// (`subCore`/`reverseCore`/`char1Core`/`rep2Core`) that tier-0's natives
    /// wrap — bytes, interned object, and allocation count are tier-identical
    /// by construction. All are `.alloc` roots (never DCE'd/hoisted/reordered)
    /// and — unlike `tostr_*` — NEVER CSE'd (codex #8: they allocate host
    /// scratch before interning; eliding a repeat would remove a fallible
    /// operation tier-0 performs). On OOM no `Heap.link` happened (scratch
    /// fails first; intern is transactional): side-exit, tier-0 replays.
    ///
    /// `ssub`: `string.sub(s, i, j)` — `a` = proven-string ref, `b` = start
    /// (proven-int) ref, and **`aux` = the end (proven-int) ref** — the third
    /// operand rides `aux` as a Ref (codex #4: `IrInstr` has no third operand
    /// field; `assertWellFormed` pins it). A 2-arg `sub` records `aux` as a
    /// konst −1 (the tier-0 default). Clamping semantics — never errors.
    /// `ty = .heap`. Wire ordinal 65.
    ssub,
    /// `srev`: `string.reverse(s)` — `a` = proven-string ref, `ty = .heap`.
    /// Wire ordinal 66.
    srev,
    /// `schar1`: 1-argument `string.char(c)` — `a` = proven-int ref,
    /// `ty = .heap`. The variadic shape stays a recording abort (no operand
    /// vector encoding). An out-of-range `c` (tier-0 would raise) side-exits
    /// with no allocation; tier-0's replay raises the located error.
    /// Wire ordinal 67.
    schar1,
    /// `srep2`: 2-argument `string.rep(s, n)` — `a` = proven-string ref,
    /// `b` = proven-int count ref, `ty = .heap`. The separator shape aborts
    /// (pinned arity, codex #4). `n <= 0` interns the empty string; a
    /// pathological `n` OOMs in scratch (before any link) and side-exits.
    /// Wire ordinal 68.
    srep2,
    /// `supper`: `string.upper(s)` (doc 26) — `a` = proven-string ref,
    /// `ty = .heap`. Snew class: full Unicode simple case mapping through the
    /// ONE shared `caseCore`, heap-only on trace (the Unicode-version pin is a
    /// committed-trace invariant, doc 26 D1 — a trace containing this op sets
    /// `Trace.requires_unicode_pin`). Scratch OOM → null → side-exit before
    /// any link. Wire ordinal 69.
    supper,
    /// `slower`: `string.lower(s)`, ditto `supper`. Wire ordinal 70.
    slower,
    /// `scp`: single-result `string.codepoint(s, i, j)` (doc 26 D3) —
    /// `a` = proven-string ref, `b` = start ref, `aux` = end ref (the ssub
    /// three-operand encoding; **`aux` is an operand ref, NEVER a PC** — this
    /// op must stay out of `guardExitPc`-class accessors), `ty = .int`. PURE
    /// and non-allocating (kind `.pure3`): full `posRelat` wrap + clamp via
    /// the shared `codepointCore`; an empty range side-exits (tier-0 replays
    /// to nil). Wire ordinal 71.
    scp,

    // ---- doc 30: pattern-engine + string→number callouts ----
    //
    // The match ops write the per-VM `Heap.match_scratch`; the projection ops
    // read it. Every failure crosses the shim ABI as a negative status
    // (`stdlib/string.zig` `MatchStatus`, doc 30 M03) and side-exits as an
    // ORDINARY unchainable header-replay exit — none of these ops join
    // `guardExitPc`/`isSideExitGuardOp` (their `aux` is an operand or an
    // immediate, NEVER a PC — doc 30 M02, pinned by the accessor tests).

    /// `sfindp`: plain-substring `string.find` (the no-specials bypass) —
    /// `a` = proven-string subject, `b` = init ref, `aux` = pattern ref (the
    /// scp/ssub ternary encoding). `ty = .int`: the matched 1-based char
    /// index (>= 1); negative → side-exit. The END index is recorder
    /// arithmetic (`start + cpLen(pat) − 1`, konst-folded), not a result.
    /// PURE (`.pure3`), heap-free, no scratch. Wire ordinal 72.
    sfindp,
    /// `smatch`: pattern locate + scratch fill (find/match flavor) —
    /// `a` = proven-string subject, `b` = init ref, `aux` = pattern ref.
    /// `ty = .int`: the status channel (0 = matched, projections may read
    /// scratch; negative → side-exit). Side-effecting producer
    /// (`.scratch3`): never DCE'd/CSE'd/hoisted/folded/reordered — the
    /// scratch write is the projections' data source. Wire ordinal 73.
    smatch,
    /// `sgmatch` (doc 30 §6): ONE composite gmatch-iterator step —
    /// `a` = state-table ref, `b` unused, `aux` = **konst-pool id of the
    /// record-time pattern** (an IMMEDIATE, never walked as a ref —
    /// `.scratch1k`). The shim verifies the pattern identity and the B03
    /// slot-3 layout, then locates from the stored pos READ-ONLY (the pos
    /// advance is `sgm_setpos`) and fills scratch incl. `slot_next_pos`.
    /// `ty = .int` status. Wire ordinal 74.
    sgmatch,
    /// `scap_int`: non-allocating scratch projection — `a` = the match op's
    /// ref (data dependence), `b` = SLOT IMMEDIATE (never remapped).
    /// `ty = .int`. Native lowering is a direct load from a baked absolute
    /// scratch address; no call, no exit path; requires the heap context
    /// (doc 30 M05). Kind `.proj`: DCE'd when unused, never CSE'd/hoisted.
    /// Wire ordinal 75.
    scap_int,
    /// `scap_str`: allocating scratch projection — `a` = match ref, `b` =
    /// slot immediate, `ty = .heap`: interns the span (≤1 link; null=OOM →
    /// side-exit, the snew protocol). Kind `.alloc_proj` (round-2 M02): an
    /// alloc ROOT (a dead one is still executed — the id stream is the
    /// observable, doc 24:140) with `.proj` operand shape. Emitted for
    /// EVERY string capture tier-0 materializes, in capture order,
    /// regardless of the caller's result window (doc 30 B02).
    /// Wire ordinal 76.
    scap_str,
    /// `str2num_i`: `tonumber(string)`, int direction — `a` = proven-string
    /// ref, `ty = .int`. The shim returns `{status, value}` (rax:rdx); a
    /// status ≠ int (nil or float) side-exits (kind honesty). Unary pure
    /// producer: DCE admitted (removing a dead parse removes only its
    /// kind-honesty exit — sound), CSE/LICM excluded fail-closed.
    /// Wire ordinal 77.
    str2num_i,
    /// `str2num_f`: ditto, float direction. `ty = .float`. Wire ordinal 78.
    str2num_f,
    /// `sgm_setpos` (doc 30 §6): the gmatch cursor commit — `a` = state ref,
    /// `b` = new-pos ref. A DEFERRED STORE on the docs-07/08 sinking
    /// discipline: sunk below every guard of the iteration, just before
    /// `.loop`, so any exit replays tier-0 against the UN-advanced pos and
    /// reproduces the same token (round-2 B01). Writes the int payload into
    /// the B03-verified `.value`-lane array cell; the shim re-verifies and a
    /// layout change side-exits (defensive; unreachable under the recorder's
    /// pins). Never DCE'd, never reordered. Wire ordinal 79.
    sgm_setpos,
    /// `guard_sid` (doc 30 §2a): the interned-identity pin for an OBSERVED
    /// (non-konst) find/match pattern — `a` = string ref (a dominating
    /// string proof is required — `guard_string` or a proven producer),
    /// `aux` = **konst-pool id** of the expected string (never a raw
    /// pointer; the native emitter resolves the konst to its address at
    /// compile time). Equal bytes ⇔ same object within a heap, so identity
    /// is a pointer compare. `aux` IS semantic identity → joins
    /// `guardKeyAux` (round-2 M01). NOT in `guardExitPc` /
    /// `isSideExitGuardOp` (aux is a konst id, not a PC). Wire ordinal 80.
    guard_sid,

    // -- rounding builtins (float→int); extends doc 23's recorded-builtin set.

    /// `math.floor(x)`: `@floor` + convert to `i64`. Operand: a proven
    /// numeric ref (float or int — an int operand is promoted to float).
    /// Result type: `.int`. Side-exits on out-of-range / NaN / inf (tier-0
    /// replays and raises TypeError). Wire ordinal 81.
    ffloor,
    /// `math.ceil(x)`: `@ceil` + convert to `i64`. Same contract as `ffloor`.
    /// Wire ordinal 82.
    fceil,

    // ---- closed-cell upvalue access (doc 43 P5) -------------------------------
    //
    // The mirror of `href`/`hload`/`hstore` for a CLOSED upvalue cell's owned
    // `Value` slot. The entry seeder resolves `&cell.loc.closed` (a `*Value`,
    // never serialized) into the synthetic slab slot `uref.aux`, after proving
    // the cell CLOSED and every access path of the alias class agreeing on one
    // cell (`InputSeed.kind == .upvalue_cell`); a failed resolution DECLINES the
    // whole entry to tier-0 (`.next_candidate`) — there are no operands to
    // re-derive the cell from, so no tier-1a downgrade exists (unlike
    // `hash_cell`). A closed cell can never re-open and the GC is non-moving,
    // so the pointer is stable for the episode with NO per-iteration
    // structural guard (the `guard_hash` analogue is unnecessary).
    //
    /// `aux` = the synthetic slab slot holding the seeded `*Value` cell pointer
    /// (tagged `.int` so a GC scan of the dead scratch never mistakes it for a
    /// header). One `uref` per alias class — the recorder keys classes on the
    /// OBSERVED `*Upvalue` at record time. Carries no usable guest `Value`
    /// (tier-1a logs nil, like `href` — a raw pointer must never enter the exec
    /// log). Classified `.aref` (memory token, canonical-to-self); native kind
    /// is the seeded cell pointer (`Kind.href`). Wire ordinal 83.
    uref,
    /// `a` = `uref` ref → load the cell's tagged `Value`, fused tag exit per the
    /// recorded `ty` (int/float/bool — v1 routes only scalar-observed reads
    /// through cells). The `hload` twin: tier-1a tag-checks before logging;
    /// native `cmp byte [cell], TAG_*` + payload load. Classified `.aload`
    /// (never folded/CSE'd across the store class). Wire ordinal 84.
    uload,
    /// `a` = `uref` ref, `b` = value ref → overwrite the closed cell's `Value`
    /// in place (tag + payload). SCALAR values only in v1 (int/float/bool —
    /// recorder-enforced), which sidesteps the native write-barrier ABI (the
    /// barrier is only meaningful for heap values; today it is a no-op
    /// everywhere). Follows the C1 store-sink discipline of `hstore` (deferred
    /// below every guard when the trace has a prior heap load). Effectful;
    /// never DCE'd. Classified `.astore`. Wire ordinal 85.
    ustore,

    // ---- one-shot trace terminator (doc 44 P0) --------------------------------

    /// Terminator of a HEAD-anchored (function-entry) trace — the one-shot
    /// shape: the trace covers the body up to (never including) a depth-0
    /// `ret` or a depth-0 direct self-`call`, then hands back to tier-0,
    /// which resumes AT that instruction and executes it exactly once.
    /// `a` = `TerminalKind` ordinal (`trace_code.TerminalKind`:
    /// return_interp / self_call_interp); `aux` = the real resume bytecode
    /// pc; `b` = the dynamic `all_results` window's end + 1 in anchor
    /// registers when the terminal instruction reads one (resolved at
    /// record time from the multret shadow; the consumers publish it as
    /// `reg_top`), else 0. No IR operands; like `.loop`/`.link` it must be the last
    /// instruction, and only kind-`.head` traces may carry it
    /// (`assertWellFormed`). A SUCCESSFUL terminal exit is NOT a side
    /// exit: it publishes end-of-trace state (sunk stores flushed exactly
    /// once — the terminator never ran in-trace, so C1 idempotence holds)
    /// and bypasses guard-hotness/side-trace/chaining accounting entirely
    /// (doc 44 D5). Guard FAILURES in a head trace deopt to the
    /// function-entry snapshot at pc 0, never to the terminal. Wire
    /// ordinal 86.
    terminal,

    /// Runtime raw lookup must be nil. `a` = table, `b` = integer or constant
    /// string key. Memory-dependent, non-CSE guard; checks metatable absence
    /// too. Covers packed holes and hash-resident keys, not just array bounds.
    guard_absent,

    /// Doc 45 D3: identity-bearing table allocation — `local t = {}` in a
    /// PRECISE recording. No operands; produces heap/table; routes through
    /// `emitAlloc` (one GC ID against the body's `guard_gc` budget). An
    /// ordered effect root: never CSE'd, DCE'd, hoisted or sunk, and only
    /// legal in an `inline_effects` trace (its OOM outcome needs the
    /// per-bytecode snapshot + `.raise` contract — entry replay
    /// would re-consume an object ID). `aux` holds the bytecode constructor’s
    /// u16 hash reservation. Calls `tnewSized` for a nonzero reservation or
    /// `tnew` otherwise, exactly once (D5); on OOM the executor restores
    /// the op's snapshot and exits `.raise` — never an ordinary
    /// deopt, never a retry. Wire ordinal 88.
    tnew,
    /// Doc 45 D3: general constructor store (`t[k] = v` on non-grid,
    /// metatable-free tables) — RESERVED at wire ordinal 89 per the doc's
    /// numbering; semantics land with the effect-ordering increment. Until
    /// then nothing emits it and every executor/prover rejects it. `a` =
    /// table, `b` = key, `aux` = value ref; produces no value.
    tset,

    // ---- doc 57: value-specialized primitive pins (LuaJIT's typed SLOAD) ----
    //
    // `a` = value ref → the value is EXACTLY the primitive the opcode names
    // (tag `nil`; or tag `boolean` with payload 0 / 1). Produces nothing; the
    // recorder reads a konst of that value for every later use of `a`, so
    // `if flag`/`not flag`/`flag == true` fold away. Unlike `guard_true`/
    // `guard_false` (truthiness), these pin the value: a table where `true`
    // was seen fails. Stamp the recording pc in `aux` like the other type
    // guards. Wire ordinals 90–92.
    guard_is_nil,
    guard_is_false,
    guard_is_true,

    // ---- doc 63 §5.1: host calls from a precise trace ----
    //
    // For a call at bytecode B the recorder emits exactly
    // `guard_native, call_host, guard_host_epoch, host_result × nwanted`,
    // nothing in between. Precise traces only. Declared in Phase 2a so
    // finalize can check the coherent-snapshot placement rule (§5.2);
    // nothing records them yet, and both executors refuse them until
    // Phase 2c (tier-1a) and Phase 3 (native). Wire ordinals 93–96.

    /// `a` = callee ref, `aux` = const index of the `Native`. Passes when the
    /// callee is exactly that native and its `disturbs` count is below the
    /// threshold. `snap` = S_B, the boundary record at B, which the
    /// preflush applies on a pass (§5.5).
    guard_native,
    /// `a` = index into `TraceCode.host_sites`. Calls the host function once.
    /// An ordered effect root. `snap` = C_B, the coherent failure snapshot.
    call_host,
    /// `a` = site index, `aux` = A_rem. Exits when the epoch moved or the
    /// remaining allocation budget is spent. `snap` = C_B1, coherent.
    guard_host_epoch,
    /// `a` = site index, `aux` = result index; `ty` is the observed type.
    /// Checks the result's tag, then loads it. `snap` = C_B1, coherent.
    host_result,

    // ---- numeric-for step direction (LuaJIT `rec_for_check`) ----
    //
    // `a` = the step ref (a guarded int or float). Produces nothing.
    // `guard_step_up` passes iff `0 < step`, the direction tier-0's
    // `for_loop` counts upward in (`arith.forStepAscending`, Lua 5.4's test);
    // `guard_step_down` passes otherwise (a NaN step included). The
    // recorder bakes the loop test's direction
    // (`le(next, limit)` or `le(limit, next)`) into the trace, so a
    // non-constant step needs its sign pinned: a later entry whose step
    // has the other sign side-exits instead of running the wrong test.
    // Deliberately not `lt` + `guard_true`/`guard_false`: every loop-test
    // classifier reads a truthiness guard sourced at the anchor's
    // `for_loop` as the loop test, whose exit resumes after the loop.
    // Like `int_of_float` it stamps its recording pc in `aux` and is a
    // hoistable side exit (`tropt` kind `.cvt`), so it runs once per entry.
    // Wire ordinals 97–98.
    guard_step_up,
    guard_step_down,

    // ---- numeric-for overflow (LuaJIT `rec_for_check`'s ADDOV) ----
    //
    // `a` = a bound ref (int or float), `b` = the int step ref. Produces
    // nothing. Passes iff `forNoOverflow`: no int index the loop test admits
    // against `a` overflows when stepped. tier-0's `for_loop` stops an int
    // loop whose add overflows; a trace's `add` wraps, so an int loop's
    // `for_loop` carries this guard ahead of its add. The recorder puts the
    // limit in `a`, which is loop-invariant, so LICM hoists the guard to once
    // per entry. Only when that fails at record time (a limit within one step
    // of the int range's end, e.g. `math.maxinteger`) does it guard the index
    // instead, per iteration. Stamps its recording pc in `aux` and is `tropt`
    // kind `.cvt`, like `guard_step_*`. Wire ordinal 99.
    guard_for_nov,

    // ---- doc 63 §5.10.7: a loop-carried bool copy ----
    //
    // `a` = value ref → the value is a boolean, either one. Produces nothing.
    // The type-only counterpart of the doc 57 pins: a carried copy changes
    // value from iteration to iteration (`a, b = b, i % 3 == 0`), so a pin
    // would fail on every change, and native carries the copy as a `.bool`
    // φ instead. Stamps its recording pc in `aux` like the other type guards.
    // Wire ordinal 100.
    guard_bool,
    /// `sjpart` (doc 82 §5): keep part `b` (a konst-int index) of a template
    /// join — `a` = the part's proven-string ref, `ty = .heap`, the result IS
    /// that string. Snew-class shape (a callout; kind `.alloc`: never DCE'd,
    /// CSE'd or reordered, so the parts reach `Heap.join_parts` in order),
    /// though it links nothing. Wire ordinal 101.
    sjpart,
    /// `sjoin` (doc 82 §5): intern the template's `b` (a konst int) parts,
    /// which the preceding `sjpart` ops stored — `a` = the last part's result
    /// (the data dependence). `ty = .heap`. At most one `Heap.link`, through
    /// the ONE `Heap.internJoin` tier-0's `interp` also uses; the id stream
    /// is therefore tier-0's. Wire ordinal 102.
    sjoin,
    // Wire ordinal 103 (the old template handler guard) is retired.
    /// `load_meta` (doc 77 §5.1): `a` = a guarded table ref; the result is
    /// that table's metatable, `ty = .heap`. Side-exits at the load when the
    /// table has none (a fused producer exit, like `hload`'s tag check), so
    /// its result is always a table and the native `.heap` home never holds
    /// nil. The field's only writer is `setmetatable`, which no trace calls
    /// (doc 77 §4.2). A memory load (tropt's `.aload` class) and a heap read
    /// for the store-after-load rule. Wire ordinal 104.
    load_meta = 104,
    /// `uvload` (doc 77 §6.6): an inlined callee's upvalue, read through the
    /// closure the trace holds. `a` = the callee ref (a closure, its proto
    /// pinned by a `guard_func`, so the cell index is in range); `aux` =
    /// `UvloadAux` (the cell index and the anchor's register count); `ty` =
    /// the observed type. Loads `closure.upvalue(index)`'s value through the
    /// cell's tag and payload pointers, so an open cell (the value in a
    /// stack slot) and a closed one read alike, and nothing about the cell
    /// is baked or seeded. Two fused exits: the value's tag is not `ty`'s
    /// (the typed-load tag exit), or the cell's payload pointer lies in the
    /// anchor's register window, whose slots the trace keeps in registers
    /// and writes back only at exit (doc 53's alias, which this op cannot
    /// read). A memory load (tropt's `.aload` class): a `ustore` to a shared
    /// cell changes it. Wire ordinal 105.
    uvload,
    /// `guard_uvslot` (doc 77 §6.6): an inlined callee's upvalue cell is open
    /// over anchor slot `UvslotAux.slot`. `a` = the callee ref (a closure,
    /// its proto pinned by a `guard_func`); `aux` = `UvslotAux`. Exits unless
    /// `closure.upvalue(index)`'s payload pointer is that slot of the running
    /// anchor activation. While it holds, the cell IS the slot, so the
    /// recorder reads it as the slot's SSA value (doc 53's alias, for a
    /// callee the trace computed and so cannot validate at entry). Depends
    /// only on where the cell lives, which no trace op changes, so it hoists
    /// with its closure. Produces no value. Wire ordinal 106.
    guard_uvslot,
    // ---- pure numeric leaf builtins: abs / min / max (wire ordinals 107–112) ----
    /// `math.abs(int)`: `if (a < 0) 0 -% a else a` (wrapping on `mininteger`).
    iabs,
    /// `math.abs(float)`: `@abs(a)` (clears IEEE-754 sign bit).
    fabs,
    /// `math.min(int, int)`: `if (b < a) b else a`.
    imin,
    /// `math.max(int, int)`: `if (b > a) b else a`.
    imax,
    /// `math.min(float, float)`: `if (b < a) b else a` (ties/NaN keep `a`, matches `minsd b, a`).
    fmin,
    /// `math.max(float, float)`: `if (b > a) b else a` (ties/NaN keep `a`, matches `maxsd b, a`).
    fmax,
    // ---- remaining pure math builtins (wire ordinals 113–121) ----
    /// `math.exp(x)` — unary float callout (`fmath.expRuntime`). Wire ordinal 113.
    fexp,
    /// `math.log(x)` — unary float callout (`fmath.logRuntime`). Wire ordinal 114.
    flog,
    /// `math.log(x, base)` — binary float callout (`fmath.logBaseRuntime`). Wire ordinal 115.
    flogb,
    /// `math.tan(x)` — unary float callout (`fmath.tanRuntime`). Wire ordinal 116.
    ftan,
    /// `math.asin(x)` — unary float callout (`fmath.asinRuntime`). Wire ordinal 117.
    fasin,
    /// `math.acos(x)` — unary float callout (`fmath.acosRuntime`). Wire ordinal 118.
    facos,
    /// `math.atan(y, x)` — binary float callout (`fmath.atan2Runtime`). Wire ordinal 119.
    fatan2,
    /// `math.fmod(x, y)` — C truncated remainder: int (`@rem`, exits on y==0) or float (`fmath.remRuntime`). Wire ordinal 120.
    rem,
    /// `math.ult(m, n)` — unsigned 64-bit integer `<` → `.boolean`. Wire ordinal 121.
    ult,
    /// `math.modf(x)` integral part — unary float callout (`fmath.truncRuntime`). Wire ordinal 122.
    ftrunc,
    /// `math.modf(x)` fractional part — unary float callout (`fmath.modfFracRuntime`). Wire ordinal 123.
    fmodf_frac,
    /// `table.isfrozen(t)` — `a` = guarded table ref → `.boolean` (`GcFlags.readonly`). Wire ordinal 124.
    tis_frozen,
    /// `@codes_iter` step — `a` = string, `b` = byte offset → packed `(len<<32)|cp` int; exits on `-1` (EOF). Wire ordinal 125.
    scodes_step,
    /// Stage `(lo, hi)` bounds into `heap.join_parts[0..2]` for `tconcat` (`aux` = mode 1 or 2) → mode int. Wire ordinal 126.
    tbounds,
    /// `table.concat` — `a` = table, `b` = sep string (or `a` for `""`), `aux` = mode ref (`0` / `tbounds`) → string (alloc). Wire ordinal 127.
    tconcat,
    /// `string.gsub(s, pat, repl)` — `a` = subject, `b` = pattern, `aux` = repl (string or table) → string (alloc); count in `match_scratch[0]`. Wire ordinal 128.
    sgsub,
    /// Stage argument `a` into `heap.fmt_args[b]` (`b` = immediate slot `0..fmt_max-1`) for `sfmt`. Produces no value. Wire ordinal 129.
    sfmt_arg,
    /// `string.format(fmt, ...)` — `a` = fmt string, `b` = nargs int ref → string (alloc). Wire ordinal 130.
    sfmt,
    /// `next(t, ctrl)` step — `a` = table, `b` = ctrl, `aux` = 0 (expect entry → `*const [2]Value` / `.href`) or 1 (expect EOF → `.none`). Wire ordinal 131.
    tnext,
    /// Typed load from a `tnext` pair pointer — `a` = `tnext` ref (`.href`), `b` = 0 (key) or 1 (val), `ty` = expected type. Wire ordinal 132.
    kvload,
    /// `table.clone(t)` — precise-only shallow table clone (`a` = guarded non-grid table, `ty` = `.heap`). Wire ordinal 133.
    tclone,
    /// `table.freeze(t)` — precise-only readonly mark (`a` = guarded writable non-grid table, produces no value). Wire ordinal 134.
    tfreeze,
    /// `table.insert(t, [pos,] v)` — precise-only array insert (`a` = table, `b` = pos int or `a` for append, `aux` = val ref). Wire ordinal 135.
    tinsert,
    /// `table.remove(t[, pos])` — precise-only array remove (`a` = table, `b` = pos int or `a` for tail, `aux` = expect_spec). Wire ordinal 136.
    tremove,
    /// `table.move(a1, f, e, tpos[, a2])` — precise-only range move (`a` = src table, `b` = dst table, `aux` = tpos int ref; `(f, e)` staged via `tbounds`). Wire ordinal 137.
    tmove,
    /// `table.sort(t)` — precise-only default-comparator heapsort (`a` = table). Wire ordinal 138.
    tsort,
    /// `a .. b` string/number concatenation (`a`, `b` = string/int/float → string, alloc). Wire ordinal 139.
    sconcat,
    /// `setmetatable(t, mt)` — precise-only metatable store (`a` = guarded writable table, `b` = table or nil). Wire ordinal 140.
    tsetmt,
    /// `string.encode(s)` — precise-only UTF-8 bytes (`a` = string → bytes, alloc). Wire ordinal 141.
    sencode,
    /// `string.decode(t)` — validate bytes and intern UTF-8 string (`a` = bytes → string, alloc; `aux` = 0 strict, 1 replace). Wire ordinal 142.
    sdecode,
    /// General `#t` / `rawlen(t)` via `Table.length()` (`a` = guarded table → `.int`). Total: handles trailing nils, non-empty hash borders, and grids without side-exiting. Wire ordinal 143.
    tlen,
    /// The frame-room guard before an inlined frame push (doc 89 §6.12):
    /// tier 0's `pushFrame` raises `StackOverflow` when the call depth or the
    /// register slab is full, and an inlined call pushes no frame, so the
    /// trace checks the same walls first. Operand-free; `aux` = `RoomAux`
    /// (the frames tier 0 would hold past the trace's entry depth once this
    /// push is made, one per inlined push, and the end of the callee's
    /// window relative to the entry base). Passes ⇔
    /// `vm.depth + frames <= max_call_depth` and `base + extent <=
    /// regCapacity()`. Emitted before the push, ahead of any of the call's
    /// effects. Both quantities are fixed for an episode (no trace op moves
    /// the depth or the base inside one), so a loop trace's LICM hoists it
    /// to the preheader: a failure there is an entry exit at the anchor,
    /// and tier 0 then makes the call and raises at it. In a one-shot trace
    /// it stays where it was emitted. Not a side-trace guard (no exit
    /// PC: a side trace at a full stack would only exit again), like
    /// `guard_gc`. Produces no value. Wire ordinal 144.
    guard_room,
    /// Positional constructor run store (`set_list`, doc 72): `a` = table,
    /// `b` = count `1..gc.stage_max` (staged in `heap.fmt_args[0..b]`),
    /// `aux` = 1-based start key `k0 >= 1`. Calls `table_runtime.tsetRun`. Wire ordinal 145.
    tset_run,
    /// Doc 94: pin the bytes subtype of heap operand a.
    guard_bytes,
    /// Fixed byte length of guarded a.
    blen,
    /// Integer byte at guarded a, 1-based index b; exits on bounds miss.
    bload,
    /// Precise ordered mutation: a[b] = ref(aux); checks bounds and u8 first.
    bstore,
};

/// `guard_room`'s `aux` (doc 89 §6.12): the frames pushed past the trace's
/// entry depth once the guarded push is made (low byte), and the callee
/// window's end in slots above the entry base (the high 23 bits; 0 when the
/// window ends at or below it).
pub const RoomAux = struct {
    frames: u8,
    extent: u23,

    pub fn encode(self: RoomAux) i32 {
        return @as(i32, self.extent) << 8 | self.frames;
    }

    pub fn decode(aux: i32) RoomAux {
        const bits: u32 = @bitCast(aux);
        return .{ .frames = @truncate(bits), .extent = @intCast(bits >> 8) };
    }

    /// The predicate every tier implements: the push fits when the depth
    /// `frames` more frames reach and the window's end both stay within
    /// tier 0's walls. `depth_left` = `max_call_depth - vm.depth`,
    /// `slots_left` = `regCapacity() - base` (both from the entry state).
    pub fn fits(self: RoomAux, depth_left: u32, slots_left: usize) bool {
        return self.frames <= depth_left and self.extent <= slots_left;
    }
};

test "RoomAux round-trips and fits at the walls" {
    const x: RoomAux = .{ .frames = 0xff, .extent = 0x7fffff };
    try std.testing.expectEqual(x, RoomAux.decode(x.encode()));
    try std.testing.expect(x.encode() > 0);
    const r: RoomAux = .{ .frames = 2, .extent = 40 };
    try std.testing.expect(r.fits(2, 40));
    try std.testing.expect(!r.fits(1, 40));
    try std.testing.expect(!r.fits(2, 39));
}

/// Doc 63 §5.1: one host call site of a precise trace, indexed by
/// `call_host`/`guard_host_epoch`/`host_result`'s `a`. Read-only at run time.
pub const HostCallSite = struct {
    /// Callee register; results land at `a ..`.
    a: u16,
    nargs: u16,
    nwanted: u16,
    /// The call's bytecode, B. Its boundary record S_B, which the preflush
    /// applies before the call (§5.5), is the one the site's `guard_native`
    /// names.
    b_pc: u32,
};

/// Doc 63 §5.2: the ops that may reference a coherent snapshot.
pub fn isHostCoherentOp(op: IrOp) bool {
    return switch (op) {
        .call_host, .guard_host_epoch, .host_result => true,
        else => false,
    };
}

/// Doc 57: the primitive a `guard_is_*` pins, or null for any other op.
pub fn primPinValue(op: IrOp) ?value_mod.Value {
    return switch (op) {
        .guard_is_nil => value_mod.Value.nil(),
        .guard_is_false => value_mod.Value.boolean(false),
        .guard_is_true => value_mod.Value.boolean(true),
        else => null,
    };
}

/// Doc 57: the `guard_is_*` that pins `v`, or null when `v` is not nil/bool.
pub fn primPinOp(v: value_mod.Value) ?IrOp {
    return switch (v.tag) {
        .nil => .guard_is_nil,
        .boolean => if (v.asBool()) .guard_is_true else .guard_is_false,
        else => null,
    };
}

/// Doc 57: `v` is exactly the primitive `op` pins (strict: tag, and for a bool
/// the payload). The one predicate every tier's `guard_is_*` check uses.
pub fn primPinPasses(op: IrOp, v: value_mod.Value) bool {
    return switch (op) {
        .guard_is_nil => v.isNil(),
        .guard_is_false => v.isBool() and !v.asBool(),
        .guard_is_true => v.isBool() and v.asBool(),
        else => unreachable,
    };
}

/// The `guard_step_*` that pins `step`'s direction.
pub fn stepGuardOp(step: value_mod.Value) IrOp {
    return if (arith.forStepAscending(step)) .guard_step_up else .guard_step_down;
}

/// `guard_for_nov`'s predicate, which every tier implements: an int index
/// that passes the loop test against `bound` can be stepped by `step`
/// without overflowing. An int `bound` admits indices up to itself (down to
/// it, counting down), so that is `bound + step` not overflowing. A float
/// `bound` admits up to `floor(bound)` (down to `ceil(bound)`): past the int
/// range on the side the loop counts toward, it fails; past the other side,
/// or NaN, it admits no index and passes. LICM may hoist the guard above its
/// operands' type guards, so a non-int step or non-number bound fails.
pub fn forNoOverflow(bound: value_mod.Value, step: value_mod.Value) bool {
    if (!step.isInt()) return false;
    const s = step.asInt();
    if (bound.isInt()) return @addWithOverflow(bound.asInt(), s)[1] == 0;
    if (!bound.isFloat()) return false;
    const f = bound.asFloat();
    if (std.math.isNan(f)) return true;
    const up = s > 0;
    const last = if (up) @floor(f) else @ceil(f);
    if (last >= 0x1p63) return !up;
    if (last < -0x1p63) return up;
    return @addWithOverflow(@as(i64, @intFromFloat(last)), s)[1] == 0;
}

/// `step` has the direction `op` pins. The one predicate every tier's
/// `guard_step_*` check implements. LICM hoists the guard above the step's
/// own type guard, so a non-number (which tier-0's `for_prep` never lets
/// through) fails rather than being read as a float.
pub fn stepGuardPasses(op: IrOp, step: value_mod.Value) bool {
    if (!step.isNumber()) return false;
    return switch (op) {
        .guard_step_up => arith.forStepAscending(step),
        .guard_step_down => !arith.forStepAscending(step),
        else => unreachable,
    };
}

/// Doc 56 Phase 3: what a `.link` terminal's hand-off means (rides
/// `link.a`). Recorded, never derived at run time, so every mode reads the
/// same tag.
pub const LinkKind = enum(u16) {
    /// The doc 15 shape: a continuation hands off to an INNER loop's root.
    /// Its run is the prefix of an enclosing iteration; the iteration only
    /// completes when that inner loop reaches its loop-done.
    inner_root = 0,
    /// The trace links back to the root of a loop that CONTAINS its own
    /// anchor (the continuation recorded to that loop's back-edge). One run
    /// to the `.link` finishes one whole iteration of that loop, so the
    /// burst counts it as a completed iteration, exactly as it counts an
    /// inner loop-done.
    enclosing_iteration = 1,
    /// Doc 87 Phase 1 (1R0C): Shape A glue trace returning from a callee loop
    /// directly into a traced loop of its caller. Net frame motion: pop 1.
    glue_pop = 2,
    /// Doc 87 Phase 1 (1R1C): Shape A glue trace returning from a callee loop
    /// into its caller, calling a new callee, and entering that callee's loop.
    /// Net frame motion: pop 1 + push 1 (rewrite top frame).
    glue_call = 3,
};

/// Doc 44: what a `.terminal` hands back to tier-0 (rides `terminal.a`).
/// The `_interp` suffix is deliberate — P0's staged model has tier-0 execute
/// the terminating instruction; Phase 4's native frame push will add
/// native-resuming kinds alongside, not replace these.
pub const TerminalKind = enum(u16) {
    /// The trace ends at a depth-0 `ret`: tier-0 resumes at the ret pc
    /// (terminal.aux) and performs the actual return.
    return_interp = 0,
    /// The trace ends at a depth-0 direct self-`call` (the up-recursion
    /// analogue, staged): tier-0 performs the call; the callee's patched
    /// head re-enters the trace.
    self_call_interp = 1,
    /// The trace ends at a depth-0 `call` of a host (`native`) function the
    /// recorder cannot model (LuaJIT's trace stitching, adapted to the
    /// coarse-deopt model): tier-0 performs the call and everything after
    /// it. Closed BEFORE any guard — whatever sits in the callee slot at run
    /// time is simply called generically — so, like `self_call_interp`, no
    /// callee pin is needed. Plain terminal exit; no frame motion.
    call_interp = 2,
    /// A `.cont` trace ends at a depth-0 loop back-edge (`for_loop`) of a loop
    /// that already has a trace: tier-0 executes the back-edge instruction
    /// (terminal.aux is its pc), whose patched entry re-enters that loop's
    /// root. No link machinery: the second half of a stitched iteration
    /// (doc 44, trace stitching). Plain terminal exit; no frame motion.
    backedge_interp = 3,
    /// Doc 77 §8: the trace ends at a depth-0 `ret_close` with a fixed
    /// result count whose closes it ran (inlined `__close` handlers, or
    /// pinned nil/false values). Tier-0 resumes at the `ret_close`
    /// (terminal.aux) with the closes done and performs only the return
    /// (`interp.resumeClosedRet`): re-dispatching it would run them again.
    /// The native return pop accepts it as it accepts a `ret`.
    return_closed_interp = 4,
};

/// Sentinel `phi.aux` for an *internal* φ (strength-reduction accumulator) that
/// flushes to no tier-0 register. A slot-bound φ stores its register index (≥ 0).
pub const PHI_INTERNAL: i32 = -1;

/// One IR instruction. `a`/`b` are operand `Ref`s (or unused); `aux` carries a
/// slot index (`slot_load`) or const-pool index (`konst`); `ty` is the inferred
/// result / guarded type; `snap` is the deopt-snapshot index for guards.
pub const IrInstr = struct {
    op: IrOp,
    a: Ref = 0,
    b: Ref = 0,
    aux: i32 = 0,
    ty: ObsType = .unknown,
    snap: SnapIdx = 0,
    /// Doc 56 §4.2: the BOUNDARY ORDINAL of the guest bytecode whose
    /// recording emitted this instruction — a monotonic count of bytecodes
    /// on the recorded path, one-based (0 = none: the entry prologue, a
    /// deserialized trace, or an ordinal overflow). Sunk
    /// stores carry the ordinal of the bytecode that DEFERRED them (stamped
    /// at `finalize`), so "which sunk stores precede this guard" is
    /// `store.ord < guard.ord` (`<=` at an exit restoring a `post` record,
    /// doc 89 §6.17 P3) in one coordinate space that survives
    /// `tropt` (DCE/CSE/compaction/LICM copy it verbatim). Fits the
    /// struct's existing padding (`@sizeOf(IrInstr) <= 16`).
    ord: u16 = 0,
};

/// The **post-increment resume/exit PC** recorded in a guard's `aux`, or null if
/// this op doesn't carry one. ONLY the type guards
/// `guard_int/float/number/true/false`, doc 57's `guard_is_nil/false/true`,
/// `int_of_float` and `alen` stamp their recording PC
/// into `aux` (see `emit`); the array guards (`guard_lane`, `guard_fits`) reuse
/// `aux` for lane ordinals, and the rest leave it zero — so reading `aux` as a PC
/// there is a category error that can mis-key a guard-failure counter or, worse,
/// chain to an unrelated trace. Exit-PC chaining (`driveChain`) and guard-failure
/// counting MUST resolve the exit PC through this accessor — never read `.aux`
/// directly. This is the *resume/exit* PC (the fall-through / continuation
/// target), NOT the source-opcode index — for the latter use `guardSourcePc`.
/// Returns the PC for the six PC-carrying guards (which may legitimately be 0);
/// callers treat 0 as "no usable PC" since no loop-body guard sits at PC 0.
pub inline fn guardExitPc(ins: IrInstr) ?u32 {
    return switch (ins.op) {
        .guard_int, .guard_float, .guard_number, .guard_true, .guard_false, .int_of_float, .alen => @intCast(ins.aux),
        .guard_is_nil, .guard_is_false, .guard_is_true, .guard_bool => @intCast(ins.aux),
        .guard_step_up, .guard_step_down, .guard_for_nov => @intCast(ins.aux),
        else => null,
    };
}

/// `uvload`'s `aux` (doc 77 §6.6): the cell index in the low half, the
/// anchor's register count (the window its alias exit covers) in the high.
pub const UvloadAux = struct {
    index: u16,
    window: u15,

    pub fn encode(self: UvloadAux) i32 {
        return @as(i32, self.window) << 16 | self.index;
    }

    pub fn decode(aux: i32) UvloadAux {
        const bits: u32 = @bitCast(aux);
        return .{ .index = @truncate(bits), .window = @intCast(bits >> 16) };
    }
};

/// `guard_uvslot`'s `aux` (doc 77 §6.6): the cell index in the low half,
/// the anchor slot the cell must be open over in the high.
pub const UvslotAux = struct {
    index: u16,
    slot: u15,

    pub fn encode(self: UvslotAux) i32 {
        return @as(i32, self.slot) << 16 | self.index;
    }

    pub fn decode(aux: i32) UvslotAux {
        const bits: u32 = @bitCast(aux);
        return .{ .index = @truncate(bits), .slot = @intCast(bits >> 16) };
    }
};

test "UvslotAux round-trips" {
    const x: UvslotAux = .{ .index = 0xfffe, .slot = 0x7fff };
    try std.testing.expectEqual(x, UvslotAux.decode(x.encode()));
    try std.testing.expect(x.encode() > 0);
}

test "UvloadAux round-trips" {
    const x: UvloadAux = .{ .index = 0xfffe, .window = 0x7fff };
    try std.testing.expectEqual(x, UvloadAux.decode(x.encode()));
    try std.testing.expect(x.encode() > 0);
}

/// Every IR op whose runtime failure side-exits the trace — i.e. an exit that a
/// SIDE TRACE could absorb by recording the alternate shape. This is the Option-A
/// discriminator (see `accountLegacyThrash`): zero progress through one of these
/// is side-trace evidence, not thrash.
pub fn isSideExitGuardOp(op: IrOp) bool {
    return switch (op) {
        .guard_absent, .load_meta, .guard_uvslot => true,
        .guard_is_nil, .guard_is_false, .guard_is_true, .guard_bool => true,
        .guard_step_up, .guard_step_down, .guard_for_nov => true,
        .guard_int, .guard_float, .guard_number, .guard_true, .guard_false, .int_of_float, .guard_table, .guard_lane, .guard_bounds, .guard_present, .guard_fits, .guard_append, .guard_func, .guard_hash, .guard_builtin, .guard_grid, .guard_stride, .guard_gcol, .guard_gpresent, .alen => true,
        // Doc 85 §5.2: the string twin of `guard_table` — the subtype pin
        // behind a `.heap` load, which a table or a closure in the string's
        // place fails.
        .guard_string, .guard_bytes, .bload, .bstore => true,
        else => false,
    };
}

/// What `alen` reads to certify its border candidate, slot `asize − 1`: the
/// op's `b` field. The recorder takes it from the lane it observed, and both
/// executors exit when the table's lane has left the class, so a trace never
/// reads a slot through the wrong layout.
pub const AlenProbe = enum(u8) {
    /// The fixed-width scalar lanes (`i8…f64`, `u8`): the per-slot presence
    /// bitmap. Ordinal 0, which is what an `alen` carried before `b` meant
    /// anything.
    bitmap = 0,
    /// The `.value` lane: the element's own tag (`nil` is in-band).
    value = 1,
    /// The `.boolean` lane: the element's byte (0 is absent).
    boolean = 2,

    /// The probe for a lane, or null for a grid: its `#t` is a row count,
    /// a different formula, and stays tier 0's.
    pub fn ofLane(lane: array.Lane) ?AlenProbe {
        return switch (lane) {
            .i8, .i16, .i32, .i64, .f64, .u8 => .bitmap,
            .value => .value,
            .boolean => .boolean,
            .grid => null,
        };
    }

    /// The probe an `alen` carries. Total: an unknown ordinal reads as
    /// `.bitmap`, whose lane check then decides.
    pub fn of(ins: IrInstr) AlenProbe {
        return switch (ins.b) {
            1 => .value,
            2 => .boolean,
            else => .bitmap,
        };
    }
};

/// A load whose recorded `ty` is checked AT THE LOAD in both executors (the
/// fused tag exit): `hload` and `uload` always, `aload` out of a `.value`
/// lane. A narrow lane's element type is structural (`guard_lane` pins it)
/// and its load cannot fail. The type guard the recorder emits behind a
/// typed load is then always satisfied, so a value of another type exits
/// here and nowhere else (doc 85 §5.2).
pub fn isTypedLoad(ins: IrInstr) bool {
    return switch (ins.op) {
        .hload, .uload, .uvload, .kvload => true,
        .aload => ins.aux == @intFromEnum(array.Lane.value),
        else => false,
    };
}

/// Every instruction whose runtime failure side-exits the trace where a
/// side trace could absorb the alternate shape: the ops of
/// `isSideExitGuardOp`, the typed loads, and `href`, which native leaves at
/// when the table's hash part does not hold the key where the trace expects
/// it (another shape of table, the miss `guard_hash` behind it stands for;
/// LuaJIT's `HREFK` is a guard for the same reason). Tier-1a resolves the
/// cell by key and never exits there. This is the predicate for
/// everything that reads one INSTRUCTION (the boundary-snapshot commit and
/// rooting, `TraceCode.exitSnapIdx`, the thrash discriminators); the
/// op-level one cannot tell a `.value`-lane `aload` from a narrow-lane one.
pub fn isSideExitInstr(ins: IrInstr) bool {
    return isSideExitGuardOp(ins.op) or isTypedLoad(ins) or ins.op == .href;
}

/// Static guest-value result type of an `IrOp` — the single source of truth
/// that the recorder (`isProvenStringRef`, `boolTyped`, `arithResultType`,
/// fresh-table checks), finalizer (`tableGuardedBefore`), nativegen prover
/// (Pass B safety witness), and nativegen allocator (`isStringProducerOp`,
/// `isTransient`) all derive from. Every `IrOp` has an explicit entry in
/// `opSpec` (exhaustive switch, no `else`), so adding a new op forces
/// classifying its result type in one place.
pub const ResultType = enum {
    /// Produces no guest value (guards, stores/effects, staging ops, markers,
    /// terminators).
    none,
    /// Produces an internal address/cursor token (`aref`, `href`, `uref`,
    /// `garow`, `gcell`, or `tnext`). Not a guest `Value`.
    ref,
    /// Always produces an integer (`Value.int`).
    int,
    /// Always produces a float (`Value.float`).
    float,
    /// Always produces a boolean (`Value.boolean`).
    boolean,
    /// Always produces an interned `*String` (`Value.heap`, `ObjectType.string`).
    string,
    /// Always produces a `*Table` (`Value.heap`, `ObjectType.table`).
    table,
    /// Fixed-length mutable byte buffer.
    bytes,
    /// Result type depends on the instruction's operands, `ty`, `aux`, or
    /// runtime/pool data (`slot_load`, `konst`, `phi`, polymorphic arithmetic,
    /// typed/polymorphic loads, `tremove`, `host_result`).
    dynamic,
};

pub const OpSpec = struct {
    result: ResultType,
    /// True iff the op allocates a fresh, non-frozen, non-grid table (`tnew`,
    /// `tclone`) — never `_G` and guaranteed to be a mutable table
    /// at the point it is produced.
    fresh_table: bool = false,
};

/// Single-source-of-truth result-type metadata for every `IrOp`.
pub fn opSpec(op: IrOp) OpSpec {
    return switch (op) {
        // Inputs / SSA / polymorphic arithmetic / polymorphic loads
        .slot_load, .konst, .phi => .{ .result = .dynamic },
        .add, .sub, .mul, .idiv, .mod, .rem, .neg => .{ .result = .dynamic },
        .aload, .hload, .uload, .gload, .uvload, .kvload, .tremove, .host_result => .{ .result = .dynamic },

        // Always-float producers
        .div, .pow => .{ .result = .float },
        .fsqrt, .fsin, .fcos, .fabs, .fmin, .fmax => .{ .result = .float },
        .fexp, .flog, .flogb, .ftan, .fasin, .facos, .fatan2, .ftrunc, .fmodf_frac => .{ .result = .float },
        .str2num_f => .{ .result = .float },

        // Always-int producers
        .band, .bor, .bxor, .shl, .shr, .sar, .bnot => .{ .result = .int },
        .int_of_float, .ffloor, .fceil, .iabs, .imin, .imax => .{ .result = .int },
        .alen, .tlen, .slen, .blen, .bload => .{ .result = .int },
        .scp, .scodes_step, .tbounds, .sfindp, .smatch, .sgmatch, .scap_int, .str2num_i => .{ .result = .int },

        // Always-boolean producers
        .not, .eq, .ne, .lt, .le, .ult, .tis_frozen => .{ .result = .boolean },

        // Always-string producers (`*String` by construction)
        .tostr_int, .tostr_num => .{ .result = .string },
        .ssub, .srev, .schar1, .srep2, .supper, .slower, .sdecode => .{ .result = .string },
        .scap_str, .sjpart, .sjoin, .sconcat, .tconcat, .sgsub, .sfmt => .{ .result = .string },

        // Heap producers with distinct subtypes. Only tables carry table facts.
        .sencode => .{ .result = .bytes },
        .tnew, .tclone => .{ .result = .table, .fresh_table = true },
        .load_meta => .{ .result = .table },

        // Internal address / cursor tokens (not guest values)
        .aref, .href, .uref, .garow, .gcell, .tnext => .{ .result = .ref },

        // Guards (produce no value)
        .guard_int, .guard_float, .guard_number, .guard_true, .guard_false => .{ .result = .none },
        .guard_table, .guard_lane, .guard_bounds, .guard_present, .guard_fits, .guard_append => .{ .result = .none },
        .guard_func, .guard_hash, .guard_builtin => .{ .result = .none },
        .guard_grid, .guard_stride, .guard_gcol, .guard_gpresent => .{ .result = .none },
        .guard_bytes, .guard_string, .guard_gc, .guard_sid, .guard_absent => .{ .result = .none },
        .guard_is_nil, .guard_is_false, .guard_is_true, .guard_bool => .{ .result = .none },
        .guard_native, .guard_host_epoch => .{ .result = .none },
        .guard_step_up, .guard_step_down, .guard_for_nov => .{ .result = .none },
        .guard_uvslot, .guard_room => .{ .result = .none },

        // Stores, effects, staging ops, markers, terminators (produce no value)
        .bstore, .astore, .astore_append, .hstore, .gstore, .sgm_setpos, .ustore => .{ .result = .none },
        .tset, .tset_run, .call_host, .sfmt_arg, .tfreeze, .tinsert, .tmove, .tsort, .tsetmt => .{ .result = .none },
        .loop, .preheader, .link, .terminal => .{ .result = .none },
    };
}

/// The allocating string ops, whose native callout returns a `StrResult`
/// and ends in `nativegen_emit.emitStrResultCheck`. A precise exit stub
/// keys its decline/OOM split on this set, so it must match the emitters
/// exactly.
pub fn isStrAllocOp(op: IrOp) bool {
    return switch (op) {
        .tostr_int, .tostr_num, .ssub, .srev, .schar1, .srep2, .supper, .slower, .sencode, .sdecode, .scap_str, .sjpart, .sjoin, .sconcat, .tconcat, .sgsub, .sfmt => true,
        else => false,
    };
}

/// Every IR op that changes guest-visible state: the heap stores (`astore`,
/// `astore_append`, `hstore`, `gstore`), the closed-cell store (`ustore`),
/// the deferred gmatch position store (`sgm_setpos`), the precise-only
/// table effects (`tnew`, `tset`) and the host call (`call_host`, doc 63
/// §5.1). An exit with none of these before it can
/// be re-run from the trace's entry state without doing anything twice
/// (`exitIsPreEffect`); a bridge exit with one after it would drop a sunk
/// store (`TraceCode.classifyBridgeCandidate`). The same set as
/// `trace_exit_attach.resumeClass`'s `.flush_store` and `.effect` classes.
/// Allocating producers (`tostr_*`, `snew`, …) only intern and are not here.
pub fn isStateEffectOp(op: IrOp) bool {
    return switch (op) {
        .bstore, .astore, .astore_append, .hstore, .gstore, .ustore, .sgm_setpos, .tnew, .tset, .tset_run, .tclone, .tfreeze, .tinsert, .tremove, .tmove, .tsort, .tsetmt, .sencode => true,
        .call_host => true,
        else => false,
    };
}

/// Doc 45 D3: every op a PRECISE trace must carry a snapshot for, because its
/// runtime failure can exit mid-iteration in EITHER executor: the guards
/// (shape/type misses → `.committed`), the fallible helpers (a callout
/// sentinel, a typed load's tag check, tier-1a's defensive operand checks on
/// arithmetic → `.committed`; an allocating string helper's OOM →
/// `.raise`) and the fallible effect ops (`tnew`/`tset` →
/// `.raise` — never an ordinary deopt, D5). Not the side-trace notion
/// of `isSideExitGuardOp`: a helper exit is no side-trace evidence, but it
/// still materializes the snapshot. `guard_gc` is absent here and added by
/// `isExitSiteOp`, which is what finalize's mandatory-record check and the
/// exit tails test (doc 89 §6.17 P3: a precise recording's `guard_gc` is the
/// lazy one, with a record, no longer a snap-less prologue guard). Finalize
/// enforces it fail-closed (`error.InvalidSnapshotMetadata` on a snap-less
/// body exit site), and both exit tails assert it: tier-1a's on every
/// precise exit, native's through `nativegen_alloc.opMayExitInBody` (a
/// subset). A precise runtime error with `snap == 0` is a bug, never
/// degraded to `.normal`.
pub fn requiresPreciseSnapshot(op: IrOp) bool {
    return isSideExitGuardOp(op) or switch (op) {
        .guard_sid => true,
        .add, .sub, .mul, .div, .idiv, .mod, .rem, .pow, .flogb, .fatan2, .band, .bor, .bxor, .shl, .shr, .sar => true,
        .neg, .not, .bnot, .iabs, .fabs, .imin, .imax, .fmin, .fmax, .eq, .ne, .lt, .le, .ult => true,
        .fsqrt, .fsin, .fcos, .fexp, .flog, .ftan, .fasin, .facos, .ffloor, .fceil, .ftrunc, .fmodf_frac => true,
        .aload, .href, .hload, .uload, .load_meta, .tis_frozen, .uvload, .guard_uvslot, .tnext, .kvload => true,
        .tostr_int, .tostr_num, .slen, .ssub, .srev, .schar1, .srep2, .supper, .slower, .sjpart, .sjoin, .sconcat, .sdecode, .tbounds, .tconcat, .sgsub, .sfmt_arg, .sfmt => true,
        .scp, .scodes_step, .sfindp, .smatch, .sgmatch, .scap_int, .scap_str, .str2num_i, .str2num_f, .sgm_setpos => true,
        .tnew, .tset, .tset_run, .tclone, .tfreeze, .tinsert, .tremove, .tmove, .tsort, .tsetmt, .sencode => true,
        .guard_native, .call_host, .guard_host_epoch, .host_result => true,
        else => false,
    };
}

/// Doc 89 §6.1: every op whose runtime failure can leave a trace, in either
/// executor — doc 45's inventory (`requiresPreciseSnapshot`: the guards, the
/// fallible helpers, the fallible effects) plus `guard_gc`, which every
/// trace emits mid-body before its first allocating op or host call (doc 89
/// §6.17 P3), and `guard_room`, before an inlined frame push (§6.12). A committed trace gives every body exit of
/// these ops a snapshot; native lowering's exits are a subset
/// (`nativegen_alloc.opMayExitInBody`, pinned by a test).
pub fn isExitSiteOp(op: IrOp) bool {
    return op == .guard_gc or op == .guard_room or requiresPreciseSnapshot(op);
}

/// Whether a trace actually entered its body or refused in its hoisted native
/// prologue. `exit_instr` is overloaded and cannot identify a refusal.
pub const ChargeKind = enum { entered, entry_refusal };

/// The **source-opcode PC** (guest bytecode index) that OWNS a guard — the single
/// canonical definition of "which bytecode op does this guard belong to", i.e. the
/// `source_pc` a future `GuardProvenance` tag keys on (doc 17, H-1b). Distinct in
/// *meaning* from `guardExitPc` (the post-increment resume/exit PC): every guard is
/// recorded with `aux = source_pc + 1` because the tier-0 fetch advances the PC by
/// exactly one fixed-width `Instr` before the recording mirror runs and jumps are
/// applied only *after* recording (`interp.zig` `step`), so the source opcode is the
/// slot immediately before the exit PC. Returns null exactly when `guardExitPc`
/// does (non-PC-carrying op, or the 0 sentinel). Callers that previously derived the
/// source opcode as `code[guardExitPc(g).? - 1]` MUST route through this accessor so
/// the "+1" fetch convention has one owner, not eight open-coded copies.
pub fn guardSourcePc(ins: IrInstr) ?u32 {
    const exit_pc = guardExitPc(ins) orelse return null;
    return if (exit_pc == 0) null else exit_pc - 1;
}

/// A loop-carried writeback: at the back-edge, tier-0 register `slot` holds the
/// value produced by IR `ref`. The set of these is the trace's exit snapshot —
/// what a future executor copies back into the register file each iteration.
pub const SlotStore = struct { slot: u16, ref: Ref };

/// Write one IR instruction in a fixed columnar form (no trailing newline).
pub fn writeIrInstr(w: *io.Writer, ins: IrInstr) io.Writer.Error!void {
    try w.print("{s:<13}", .{@tagName(ins.op)});
    switch (ins.op) {
        .slot_load => try w.print("r{d}", .{ins.aux}),
        .konst => try w.print("k{d}", .{ins.aux}),
        .neg,
        .not,
        .bnot,
        .iabs,
        .fabs,
        .guard_int,
        .guard_float,
        .guard_number,
        .guard_true,
        .guard_false,
        .guard_is_nil,
        .guard_is_false,
        .guard_is_true,
        .guard_bool,
        .aload,
        .guard_table,
        .guard_bounds,
        .guard_present,
        .guard_fits,
        .int_of_float,
        .guard_step_up,
        .guard_step_down,
        .guard_func,
        .fsqrt,
        .alen,
        .tlen,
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
        .tis_frozen,
        .tclone,
        .tfreeze,
        .tsort,
        .tostr_int,
        .tostr_num,
        .slen,
        .guard_bytes,
        .blen,
        .guard_string,
        .srev,
        .schar1,
        .supper,
        .slower,
        .sencode,
        => try w.print("%{d}", .{ins.a}),
        .sdecode => try w.print("%{d}  {s}", .{ ins.a, if (ins.aux == 1) "replace" else "strict" }),
        // guard_lane pins the array lane in aux — print it, so a dump answers
        // "which lane does this sibling specialize on?" directly (the
        // alternating-lane eviction diagnosis needed exactly this).
        .guard_lane => try w.print("%{d}  lane={d}", .{ ins.a, ins.aux }),
        // guard_gc's aux is the allocation bound, not an operand.
        .guard_gc => try w.print("A={d}", .{ins.aux}),
        // guard_room's aux packs the push's frames and window end.
        .guard_room => {
            const r = RoomAux.decode(ins.aux);
            try w.print("frames={d}  extent={d}", .{ r.frames, r.extent });
        },
        // Doc 63 §5.1: the callee ref and the native's constant; the host
        // site ops carry a site index in `a`, not a ref.
        .guard_native => try w.print("%{d}  k{d}", .{ ins.a, ins.aux }),
        .call_host => try w.print("site={d}", .{ins.a}),
        .guard_host_epoch => try w.print("site={d}  A={d}", .{ ins.a, ins.aux }),
        .host_result => try w.print("site={d}  [{d}]", .{ ins.a, ins.aux }),
        // ssub's third operand rides aux as a ref (codex #4); scp shares the
        // encoding (doc 26 D3), as do doc 30's sfindp/smatch.
        .ssub, .scp, .sfindp, .smatch, .tconcat, .sgsub, .bstore, .tset, .tinsert, .tmove => try w.print("%{d}  %{d}  %{d}", .{ ins.a, ins.b, ins.aux }),
        .tset_run => try w.print("%{d}  n={d}  k0={d}", .{ ins.a, ins.b, ins.aux }),
        .tremove => try w.print("%{d}  %{d}  spec=0x{x}", .{ ins.a, ins.b, @as(u32, @bitCast(ins.aux)) }),
        // Doc 30: sgmatch reads the state `%a` and pins the pattern konst id.
        .sgmatch => try w.print("%{d}  pat=k{d}", .{ ins.a, ins.aux }),
        // Projections: match ref + slot immediate.
        .scap_int, .scap_str, .sfmt_arg, .kvload => try w.print("%{d}  [{d}]", .{ ins.a, ins.b }),
        .tnext => if (ins.aux != 0) try w.print("%{d}  %{d}  eof", .{ ins.a, ins.b }) else try w.print("%{d}  %{d}", .{ ins.a, ins.b }),
        .str2num_i, .str2num_f => try w.print("%{d}", .{ins.a}),
        .sgm_setpos => try w.print("%{d}  pos=%{d}", .{ ins.a, ins.b }),
        // Closed-cell upvalue access (doc 43 P5): uref renders its seed slot,
        // uload its cell token, ustore cell + value.
        .uref => try w.print("r{d}", .{ins.aux}),
        .uload => try w.print("%{d}", .{ins.a}),
        .ustore => try w.print("%{d}  %{d}", .{ ins.a, ins.b }),
        .uvload => {
            const ua = UvloadAux.decode(ins.aux);
            try w.print("%{d}  upval={d}  window={d}", .{ ins.a, ua.index, ua.window });
        },
        .guard_uvslot => {
            const ua = UvslotAux.decode(ins.aux);
            try w.print("%{d}  upval={d}  slot=r{d}", .{ ins.a, ua.index, ua.slot });
        },
        // guard_sid: operand + the expected string's konst id.
        .guard_sid => try w.print("%{d}  sid=k{d}", .{ ins.a, ins.aux }),
        // href: decode which of the three aux modes (doc 49) this access uses,
        // so a dump answers "callout or inline?" directly — the doc-52
        // diagnosis needed exactly this.
        .href => {
            try w.print("%{d}  %{d}  ", .{ ins.a, ins.b });
            if (ins.aux >= 0) {
                try w.print("seed=r{d}", .{ins.aux});
            } else if (HrefAux.decode(ins.aux)) |dec| {
                try w.print("hrefk slot={d} mask={d}", .{ dec.slot, dec.mask });
            } else {
                try w.writeAll("callout");
            }
        },
        // `guard_builtin` reads the callee `%a` and tags the builtin in `aux`.
        .guard_builtin => try w.print("%{d}  [{s}]", .{ ins.a, @tagName(@as(function.RecordedBuiltin, @enumFromInt(ins.aux))) }),
        .loop, .preheader => {},
        // `.link` (doc 15): terminal hand-off; `aux` is the inner root's anchor pc.
        .link => switch (@as(LinkKind, @enumFromInt(ins.a))) {
            .inner_root => try w.print("-> {d}", .{ins.aux}),
            .enclosing_iteration => try w.print("-> {d} (iteration)", .{ins.aux}),
            .glue_pop => try w.print("-> {d} (glue pop)", .{ins.aux}),
            .glue_call => try w.print("-> {d} (glue call)", .{ins.aux}),
        },
        // `.terminal` (doc 44): one-shot close; kind tag + resume pc.
        .terminal => {
            try w.print("{s} @ {d}", .{ @tagName(@as(TerminalKind, @enumFromInt(ins.a))), ins.aux });
            if (ins.b != 0) try w.print(" window end r{d}", .{ins.b - 1});
        },
        // φ: a slot-bound φ prints `update=%b → r{slot}` (init is implicit
        // `regs[slot]`); an internal φ prints `init=%a update=%b → internal`.
        // Doc 39: a peeled trace's slot-bound φ may carry `a` = the slot's
        // internal (steady-state) φ ref; print it as `steady=%a` so peel
        // associations are visible in dumps.
        .phi => {
            if (ins.aux == PHI_INTERNAL) {
                try w.print("init=%{d} update=%{d} -> internal", .{ ins.a, ins.b });
            } else if (ins.a != 0) {
                try w.print("update=%{d} -> r{d} steady=%{d}", .{ ins.b, ins.aux, ins.a });
            } else {
                try w.print("update=%{d} -> r{d}", .{ ins.b, ins.aux });
            }
        },
        else => try w.print("%{d}  %{d}", .{ ins.a, ins.b }),
    }
}

/// Test helper: splice slot-bound `phi` nodes for a `carry` spec (tier-0 register
/// `slot` ← body update `ref`) into a `body` that ends in `.loop`, placing them
/// just before the terminator. This mirrors exactly what `commit()` builds, so
/// hand-built test traces (in `nativegen`/`irinterp`/`interp`) can keep expressing
/// loop carry as a `SlotStore` list. Body refs are *stable* — only `loop` shifts
/// down by `carry.len`, and nothing references `loop` by index, so every operand
/// ref in `body` stays valid.
///
/// `body` / `carry` are `*const [N]…` (pointers to fixed-size arrays): the array
/// *lengths* are comptime (so the return type is a sized array) while the element
/// *values* may be runtime — tropt's tests build instrs with a runtime `op`.
pub fn withPhis(
    body: anytype,
    carry: anytype,
) [
    @typeInfo(@typeInfo(@TypeOf(body)).pointer.child).array.len +
        @typeInfo(@typeInfo(@TypeOf(carry)).pointer.child).array.len
]IrInstr {
    const nbody = @typeInfo(@typeInfo(@TypeOf(body)).pointer.child).array.len;
    const ncarry = @typeInfo(@typeInfo(@TypeOf(carry)).pointer.child).array.len;
    const last = nbody - 1;
    std.debug.assert(body[last].op == .loop);
    var out: [nbody + ncarry]IrInstr = undefined;
    for (0..last) |i| out[i] = body[i];
    for (carry, 0..) |st, j| {
        // Slot-bound φ: implicit init (`regs[slot]`, so `a` = 0), update `b`.
        out[last + j] = .{ .op = .phi, .a = 0, .b = st.ref, .aux = @intCast(st.slot), .ty = body[st.ref].ty };
    }
    out[last + ncarry] = .{ .op = .loop };
    return out;
}

/// doc 49 — the packed `href.aux` hrefk encoding, the ONE encode/decode point
/// (codex round-1 item 6: never open-code the negation/shift logic).
///
/// Layout of the encoded payload `p` (before negation): bits 0..19 = the live
/// node slot, bits 20..24 = log2(capacity) of the hash part (capacity = mask+1,
/// power of 2). Stored as `aux = -(2 + p)`, keeping the three `href.aux`
/// domains disjoint: `>= 0` seed slab slot, `-1` callout, `<= -2` hrefk.
///
/// Determinism: `(slot, mask)` is a pure function of the deterministic
/// id-based key hash and the guest's insertion/deletion history (doc 49
/// §Determinism), so the encoded aux is byte-identical across modes and
/// independent runs. Nothing address-shaped is encoded.
pub const HrefAux = struct {
    pub const Decoded = struct { slot: u32, mask: u32 };

    const slot_bits: u5 = 20;
    const max_slot: u32 = (1 << slot_bits) - 1;
    /// Capacity above 2^20 (or a slot index past it) falls back to the
    /// callout — LuaJIT caps hslot at 65535 for the same "huge table" reason.
    const max_log2_cap: u32 = slot_bits;

    /// Encode a live slot + mask, or null when out of the encodable range
    /// (caller falls back to `aux = -1`, the callout).
    pub fn encode(slot: u32, mask: u32) ?i32 {
        const cap = @as(u64, mask) + 1;
        if (mask == 0 or !std.math.isPowerOfTwo(cap)) return null;
        const log2_cap: u32 = @intCast(std.math.log2_int(u64, cap));
        if (log2_cap < 2 or log2_cap > max_log2_cap) return null; // min capacity 4
        if (slot > mask) return null; // slot <= mask by construction upstream
        const p: u32 = (log2_cap << slot_bits) | slot;
        return -(2 + @as(i32, @intCast(p)));
    }

    /// Decode an `href.aux`, or null when it is not an hrefk encoding
    /// (seed slot / callout) OR fails validation (malformed log2, slot past
    /// mask) — a failed decode routes native to the callout, never a bogus
    /// inline access.
    pub fn decode(aux: i32) ?Decoded {
        if (aux > -2) return null;
        const p: u32 = @intCast(-(@as(i64, aux)) - 2);
        const slot: u32 = p & max_slot;
        const log2_cap: u32 = p >> slot_bits;
        if (log2_cap < 2 or log2_cap > max_log2_cap) return null;
        const mask: u32 = (@as(u32, 1) << @intCast(log2_cap)) - 1;
        if (slot > mask) return null;
        return .{ .slot = slot, .mask = mask };
    }
};

test "doc 85: the typed loads are side exits, a narrow-lane aload is not" {
    const value_lane: i32 = @intFromEnum(array.Lane.value);
    try std.testing.expect(isTypedLoad(.{ .op = .hload, .ty = .int }));
    try std.testing.expect(isTypedLoad(.{ .op = .uload, .ty = .float }));
    try std.testing.expect(isTypedLoad(.{ .op = .aload, .aux = value_lane, .ty = .heap }));
    try std.testing.expect(isSideExitInstr(.{ .op = .aload, .aux = value_lane, .ty = .boolean }));
    // A narrow lane's element type is structural: nothing to check, no exit.
    inline for (.{ array.Lane.i64, array.Lane.f64, array.Lane.boolean }) |lane| {
        const ins: IrInstr = .{ .op = .aload, .aux = @intFromEnum(lane) };
        try std.testing.expect(!isTypedLoad(ins));
        try std.testing.expect(!isSideExitInstr(ins));
    }
    // A grid cell's type is fixed by the grid; `gload` cannot fail either.
    try std.testing.expect(!isSideExitInstr(.{ .op = .gload }));
    // The guard ops keep their op-level membership, `guard_string` with them.
    try std.testing.expect(isSideExitInstr(.{ .op = .guard_table }));
    try std.testing.expect(isSideExitInstr(.{ .op = .guard_string }));
    try std.testing.expect(isSideExitInstr(.{ .op = .guard_bytes }));
    try std.testing.expect(isSideExitInstr(.{ .op = .bload }));
    try std.testing.expect(isSideExitInstr(.{ .op = .bstore }));
    try std.testing.expect(!isSideExitInstr(.{ .op = .blen }));
    try std.testing.expect(isStateEffectOp(.bstore));
    try std.testing.expect(!opSpec(.sencode).fresh_table);
    // A hash cell resolution misses on another shape of table; an array
    // address cannot fail.
    try std.testing.expect(isSideExitInstr(.{ .op = .href, .aux = HrefAux.encode(1, 3).? }));
    try std.testing.expect(isSideExitInstr(.{ .op = .href, .aux = -1 }));
    try std.testing.expect(!isSideExitInstr(.{ .op = .aref }));
    try std.testing.expect(!isSideExitInstr(.{ .op = .guard_sid }));
    try std.testing.expect(!isSideExitInstr(.{ .op = .guard_gc }));
}

test "HrefAux round-trips, keeps domains disjoint, rejects malformed" {
    // Round-trip across the range.
    const cases = [_]HrefAux.Decoded{
        .{ .slot = 0, .mask = 3 },
        .{ .slot = 3, .mask = 3 },
        .{ .slot = 17, .mask = 31 },
        .{ .slot = (1 << 20) - 1, .mask = (1 << 20) - 1 },
    };
    for (cases) |c| {
        const aux = HrefAux.encode(c.slot, c.mask).?;
        try std.testing.expect(aux <= -2); // hrefk domain
        const d = HrefAux.decode(aux).?;
        try std.testing.expectEqual(c.slot, d.slot);
        try std.testing.expectEqual(c.mask, d.mask);
    }
    // Seed-slot and callout auxes never decode.
    try std.testing.expect(HrefAux.decode(-1) == null);
    try std.testing.expect(HrefAux.decode(0) == null);
    try std.testing.expect(HrefAux.decode(1234) == null);
    // Out-of-range encodes decline.
    try std.testing.expect(HrefAux.encode(0, 0) == null); // empty map
    try std.testing.expect(HrefAux.encode(0, 1) == null); // capacity 2 < min 4
    try std.testing.expect(HrefAux.encode(5, 3) == null); // slot > mask
    try std.testing.expect(HrefAux.encode(0, (1 << 21) - 1) == null); // too big
    // Malformed decode payloads (hand-built) decline.
    try std.testing.expect(HrefAux.decode(-2) == null); // p=0 → log2 0
}
