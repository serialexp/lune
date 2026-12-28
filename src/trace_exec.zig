//! Executor-independent semantic results for trace execution.
//!
//! Both tier-1a and tier-1b produce this contract. Native's layout-pinned extern
//! transport and its explicit decoding remain in `nativegen.zig`.

const std = @import("std");

/// Sentinel `final_trace_id`: "no chain-final trace was identified" — a tier-1a
/// result (which always belongs to the entered trace) or a native result whose
/// exit stub somehow didn't write the id. The dispatcher resolves it to the entered
/// trace `ct`. `maxInt(u32)` is unreachable as a real `Trace.id` (a session never
/// records 4 billion traces).
pub const NO_TRACE_ID: u32 = std.math.maxInt(u32);

/// Why a (possibly chained) native run left its final body. Distinct from
/// `exit_instr` because `exit_instr == maxInt` is overloaded: on tier-1a it means
/// "ran to natural completion" (a real, productive exit), while on native it is ALSO
/// baked by `prologue_fail` (a hoisted entry-type guard failed BEFORE the body
/// committed any of its own iterations — no guard identity, zero local progress).
/// 2.3c-0b (doc 17) splits those apart so the dispatcher/`driveChain` can model a
/// chained child that prologue-fails after the parent committed as three independent
/// facts (final = child, `local_completed == 0`, chain `completed > 0`) instead of
/// re-deriving intent from the `maxInt` artifact. Backed `u32` so it matches the
/// JIT-emitted `movMemImm32` store into `NativeResult`.
pub const ExitReason = enum(u32) {
    /// A guard / terminal / loop-done exit with a valid `exit_instr`, OR a tier-1a
    /// clean loop completion (`exit_instr == maxInt`, `completed > 0`). In every case
    /// `exit_instr`/`completed` mean exactly what they say.
    normal = 0,
    /// Native only: a hoisted entry-type guard failed pre-commit. `exit_instr` carries
    /// no guard identity (`maxInt`); `local_completed == 0` even when the enclosing
    /// chain holds nonzero cumulative progress in `completed`.
    prologue_fail = 1,
    /// Doc 22 §B.2, native only: a seeded page's entry prologue called the seeding
    /// twin (`nativeSeedFn`) and a `hash_cell` seed failed validation (metatable
    /// appeared, key vanished, population drifted). The slab holds exactly the state
    /// VM-side seeding leaves on the same failure (the 0-bits cell slot IS written),
    /// so the dispatcher reruns THIS entry on tier-1a — same shape as the pre-B-ii
    /// `native_eligible = false` route. Like `prologue_fail`: no guard identity
    /// (`exit_instr == maxInt`), zero local progress. No strike is charged.
    seed_hash_decline = 2,
    /// Doc 22 §B.2, native only: the seeding twin declined before ANY slab write
    /// because the seed slots don't fit the register slab (`base + count >
    /// capacity`). The candidate itself is unusable at this depth — the dispatcher
    /// moves to the next candidate (the native analogue of `seedTraceInputs`
    /// returning null). No guard identity, zero local progress, no strike.
    seed_capacity_decline = 3,
    // 4 and 5 were doc 45's `precise_resume` and `precise_error`, retired by
    // doc 89 §6.17 P2 (`committed` and `raise`) and not reused.
    /// Doc 56 §4.1/§4.4 (Phase 3 tier-1a, Phase 4 native): an ORDINARY
    /// trace's guard failed at an exit that is wanted or attached
    /// (`TraceRecord.exit_side`; natively, a published exit adapter), and the
    /// executor took the resume-coherent contract. It has ALREADY
    /// applied the earlier bytecodes' sunk stores and written the exit
    /// snapshot's slots, so the guest registers are the tier-0 state at the
    /// exit's resume pc `P` (`TraceCode.exitResumePc(exit_instr)`), not at
    /// the anchor. The dispatcher resumes (or chains) at `P` and never
    /// re-runs the iteration from the anchor.
    exit_side = 6,
    /// Doc 89 D3: a COMMITTED trace (`deopt_mode == .committed`) failed a
    /// guard that restores its record (`exit_attach.exitRestoresRecord`: on
    /// an ordinary trace one whose record has done work beyond the iteration
    /// start, `exitWork > 0`; on an `inline_effects` one, any exit that
    /// names a record). The executor has ALREADY applied the exit's sunk
    /// stores and written the record's slots, so the guest registers are the
    /// tier-0 state at the record's `resume_pc` P; `snapshot_id` names the
    /// one-based record in `exit_snapshots`. The dispatcher resumes tier-0
    /// at P and never re-runs the iteration from the anchor. A committed
    /// exit that restores no record is exactly an entry-replay exit and
    /// stays `.normal`.
    committed = 7,
    /// Doc 45 D5/D6, doc 89 §6.17 P2: a runtime error (OOM/type) raised by
    /// an `inline_effects` trace's effect helper (`table_runtime.tnew`, an
    /// allocating string helper, a host call). The executor has ALREADY
    /// restored the failing op's record (pre-instruction state);
    /// `snapshot_id` names it and `runtime_error` carries the shim's
    /// `table_runtime.Status` ordinal, nonzero. The dispatcher parks the
    /// ACTUAL error at the record's `resume_pc`: the partial heap of the
    /// iteration's earlier effects is preserved (D5), the operation is
    /// never retried (execute-once), and no strike/receipt/chain/side-trace
    /// accounting runs (the error is about to unwind). `runtime_error`
    /// alone never tells a raise from a resume, so it is a reason of its
    /// own.
    raise = 8,
    /// Native & tier-1a seed decline for upvalue/alias mismatch (a cell open
    /// at or above `seed_base` on the running stack, or a failed cell/alias
    /// relation). Distinct from `seed_capacity_decline` so callers know a
    /// specialized sibling trace may succeed where this candidate declined.
    seed_mismatch_decline = 9,
};

/// 2.3c-2a (doc 17): capacity of the per-transition native ledger carried in
/// `NativeResult`. A fused native span (`C→I→C→…` chained under the shared frame)
/// returns ONE result whose scalar fields describe only the TERMINAL body; every
/// intermediate exit is otherwise unrecoverable. Each exit-materialization appends
/// one entry so `runLinkedBurst` can replay the hops it never re-entered Zig to
/// observe. Sized to cover the burst-hop bound (≤9 enclosing iterations × 2
/// transitions/iteration = 18) in a single native span so the common closed-cycle
/// case never forces an early yield; the native append is bounds-guarded, so an
/// over-long span drops the overflow entry (2.3c-2a/b, no cycle → never reached) or,
/// once 2.3c-2c closes the cycle, a chain-source forces a yield to `shared_exit`.
pub const LEDGER_CAP: usize = 32;

/// Doc 54 P2: per-episode frame-motion transition budget — the blackout
/// bound that replaces `LEDGER_CAP` for ROW-FREE frame-motion cycles (rows
/// mode keeps the cap). Initialized into `NativeResult.descent_budget` by
/// the run wrapper for every native episode; every frame-motion sequence
/// (inline push — same-page or cont — and inline pop) decrements-and-tests
/// it PRE-mutation, and at zero takes its ordinary decline path (plain
/// terminal exit, outcome `.normal`, no frame mutated — already legal
/// grammar at every site). A pure function of the deterministic transition
/// stream: replay-stable, 8-mode-invisible (it moves WHERE code runs,
/// never what it computes).
pub const DESCENT_BUDGET: u32 = 65_536;

/// Untagged GC header addresses, never persisted. The only possible value
/// is a closure; keep this executor ABI independent of the VM value model.
pub const MAX_INLINE_DEPTH = 3;
pub const ExitClosures = [MAX_INLINE_DEPTH]usize;

/// Result of executing a trace.
pub const ExecResult = struct {
    /// Tier-1a: completed guest iterations. Native: raw chain-cumulative back-edge
    /// count, also used by the ledger. For a peeled native trace, local_completed
    /// includes the run-once iteration whereas this raw counter does not.
    completed: usize,
    /// Index of the failing IR instruction when completed==0 (guard/arith
    /// failure). `maxInt(u32)` means the trace ran to completion with no
    /// failure (completed > 0).
    exit_instr: u32,
    /// P-B (doc 17): the stable `Trace.id` of the trace that performed the FINAL
    /// exit of the (possibly chained) native run. Native bakes this per exit stub;
    /// tier-1a leaves it at `NO_TRACE_ID` (a single `execute` call always belongs to
    /// the entered trace). Defaulted so the ~40 tier-1a construction sites are
    /// untouched. The dispatcher maps `(final_trace_id, exit_instr)` → the final
    /// trace; with no linking yet this is always the entered trace.
    final_trace_id: u32 = NO_TRACE_ID,
    /// 2.3b-0 (doc 17): iterations committed by the FINAL trace's OWN loop, as
    /// opposed to `completed` which is the chain-cumulative count (`rbx`). Native
    /// derives its raw count as `completed − entry_rbx`, where `entry_rbx` is the
    /// value at final-body entry. For peeled code, nonzero raw progress gains one
    /// guest iteration for the run-once region. Unchained, non-peeled executions
    /// have equal local and cumulative counts. A child entered under the shared
    /// frame inherits its parent's `rbx`, and the accounting that steers
    /// recording (`onSideExit`) must use this local count, never the inflated
    /// cumulative one. Defaulted to 0 so the ~40 tier-1a construction sites are
    /// untouched; `local_completed` is only ever READ on the native chained path
    /// (`driveChain`, `tier == .native_only`) — the tier-1a chain path reads
    /// `completed` directly (a single `execute` is never fused, so its local count IS
    /// its `completed`).
    local_completed: usize = 0,
    /// 2.3c-0b (doc 17): why the final body exited, disambiguating the overloaded
    /// `exit_instr == maxInt`. Native marshals it from `NativeResult.exit_reason`;
    /// tier-1a leaves it `.normal` (a single `execute` either takes a real guard exit
    /// or completes cleanly — it has no hoisted-entry-guard prologue to fail).
    /// Defaulted so the ~40 tier-1a construction sites are untouched; only ever READ on
    /// the native chained path (`driveChain`, `tier == .native_only`).
    exit_reason: ExitReason = .normal,
    /// Doc 45 D6: one-based index into `TraceCode.exit_snapshots` selecting the
    /// record the executor restored for a `.committed` or `.raise` exit; the
    /// dispatcher resumes tier-0 (or parks the error) at that record's
    /// `resume_pc`. 0 (defaulted, construction sites untouched) everywhere
    /// else — entry-replay exits, prologue failures, terminals. Tier-1a
    /// fills it at its shared exit point; natively the restore stamps it.
    snapshot_id: u32 = 0,
    /// Valid only for the restored snapshot's frames_len prefix. Read before
    /// any GC allocation: the VM publishes these as frame roots on resume.
    exit_closures: ExitClosures = undefined,
    /// Doc 89 §6.19 E2: `exit_closures` was written: a framed exit restored
    /// its record, or the run was entered inside inlined frames and brought
    /// theirs along. `stageExitFrames` keeps the closures when it is set.
    closures_set: bool = false,
    /// Doc 45 D5: the `table_runtime.Status` ordinal of the effect-shim
    /// failure behind a `.raise` exit (nonzero there, 0 everywhere
    /// else). Kept as the raw C-ABI status — the dispatcher owns the
    /// status→`Error` mapping — so the future native exit stub can bake the
    /// shim's return register verbatim.
    runtime_error: u32 = 0,
    /// Doc 45 D6 activation contract for precise exits: the frame-window
    /// base and inlined-frame depth the snapshot's slots are relative to.
    /// P2 precise recording refuses frame inlining outright, so tier-1a
    /// always reports the anchor activation (base 0, depth 0) and the
    /// dispatcher asserts exactly that before consuming a precise exit —
    /// the fields exist so the assert (and the wire shape the native
    /// executor will fill) is explicit rather than implied.
    activation_base: u32 = 0,
    activation_depth: u32 = 0,
    /// 2.3c-2a (doc 17): number of exit-materializations the (possibly fused) native
    /// span recorded in `NativeResult`'s per-transition ledger. 1 for an un-fused run;
    /// >1 when an armed slot chained bodies under the shared frame (a `C→I` `.link`
    /// fusion records 2 — C's terminal exit then I's). In 2.3c-2a the ledger ENTRIES
    /// are not carried here (the drain still reads scalar fields); `runLinkedBurst`
    /// consumes them in 2.3c-2b. Native only — tier-1a leaves it 0 (defaulted, so the
    /// ~40 tier-1a construction sites are untouched).
    ledger_len: usize = 0,
    /// Doc 17 B-3 frozen silent-burst ABI. Tier-1a and B-3a native runs leave these
    /// zero; B-3b will consume them through the universal native-result drain.
    silent_active: u64 = 0,
    silent_transitions: u64 = 0,
    silent_budget: u64 = 0,
    barren_budget: u64 = 0,
    silent_cell: u64 = 0,
    cur_zero_run: u64 = 0,
    silent_cum: u64 = 0,
    /// Address of the `SilentExitMetadata` of the LAST promoted edge that fired.
    /// Round-6 exactness: the terminal edge is measured, never reconstructed from
    /// the transition count (see `TraceState.silentCellOwner`).
    silent_last_cell: u64 = 0,
    /// Doc 88 §7.2: head of the call's touched chain (the metadata of every
    /// promoted edge that fired, linked through `touched_next`).
    silent_touched: u64 = 0,
    /// Doc 44 D11 / doc 54: how many REAL VM frames the native run pushed via
    /// the inline self-call push sequence, plus one credit per borrowed pop
    /// (see `popped_frames`). Nonzero breaks the old
    /// episode invariant "a native run never changes the VM frame stack":
    /// BOTH dispatcher consumers must branch on it FIRST — before the silent
    /// drain, the seed-decline handlers, the D10 burst consumer, and every
    /// scalar head consumer — because those all reason against the ENTRY
    /// activation while the top frame is now the descent's leaf. Native only;
    /// tier-1a leaves it 0 (defaulted, construction sites untouched).
    pushed_frames: u64 = 0,
    /// Doc 44 D12c / doc 54 P1: how many episode-pushed frames the native
    /// run popped back via the inline pop sequence. A pop of a frame the
    /// episode did NOT push (a continuation page's entry frame, validated by
    /// the emitted borrowed-frame walls) credits `pushed_frames` as it pops,
    /// so the net floor (`pushed - popped` = frames the episode owns) stays
    /// non-negative and `popped_frames > 0` still implies `pushed_frames > 0`:
    /// the dispatchers' pushed-frame branch routes every frame-motion result.
    /// Native only; tier-1a leaves it 0.
    popped_frames: u64 = 0,
    /// Doc 54 P2: the episode took at least one ROW-FREE cross-page
    /// frame-motion transition (`.ret_cont`/`.call_head` armed hit with an
    /// empty ledger). Selects the totals path in `consumePushedDescent`:
    /// the ledger is then always empty-plus-final (zero intermediate rows;
    /// the final row's owner is the exiting page, NOT the entered trace),
    /// and the per-slot hit counters published to the seed ctx's touched
    /// list carry the transition counts. Implies `pushed_frames > 0`
    /// (asserted at the marshal). Native only; tier-1a leaves it false.
    frame_motion_taken: bool = false,
    /// Doc 89 §6.15 link contract part 4: a native glue's entry wall
    /// declined (`.prologue_fail`) at the motion permission or the unicode
    /// pin, which read no state, so every sibling with the same pops would
    /// decline too. False for every other result. Native only.
    glue_motion_held: bool = false,
};

/// 2.3c-2c (doc 17): which exit-materialization SITE appended a ledger entry —
/// the static discriminator the generic `replayLedger` needs to classify a hop's
/// coherent-resume contract without re-deriving it from the trace IR. There is
/// exactly one value per native exit-materialization site (see `emitLedgerAppend`
/// callers in `nativegen.zig`); the append bakes the site's compile-time constant.
/// Finer distinctions WITHIN `.deopt` (ordinary source-branch guard vs. ordinary
/// numeric-for loop-done vs. plain mid-loop guard) stay derived from `exit` + the
/// trace IR (`guardExitPc` + `for_loop`) exactly as the ≤2-entry drain does today —
/// they all share one emit site and one resume contract (tier-0 at the exit PC), so
/// they need no separate kind.
pub const LedgerKind = enum(u32) {
    /// `.link` terminal hand-off (single-contract). Chain source when its slot is
    /// armed; the linked child is the inner root at `.link.aux`. Regs coherent at
    /// that inner PC.
    link_terminal = 0,
    /// Numeric-`for` loop-done, LINKED materialization (mode 1): the final iteration's
    /// post-guard stores + phi snapshot were committed, so regs are coherent at the
    /// continuation anchor PC. Chain source when its `slot[ei]` is armed (2.3c-2c).
    loop_done_linked = 1,
    /// The shared `deopt_exit` flush: an ordinary per-guard side exit, an ordinary
    /// (mode 0) numeric-`for` loop-done deopt, or a plain mid-loop guard. Regs coherent
    /// at the guard's exit PC for tier-0 replay. Chain source when the mini-stub's
    /// `slot[ei]` is armed (2.3c-1, source-branch guards).
    deopt = 2,
    /// A hoisted entry-type guard failed pre-commit (`exit_instr = -1`,
    /// `reason = .prologue_fail`). Always terminal — never a chain source.
    prologue_fail = 3,
    /// Part A-v (doc 17): a composite-guard bridge committed the parent trace's
    /// dominating phi updates before handing off to an outer-loop successor.
    /// A-v emits this site but never arms it, so no runtime ledger can contain
    /// this kind until A-vii lands the arm and replay contract.
    region_bridge = 4,
    /// Doc 22 §B.2: a seeded page's entry prologue declined on `hash_cell`
    /// validation (`reason = .seed_hash_decline`, `exit_instr = -1`). Always
    /// terminal — the decline happens before the body runs, never a chain source.
    seed_hash_decline = 5,
    /// Doc 22 §B.2: a seeded page's entry prologue declined on slab capacity
    /// (`reason = .seed_capacity_decline`, `exit_instr = -1`, nothing written).
    /// Always terminal.
    seed_capacity_decline = 6,
    /// Doc 44 P0: a head trace's `.terminal` completion — the one-shot φ
    /// writeback committed and tier-0 resumes at the terminal's resume pc.
    /// Always a natural terminal, never a chain source (the dispatcher's
    /// terminal consumer owns resumption; no slot indirection is emitted).
    head_terminal = 7,
    /// Doc 44 D12c: a `.terminal(return_interp)` whose native pop epilogue
    /// COMMITTED (doc 54 P1: the inline sequence): the episode popped one
    /// of its own pushed frames, so the top frame is the popped-into CALLER
    /// and regs are coherent at its frozen one-past-call cursor. With no
    /// `.ret_cont` links armed yet this row is always FINAL (the pop exits
    /// plain); once links land it doubles as the transition row for a pop
    /// that dispatched into a cont page. A DECLINED pop appends the ordinary
    /// `head_terminal` row instead — the two kinds are what let the
    /// dispatcher's motion consumer tell "resume the caller at its cursor"
    /// from "re-execute the leaf's ret at `term.aux`".
    ret_pop = 8,
    /// A continuation page committed a native self-call push and dispatched
    /// through its `.call_head` link into the proto's head page.
    call_push = 9,
    // 10 and 11 were doc 45's `precise_deopt` and `precise_error`, retired
    // by doc 89 §6.17 P2 (`committed` and `raise`) and not reused.
    /// Doc 56 Phase 4: a native exit adapter materialized the tier-0 state at
    /// the exit's resume pc `P` (`reason = .exit_side`): the earlier
    /// bytecodes' sunk stores, the carried homes and the exit snapshot. The
    /// interrupted iteration is committed forward up to `P`. Always terminal
    /// in Phase 4 (the adapter returns to the runtime) and only ever written
    /// by the dispatcher's direct entry with an empty ledger, so no chain
    /// ledger can contain it until Phase 5 adds the direct jump and its
    /// replay arm.
    exit_side = 12,
    /// Doc 77: the `.loop` back-edge saw `Heap.interrupt_requested`. The laps
    /// up to this row are committed (`cum`), the carried homes are flushed, and
    /// the slab is coherent at the owner's anchor: the same state a coarse
    /// deopt leaves, but with no guard identity (`exit_instr = maxInt`,
    /// reason `.normal`). Always terminal and never a chain source: the stub
    /// returns to `shared_exit`, never through a slot.
    interrupt = 13,
    /// Doc 89 §6.2: a committed trace's exit that restores its record
    /// (`exit_attach.exitRestoresRecord`). `restoreExit` applied the exit's
    /// sunk stores and wrote its record, so the slab is the tier-0 state at
    /// the record's resume pc, mid-iteration (`reason = .committed`,
    /// `snapshot_id` = the record). Terminal: the tail leaves through
    /// `shared_exit`. An `inline_effects` page is never chained into or
    /// fused, but a one-shot one may be armed into by `.sibling_handoff`,
    /// `.ret_cont` or `.call_head` (`arm`), so its row can end a head burst
    /// or a pushed descent after other rows.
    committed = 14,
    /// Doc 45 D6, doc 89 §6.17 P2: an `inline_effects` page's callout FAILED
    /// (nonzero status): the record is restored, `runtime_error` stamped,
    /// and the body exits `.raise`. Always terminal; the dispatcher parks
    /// the mapped error at the record's `resume_pc` without re-execution.
    raise = 15,
    /// A seeded page's entry prologue declined on upvalue/alias mismatch
    /// (`reason = .seed_mismatch_decline`, `exit_instr = -1`). Always terminal.
    seed_mismatch_decline = 16,

    /// Whether a row of this kind proves the burst COMMITTED guest work at
    /// that exit, independent of the `cum` back-edge counter. `cum` counts
    /// only taken loop back-edges, so a segment that ran a body and then
    /// committed through a completion exit — a one-trip loop's
    /// `loop_done_linked`, a continuation page's `link_terminal` — advances
    /// the guest while leaving `cum` flat. Zero-progress detectors must
    /// count these rows as progress (doc 55 §1). Conservative: a kind that
    /// commits nothing (`.deopt` re-runs its iteration in tier 0; the
    /// declines run no body) or ends in an error (`.raise`) is
    /// NOT proof. A `.deopt` row proves progress on its own only through
    /// `cum`; the detector still credits a later committing row in its suffix.
    pub fn commitsGuestWork(self: LedgerKind) bool {
        return switch (self) {
            .link_terminal,
            .loop_done_linked,
            .region_bridge,
            .head_terminal,
            .ret_pop,
            .call_push,
            // The interrupted iteration is committed forward up to `P`.
            .exit_side,
            // An ordinary committed trace restores a record only with work
            // past the iteration start. An `inline_effects` trace restores
            // every record it names, one at the iteration start included
            // (doc 89 §6.17 P2; P1 wrote such rows `.precise_deopt`, which
            // did not count). Three arms put such a row after another
            // (`arm`): `.ret_cont` and `.call_head`, whose preceding row
            // (`.ret_pop`/`.call_push`) already counts, and a one-shot's
            // `.sibling_handoff`. The provenance drain deletes any edge with
            // a committed parent or an `inline_effects` child, so a verdict
            // sees the row only after an entry-replay head (committed exits
            // off, or a head whose one-shot shape refused commit) and a
            // non-inline sibling it handed off to. Crediting it there keeps a sound arm alive,
            // nothing more: a head burst is capped and walk-bounded, so no
            // run livelocks and no result changes.
            .committed,
            => true,
            .deopt,
            .prologue_fail,
            .seed_hash_decline,
            .seed_capacity_decline,
            .seed_mismatch_decline,
            .raise,
            // The laps it ends are already in `cum`; the exit itself commits
            // nothing further.
            .interrupt,
            => false,
        };
    }
};

/// 2.3c-2c (doc 17): what a chain-source exit DID with its (possibly armed) slot —
/// the signal the generic `replayLedger` needs to tell a forced yield apart from a
/// natural terminal, which position alone cannot (both are the LAST ledger entry).
/// Only `.yielded` is stamped at runtime (in the static forced-yield branch of
/// `emitForcedYieldCheck`); `.normal` is the default every append writes.
/// `.normal` is deliberately two-in-one — a non-final `.normal` entry DISPATCHED
/// (an armed slot carried control into the successor recorded next), a final
/// `.normal` entry is a natural TERMINAL (unarmed → `shared_exit`, or a plain
/// deopt/prologue-fail). Replay disambiguates those two by position; the successor-
/// adjacency validation (2.3c-2c) is what makes the positional inference sound.
pub const LedgerOutcome = enum(u32) {
    /// Dispatched into a successor (non-final) OR a natural terminal (final).
    normal = 0,
    /// Forced yield: an ARMED chain source hit a full ledger (`ledger_len == CAP`)
    /// and jumped to `shared_exit` instead of its child, bounding the closed cycle.
    /// The cycle may not be finished — the driver re-enters at the coherent resume
    /// PC to continue it.
    yielded = 1,
};

/// 2.3c-2b (doc 17): one decoded entry from the native per-transition ledger. A
/// fused native span returns ONE `NativeResult` whose scalar fields describe only
/// the TERMINAL body; `runLinkedBurst` copies the parallel `ledger_*[0..ledger_len]`
/// arrays into a `TraceState`-owned scratch of these (via `runCapturingLedger`) and
/// replays each recorded hop instead of reading the terminal-only scalars. `cum` is
/// the cumulative `rbx` at that exit; the per-segment local of entry `i` is
/// `cum[i] − cum[i-1]` (`cum[-1] = 0`, the trampoline-zeroed call-start `rbx`).
pub const LedgerEntry = struct {
    /// Cumulative `rbx` (enclosing-iteration counter) at this exit.
    cum: usize,
    /// `Trace.id` whose body performed this exit.
    id: u32,
    /// That exit's `exit_instr` (`maxInt(u32)` for a prologue fail).
    exit: u32,
    /// Why the body exited (`.normal` / `.prologue_fail`).
    reason: ExitReason,
    /// 2.3c-2c: the exit-materialization site that appended this entry. Written by
    /// `emitLedgerAppend` from a per-site compile-time constant; only READ by the
    /// generic `replayLedger` (2.3c-2c) — inert until then.
    kind: LedgerKind = .deopt,
    /// 2.3c-2c: whether this exit force-yielded. Default `.normal`; the forced-yield
    /// branch stamps `.yielded`. Only READ by the generic `replayLedger` — inert
    /// until the cycle can fill the ledger (2.3c-2e).
    outcome: LedgerOutcome = .normal,
};

test "execution contract defaults" {
    const result = ExecResult{ .completed = 3, .exit_instr = 7 };
    try std.testing.expectEqual(NO_TRACE_ID, result.final_trace_id);
    try std.testing.expectEqual(@as(usize, 0), result.local_completed);
    try std.testing.expectEqual(ExitReason.normal, result.exit_reason);
    try std.testing.expectEqual(@as(usize, 0), result.ledger_len);
    try std.testing.expectEqual(@as(u64, 0), result.silent_last_cell);

    const entry = LedgerEntry{ .cum = 3, .id = 11, .exit = 7, .reason = .normal };
    try std.testing.expectEqual(LedgerKind.deopt, entry.kind);
    try std.testing.expectEqual(LedgerOutcome.normal, entry.outcome);
}

test "execution contract wire ordinals and capacity" {
    try std.testing.expectEqual(@as(u32, 0), @backingInt(ExitReason.normal));
    try std.testing.expectEqual(@as(u32, 1), @backingInt(ExitReason.prologue_fail));
    try std.testing.expectEqual(@as(u32, 2), @backingInt(ExitReason.seed_hash_decline));
    try std.testing.expectEqual(@as(u32, 3), @backingInt(ExitReason.seed_capacity_decline));
    try std.testing.expectEqual(@as(u32, 6), @backingInt(ExitReason.exit_side));
    try std.testing.expectEqual(@as(u32, 7), @backingInt(ExitReason.committed));
    try std.testing.expectEqual(@as(u32, 8), @backingInt(ExitReason.raise));
    try std.testing.expectEqual(@as(u32, 9), @backingInt(ExitReason.seed_mismatch_decline));
    try std.testing.expectEqual(@as(u32, 0), @backingInt(LedgerKind.link_terminal));
    try std.testing.expectEqual(@as(u32, 1), @backingInt(LedgerKind.loop_done_linked));
    try std.testing.expectEqual(@as(u32, 2), @backingInt(LedgerKind.deopt));
    try std.testing.expectEqual(@as(u32, 3), @backingInt(LedgerKind.prologue_fail));
    try std.testing.expectEqual(@as(u32, 4), @backingInt(LedgerKind.region_bridge));
    try std.testing.expectEqual(@as(u32, 5), @backingInt(LedgerKind.seed_hash_decline));
    try std.testing.expectEqual(@as(u32, 6), @backingInt(LedgerKind.seed_capacity_decline));
    try std.testing.expectEqual(@as(u32, 7), @backingInt(LedgerKind.head_terminal));
    try std.testing.expectEqual(@as(u32, 8), @backingInt(LedgerKind.ret_pop));
    try std.testing.expectEqual(@as(u32, 9), @backingInt(LedgerKind.call_push));
    try std.testing.expectEqual(@as(u32, 12), @backingInt(LedgerKind.exit_side));
    try std.testing.expectEqual(@as(u32, 13), @backingInt(LedgerKind.interrupt));
    try std.testing.expectEqual(@as(u32, 14), @backingInt(LedgerKind.committed));
    try std.testing.expectEqual(@as(u32, 15), @backingInt(LedgerKind.raise));
    try std.testing.expectEqual(@as(u32, 16), @backingInt(LedgerKind.seed_mismatch_decline));
    try std.testing.expectEqual(@as(u32, 0), @backingInt(LedgerOutcome.normal));
    try std.testing.expectEqual(@as(u32, 1), @backingInt(LedgerOutcome.yielded));
    try std.testing.expectEqual(@as(usize, 32), LEDGER_CAP);
}
