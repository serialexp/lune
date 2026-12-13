//! Mutable lifecycle record for one committed trace.
//!
//! The immutable, owned `TraceCode` payload is embedded by value. Registry and
//! coordinator layers own `TraceRecord` allocations and may mutate the runtime
//! lifecycle fields without making code consumers depend on those layers.

const std = @import("std");
const nativegen = @import("nativegen.zig");
const trace_code = @import("trace_code.zig");
const trace_ir = @import("trace_ir.zig");
const value = @import("value.zig");

const TraceCode = trace_code.TraceCode;
const ExitSide = @import("trace_exit_attach.zig").ExitSide;

/// Doc 20 (patched trace entry) §R4-2: per-trace entry-patch lifecycle.
/// Suppression is split by reason because the arms have different wake behaviour
/// (§R5-2, §R6-2): `.suppressed_incumbent` is woken only by its recorded
/// incumbent's tombstone; `.suppressed_capacity` by ANY tombstone;
/// `.suppressed_permanent` (not-`.compiled`, ambiguous patch pc — properties
/// that never change) is never woken, the trace simply keeps entering via the
/// walk.
pub const EntryPatchState = enum {
    eligible,
    pending,
    bound,
    suppressed_incumbent,
    suppressed_capacity,
    suppressed_permanent,
};

/// One wanted exit's bounds on reaching a child (doc 89 §6.15 item 4 and
/// review round 18), each capped at `tryside`. Four bits a count
/// (`Config.tryside` is a `u4`) keep it at two bytes an exit: at three,
/// repack ran 0.14% more instructions.
pub const ExitSideBudget = packed struct(u16) {
    /// Firings the exit side was offered that bound no child.
    attempts: u4 = 0,
    /// Recordings the exit requested.
    requests: u4 = 0,
    /// Nonzero while a retry is owed: a recording the exit requested ended
    /// `.link_peel` (`trace_link.oweExitSideRetry`), so its next request
    /// arms uncounted and the exit does not give up before it. The value
    /// is the refused arms the owed retry still outlives: `tryside` when
    /// owed, one less per refusal, and at zero nothing is owed any more.
    retry_refusals: u4 = 0,
    /// While a retry is owed, the firings it still keeps from giving the
    /// exit up (a firing at the attempt or firing limit): `tryside` when
    /// owed, one less per such firing; the one after them gives up.
    retry_firings: u4 = 0,

    pub fn retryOwed(self: ExitSideBudget) bool {
        return self.retry_refusals != 0;
    }

    pub fn dropRetry(self: *ExitSideBudget) void {
        self.retry_refusals = 0;
        self.retry_firings = 0;
    }
};

/// A completed, cached trace: the recorded IR plus the entry/exit snapshots that
/// connect it back to tier-0 register slots. The IR is immutable once
/// committed; a trace leaves the cache only wholesale (`removeTrace` /
/// `clearCache` — see the lifecycle doc).
pub const TraceRecord = struct {
    /// Stable, monotonically-assigned identity (P-B, doc 17). Unlike the cache
    /// index (`traceIndex`, which `swapRemove` shuffles), this is assigned once at
    /// finalize from `TraceState.registry.next_trace_id` and NEVER reused — so it can be
    /// baked into native exit code as `final_trace_id` and resolved back via
    /// `traceById` even after unrelated traces retire. Default 0 for hand-built test
    /// traces that never go through finalize (they don't chain, so id collisions are
    /// harmless — the dispatcher's id path only runs for real recorded traces).
    id: u32 = 0,
    /// Doc 20 §R7-2: back-reference to this trace's entry-patch registry slot
    /// while entry-patch-bound, else null. Lets `removeTrace` mark the slot
    /// (clear `live`, set pending) in O(1) BEFORE destruction, and lets
    /// qualification assert a trace never binds two slots.
    entry_slot: ?u16 = null,
    /// Doc 20 §R4-2: the per-trace entry-patch state machine. The receipt
    /// funnel (`accountTraceRun`) may make exactly ONE transition —
    /// `.eligible → .pending` — behind a single state compare, so a `.bound`
    /// trace's productive receipts cost one never-taken branch. Every other
    /// transition happens at the safe-point drain (`drainEntryPatchWork`) or
    /// an unpatch (`unpatchSlot`), all deterministic events.
    entry_patch: EntryPatchState = .eligible,
    /// Valid ONLY while `entry_patch == .suppressed_incumbent`: the registry
    /// slot index of the live incumbent that blocked this trace's install.
    /// Its tombstone (and only its) wakes this trace back to `.eligible`.
    entry_patch_incumbent: u16 = 0,
    /// Doc 61 §7.1 item 5: set by `TraceState.removeTraces` on every member
    /// of the batch being retired, so each teardown pass can test membership
    /// with one load. Never set on a published, surviving trace.
    doomed: bool = false,
    /// Memo of `EntryRegistry.resolvePatchPc` for this trace's anchor: a pure
    /// function of immutable bytecode, so a re-install after an unpatch (or a
    /// bulk entry-patch drain) does no bytecode scan. `patch_pc_known` false =
    /// not resolved yet; `patch_pc` null = unresolvable (permanent).
    patch_pc_known: bool = false,
    patch_pc: ?u32 = null,
    /// Immutable, owned payload consumed by execution, serialization, and lowering.
    code: TraceCode,
    /// Tier-1b native-codegen cache (Phase 8): lazily compiled machine code for
    /// this trace, or a terminal `unsupported` verdict. `unattempted` until the
    /// first native dispatch (`TraceState.nativeFor`). Runtime-only — not part of
    /// the serialized trace; the page is freed in `destroy`.
    native: nativegen.NativeState = .unattempted,
    /// Runtime counter: how many times this trace has committed a useful
    /// number of iterations (>= `min_useful`).  Used by `findTrace` to
    /// return the most-successful trace first — a stable frequency-based
    /// priority that does not thrash on alternating types.
    hit_count: u64 = 0,
    /// Cumulative completed iterations from short-trip entries (`0 < completed <
    /// min_useful`) while `entry_patch == .eligible`. Lets consistently
    /// productive short loops (`for k = 1, 3`, etc.) qualify for an entry patch
    /// (`jfor_loop` + `enterLoopLane`) once their total work reaches `min_useful`
    /// instead of paying the unpatched `enterSelectedTrace` walk forever.
    short_trip_iters: u32 = 0,
    /// Consecutive native-prologue refusals for this candidate. Any body entry
    /// resets the streak; a maxed streak suppresses only this trace.
    consec_refusals: u32 = 0,
    /// One-shot prologue-refusal hotness counter (parallels `exit_counts` for
    /// hoisted entry guards whose failure carries `exit_instr == maxInt`).
    /// Crossing `hotexit` raises `wants_head_sibling` so polymorphic one-shot
    /// anchors record their alternate type/shape specializations; retired to
    /// `EXIT_COUNT_DONE` once another sibling completes.
    prologue_fail_count: u8 = 0,
    /// Permanent bitmask of non-branch exits (`exit_instr < 64`) that hit a
    /// full-cap head-burst yield and were disarmed to break a cycle; never
    /// cleared on arm/disarm so the cycle cannot re-arm.
    sibling_banned_exits: u64 = 0,

    /// B-iv.3 backoff: the exit whose composite-bridge arm pipeline last ran in
    /// full and declined because the child's page was not stub-enterable.
    /// `maybeArmCompositeExit` short-circuits on a hit, so a durably
    /// non-enterable child costs ONE full pipeline run per
    /// (activation x `region_defs_gen`) instead of one per terminal composite
    /// deopt. Purely an accelerator: it can only skip work that would have
    /// declined identically, never change an arm decision that would otherwise
    /// have been made. `maxInt` = no memo. Runtime-only — not serialized.
    bridge_decline_exit: u32 = std.math.maxInt(u32),
    /// `region_defs_gen` the memo was stamped under; 0 = never stamped.
    bridge_decline_gen: u32 = 0,
    /// `region_context.call_seq` the memo was stamped under.
    bridge_decline_seq: u64 = 0,
    /// Doc 88 §7.2: drain scratch — the latest silent-transition ordinal of
    /// any promoted edge that fired out of this trace in the native call
    /// being drained (`silentSiblingEvidence`'s return evidence), valid only
    /// while `silent_latest_seq` equals the registry's `drain_seq`; a stamp
    /// from an earlier drain reads as 0 and is never cleared
    /// (`native_physical.noteFiringOutOfParent`). Runtime-only — not
    /// serialized.
    silent_latest_out: u64 = 0,
    silent_latest_seq: u64 = 0,

    /// The registry's per-anchor list (`TraceRegistry.by_anchor`): the
    /// neighbouring published traces at this record's anchor, in cache order.
    /// Owned by the registry; null while unpublished.
    anchor_prev: ?*TraceRecord = null,
    anchor_next: ?*TraceRecord = null,
    /// Doc 84 §4.1: may this trace's anchor have an entry in
    /// `TraceState.penalty` / `TraceState.gate` (the dispatch gate)? A FALSE
    /// mark is exact: the anchor is in neither map. True means "in the map,
    /// or unknown". Unpublished and detached traces carry true (the
    /// registry sets it on link and unlink), so a receipt on a trace retired
    /// mid-entry takes the exact hash path. For a published trace, the
    /// publish site sets both marks from the maps, and the maps' funnels
    /// (`penaltyEntry`, `removePenalty`, `bumpGateEntry`,
    /// `clearDispatchGate`) keep every published trace at the anchor exact.
    /// The productive receipt and the quiet one-shot path read them with one
    /// load instead of a hash or a whole-map emptiness test.
    /// `TraceState.assertAnchorMarks` checks the false case in Safe builds.
    anchor_penalty: bool = true,
    anchor_gate: bool = true,
    /// On its anchor's list (`anchor_prev`/`anchor_next` valid). Set and
    /// cleared by the registry's link/unlink. Lets the map funnels walk an
    /// anchor's traces from one of them without hashing the anchor.
    anchor_linked: bool = false,

    /// Memo for `TraceState.hasNativeLoopDoneLink` — a pure function of this
    /// trace's instrs (fixed after commit), its dispatch proto (fixed: the
    /// anchor proto), and the trace cache contents (covered by
    /// `TraceState.registry.cache_gen`). Ran per NATIVE DISPATCH before; now one gen
    /// compare in steady state. Gen 0 = never computed.
    ldl_memo_gen: u32 = 0,
    ldl_memo: bool = false,

    /// Pall's per-snapshot exit hotcount (`snap->count`, lj_trace.c
    /// `trace_hotside`): one taken-exit counter per committed instruction index,
    /// bumped by `noteTakenExit` on EVERY taken exit through that instruction.
    /// `EXIT_COUNT_DONE` (255, LuaJIT's `SNAPCOUNT_DONE`) latches once a side
    /// trace triggered by this exit commits — the exit is never counted again.
    /// Alloc-once at commit (FAIL-SOFT: an OOM leaves it empty and
    /// `noteTakenExit` bounds-checks, costing hotness, never correctness — same
    /// rationale as `bridge_cand`); empty for hand-built test traces; owned;
    /// freed in `destroy`; never serialized. Per-receipt cost is one direct
    /// byte RMW — no hashing (the Part S lesson below: a per-receipt hashmap
    /// probe was a measured 15% regression).
    exit_counts: []u8 = &.{},
    /// Doc 56 §4.4 (Phase 3): the exit-side state of each instruction
    /// (`ExitSide`, one byte each), indexed like `exit_counts`. Allocated at
    /// commit only when the trace has an attachable exit; FAIL-SOFT (an OOM
    /// or a trace without attachable exits leaves it empty, and every exit
    /// keeps today's anchor-coherent path). A pure function of the receipt
    /// stream. Owned; freed in `destroy`; never serialized.
    exit_side: []ExitSide = &.{},
    /// Doc 56 §4.8.3 R4 (G4): per exit, the consecutive firings of an
    /// ATTACHED exit whose chain at `P` did not link (no continuation there
    /// fits what this exit brings). Reset by a firing that links; at
    /// `tryside` the exit gives up. Allocated with `exit_side` (both or
    /// neither), indexed like it. Owned; freed in `destroy`; never
    /// serialized.
    exit_side_misses: []u8 = &.{},
    /// Doc 89 §6.15 item 4: per exit, the firings of a WANTED own-record
    /// exit (`trace_exit_attach.usesOwnRecord`) that could have taken its
    /// adapter and did not bind a child. Such an exit heats on every route
    /// (a chain or burst reaches it as often as a direct run does), so its
    /// give-up counts attempts, not firings: at `tryside` it gives up.
    /// Beside it (doc 89 review round 18), the recordings the exit has
    /// requested (`trace_link.requestExitSideRecording`): at most `tryside`,
    /// whatever charged or did not charge the firings that asked.
    /// Reset wherever `exit_counts` and `exit_side_misses` are (bind,
    /// give-up, revival). Allocated with `exit_side` (all four or none),
    /// indexed like it. Owned; freed in `destroy`; never serialized.
    exit_side_budget: []ExitSideBudget = &.{},
    /// Doc 64 §10 step 3: per exit, the entry pc of the child an ATTACHED
    /// exit is bound to (`exitSideTarget`'s `entry_pc`: `P` for a
    /// continuation, the header for a loop root behind the marker at `P`),
    /// or `NO_EXIT_SIDE_ENTRY`. Which of the two serves an exit depends on
    /// the slab's types at run time, so the region topology reads this
    /// instead of guessing (`resolveSuccessorAnchor`). Allocated with
    /// `exit_side` (all three or none), indexed like it. Owned; freed in
    /// `destroy`; never serialized.
    exit_side_entry: []u32 = &.{},
    /// Doc 56 (`maxside`, LuaJIT's `J->param[JIT_P_maxside]`): how many
    /// exit-side children this trace has bound. Once it reaches `maxside`
    /// no further exit of this trace becomes wanted.
    side_children: u32 = 0,

    /// Part S — the sibling-handoff watch, deliberately a THREE-SCALAR, one-slot,
    /// allocation-free counter rather than a `(trace, exit) -> u32` side map.
    ///
    /// The first cut of Part S kept a `sibling_counts` hashmap keyed by `ExitKey` and
    /// resolved its owner with a `traceById` linear scan, both executed on EVERY
    /// dispatcher burst terminal (472k times on nsieve N=9). Measured: the bookkeeping
    /// cost more than the handoff saved — a 26% burst reduction that came out 15%
    /// SLOWER on the clock. The counter therefore has to be free, not merely cheap:
    ///
    ///   * one watched exit at a time (`sibling_watch_exit`), so a receipt is a `u32`
    ///     compare and an increment — no hashing, no probe, no allocation;
    ///   * eligibility is only consulted when the watch MOVES, not per receipt;
    ///   * `sibling_arms` is a COUNT, and its only per-receipt job is the `== 0` fast
    ///     reject in `hasArmedSiblingHandoff`.
    ///
    /// A count rather than a bool because a trace can have several hot exits and each
    /// deserves its own handoff. The first cut latched a bool on the first arm, which
    /// silently capped nsieve at ONE arm: exit 9 fused, and exit 16 — still terminating
    /// 304k bursts, half the remaining seam — could never be watched again. After the
    /// arm the watch resets so the next exit can qualify; an exit that is already armed
    /// is rejected by `siblingHandoffEligible`, so it cannot re-arm.
    ///
    /// Determinism is unchanged: all three are pure functions of the receipt stream,
    /// in receipt order. The one-slot watch is *less* eager than a full per-exit map
    /// (two co-hot exits qualify one after the other, not simultaneously), which can
    /// only ever DELAY an arm — never arm something a map wouldn't have.
    sibling_watch_exit: u32 = std.math.maxInt(u32),
    sibling_watch_count: u32 = 0,
    sibling_arms: u32 = 0,
    /// Single-slot INELIGIBLE-exit memo for `noteSiblingTerminal`: the last exit
    /// whose `siblingHandoffEligible` came back false. Repeat receipts at that
    /// exit are one `u32` compare instead of a full eligibility re-scan (measured:
    /// nsieve terminated 84k bursts/run at one statically-ineligible exit, each
    /// re-running the armed-links scan + bridge memo + branch-source test — ~5%
    /// wall-clock). Sound because eligibility for a fixed `(trace, exit)` is
    /// static EXCEPT for the armed-slot exclusion, so the memo is cleared wherever
    /// the arm set touching this trace changes (`clearSiblingLatch`, a successful
    /// sibling arm).
    sibling_reject_exit: u32 = std.math.maxInt(u32),
    /// D12c allocation-free hotguard evidence for the K dynamic return resume
    /// PCs. Fib alternates two PCs on the same returning page, so a single
    /// last-key watch can never reach the threshold. First-observation order
    /// claims these fixed cells deterministically; there is no eviction.
    ret_cont_watch_pcs: [nativegen.RET_CONT_SLOTS]u32 = @splat(std.math.maxInt(u32)),
    ret_cont_watch_counts: [nativegen.RET_CONT_SLOTS]u32 = @splat(0),
    /// One terminal self-call per continuation page; retries remain event-counted.
    call_head_watch_count: u32 = 0,

    /// Freeze-after-qualify membership memo (task #70, the runtime-seam kill): the
    /// last `regionMemberPoint(rid, anchor)` answer for this trace, keyed by
    /// `(region_defs_gen, rid)`. `replayLedger`'s frozen fast path asks "is this
    /// row's owner anchored inside the live region's footprint" once per ROW; the
    /// answer is a pure function of the trace anchor (immutable) and the region
    /// def's `member_points`/`armable` (invalidated by bumping
    /// `TraceState.region_policy.region_defs_gen` at every `region_defs` mutation), so two
    /// scalars + a bool replace a per-row footprint scan. Gen 0 never matches
    /// (`region_defs_gen` starts at 1), so a fresh trace always recomputes.
    region_memo_rid: u64 = std.math.maxInt(u64),
    region_memo_gen: u32 = 0,
    region_memo_member: bool = false,

    /// Free a heap-allocated trace and its arrays.
    /// LuaJIT's `SNAPCOUNT_DONE` (lj_jit.h): a side trace for this exit has been
    /// committed — stop counting it. Saturation caps at `DONE - 1` so an exit can
    /// never drift into DONE by counting alone.
    pub const EXIT_COUNT_DONE: u8 = 255;
    /// `exit_side_entry` of an exit bound to no child.
    pub const NO_EXIT_SIDE_ENTRY: u32 = std.math.maxInt(u32);

    pub fn destroy(self: *TraceRecord, gpa: std.mem.Allocator) void {
        // Native pages can contain references to code-owned metadata. Tear them
        // down before releasing the immutable payload.
        self.native.deinit();
        self.code.deinit(gpa);
        if (self.exit_counts.len != 0) gpa.free(self.exit_counts); // hotexit counters
        if (self.exit_side.len != 0) gpa.free(self.exit_side);
        if (self.exit_side_misses.len != 0) gpa.free(self.exit_side_misses);
        if (self.exit_side_budget.len != 0) gpa.free(self.exit_side_budget);
        if (self.exit_side_entry.len != 0) gpa.free(self.exit_side_entry);
        gpa.destroy(self);
    }

    /// Doc 56: the exit-side state of exit `exit_instr` (`.none` when the
    /// trace carries no state array).
    pub inline fn exitSideAt(self: *const TraceRecord, exit_instr: usize) ExitSide {
        return if (exit_instr < self.exit_side.len) self.exit_side[exit_instr] else .none;
    }
};

test "trace record teardown owns record and code arrays" {
    const testing = std.testing;
    const gpa = testing.allocator;

    const record = try gpa.create(TraceRecord);
    errdefer gpa.destroy(record);

    const instrs = try gpa.alloc(trace_ir.IrInstr, 1);
    errdefer gpa.free(instrs);
    @memset(instrs, std.mem.zeroes(trace_ir.IrInstr));

    const consts = try gpa.alloc(value.Value, 1);
    errdefer gpa.free(consts);
    @memset(consts, std.mem.zeroes(value.Value));

    const entry_slots = try gpa.alloc(u16, 1);
    errdefer gpa.free(entry_slots);
    @memset(entry_slots, 0);

    const entry_guards = try gpa.alloc(trace_code.EntryGuard, 1);
    errdefer gpa.free(entry_guards);
    @memset(entry_guards, std.mem.zeroes(trace_code.EntryGuard));

    const exit_counts = try gpa.alloc(u8, 1);
    errdefer gpa.free(exit_counts);
    @memset(exit_counts, 0);

    record.* = .{
        .code = .{
            .anchor = undefined,
            .instrs = instrs,
            .consts = consts,
            .entry_slots = entry_slots,
            .entry_guards = entry_guards,
        },
        .native = .unattempted,
        .exit_counts = exit_counts,
    };
    errdefer record.destroy(gpa);

    record.destroy(gpa);
}
