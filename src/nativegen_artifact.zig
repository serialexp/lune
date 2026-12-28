//! Compiled-artifact types for tier-1b native codegen (split from
//! `nativegen.zig`, file-split pass): the proved `Kind` lattice, the
//! `NativeResult` exit ABI + silent-episode ledger layouts, silent-site
//! descriptors, the entry `SeedPlan`, and `CompiledTrace`/`NativeState` —
//! the callable artifact and its run wrappers.

const std = @import("std");
const trace_exec = @import("trace_exec.zig");
const trace_code = @import("trace_code.zig");
const RegWindow = @import("regwindow.zig").RegWindow;
const mcode = @import("nativegen_mcode.zig");
const slab_facts = @import("nativegen_facts.zig");
const Trace = trace_code.TraceCode;
const NativeSeedCtx = trace_code.NativeSeedCtx;
const ExecPage = mcode.ExecPage;
const mapExecutable = mcode.mapExecutable;

/// The proven kind of each SSA ref.
///   - `none`  — produces no usable value (a guard / the `loop` marker);
///               referencing it as an operand is a bail.
///   - `int` / `bool` — a boxed scalar (GP register) that may be carried, flushed,
///               or stored.
///   - `float` — a boxed f64 (Phase D). Lives in an XMM register / a shared 8-byte
///               spill cell; carried & flushed (TAG_FLOAT + `movsd`) like an int but
///               in the disjoint XMM pool. `div`/`pow` results and any arithmetic
///               with a float operand are `.float`.
///   - `ptr`   — a raw `*GcHeader` (a `guard_table`-covered table `slot_load`).
///               Classified `invariant`, loaded once; **must never** reach
///               `exit_stores` (the deopt flush boxes as TAG_INT — C2).
///   - `func`  — a raw `*GcHeader` for a Lua closure (a `guard_func`-covered
///               `slot_load`: the cross-frame callee snapshot, U1). Like `.ptr` it
///               is an invariant heap pointer loaded once and tag-checked TAG_HEAP,
///               but the prologue verifies it is a closure of the recorded
///               `Proto.id` (not a table+lane). Consumed ONLY by `guard_func` (an
///               entry guard) — never feeds arithmetic, an `aref`, or a flush.
///   - `aref`  — the paired `(table, index)` addressing token produced by `aref`
///               (its register holds `idx0 = index-1`). A distinct kind so it can
///               neither feed arithmetic nor be flushed to a slot.
///   - `href` — the hash-part value-cell pointer produced by `href` (H1). A
///               loop-invariant `*Value` into a table's hash part, **seeded** into a
///               slab slot per entry (`seedTraceInputs`) and loaded from
///               `[rsi + aux*8]`, not computed from the operands. Like `.aref` it is a
///               distinct addressing kind — it can neither feed arithmetic nor be
///               flushed to a slot (C2). Consumed only by `hload`/`hstore`/`guard_hash`.
pub const Kind = enum { none, int, bool, ptr, aref, float, func, href, native, heap, boxed, nil };

pub const NativeResult = extern struct {
    completed: usize,
    exit_instr: u32,
    linked_loop_done: u64,
    /// P-B (doc 17): the stable `Trace.id` of the trace performing the final exit,
    /// baked as an imm32 into every exit stub (`emitReturn`). With no linking yet it
    /// is always the entered trace's id; once a native parent `jmp`s into a linked
    /// child (2.3), the child's exit stub overwrites it, so the dispatcher can map
    /// the result back to the correct final trace instead of assuming the parent.
    final_trace_id: u32,
    /// 2.3b-0 (doc 17): the value of the `rbx` iteration counter at the moment this
    /// body was entered, snapshotted by the first body instruction
    /// (`mov [rdx+entry_rbx], rbx`). A fresh trampoline entry zeroes `rbx`, so for an
    /// un-fused run this is 0 and `local_completed == completed`. Once a native parent
    /// `jmp`s into a child under the shared frame (2.3b-1) `rbx` already holds the
    /// parent's cumulative count, so the child's body records that baseline here and
    /// the Zig wrapper recovers the child's OWN committed count as
    /// `completed − entry_rbx`. Written by whichever body performs the FINAL exit
    /// (each body's entry overwrites it), so the returned value always describes the
    /// final trace. Not consumed by the host — pure scratch that rides in the result.
    entry_rbx: usize,
    /// 2.3c-0b (doc 17): why the final body exited — `trace_exec.ExitReason` as a raw
    /// `u32`. The wrapper inits it to `.normal` (0); ONLY the `prologue_fail` stub
    /// overwrites it (to 1) via `movMemImm32`, so it splits a native prologue-fail from
    /// the tier-1a "ran to completion" meaning of `exit_instr == maxInt`. Written by
    /// whichever body performs the FINAL exit (each exit path either leaves it 0 or, at
    /// prologue_fail, sets 1), so the returned value describes the final trace.
    exit_reason: u32,
    /// 2.3c-0 (doc 17): the resolved absolute dispatch target for the shared
    /// `deopt_exit` flush. Each ordinary / loop-done-ordinary mini-stub RESOLVES its
    /// dispatch target and stashes it HERE, in memory, BEFORE the carried-home flush
    /// runs — an ordinary guard derefs its own `slot[ei]` (holds `shared_exit` while
    /// unarmed, a child body entry once 2.3c-1 arms it); a loop-done ordinary deopt uses
    /// `shared_exit` directly (its `slot[ei]` is the EXCLUSIVE linked exit, P-C option
    /// (b)). `deopt_exit` ends with `jmp qword [rdx+exit_target]`. Why a memory field
    /// and not a register: `flushSlot`'s spilled-payload path clobbers rax, so a
    /// register-staged holder would be destroyed by any spilled carried home before the
    /// jump; a `*NativeResult` field is flush-immune. Frameless production path only
    /// (the self-framed test page tears down + `ret`, never reading this). Pure scratch,
    /// not host-consumed; the wrapper inits it to 0 and every deopt exit overwrites it.
    exit_target: usize,
    /// 2.3c-2a (doc 17): per-transition ledger. A fused native span (`C→I→C→…` chained
    /// under the shared frame) returns ONE `NativeResult` whose scalar fields describe
    /// only the TERMINAL body; every intermediate exit is otherwise lost. Each
    /// exit-materialization (`emitLedgerAppend`, called by all four exit sites) appends
    /// one entry — parallel arrays indexed by `ledger_len` — so `runLinkedBurst` can
    /// replay the hops it never re-entered Zig to observe (2.3c-2b+ consume it; 2.3c-2a
    /// only writes + cross-checks the terminal entry against the scalar fields). Parallel
    /// (not array-of-struct) so the JIT indexes each lane with a native SIB scale — 8 for
    /// `ledger_cum`, 4 for the u32 lanes — with no ×stride multiply. `ledger_cum[i]` is
    /// the cumulative `rbx` counter at hop `i`, so a segment's OWN count is
    /// `ledger_cum[i] − ledger_cum[i-1]` (`− entry_rbx` for i==0). The Zig wrapper inits
    /// `ledger_len = 0` (arrays left `undefined`; only `[0..ledger_len]` is read). MUST
    /// stay LAST: every scalar field's `@offsetOf` is baked into the exit stubs, so
    /// appending here keeps them byte-identical.
    ledger_len: usize,
    ledger_cum: [trace_exec.LEDGER_CAP]usize,
    ledger_id: [trace_exec.LEDGER_CAP]u32,
    ledger_exit: [trace_exec.LEDGER_CAP]u32,
    ledger_reason: [trace_exec.LEDGER_CAP]u32,
    /// 2.3c-2c (doc 17): parallel `LedgerKind` lane — the exit-materialization SITE
    /// that appended each hop (one static constant per `emitLedgerAppend` caller).
    /// The generic `replayLedger` reads it to classify a hop's coherent-resume
    /// contract without re-deriving it from the trace IR. Like the other ledger
    /// lanes, appended AFTER the scalar fields so every baked scalar `@offsetOf` in
    /// the exit stubs stays byte-identical.
    ledger_kind: [trace_exec.LEDGER_CAP]u32,
    /// 2.3c-2c (doc 17): parallel `LedgerOutcome` lane — `.normal` for every entry by
    /// default (written by `emitLedgerAppend`), rewritten to `.yielded` by
    /// `emitForcedYieldCheck` when an armed chain source hits a full ledger. Lets
    /// `replayLedger` tell a forced yield apart from a natural terminal at the last
    /// entry. Appended last (after `ledger_kind`), same byte-identity rationale.
    ledger_outcome: [trace_exec.LEDGER_CAP]u32,
    // Doc 17 B-3 frozen tail. These stay zero until a promoted silent site
    // (nonzero metadata cell) enters a silent epilogue.
    silent_active: u64,
    silent_transitions: u64,
    silent_budget: u64,
    barren_budget: u64,
    silent_cell: u64,
    cur_zero_run: u64,
    silent_cum: u64,
    /// Round-6 exactness: the `*SilentExitMetadata` of the LAST promoted edge that
    /// fired in this call, overwritten by every silent epilogue. `silent_cell` keeps
    /// the FIRST (entry ownership); this keeps the terminal one. Zig derives the
    /// resume contract from this instead of reconstructing it as
    /// `(first_phase + transitions - 1) % len`, which silently assumed a strict
    /// round-robin that neither a repeated-parent ring nor two concurrently live
    /// promoted cycles obey.
    silent_last_cell: u64,
    /// Doc 44 D11 / doc 54: count of successful native self-call frame pushes
    /// this run (the inline push sequence's step-9 witness increment — the
    /// runtime helper is gone since doc 54 P2). At the ABI TAIL by the frozen-
    /// offset rule: every scalar field's `@offsetOf` is baked into exit stubs,
    /// so this may only ever be appended, never inserted. The wrapper inits it
    /// to 0 and marshals it into `ExecResult.pushed_frames`.
    pushed_frames: u64,
    /// Doc 44 D12c / doc 54 P1: count of committed native frame pops this
    /// run (the `.terminal(return_interp)` pop epilogue increments it after
    /// the inline pop sequence falls through). Appended at the ABI tail like
    /// its push twin; the wrapper inits it to 0 and marshals it into
    /// `ExecResult.popped_frames`. The emitted sequence also READS both
    /// motion counters for its net-pushed floor.
    popped_frames: u64,
    /// Doc 89: the stub passes a zero-based descriptor index to restoreExit,
    /// which replaces it with the one-based `TraceCode.exit_snapshots` index
    /// before returning (`.committed` / `.raise`); 0 otherwise. Appended at
    /// the ABI tail by the frozen-offset rule (every scalar `@offsetOf` is
    /// baked into exit stubs — append only, never insert). The wrapper inits
    /// it to 0 and marshals it into `ExecResult.snapshot_id`.
    snapshot_id: u32,
    /// Doc 45 D6: raw `table_runtime.Status` ordinal from a failed allocating
    /// callout (nonzero ⟺ `exit_reason == .raise`). Stamped by the
    /// exit stub BEFORE any flush/ledger code (those clobber rax). Zero-init;
    /// marshaled into `ExecResult.runtime_error`.
    runtime_error: u32,
    /// Doc 45 D6: activation window of a precise exit. Always 0/0 while the
    /// precise recorder refuses frame inlining; the dispatcher asserts that.
    /// Zero-init; marshaled into `ExecResult.activation_base`/`_depth`.
    activation_base: u32,
    activation_depth: u32,
    /// Doc 54 P2: the per-episode frame-motion transition budget — the
    /// blackout bound for row-free frame-motion cycles (see
    /// `trace_exec.DESCENT_BUDGET`). Appended at the ABI tail by the
    /// frozen-offset rule; the wrapper inits it to the compile-time
    /// constant. Every inline frame-motion sequence (push — same-page or
    /// cont — and pop) runs `load; sub 1; js decline; store` at its TOP,
    /// pre-mutation: at zero the sequence takes its ordinary decline path
    /// (plain terminal exit, nothing mutated), which ends the episode, so
    /// the value is never read again after a decline. Rows-mode armed
    /// frame-motion jumps additionally keep `emitForcedYieldCheck`'s
    /// `LEDGER_CAP` bound — the budget only SUBSTITUTES for the cap on the
    /// row-free path. Not marshaled (scratch).
    descent_budget: u32,
    /// Doc 54 P2: 1 once the episode has taken a ROW-FREE cross-page
    /// frame-motion transition. Set by the row-free `.ret_cont`/
    /// `.call_head` hit paths only (same-page D11 pushes set nothing in
    /// either mode); read by `emitForcedYieldCheck` at EVERY armed
    /// non-frame dispatch site on every page — set ⇒ the arm is refused
    /// (target rewritten to `shared_exit`, outcome stays `.normal`), so a
    /// row-free episode's ledger is always empty-plus-final and the
    /// positional grammar is never poisoned. Zero-init; marshaled into
    /// `ExecResult.frame_motion_taken`.
    ///
    /// AMENDMENT (doc 54 P2 amendment, codex-approved): the refusal is no
    /// longer blanket — an armed ORDINARY exit whose slot carries the
    /// `slot_rowless_ok` gate (a `.sibling_handoff` arm between one-shot
    /// pages) FOLLOWS rowlessly post-motion (budget-consumed,
    /// counter-published, at most one hop between frame motions via
    /// `sibling_hop_taken`). `emitForcedYieldCheck`'s motion branch
    /// remains the refusal for everything else.
    frame_motion_taken: u8,
    /// Doc 54 P2 amendment: the sibling-hop progress bound — at most ONE
    /// rowless sibling hop between committed frame motions. SET by every
    /// rowless sibling follow (ordinary deopt tail fast path); CLEARED by
    /// every COMMITTED frame-motion sequence (push, pop, row-free
    /// `.ret_cont`/`.call_head` hop) at the committed-motion point, AFTER
    /// the sequence's last declining check — a declined push/pop must not
    /// clear it. A rowless follow is admitted only while this byte is
    /// clear, so a zero-progress sibling cycle (A→B→A…) emits a normal
    /// final deopt row after at most one hidden hop — the constant-work
    /// bound that makes a 65,536-hop silent burn impossible. Zero-init
    /// per episode; scratch (not marshaled).
    sibling_hop_taken: u8,
    /// Doc 56 Phase 4: 1 lets an exit whose `exit_side_cells` entry is
    /// published take its exit adapter (resume-coherent at `P`). Set ONLY by
    /// the dispatcher's direct entry (`runCapturingLedgerEntry` /
    /// `runLinkedLoopDoneCapturingEntry`); every other native call leaves it
    /// 0, so bursts, chains and silent drains keep the anchor-coherent exit
    /// and no ledger replay can meet an `.exit_side` row. The stub also
    /// requires an empty ledger and no silent transition. Appended at the
    /// ABI tail (frozen-offset rule); scratch (not marshaled).
    exit_side_ok: u8,
    /// Doc 88 §7.2: head of this call's touched chain — the
    /// `*SilentExitMetadata` of every promoted edge that fired, linked
    /// through `touched_next` by the silent epilogue at each edge's first
    /// firing. The drain walks it instead of every published edge. Appended
    /// at the ABI tail (frozen-offset rule); zero-init, marshaled into
    /// `ExecResult.silent_touched`.
    silent_touched: u64,
    /// Doc 89 §6.15 link contract part 4: 1 when a glue's entry wall
    /// declined at the motion permission or the unicode pin (the walls that
    /// read no state), 0 when it declined anywhere else. Written only by the
    /// `prologue_fail` tails, so it costs no entry a store; read only when
    /// `exit_reason` is `.prologue_fail`. Appended at the ABI tail
    /// (frozen-offset rule); marshaled into `ExecResult.glue_motion_held`.
    glue_motion_held: u8,
    /// Doc 89 §6.18 D3a: the closure of each inlined frame the restored
    /// record names, outermost first, written by `restoreExit` for the
    /// consumer's frame push. Only the record's `frames_len` prefix is ever
    /// written or valid. Doc 89 §6.19 E6: a framed exit's adapter writes it
    /// too, and a trace that starts in those frames reads its entry closures
    /// from here; the wrapper initializes it only for a run entered at such a
    /// trace (`SilentStaging.entry_closures`). Appended at the ABI tail
    /// (frozen-offset rule); marshaled into `ExecResult.exit_closures`.
    exit_closures: trace_exec.ExitClosures,
    /// Doc 89 §6.19 E2: 1 once `exit_closures` holds a framed exit's or
    /// entry's closures. Marshaled into `ExecResult.closures_set`.
    closures_set: u8,
};

/// Host-staged bounds/state for a native call that may enter a promoted silent
/// cycle. Keeping these values together makes the wrapper initialization the
/// single ABI staging point for every native-call origin.
pub const SilentStaging = struct {
    silent_budget: u64 = 0,
    barren_budget: u64 = 0,
    cur_zero_run: u64 = 0,
    /// Doc 89 §6.19 E2: the staged closures of the inlined frames a framed
    /// trace is entered in; null for every other entry.
    entry_closures: ?*const trace_exec.ExitClosures = null,
};

/// The pre-B-3 ABI prefix, retained solely as a compile-time layout oracle. Appending
/// the silent tail must not move any existing ledger lane.
pub const NativeResultLedgerLayout = extern struct {
    completed: usize,
    exit_instr: u32,
    linked_loop_done: u64,
    final_trace_id: u32,
    entry_rbx: usize,
    exit_reason: u32,
    exit_target: usize,
    ledger_len: usize,
    ledger_cum: [trace_exec.LEDGER_CAP]usize,
    ledger_id: [trace_exec.LEDGER_CAP]u32,
    ledger_exit: [trace_exec.LEDGER_CAP]u32,
    ledger_reason: [trace_exec.LEDGER_CAP]u32,
    ledger_kind: [trace_exec.LEDGER_CAP]u32,
    ledger_outcome: [trace_exec.LEDGER_CAP]u32,
};

comptime {
    for (.{ "ledger_len", "ledger_cum", "ledger_id", "ledger_exit", "ledger_reason", "ledger_kind", "ledger_outcome" }) |field|
        std.debug.assert(@offsetOf(NativeResult, field) == @offsetOf(NativeResultLedgerLayout, field));
    std.debug.assert(@offsetOf(NativeResult, "silent_active") == @sizeOf(NativeResultLedgerLayout));
    std.debug.assert(@offsetOf(NativeResult, "silent_cum") == @offsetOf(NativeResult, "silent_active") + 6 * @sizeOf(u64));
    std.debug.assert(@offsetOf(NativeResult, "silent_last_cell") == @offsetOf(NativeResult, "silent_active") + 7 * @sizeOf(u64));
    // Doc 44 D11: `pushed_frames` is appended at the very tail — nothing that
    // was baked before it may have moved.
    std.debug.assert(@offsetOf(NativeResult, "pushed_frames") == @offsetOf(NativeResult, "silent_last_cell") + @sizeOf(u64));
    // Doc 44 D12c: `popped_frames` appended after its push twin, same rule.
    std.debug.assert(@offsetOf(NativeResult, "popped_frames") == @offsetOf(NativeResult, "pushed_frames") + @sizeOf(u64));
    // Doc 45 D6: the precise-exit quad is appended after the frame-motion
    // counters, same append-only rule — nothing baked before it may move.
    std.debug.assert(@offsetOf(NativeResult, "snapshot_id") == @offsetOf(NativeResult, "popped_frames") + @sizeOf(u64));
    std.debug.assert(@offsetOf(NativeResult, "runtime_error") == @offsetOf(NativeResult, "snapshot_id") + @sizeOf(u32));
    std.debug.assert(@offsetOf(NativeResult, "activation_base") == @offsetOf(NativeResult, "runtime_error") + @sizeOf(u32));
    std.debug.assert(@offsetOf(NativeResult, "activation_depth") == @offsetOf(NativeResult, "activation_base") + @sizeOf(u32));
    // Doc 54 P2: the budget dword + motion byte are appended after the
    // precise-exit quad, same append-only rule.
    std.debug.assert(@offsetOf(NativeResult, "descent_budget") == @offsetOf(NativeResult, "activation_depth") + @sizeOf(u32));
    std.debug.assert(@offsetOf(NativeResult, "frame_motion_taken") == @offsetOf(NativeResult, "descent_budget") + @sizeOf(u32));
    // Doc 54 P2 amendment: the sibling-hop byte is appended after the
    // motion byte, same append-only rule.
    std.debug.assert(@offsetOf(NativeResult, "sibling_hop_taken") == @offsetOf(NativeResult, "frame_motion_taken") + @sizeOf(u8));
    // Doc 56 Phase 4: the exit-side gate byte, same append-only rule.
    std.debug.assert(@offsetOf(NativeResult, "exit_side_ok") == @offsetOf(NativeResult, "sibling_hop_taken") + @sizeOf(u8));
    // Doc 88 §7.2: the touched-chain head, same append-only rule.
    std.debug.assert(@offsetOf(NativeResult, "silent_touched") == std.mem.alignForward(usize, @offsetOf(NativeResult, "exit_side_ok") + @sizeOf(u8), @alignOf(u64)));
    // Doc 89 §6.18: the frame closures, same append-only rule.
    std.debug.assert(@offsetOf(NativeResult, "exit_closures") == std.mem.alignForward(usize, @offsetOf(NativeResult, "glue_motion_held") + @sizeOf(u8), @alignOf(usize)));
    std.debug.assert(@offsetOf(NativeResult, "closures_set") == @offsetOf(NativeResult, "exit_closures") + @sizeOf(trace_exec.ExitClosures));
}

/// Doc 54 P2: one per-slot hit-counter record — page-owned storage
/// (allocated beside `ret_cont_keys`, one record per PHYSICAL SLOT in
/// the same layout as `slots`: `instrs.len` ordinary exit cells
/// (`.sibling_handoff`, doc 54 P2 amendment), then four `.ret_cont`
/// cells, then the `.call_head` cell).
/// A ROW-FREE armed hit bumps `count` inline instead of appending a
/// ledger row; the dispatcher's episode-end drain reads the records
/// back through the seed ctx's touched list. `gen` is the episode
/// stamp: counts are meaningful only while `gen` equals the ctx's
/// `episode_gen` — the first hit of an episode (gen mismatch) zeroes
/// `count`, publishes the record to the touched list, and restamps, so
/// a drain can never read lifetime-cumulative counts as episode
/// counts. (`episode_gen` saturates at `maxInt(u64)` and saturation
/// kills `descent_ok`, so a stale stamp can never falsely match a
/// reused generation — the rollover discipline.) Extern layout:
/// emitted code addresses the fields by byte offset (gen 0, count 8,
/// owner_id 16, kind 20).
pub const LinkHitCounter = extern struct {
    gen: u64 = 0,
    count: u64 = 0,
    /// The owning trace's stable id (baked at compile) — the drain's
    /// accounting key.
    owner_id: u32 = 0,
    /// `LinkHitKind` ordinal — which diagnostic counter the drained
    /// count feeds.
    kind: u32 = 0,
};

/// Doc 54 P2: which slot family a `LinkHitCounter` describes.
/// `.sibling_handoff` (amendment) covers the ordinary exit slots — the
/// only arm kind eligible for a rowless post-motion follow. `.exit_side`
/// (doc 56 Phase 5) covers the trailing exit-side cells; they are never
/// followed rowlessly, so their records are never published.
pub const LinkHitKind = enum(u32) { ret_cont = 0, call_head = 1, sibling_handoff = 2, exit_side = 3 };

comptime {
    std.debug.assert(@offsetOf(LinkHitCounter, "gen") == 0);
    std.debug.assert(@offsetOf(LinkHitCounter, "count") == 8);
    std.debug.assert(@offsetOf(LinkHitCounter, "owner_id") == 16);
    std.debug.assert(@offsetOf(LinkHitCounter, "kind") == 20);
    std.debug.assert(@sizeOf(LinkHitCounter) == 24);
}

pub const SilentSummaryCell = extern struct {
    region_work: u64,
    selection_work: u64,
    qualifying_rows: u64,
    productive_firings: u64,
    /// Dynamic local of this edge's most recent firing in the native call.
    last_local: u64,
    /// One-based silent-transition ordinal of this edge's most recent
    /// productive firing; zero means none in this call.
    last_productive_ordinal: u64,
    /// Round-6 exactness: how many times THIS edge fired in this call, counted by
    /// the epilogue itself. Replaces the derived `transitions/len + …` round-robin
    /// estimate, which is only valid when every trace owns exactly one phase of
    /// exactly one live ring — a property the detector does not enforce.
    firings: u64,
    /// One-based silent-transition ordinal of this edge's most recent firing
    /// (productive or not); zero means it never fired in this call.
    last_ordinal: u64,
};

comptime {
    std.debug.assert(@sizeOf(SilentSummaryCell) == 8 * @sizeOf(u64));
    std.debug.assert(@offsetOf(SilentSummaryCell, "productive_firings") == 3 * @sizeOf(u64));
    std.debug.assert(@offsetOf(SilentSummaryCell, "last_local") == 4 * @sizeOf(u64));
    std.debug.assert(@offsetOf(SilentSummaryCell, "last_productive_ordinal") == 5 * @sizeOf(u64));
    std.debug.assert(@offsetOf(SilentSummaryCell, "firings") == 6 * @sizeOf(u64));
    std.debug.assert(@offsetOf(SilentSummaryCell, "last_ordinal") == 7 * @sizeOf(u64));
}

/// Runtime-owned payload addressed through a compile-time-owned pointer cell. B-3a
/// froze this transport. Since doc 55 §2d the cell IS the silent switch:
/// publishing a pointer into it promotes the exit, and zeroing it demotes.
pub const SilentExitMetadata = extern struct {
    summary: *SilentSummaryCell,
    slot: *usize,
    min_useful: u64,
    reporting_target: usize,
    /// Doc 52 P1: nonzero for edges of a RESIDENT promoted set. Barren-run is
    /// an activation-decay detector; a resident set has no activation, so its
    /// firings must neither advance nor reset `cur_zero_run`. The epilogue
    /// branches around both the increment arms and the `reset_zero` store when
    /// this is set (data-driven — one code variant, per-edge metadata). The
    /// unconditional budget/barren tail compares still run for exempt edges
    /// and are provably harmless: every staged `cur_zero_run` is < the barren
    /// budget, and only an activation-edge increment can reach the bound.
    barren_exempt: u64,
    /// Doc 88 §7.2: the next metadata in this call's touched chain
    /// (`NativeResult.silent_touched`), written by the epilogue at the
    /// edge's first firing and zeroed by the drain that walks it.
    touched_next: u64 = 0,
    /// Doc 88 §7.2: the owning promoted set's index in `promoted_sets` and
    /// this edge's phase in it. Runtime-only (native never reads them): the
    /// drain resolves a metadata address to its set by index, proven by the
    /// set's own cell address, instead of scanning every set. The registry
    /// rewrites the index when a demotion's swap-remove moves the set.
    set_index: u32 = 0,
    phase: u32 = 0,
};

comptime {
    // The epilogue addresses `touched_next` by offset; the fields before it
    // are the frozen B-3a transport. Two of them are pointers, so the pin
    // holds where native code reads the struct (64-bit targets); a 32-bit
    // build (wasm) never runs native code.
    if (@sizeOf(usize) == 8)
        std.debug.assert(@offsetOf(SilentExitMetadata, "touched_next") == 5 * @sizeOf(u64));
}

/// `exit_side` (doc 56 Phase 6): the silent switch of an exit adapter. Its
/// site lives on the adapter's own page (`ExitAdapter.site`), and its data
/// cell is `CompiledTrace.exit_side_metadata_cells[exit]`, not
/// `metadata_cells[exit]` (the same exit's ordinary deopt site).
pub const SilentSiteKind = enum(u8) { deopt, link_terminal, loop_done_linked, region_bridge, exit_side };
/// Four dynamic return-continuation slots plus one continuation-to-head slot.
pub const RET_CONT_SLOTS: usize = 4;
pub const NATIVE_TRANSITION_SLOTS: usize = RET_CONT_SLOTS + 1;

/// A promotable exit's silent switch (doc 17 B-3, doc 55 §2d). The code is
/// emitted once and never rewritten: at `check_off` the exit tests its
/// per-exit data cell (`mov rax, &metadata_cell; cmp qword [rax], 0;
/// jne epilogue`), and it falls through to the reporting path at
/// `resume_off` while the cell is zero. Promotion and demotion are cell
/// writes, with no `mprotect`, following LuaJIT's rule that runtime state
/// lives in data and code changes only at compile time. (Before §2d each
/// flip rewrote a `nop5`/`jmp` through an RX→RW→RX `mprotect` pair per
/// edge; fft paid 60,000 of those.)
pub const SilentSite = struct {
    kind: SilentSiteKind,
    exit_instr: u32,
    check_off: u32,
    resume_off: u32,
    epilogue_off: u32,
    metadata_cell: *usize,
};

/// Doc 22 §A.1b/§B.4: the page-owned seed plan — which of `t.inputs` this
/// compiled page actually consumes at entry. A committed `Trace` is immutable
/// (its `inputs` cannot be edited at analysis time), and the carried-heap
/// rewrite makes some recorded `hash_cell` seeds redundant: an `href` rooted at
/// a carried-heap slot re-resolves the CURRENT table's cell per iteration via
/// the `resolveHashCell` callout and never reads the entry-seeded slab slot.
/// Processing such a seed normally is worse than wasteful — its entry-table
/// validation could hash-decline the whole entry even though the emitted body
/// deliberately re-resolves per iteration. So compilation *deactivates* it here
/// instead. The Phase-B seeding helper (`NativeSeedCtx.seed_fn`) resolves only
/// active seeds (inactive slab slots stay unwritten), and "does this page seed
/// at entry" is defined as `plan.nonEmpty()` — never raw `inputs.len`.
/// Computed by `computeSeedPlan` for every compile; consumed by the Phase-B
/// entry prologue (inert until B-ii emits it).
pub const SeedPlan = struct {
    /// LSB-first bitmap over `t.inputs` indices; bit set ⇒ the seed is active.
    /// 64 bits bounds `inputs.len` for seeded pages (`computeSeedPlan` bails
    /// beyond it, fail closed — real traces carry a handful of inputs).
    bits: u64 = 0,

    pub fn nonEmpty(self: SeedPlan) bool {
        return self.bits != 0;
    }

    pub fn isActive(self: SeedPlan, i: usize) bool {
        return i < 64 and (self.bits >> @intCast(i)) & 1 != 0;
    }

    // pub for nativegen.zig's computeSeedPlan (file-split pass).
    pub fn activate(self: *SeedPlan, i: usize) void {
        self.bits |= @as(u64, 1) << @intCast(i);
    }
};

/// Doc 56 §4.2 (Phase 1): what kind of place holds one value in a compiled
/// body. `reg`/`xmm` carry the register number, `spill` the frame byte
/// displacement (`[rsp + disp]` in the body frame), `konst` the index into
/// `TraceCode.consts` (rebuilt from the constant, never read from the
/// body), and `none` means the body keeps no copy at all (a `.none`-kind
/// value, e.g. a dead window load).
pub const ExitPlaceTag = enum(u8) { reg, xmm, spill, slab, konst, none };

/// Doc 56 §4.2 (Phase 1): one row of the exit location map — where the
/// value of IR ref `ref` lives in the compiled body.
///
/// The allocator never splits a live range, so a value has ONE place for
/// its whole life; only the life itself varies. The place holds the value
/// at an exit instruction `e` exactly when `live_from <= e <= live_until`
/// (`holdsAt`). An ordinary value is held from the instruction after its
/// definition (`live_from = ref + 1`). A slot home is loaded in the
/// prologue, so it holds the slot's iteration-entry value from the very
/// start of the body (`live_from = 0`) — even at exits above the
/// `slot_load` in IR order — and all body long (`live_until` =
/// `LIVE_WHOLE_BODY`) unless an in-place (win 2) update overwrites it. A
/// constant is always recoverable.
pub const ExitLoc = struct {
    ref: u16,
    live_from: u16,
    live_until: u16,
    kind: Kind,
    tag: ExitPlaceTag,
    /// For a `slot_load` of an INVARIANT slot: that slot. Restoring the
    /// same slot from this value needs no store (nothing in the body writes
    /// it, so the slab is already current). `NO_SLOT` otherwise.
    invariant_slot: u16 = NO_SLOT,
    /// `reg`/`xmm`: the register's enum value; `spill`: byte displacement;
    /// `slab`: the slot whose payload cell holds it; `konst`: constant
    /// index; `none`: 0.
    payload: u32 = 0,
    /// Doc 56 Phase 4: the proved kind of the IR value itself. `kind` is
    /// what a slot flush boxes with (the SLOT's kind for a `slot_load`);
    /// this is what the store emitters branch on (`kinds[ref]`), so an exit
    /// adapter can rebuild the kinds slice the body was lowered with.
    ir_kind: Kind = .none,

    pub const Tag = ExitPlaceTag;
    pub const NO_SLOT: u16 = std.math.maxInt(u16);
    pub const LIVE_WHOLE_BODY: u16 = std.math.maxInt(u16);

    pub fn holdsAt(self: ExitLoc, exit_instr: usize) bool {
        if (self.tag == .none) return false;
        if (self.tag == .konst) return true;
        return self.live_from <= exit_instr and exit_instr <= self.live_until;
    }
};

/// Doc 56 §4.2 (Phase 1): a carried slot whose current value lives in a
/// machine home, not the slab (the slab is stale after the first
/// back-edge). An exit that resumes mid-iteration must write it back unless
/// its snapshot restores that slot itself. `ref` is the slot's entry
/// `slot_load`; its place is in `ExitLocMap.values`.
pub const CarriedHome = struct {
    slot: u16,
    ref: u16,
    kind: Kind,
};

/// Doc 56 §4.2 (Phase 1): the native EXIT LOCATION MAP. For every value an
/// exit may need — an exit-snapshot ref, anything a sunk store reads
/// (through its address tokens), and each carried slot's home — the place
/// that value lives in the compiled body. One row per distinct value,
/// sorted by `ref`; an exit's view is derived through its snapshot
/// (`TraceCode.exit_snap_by_ord`) plus `ExitLoc.holdsAt`. It is data, so an
/// adapter can be built later without recompiling the parent (§4.6).
///
/// Inert in Phase 1: nothing reads it, and building it changes neither the
/// allocation nor the code. A value whose life ended before an exit is
/// simply not held there; attachable exits get their liveness extended in
/// a later phase. Fail-soft: empty on precise, peeled and snapshot-less
/// traces, and on allocation failure. Owned by the `CompiledTrace`.
pub const ExitLocMap = struct {
    values: []ExitLoc = &.{},
    carried: []CarriedHome = &.{},
    /// Doc 56 Phase 4: the body's frame size in 8-byte spill words — the
    /// allocator's `spill_count` plus the boxed-tag spill cells past it
    /// (`boxedTagSpill`). Words from here up to `SPILL_MAX` are free at every
    /// exit, so an exit adapter stages constants there.
    frame_words: u32 = 0,
    /// Whether `exitloc.build` described this page. A built map can hold no
    /// rows at all (no exit of the trace restores, stores or flushes a
    /// value: a bare `for` step's loop-done), which an exit adapter serves;
    /// an unbuilt one (a precise, peeled or snapshot-less trace, or a build
    /// that ran out of memory) describes nothing, so no adapter is built
    /// from it.
    built: bool = false,

    pub fn deinit(self: *ExitLocMap, gpa: std.mem.Allocator) void {
        if (self.values.len != 0) gpa.free(self.values);
        if (self.carried.len != 0) gpa.free(self.carried);
        self.* = .{};
    }

    /// The row for `ref`, or null when no exit needs it.
    pub fn find(self: *const ExitLocMap, ref: usize) ?ExitLoc {
        var lo: usize = 0;
        var hi: usize = self.values.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const r = self.values[mid].ref;
            if (r == ref) return self.values[mid];
            if (r < ref) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    /// Where `ref` lives at exit instruction `exit_instr`, or null when the
    /// body no longer holds it there (or never did).
    pub fn at(self: *const ExitLocMap, ref: usize, exit_instr: usize) ?ExitLoc {
        const loc = self.find(ref) orelse return null;
        return if (loc.holdsAt(exit_instr)) loc else null;
    }

    pub fn bytes(self: *const ExitLocMap) usize {
        return self.values.len * @sizeOf(ExitLoc) + self.carried.len * @sizeOf(CarriedHome);
    }
};

/// Doc 89 §6.2 (Phase 2): where `restoreExit` reads one native word at a
/// committed exit. Every place is resolved at compile time
/// (`nativegen_restore.build`), so nothing scans IR when an exit fires.
pub const RestorePlace = enum(u8) {
    /// An allocatable GPR, saved by the restore trampoline (`aux` = its
    /// `x64.Reg` number).
    reg,
    /// An allocatable XMM register, saved by the trampoline (`aux` = its
    /// number, 2..15).
    xmm,
    /// A body spill cell (`aux` = the cell index, `[rsp + aux*8]`).
    spill,
    /// A slab payload cell (`aux` = the slot): a prologue-only home moved
    /// to its own cell, or a `uref`'s seed slot.
    payload,
    /// A word from the descriptor's constant pool (`aux` = its index).
    konst,
    /// Copy slot `aux`'s tag and payload as they are (a snapshot row whose
    /// value is an untyped load of an invariant slot, doc 56's step 3a).
    copy,
};

/// One source: a place plus the tag the value is boxed with when written
/// to the slab or stored as a `Value` (`boundary.flushTag` of its kind, or
/// the constant's own tag). Operands that are not values (a table, an
/// index, a cell pointer) carry tag 0, which nothing reads.
pub const RestoreSrc = extern struct {
    place: RestorePlace,
    tag: u8 = 0,
    _pad: u16 = 0,
    aux: u32,
};

/// One slab write of a committed exit: `slot` gets `src`.
pub const RestoreRow = extern struct {
    slot: u32,
    src: RestoreSrc,
};

/// The sunk store kinds a committed exit applies (`appliesAtExit`).
pub const RestoreStoreOp = enum(u8) {
    /// `srcs` = table, 0-based index, value.
    astore,
    /// `srcs` = the value cell's address, value (an `hstore`'s `href` or a
    /// `ustore`'s `uref`).
    cell,
    /// `srcs` = table, 0-based row, 1-based column, value.
    gstore,
    /// Not a sunk store: a parallel move over the slab, the last entry of
    /// an exit's stores. The exit's rows that read the slab are a
    /// permutation of it (`t, u = u, t` on slots the body left there), so
    /// some row would read a slot an earlier one wrote. They sit in
    /// `ExitRestoreDesc.rows[srcs[0].aux..][0..srcs[1].aux]`, outside the
    /// exit's own row span, and are all read into
    /// `ExitRestoreDesc.scratch_*` before any is written. Riding the store
    /// dispatch keeps the exits that have none, nearly all of them, free
    /// of a check.
    slab_moves,
};

/// One sunk store a committed exit applies before its rows.
pub const RestoreStore = extern struct {
    op: RestoreStoreOp,
    _pad: [3]u8 = .{ 0, 0, 0 },
    srcs: [4]RestoreSrc,
};

/// One committed exit: its exit record and the spans of its frame closures
/// (`ExitRestoreDesc.closures`, one per frame of the record, read before
/// anything is written), its stores (`ExitRestoreDesc.store_refs`) and its
/// rows. Rows run in order; the rows
/// that read the slab come first (`nativegen_restore.build`), or run as a
/// `RestoreStoreOp.slab_moves` when they overlap.
pub const RestoreExit = extern struct {
    exit_instr: u32,
    snap: u32,
    rows_begin: u32,
    rows_len: u32,
    stores_begin: u32,
    stores_len: u32,
    closures_begin: u32 = 0,
    closures_len: u32 = 0,
};

/// Doc 89 §6.2 (Phase 2): what `restoreExit` needs to make the slab the
/// tier-0 state at a committed exit's resume pc. Heap-allocated before
/// `lower` bakes its address into the page's exit tail, owned by the
/// `CompiledTrace` and freed with it.
pub const ExitRestoreDesc = struct {
    /// Sorted by `exit_instr`.
    exits: []RestoreExit = &.{},
    rows: []RestoreRow = &.{},
    /// Indices into `stores`, one span per exit.
    store_refs: []u32 = &.{},
    stores: []RestoreStore = &.{},
    /// The inlined frames' closures (doc 89 §6.18 D3a), one span per exit,
    /// outermost frame first.
    closures: []RestoreSrc = &.{},
    konst: []u64 = &.{},
    /// How many times each exit restored, parallel to `exits`. Counted by
    /// `restoreExit` itself (doc 89 Phase 0's per-kind firing counts).
    /// Diagnostic only: nothing tiers on it.
    fired: []u64 = &.{},
    /// Where `restoreExit` holds a `RestoreStoreOp.slab_moves`' rows
    /// between reading and writing them: the largest one long, empty when
    /// no exit has any. A restore runs to completion, so one buffer serves
    /// every exit of the page.
    scratch_tags: []u8 = &.{},
    scratch_payloads: []u64 = &.{},
    /// Doc 89 §6.17 (doc 63 §5.5): the arena's preflush trampoline
    /// (`McodeArena.ensurePreflushTrampoline`), which a host call's passing
    /// `guard_native` calls through this field with the descriptor in rax.
    /// 0 on a page without host calls.
    preflush: usize = 0,

    pub fn destroy(self: *ExitRestoreDesc, gpa: std.mem.Allocator) void {
        gpa.free(self.scratch_tags);
        gpa.free(self.scratch_payloads);
        gpa.free(self.fired);
        gpa.free(self.exits);
        gpa.free(self.rows);
        gpa.free(self.store_refs);
        gpa.free(self.stores);
        gpa.free(self.closures);
        gpa.free(self.konst);
        gpa.destroy(self);
    }

    /// The entry of exit `exit_instr`, or null when it does not commit.
    pub fn find(self: *const ExitRestoreDesc, exit_instr: u32) ?*const RestoreExit {
        return &self.exits[self.indexOf(exit_instr) orelse return null];
    }

    /// The index in `exits` of exit `exit_instr`, or null when it does not
    /// commit.
    pub fn indexOf(self: *const ExitRestoreDesc, exit_instr: u32) ?usize {
        var lo: usize = 0;
        var hi: usize = self.exits.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const e = self.exits[mid].exit_instr;
            if (e == exit_instr) return mid;
            if (e < exit_instr) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    pub fn bytes(self: *const ExitRestoreDesc) usize {
        return self.exits.len * @sizeOf(RestoreExit) + self.rows.len * @sizeOf(RestoreRow) +
            self.store_refs.len * @sizeOf(u32) + self.stores.len * @sizeOf(RestoreStore) +
            self.closures.len * @sizeOf(RestoreSrc) +
            self.konst.len * @sizeOf(u64) + self.fired.len * @sizeOf(u64) +
            self.scratch_tags.len + self.scratch_payloads.len * @sizeOf(u64);
    }

    /// Restores across every exit of the page.
    pub fn firedTotal(self: *const ExitRestoreDesc) u64 {
        var n: u64 = 0;
        for (self.fired) |f| n +|= f;
        return n;
    }
};

/// Doc 89 §6.2: the registers the restore trampoline saves, in its push
/// order (`nativegen_mcode.ensureRestoreTrampoline`): the fourteen
/// allocatable XMMs (low 64 bits) at the lowest addresses, then the nine
/// allocatable GPRs, the last one pushed first.
pub const ExitRegs = extern struct {
    /// xmm2 .. xmm15.
    xmm: [14]u64,
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rbp: u64,

    /// The saved value of GPR number `reg`. Only allocatable registers are
    /// saved; `nativegen_restore.build` never names another.
    pub fn gpr(self: *const ExitRegs, reg: u32) u64 {
        return switch (reg) {
            5 => self.rbp,
            8 => self.r8,
            9 => self.r9,
            10 => self.r10,
            11 => self.r11,
            12 => self.r12,
            13 => self.r13,
            14 => self.r14,
            15 => self.r15,
            else => unreachable,
        };
    }
};

/// Doc 89 §6.5: what the allocator decided for one carried slot's back-edge
/// value (win 2, `nativegen_alloc.analyzeInner`): updated in its home, or
/// the first condition that kept it out. The census `--jit-stats` prints.
pub const InPlace = enum(u8) {
    /// The producer computes into the home: no back-edge copy.
    in_place,
    /// A peeled trace's steady-φ slot (doc 39).
    peeled,
    /// The back-edge value's kind differs from the home's.
    kind,
    /// An entry-replay exit at or after the producer would flush the home.
    replay_exit,
    /// A committed exit at or after the producer restores the slot from its
    /// home (doc 89 §6.4 step 2).
    home_read,
    /// Something reads the slot's old value after the producer.
    old_live,
    /// The producer already updates another carried slot in its home.
    shared,
    /// The producer materializes no result of its own (a konst, a
    /// non-transient) or is a body callout.
    op,
    /// An integer multiply that reads the old value from a spilled home
    /// (no `imul [mem], reg` form).
    spilled_mul,
    /// The producer reads the old value in a way its lowering may not
    /// survive sharing a register with its result.
    operand,
};

pub const InPlaceCensus = std.enums.EnumArray(InPlace, u16);

/// A compiled trace: an executable page whose entry is
/// `fn(tags: [*]u8, payloads: [*]u64, result: *NativeResult) callconv(.c) void` —
/// the SoA register file's two base pointers (tags in rdi, payloads in rsi), plus
/// an out-param in rdx for the committed iteration count and deterministic exit
/// instruction. Semantically identical to `irinterp.execute(t, regs, scratch)`.
pub const CompiledTrace = struct {
    page: ExecPage,
    /// Frameless dispatch (P-A / doc 17 Increment 2). `null` → the page is a
    /// self-framed function (test path via `compile`/`mapExecutable`), called
    /// directly as `EntryFn`. Non-null → the page is a frameless body; run it by
    /// calling this shared trampoline with `page.code.ptr` as the body_entry arg.
    trampoline_entry: ?usize = null,
    /// Link-slot table (doc 17 Increment 2.3), one 8-byte absolute target per IR
    /// instruction index. A chainable exit (`.link` terminal / linked-loop-done stub)
    /// jumps through `jmp qword [&slots[i]]`; the default value is the shared
    /// trampoline teardown (`shared_exit`), so an unarmed slot behaves exactly like
    /// 2.1's direct `jmp shared_exit`. `driveChain` arms a slot (2.3b+) by storing a
    /// child's frameless body entry into it — a plain data write (the array is
    /// ordinary GPA heap memory, always RW; no `mprotect`, no rel32 constraint since
    /// the exit loads the slot address as a full imm64). Empty for self-framed test
    /// pages (`trampoline_entry == null`). Owned; freed in `deinit` via `gpa`.
    ///
    /// Layout: `instrs.len` ordinary exit cells, then the
    /// `NATIVE_TRANSITION_SLOTS` frame cells, then — only on a page built
    /// with the exit-side stub (`exit_side_cells.len != 0`) — one exit-side
    /// cell per instruction (doc 56 Phase 5, `exitSideSlot`). An exit
    /// adapter jumps through its exit's cell; an `ArmKind.exit_side` arm
    /// writes the child's `ordinary_entry` there. It is separate from the
    /// ordinary cell of the same exit because the two send different
    /// register states (coherent at the resume pc vs at the anchor).
    slots: []usize = &.{},
    /// Resume-PC keys parallel to the four trailing `.ret_cont` cells. A zero
    /// target means unarmed; keys are metadata, never executable addresses.
    ret_cont_keys: []u32 = &.{},
    /// Doc 54 P2 (+amendment): per-slot row-free hit counters, parallel to
    /// the FULL `slots` layout — `instrs.len` ordinary cells
    /// (`.sibling_handoff`) then the five trailing physical link cells
    /// (four `.ret_cont` records then the `.call_head` record). Allocated
    /// beside `ret_cont_keys` on the frameless production path (empty
    /// otherwise); the emitted row-free hit paths bake record addresses
    /// (frame slots) or compute them from `exit_instr` (ordinary slots),
    /// so the array address must be stable before `lower` runs. Owned;
    /// freed in `deinit`.
    link_hit_counters: []LinkHitCounter = &.{},
    /// Doc 54 P2 amendment: the per-slot rowless-follow gate, parallel to
    /// `slots` (full length, index parity; only ordinary cells are ever
    /// set). 1 ⟺ the slot's arm is a `.sibling_handoff` between one-shot
    /// pages — the only relation eligible for a rowless post-motion
    /// follow. Published ONLY by `commitSlotMutation`'s paired commit
    /// (arm: gate before target; disarm/refusing kind: target before gate
    /// clear) under the single-runner model (slot mutation never runs
    /// while a native episode executes in this VM). Owned; freed in
    /// `deinit`.
    slot_rowless_ok: []u8 = &.{},
    /// The allocator that owns `slots` (needed at `deinit`, which has no other handle
    /// to a gpa — the page frees itself through its own owner).
    gpa: std.mem.Allocator = undefined,
    /// Secondary entry point (doc 17 Increment 2.3b-0): absolute address of the
    /// `linked_entry` stub, which presets `NativeResult.linked_loop_done = 1` then
    /// falls through to `body_entry`. When a native parent arms a `.link`-terminal
    /// handoff into this trace (2.3b-1), the slot targets THIS address, not
    /// `page.code.ptr`, so the child materializes its numeric-for loop-done in linked
    /// mode (commit the final iteration) exactly as `runLinkedLoopDone` would — a bare
    /// jump to the body would leave `linked_loop_done = 0` and mis-deopt. `null` for
    /// self-framed test pages (never chained) and non-frameless builds. Points into
    /// the same owned `page`, so it needs no separate free.
    linked_entry: ?usize = null,
    /// Whether every numeric-for loop-done guard of this page took its linked
    /// branch (`TraceCode.loopDoneFlushSupported`). When one declines, a run
    /// entered at `linked_entry` ends that loop in an ordinary deopt, which a
    /// linked fusion does not model, so nothing arms a `.link_terminal` into
    /// this page (`trace_link.arm`). Recorded from emission itself.
    linked_loop_done_ok: bool = true,
    /// Secondary entry point (doc 17 Increment 2.3c-0): the dual of `linked_entry`.
    /// Presets `NativeResult.linked_loop_done = 0` then falls through to `body_entry`.
    /// A FUSED handoff inherits whatever `linked_loop_done` sits in the shared
    /// `NativeResult` (rdx) — and `linked_entry` leaves it stuck at 1. The
    /// inner→continuation hop (2.3c-2) arms the inner's linked-loop-done slot into a
    /// continuation that must run in ORDINARY mode, so it targets THIS entry to clear
    /// the inherited flag; a bare jump to `body_entry` would let the continuation's own
    /// numeric-for loop-done guard wrongly take the linked-materialization path. `null`
    /// on the same builds as `linked_entry` (frameless production only). Points into
    /// the same owned `page`; no separate free. INERT until 2.3c-2 arms a slot to it.
    ordinary_entry: ?usize = null,
    /// Doc 89 §6.15 part 1b: the PROVEN twins of `linked_entry` and
    /// `ordinary_entry`. Each presets the same flag and joins the prologue
    /// after the checks on this page's skippable slots (`R`, the facts
    /// `PageFacts.need` lists), so an arm targets one only when its parent
    /// exit's facts prove all of `R` (`trace_native_registry.linkTarget`).
    /// Present on every non-glue production page; null on glue and
    /// self-framed pages.
    linked_proven_entry: ?usize = null,
    ordinary_proven_entry: ?usize = null,
    /// Silent-site descriptors (doc 55 §2d) and stable per-exit metadata pointer
    /// cells. A cell stays zero, and its epilogue unreachable, until B-3b promotion
    /// publishes it.
    silent_sites: []SilentSite = &.{},
    metadata_cells: []usize = &.{},
    /// Doc 22 §B.4: which of the trace's `inputs` this page consumes at entry
    /// (see `SeedPlan`). Set by `compileImpl` for every page; "this page seeds
    /// at entry" is `seed_plan.nonEmpty()`, never raw `inputs.len`. The Phase-B
    /// invariant `seed_plan.nonEmpty() == seed_prologue` is release-asserted by
    /// `trace.TraceState.stubEnterable` at every arm/link gate (B-iv).
    seed_plan: SeedPlan = .{},
    /// Doc 22 §B.4: whether the emitted body actually carries the seed prologue,
    /// recorded at emission time (see `EntryStubs.seed_prologue`). Independent
    /// witness for the `seed_plan.nonEmpty() ⟺ prologue-present` invariant.
    seed_prologue: bool = false,
    /// Doc 44 D9: whether the ACTIVE seed plan contains a `.hash_cell` input —
    /// the only seed whose prologue can raise `seed_hash_decline` (the one
    /// decline needing the dispatcher's tier-1a rerun machinery;
    /// `nativeSeedFn` raises it solely while resolving an active hash cell,
    /// every other failure is a capacity decline). The quiet head episode
    /// refuses pages with this set. Computed from active PLAN bits, not raw
    /// `inputs` (an inactive hash cell never seeds).
    has_hash_seed: bool = false,
    /// Doc 39: the compiled trace is a PEELED root (`Trace.peeled`). Its first
    /// back-edge closes TWO tier-0 iterations (the run-once stabilizing pass +
    /// the first steady-state pass), so the run wrapper adds 1 to the reported
    /// `local_completed` whenever local progress is nonzero — mirroring
    /// irinterp's `completed += 1 + (peeled and completed == 0)` at `.loop`.
    peeled: bool = false,
    /// Doc 89 §6.14: the `preheader` marker index of a peeled trace
    /// (`TraceCode.peel_marker`). A committed exit past it before the first
    /// back-edge commits iteration 1 with its record, so it reports one
    /// completed iteration, as irinterp does.
    peel_marker: u32 = 0,
    /// Doc 56 §4.2 (Phase 1): where each value an exit may need lives in
    /// this body (see `ExitLocMap`). Read when an exit adapter is built.
    /// Owned; freed in `deinit` via `gpa`.
    exit_locs: ExitLocMap = .{},
    /// Doc 56 Phase 4: one cell per IR instruction. The exit-side stub of an
    /// attachable exit loads its cell and, when it is nonzero (and the entry
    /// allows it), jumps to that address: the exit's adapter. Zero = the
    /// ordinary exit. Plain heap memory (RW), so publishing or clearing an
    /// adapter is a data write, like the link slots. Empty unless the page
    /// was compiled with `CompileOpts.exit_side`. Owned; freed in `deinit`.
    exit_side_cells: []usize = &.{},
    /// Doc 56 Phase 6: one silent data cell per IR instruction, allocated
    /// with `exit_side_cells` (same length, stable address, zero = not
    /// promoted). Exit `ei`'s adapter tests `exit_side_metadata_cells[ei]`;
    /// promotion of its `.exit_side` edge publishes a `*SilentExitMetadata`
    /// there. Separate from `metadata_cells[ei]` because the ordinary deopt
    /// site of the same exit is different code with a different state
    /// (coherent at the anchor, not at the resume pc). Owned; freed in
    /// `deinit`.
    exit_side_metadata_cells: []usize = &.{},
    /// Doc 87 Phase 5c: trailing `slots` index for a glue trace's polymorphic
    /// caller-miss dispatch cell (`glue_caller_next`), plus the default target
    /// (`glue_prologue_fail`, this page's `prologue_fail` stub) written on init
    /// and restored on disarm/teardown. `null` / `0` on non-glue or self-framed pages.
    glue_caller_next_slot: ?u32 = null,
    glue_prologue_fail: usize = 0,
    /// Doc 56 Phase 4: the exit adapters built for this page, at most one
    /// per exit. An adapter lives until the page dies (a give-up only clears
    /// its cell). Owned; freed in `deinit`.
    exit_adapters: std.ArrayListUnmanaged(ExitAdapter) = .empty,
    /// Doc 67 §5.3: the slab facts this page's prologue checks, and those
    /// each armable exit establishes when it jumps (`PageFacts`). Null when
    /// building them failed: such a page proves nothing and its own
    /// requirements are unknown. P0 (dry run): the entry list already counts
    /// the entry-hoisted `for` guards, which the prologue checks only from
    /// P1, so nothing may target a proven entry from these yet. Owned; freed
    /// in `deinit`.
    facts: ?slab_facts.PageFacts = null,
    /// Doc 89 §6.2 (Phase 2): a committed page's restore descriptor, whose
    /// address its exit tail bakes. Null on every other page. Owned; freed
    /// in `deinit`.
    restore: ?*ExitRestoreDesc = null,
    /// Doc 89 §6.5: per outcome, how many of the page's carried slots the
    /// allocator updated in place or kept out of their home, and why. Read
    /// only by `--jit-stats`.
    in_place: InPlaceCensus = InPlaceCensus.initFill(0),

    pub const EntryFn = fn ([*]u8, [*]u64, *NativeResult) callconv(.c) void;
    /// The shared frameless trampoline's C-ABI type: SoA lanes + result out-param,
    /// plus the body entry address in the 4th arg (rcx).
    pub const TrampolineFn = fn ([*]u8, [*]u64, *NativeResult, *const anyopaque) callconv(.c) void;

    /// Run the trace over the register file `regs` (mutated in place at each loop
    /// commit, exactly as the IR-interpreter does). Returns the committed-iteration
    /// count plus the failing IR instruction when native can identify it. The two
    /// lanes are passed as the SysV first two args (rdi=tags, rsi=payloads); the
    /// result pointer is the third (rdx), reserved out of the allocator pools.
    pub inline fn run(self: CompiledTrace, regs: RegWindow) trace_exec.ExecResult {
        return self.runWithLinkedLoopDone(regs, false, null, .{}, false);
    }

    /// Run in the chain-consumed loop-done mode. Numeric-for loop-done exits commit
    /// the final iteration's post-guard stores and phi snapshot before returning,
    /// so the native nested-loop chainer can jump to the `.link` continuation
    /// without tier-0 replay.
    pub inline fn runLinkedLoopDone(self: CompiledTrace, regs: RegWindow) trace_exec.ExecResult {
        return self.runWithLinkedLoopDone(regs, true, null, .{}, false);
    }

    /// Doc 89 §6.15 part 1b: run the page entered through one of its stubs
    /// (`ordinary_entry`, `ordinary_proven_entry`, ...) instead of its body
    /// entry, as an arm's jump enters it. The stub sets the mode itself.
    /// Production pages only: a stub needs the shared trampoline's frame.
    /// Tests use it to pin what each entry checks.
    pub fn runFromStub(self: CompiledTrace, regs: RegWindow, stub: usize) trace_exec.ExecResult {
        var result: NativeResult = undefined;
        initResult(&result, false, .{}, false);
        const f: *const TrampolineFn = @ptrFromInt(self.trampoline_entry.?);
        f(regs.tags, regs.payloads, &result, @ptrFromInt(stub));
        return self.decodeResult(&result, null, false);
    }

    /// 2.3c-2b (doc 17): like `run` (ordinary mode, `linked_loop_done = 0`) but ALSO
    /// decodes the native per-transition ledger into `ledger_out[0..ledger_len]`, so
    /// `runLinkedBurst` replays each fused `C→I` hop the terminal-only scalar fields
    /// hide instead of re-reading them. `ledger_out` must have room for `LEDGER_CAP`
    /// entries (the native append is bounds-guarded at that cap). The borrow is
    /// consumed immediately by the caller's replay — no native call / resize / nested
    /// replay may intervene between this capture and its consumption.
    pub inline fn runCapturingLedger(self: CompiledTrace, regs: RegWindow, ledger_out: []trace_exec.LedgerEntry, silent: SilentStaging) trace_exec.ExecResult {
        return self.runWithLinkedLoopDone(regs, false, ledger_out, silent, false);
    }

    /// Doc 56 Phase 4: `runCapturingLedger` for the dispatcher's DIRECT
    /// entry only — the one caller that may let an exit take its published
    /// exit adapter (`exit_side_ok`), because it consumes an `.exit_side`
    /// result itself before any ledger replay.
    pub inline fn runCapturingLedgerEntry(self: CompiledTrace, regs: RegWindow, ledger_out: []trace_exec.LedgerEntry, silent: SilentStaging, exit_side_ok: bool) trace_exec.ExecResult {
        return self.runWithLinkedLoopDone(regs, false, ledger_out, silent, exit_side_ok);
    }

    /// 2.3c-2d (D1): the LINKED-mode counterpart of `runCapturingLedger`. Call A
    /// (`runLinkedBurst`'s first inner drive, trace.zig) needs the chain-consumed
    /// loop-done materialization (`linked_loop_done = 1`: the final inner iteration's
    /// post-guard stores + phi snapshot are committed so regs are coherent at the
    /// continuation anchor) AND the per-transition ledger. A literal `runCapturingLedger`
    /// swap would flip the mode to ordinary (0) and leave the final iteration for tier-0
    /// replay, corrupting the coherent resume — so capture MUST preserve the mode. Same
    /// borrow contract as `runCapturingLedger`: `ledger_out` holds `LEDGER_CAP` entries
    /// and is consumed immediately, with no intervening native call.
    pub inline fn runLinkedLoopDoneCapturing(self: CompiledTrace, regs: RegWindow, ledger_out: []trace_exec.LedgerEntry, silent: SilentStaging) trace_exec.ExecResult {
        return self.runWithLinkedLoopDone(regs, true, ledger_out, silent, false);
    }

    /// Doc 56 Phase 4: the linked-mode twin of `runCapturingLedgerEntry`.
    pub inline fn runLinkedLoopDoneCapturingEntry(self: CompiledTrace, regs: RegWindow, ledger_out: []trace_exec.LedgerEntry, silent: SilentStaging, exit_side_ok: bool) trace_exec.ExecResult {
        return self.runWithLinkedLoopDone(regs, true, ledger_out, silent, exit_side_ok);
    }

    /// Task #28 (doc 45 seam overhead): this wrapper and the four public
    /// entries above are FORCED inline. The ~1.3KB `NativeResult` stack init
    /// and the `ExecResult` marshal are only cheap when LLVM can scalarize
    /// and dead-store-eliminate them per call site (constant `linked_loop_done`
    /// / `ledger_out` / `silent` at every caller); when the doc-45 D6 code
    /// growth pushed this out of the cost model's inline budget at the
    /// dispatcher's hottest call site, the out-of-line copy alone cost ~250M
    /// cycles per binary-trees run (~+9% wall). Both levels must stay inline:
    /// forcing only the inner fn would just move the call boundary to the
    /// ~1KB public wrappers.
    inline fn runWithLinkedLoopDone(self: CompiledTrace, regs: RegWindow, linked_loop_done: bool, ledger_out: ?[]trace_exec.LedgerEntry, silent: SilentStaging, exit_side_ok: bool) trace_exec.ExecResult {
        var result: NativeResult = undefined;
        initResult(&result, linked_loop_done, silent, exit_side_ok);
        self.enterPage(regs, &result);
        return self.decodeResult(&result, ledger_out, exit_side_ok);
    }

    /// Doc 84 §4.4: the quiet one-shot episode's call into the page. It
    /// leaves the raw `NativeResult` with the caller, who reads the scalar
    /// outcome from it directly and pays for `decodeQuiet` (the ledger
    /// rows and the `ExecResult` marshal) only when the episode moved
    /// frames or fused. Ordinary mode, no silent staging and no exit-side
    /// permission, as `runCapturingLedger(regs, out, .{})` passes.
    pub inline fn enterQuiet(self: CompiledTrace, regs: RegWindow, result: *NativeResult) void {
        self.enterRaw(regs, result, false, .{}, false);
    }

    /// The decode half of `runCapturingLedger` for a result `enterQuiet`
    /// produced.
    pub inline fn decodeQuiet(self: CompiledTrace, result: *const NativeResult, ledger_out: []trace_exec.LedgerEntry) trace_exec.ExecResult {
        return self.decodeRaw(result, ledger_out, false);
    }

    /// Doc 87 §5.6: the entry half of the dispatcher's direct entries
    /// (`runCapturingLedgerEntry`, or `runLinkedLoopDoneCapturingEntry`
    /// with `linked_loop_done`), for a caller that reads the usual outcome
    /// from the raw `NativeResult` and decodes (`decodeRaw`) only the
    /// results it hands to the shared consumers.
    pub inline fn enterRaw(self: CompiledTrace, regs: RegWindow, result: *NativeResult, linked_loop_done: bool, silent: SilentStaging, exit_side_ok: bool) void {
        initResult(result, linked_loop_done, silent, exit_side_ok);
        self.enterPage(regs, result);
        assertResult(result, exit_side_ok);
    }

    /// The decode half for a result `enterRaw` produced under the same
    /// `exit_side_ok`.
    pub inline fn decodeRaw(self: CompiledTrace, result: *const NativeResult, ledger_out: []trace_exec.LedgerEntry, exit_side_ok: bool) trace_exec.ExecResult {
        return self.decodeResult(result, ledger_out, exit_side_ok);
    }

    /// The fresh state every native entry starts from.
    inline fn initResult(result: *NativeResult, linked_loop_done: bool, silent: SilentStaging, exit_side_ok: bool) void {
        // Field by field, never a struct literal: a literal with `undefined`
        // ledger arrays still lowers to a copy of the whole ~1 KiB struct
        // from a constant template, on every entry — a quarter of a
        // short-trip entry's cost (a head trace of a tiny callee).
        result.completed = 0;
        result.exit_instr = std.math.maxInt(u32);
        result.linked_loop_done = if (linked_loop_done) 1 else 0;
        result.final_trace_id = trace_exec.NO_TRACE_ID;
        result.entry_rbx = 0;
        result.exit_reason = @backingInt(trace_exec.ExitReason.normal);
        result.exit_target = 0;
        // 2.3c-2a: fresh span → zero recorded transitions. Arrays stay `undefined`;
        // only `[0..ledger_len]` is ever read, and every appended slot is fully
        // written by `emitLedgerAppend` before `ledger_len` counts it.
        result.ledger_len = 0;
        result.silent_active = 0;
        result.silent_transitions = 0;
        result.silent_budget = silent.silent_budget;
        result.barren_budget = silent.barren_budget;
        result.silent_cell = 0;
        result.cur_zero_run = silent.cur_zero_run;
        result.silent_cum = 0;
        result.silent_last_cell = 0;
        result.silent_touched = 0;
        result.pushed_frames = 0;
        result.popped_frames = 0;
        result.snapshot_id = 0;
        result.runtime_error = 0;
        result.activation_base = 0;
        result.activation_depth = 0;
        // Doc 54 P2: fresh transition budget + motion flag per episode.
        // The wrapper is the replay-stable init point — every episode
        // re-entry after a yield/bounce gets a full budget by
        // construction.
        result.descent_budget = trace_exec.DESCENT_BUDGET;
        result.frame_motion_taken = 0;
        // Doc 54 P2 amendment: fresh sibling-hop allowance per episode.
        result.sibling_hop_taken = 0;
        result.exit_side_ok = if (exit_side_ok) 1 else 0;
        result.closures_set = 0;
        if (silent.entry_closures) |c| {
            result.exit_closures = c.*;
            result.closures_set = 1;
        }
    }

    /// The call itself: through the shared trampoline when the page has
    /// one, else the page's own entry.
    inline fn enterPage(self: CompiledTrace, regs: RegWindow, result: *NativeResult) void {
        if (self.trampoline_entry) |tramp| {
            const f: *const TrampolineFn = @ptrFromInt(tramp);
            f(regs.tags, regs.payloads, result, self.page.code.ptr);
        } else {
            self.page.entry(EntryFn)(regs.tags, regs.payloads, result);
        }
    }

    /// `ExecResult.local_completed` of a native result: the final trace's
    /// OWN committed count.
    pub inline fn localCompleted(self: CompiledTrace, result: *const NativeResult) usize {
        // 2.3b-0/2.3b-1: the final trace's OWN committed count = cumulative rbx − the
        // rbx it inherited at entry. `-%` because a spurious wrap is never worse than the
        // old behaviour and there is no valid case where entry_rbx > completed. Before
        // 2.3b-1 armed a slot, every body was entered fresh (rbx = 0 → entry_rbx = 0) and
        // this equalled `completed`; now that a parent `.link` slot can `jmp` straight
        // into a child under the shared frame, the fused child inherits the parent's
        // cumulative `rbx`, so `entry_rbx > 0` is the expected steady state and the old
        // `assert(entry_rbx == 0)` no longer holds.
        const raw = result.completed -% result.entry_rbx;
        // Doc 39: a peeled trace's first back-edge closes TWO tier-0
        // iterations (run-once pass + first steady pass) but increments rbx
        // once, so nonzero local progress under-counts by exactly 1. Add it
        // back HERE — the seam where tier-1a's contract (irinterp bakes the
        // +1 into its returned `completed`) meets native's raw rbx delta —
        // so every consumer sees the same iteration accounting on both
        // tiers. `result.completed` itself stays the raw chain-cumulative
        // rbx (the ledger asserts in `assertResult` compare raw values);
        // peeled traces are excluded from fusion (armNativeLink refuses
        // them), so the raw/adjusted split never crosses a chain boundary.
        // Zero local progress stays zero: an exit before the first
        // back-edge replays both partial iterations on tier-0.
        if (!self.peeled) return raw;
        if (raw > 0) return raw + 1;
        // Doc 89 §6.14: a committed body exit on the second trip restored
        // iteration 1 with its record.
        if (result.exit_reason == @backingInt(trace_exec.ExitReason.committed) and result.exit_instr > self.peel_marker) return 1;
        return 0;
    }

    /// Safe builds: the tripwire every native result passes before it is
    /// consumed.
    inline fn assertResult(result: *const NativeResult, exit_side_ok: bool) void {
        // 2.3c-2a: the per-transition ledger's TERMINAL entry must reproduce the scalar
        // result fields. The ledger's whole reason to exist — recover the HIDDEN
        // intermediate hops a fused span drops — is only trustworthy if its last entry
        // agrees with the body that actually returned. A debug tripwire while the drain
        // still reads scalar fields (2.3c-2b flips the drain to consume the ledger
        // authoritatively); it proves the append fired (`ledger_len ≥ 1`), stayed in
        // bounds, and that the scale-8 `ledger_cum` store landed at the right index with
        // `rbx`. Native only (tier-1a never enters this wrapper).
        if (std.debug.runtime_safety) {
            const n = result.ledger_len;
            std.debug.assert(n <= trace_exec.LEDGER_CAP);
            std.debug.assert(result.silent_active != 0 or n >= 1);
            // Doc 54 P2: a row-free frame-motion episode implies real frame
            // motion (the flag is set only on an armed cross-page hit, which
            // a push/pop must precede) and an empty-plus-final ledger.
            if (result.frame_motion_taken != 0) {
                std.debug.assert(result.pushed_frames > 0);
                std.debug.assert(n == 1);
            }
            if (n != 0) {
                std.debug.assert(result.ledger_cum[n - 1] == result.completed);
                std.debug.assert(result.ledger_id[n - 1] == result.final_trace_id);
                std.debug.assert(result.ledger_exit[n - 1] == result.exit_instr);
                std.debug.assert(result.ledger_reason[n - 1] == result.exit_reason);
                // 2.3c-2c: the site tag must agree with the scalar reason on the only
                // axis the scalar fields expose — each non-`.normal` reason ⟺ its
                // matching terminal site (prologue_fail, and doc 22 §B.2's two seed
                // declines), and vice-versa. (link_terminal / loop_done_linked /
                // deopt all carry reason `.normal`, so the ledger `kind` is what tells them
                // apart; nothing scalar cross-checks those three yet — the generic replay
                // validates them structurally in 2.3c-2c.)
                const term_kind: trace_exec.LedgerKind = @fromBackingInt(@intCast(result.ledger_kind[n - 1]));
                std.debug.assert((result.exit_reason == @backingInt(trace_exec.ExitReason.prologue_fail)) ==
                    (term_kind == .prologue_fail));
                std.debug.assert((result.exit_reason == @backingInt(trace_exec.ExitReason.seed_hash_decline)) ==
                    (term_kind == .seed_hash_decline));
                std.debug.assert((result.exit_reason == @backingInt(trace_exec.ExitReason.seed_capacity_decline)) ==
                    (term_kind == .seed_capacity_decline));
                std.debug.assert((result.exit_reason == @backingInt(trace_exec.ExitReason.seed_mismatch_decline)) ==
                    (term_kind == .seed_mismatch_decline));
                // Doc 45 D6: the raise reason is likewise site-paired — its
                // terminal tail stamps the reason then appends its own
                // kind — and always carries a one-based snapshot id.
                std.debug.assert((result.exit_reason == @backingInt(trace_exec.ExitReason.raise)) ==
                    (term_kind == .raise));
                if (term_kind == .raise) std.debug.assert(result.snapshot_id >= 1 and result.runtime_error != 0);
                // Doc 89 §6.2: a committed exit's tail stamps `.committed`,
                // appends its own kind, and `restoreExit` stamps the record.
                std.debug.assert((result.exit_reason == @backingInt(trace_exec.ExitReason.committed)) ==
                    (term_kind == .committed));
                if (term_kind == .committed) std.debug.assert(result.snapshot_id >= 1);
                // Doc 56 Phases 4–5: the exit adapter stamps `.exit_side`
                // then appends its own kind; it resets the reason to
                // `.normal` only when it jumps into an armed child, so the
                // call returns `.exit_side` exactly when its terminal row
                // is an adapter's (unarmed, or a full-ledger yield). Only a
                // flagged direct entry takes it; since Phase 6 that includes
                // one that went silent first (the adapter's reporting path
                // then writes a suffix row, doc 56 §4.8.2 item 7).
                std.debug.assert((result.exit_reason == @backingInt(trace_exec.ExitReason.exit_side)) ==
                    (term_kind == .exit_side));
                if (term_kind == .exit_side) std.debug.assert(exit_side_ok);
            }
        }
    }

    /// The ledger rows and the scalar fields of a native result, as the
    /// dispatcher's consumers read them.
    inline fn decodeResult(self: CompiledTrace, result: *const NativeResult, ledger_out: ?[]trace_exec.LedgerEntry, exit_side_ok: bool) trace_exec.ExecResult {
        const local = self.localCompleted(result);
        assertResult(result, exit_side_ok);
        // 2.3c-2b: decode the per-transition ledger for the caller's replay. Only
        // `[0..ledger_len]` is meaningful; the append fully writes every counted slot.
        if (ledger_out) |out| {
            std.debug.assert(out.len >= result.ledger_len);
            var k: usize = 0;
            while (k < result.ledger_len) : (k += 1) {
                out[k] = .{
                    .cum = result.ledger_cum[k],
                    .id = result.ledger_id[k],
                    .exit = result.ledger_exit[k],
                    .reason = @fromBackingInt(@intCast(result.ledger_reason[k])),
                    .kind = @fromBackingInt(@intCast(result.ledger_kind[k])),
                    .outcome = @fromBackingInt(@intCast(result.ledger_outcome[k])),
                };
            }
        }
        return .{
            .completed = result.completed,
            .exit_instr = result.exit_instr,
            .final_trace_id = result.final_trace_id,
            .local_completed = local,
            .exit_reason = @fromBackingInt(@intCast(result.exit_reason)),
            .ledger_len = result.ledger_len,
            .silent_active = result.silent_active,
            .silent_transitions = result.silent_transitions,
            .silent_budget = result.silent_budget,
            .barren_budget = result.barren_budget,
            .silent_cell = result.silent_cell,
            .cur_zero_run = result.cur_zero_run,
            .silent_cum = result.silent_cum,
            .silent_last_cell = result.silent_last_cell,
            .silent_touched = result.silent_touched,
            .pushed_frames = result.pushed_frames,
            .popped_frames = result.popped_frames,
            .snapshot_id = result.snapshot_id,
            .exit_closures = result.exit_closures,
            .closures_set = result.closures_set != 0,
            .runtime_error = result.runtime_error,
            .activation_base = result.activation_base,
            .activation_depth = result.activation_depth,
            .frame_motion_taken = result.frame_motion_taken != 0,
            .glue_motion_held = result.exit_reason == @backingInt(trace_exec.ExitReason.prologue_fail) and
                result.glue_motion_held != 0,
        };
    }

    pub fn deinit(self: *CompiledTrace) void {
        self.page.deinit();
        if (self.slots.len > 0) self.gpa.free(self.slots);
        if (self.ret_cont_keys.len > 0) self.gpa.free(self.ret_cont_keys);
        if (self.link_hit_counters.len > 0) self.gpa.free(self.link_hit_counters);
        if (self.slot_rowless_ok.len > 0) self.gpa.free(self.slot_rowless_ok);
        if (self.silent_sites.len > 0) self.gpa.free(self.silent_sites);
        if (self.metadata_cells.len > 0) self.gpa.free(self.metadata_cells);
        self.exit_locs.deinit(self.gpa);
        if (self.facts) |*f| f.deinit(self.gpa);
        if (self.exit_side_cells.len > 0) self.gpa.free(self.exit_side_cells);
        if (self.exit_side_metadata_cells.len > 0) self.gpa.free(self.exit_side_metadata_cells);
        for (self.exit_adapters.items) |*ad| ad.deinit();
        self.exit_adapters.deinit(self.gpa);
        if (self.restore) |d| d.destroy(self.gpa);
        self.* = undefined;
    }

    /// Doc 56 Phase 4: the adapter built for exit `exit_instr`, if any.
    pub fn exitAdapter(self: *const CompiledTrace, exit_instr: u32) ?*const ExitAdapter {
        for (self.exit_adapters.items) |*ad| {
            if (ad.exit == exit_instr) return ad;
        }
        return null;
    }

    /// Doc 56 Phase 6: the mutable adapter of exit `exit_instr` (its
    /// silent site is handed out as `*SilentSite`, like the page's own).
    pub fn exitAdapterMut(self: *CompiledTrace, exit_instr: u32) ?*ExitAdapter {
        for (self.exit_adapters.items) |*ad| {
            if (ad.exit == exit_instr) return ad;
        }
        return null;
    }

    /// Doc 56 Phase 4: whether exit `exit_instr` currently takes its adapter
    /// (its cell is published).
    pub fn exitSidePublished(self: *const CompiledTrace, exit_instr: u32) bool {
        return exit_instr < self.exit_side_cells.len and self.exit_side_cells[exit_instr] != 0;
    }

    /// Doc 56 Phase 5: the physical `slots` index of exit `exit_instr`'s
    /// exit-side cell, or null when this page has no exit-side cells
    /// (built without the stub, or a self-framed test page).
    pub fn exitSideSlot(self: *const CompiledTrace, exit_instr: u32) ?u32 {
        const n = self.exit_side_cells.len;
        if (n == 0 or exit_instr >= n) return null;
        const p = n + NATIVE_TRANSITION_SLOTS + exit_instr;
        if (p >= self.slots.len) return null;
        return @intCast(p);
    }
};

/// Doc 56 Phase 4: one native exit adapter — a small arena page that makes
/// the slab coherent at the exit's resume pc and then jumps through the
/// exit's exit-side cell in the parent's `slots` (`exitSideSlot`): the
/// shared trampoline exit while unarmed, the child's `ordinary_entry` once
/// an `ArmKind.exit_side` arm is published (Phase 5).
pub const ExitAdapter = struct {
    exit: u32,
    page: ExecPage,
    /// Doc 56 Phase 6: the adapter's silent switch (kind `.exit_side`;
    /// offsets relative to `page`, data cell
    /// `exit_side_metadata_cells[exit]`). Null when the adapter was built
    /// without a data cell (a page with no silent machinery).
    site: ?SilentSite = null,
    /// How many of its slot writes read the slab as one parallel move,
    /// staged through frame cells (`nativegen_adapter.emitAdapter`). 0 for
    /// nearly every adapter. Diagnostic only.
    staged_moves: u16 = 0,

    /// Release the page slot.
    pub fn deinit(self: *ExitAdapter) void {
        self.page.deinit();
        self.* = undefined;
    }
};

/// Per-trace memoized native-codegen status (a tri-state, so "not yet attempted"
/// never aliases "known unsupported"). Lives on the cached `Trace`; lazily resolved
/// on the first native dispatch and then terminal — a `.compiled` page runs forever,
/// an `.unsupported` trace stays on tier-1a forever. Runtime-only (not serialized).
pub const NativeState = union(enum) {
    /// Native compilation has not been attempted yet.
    unattempted,
    /// The trace is outside the proven-int/bool subset (or this is an off-target
    /// build): it runs on the tier-1a IR-interpreter. Never retried.
    unsupported,
    /// Successfully lowered to an executable page.
    compiled: CompiledTrace,

    /// Free any owned executable page and reset to `unattempted`.
    pub fn deinit(self: *NativeState) void {
        switch (self.*) {
            .compiled => |*c| c.deinit(),
            .unattempted, .unsupported => {},
        }
        self.* = .unattempted;
    }
};
