//! The region data model: the types the region-accounting layer is built out of.
//!
//! A *region* is a strongly-connected component of the structural trace graph
//! that contains a cycle — the guest-logical unit the exit-branch-patching gate
//! reasons about. This module owns the vocabulary (identity, discovery output,
//! per-activation accumulator, observer caches) and nothing else.
//!
//! SCOPE, deliberately: the region *policy* — `openRegion`, `closeRegion`,
//! `flushRegionWindow`, `accountRegionProfit`, `rebuildRegions`,
//! `validateRegionBridge` and the rest — stays on `TraceState` in `trace.zig`.
//! Those functions reach into `penalty`, `gate`, `promoted_sets`, `gateAnchor`,
//! `condemnProvenanceEdgesAt` and `disarmAllLinks`; at this revision the region
//! layer IS the tiering policy layer, and there is no boundary to cut along
//! without changing behaviour. Extracting the state-free data model is the part
//! that can be done as a pure move, so it is the part that was done.

const std = @import("std");
const trace_types = @import("trace_types.zig");

const StructuralEdgeId = trace_types.StructuralEdgeId;
const ProgramPoint = trace_types.ProgramPoint;
const AnchorKey = trace_types.AnchorKey;
const ExitKey = trace_types.ExitKey;

// ---------------------------------------------------------------------------
// Region model (doc 17 §A3.3 / §A3.5 / §A8-ii, A-ii.4)
//
// A *region* is a strongly-connected component of the structural trace graph
// (`StructuralEdgeId` edges over `{proto_id, pc}` anchor nodes) that contains a
// cycle — the guest-logical unit the exit-branch-patching gate reasons about. A-ii
// made discovery/classification queryable; A-iv consumes it only into transient
// `region_profit`. No selection/gating path reads that accumulator yet.
// ---------------------------------------------------------------------------

/// Opaque interned handle for a region (doc 17 §A3.3): assigned sequentially by the
/// intern map, NEVER a bare hash. Interned on the region's canonical sorted INTERNAL
/// `StructuralEdgeId` set, so a re-recorded logically-identical region (new
/// `Trace.id`s) re-interns to the SAME id.
pub const RegionId = enum(u64) { _ };

/// Per-activation identity and accounting payload for doc 17 A-iv/A-vii. The map
/// is transient tiering state: it is never serialized. As of A-vii-c the window
/// flushes drive the penalty/gate state machine (keyed by the region OWNER
/// anchor); the accumulator itself is still never a selection input.
pub const RegionKey = struct {
    region_id: RegionId,
    activation: u64,
};

pub const RegionAccum = struct {
    outer_traversals: u64 = 0,
    window_base: u64 = 0,
    root_frame_depth: u32,
    root_call_seq: u64,
    /// A-vii qualification latch (doc 17 §A8-iii seam): true once this activation
    /// has committed at least one complete `N = min_useful` window. Structural
    /// eligibility (`RegionDef.armable`) is not profitability — A-vii-d's arm site
    /// requires BOTH. Activation-local: a fresh `openRegion` starts false.
    useful_window_seen: bool = false,
    /// Gate-fix arc (2026-08-12): consecutive CONSUMED zero-work receipts since
    /// the last credited work. At `config.max_barren_run` the streak flushes a
    /// synthetic low-yield verdict (`noteBarrenConsumed`) so a qualified
    /// activation that decays into barren-only execution is still priced.
    barren_run: u32 = 0,
    /// Freeze-after-qualify (task #70): consecutive USEFUL window flushes since
    /// the last strike. At `config.freeze_windows` the activation FREEZES —
    /// `replayLedger` stops running the full classify/choose/destination
    /// pipeline per ledger row for member→member transitions and just credits
    /// this accumulator directly (see the frozen fast path there). Any strike
    /// (`flushRegionWindow` low-yield, incl. the barren-run synthetic verdict)
    /// unfreezes and zeroes the streak, so a decaying region drops straight
    /// back to full pricing. Pure function of the receipt stream — every mode
    /// freezes/unfreezes on the same receipt.
    useful_streak: u32 = 0,
    frozen: bool = false,
};

/// Destination knowledge carried by a concrete trace receipt. A selected trace
/// is classified through `dest_entry_regions`; `.deferred` deliberately retains
/// the source accumulator until a later receipt/program-point resolves departure.
pub const RegionDestination = union(enum) {
    deferred,
    known_trace: u32,
    terminal_outside,
};

pub const RegionContext = struct {
    depth: u32,
    call_seq: u64,
};

/// Why an accumulator closed. Diagnostic only: `closeRegion` logs it under
/// `-Djit-debug` and no policy reads it (doc 64 §10 step 1).
pub const CloseReason = enum {
    /// A caller outside the receipt pipeline (tests, teardown).
    direct,
    /// Another region with the same owner opened in this activation.
    collision,
    /// The region was invalidated or tombstoned.
    invalidated,
    /// The active source region is no longer armable.
    source_not_armable,
    /// A receipt's source trace is not a member of the active region.
    source_outside,
    /// A receipt's destination is not a member of the selected region.
    destination_outside,
    /// Tier-0 reached a program point outside the region's membership.
    departure,
    /// Doc 64 step 4 (1e): a departure in the activation's own frame, past
    /// the owner loop's static extent — the owner loop finished. Every
    /// earlier tier-0 point of the activation was a member (an in-loop
    /// departure would have closed it first), so a short remainder here is
    /// a short loop, not low yield: it neither strikes nor recovers.
    loop_exit,
    /// The activation's frame returned.
    activation_drop,
    /// A physical rebuild left the region non-armable.
    non_armable,
    /// Doc 88 §3.3: the region's cycle went resident, so the region stops
    /// opening activations. Its last window neither strikes nor recovers:
    /// residency is the opposite of low yield.
    resident,
    /// Doc 89 §6.19: the region's accounting costs more than it saves, so it
    /// stops opening activations (`sleepRegion`). No verdict either.
    dormant,
    /// An outer-loop region transitioned natively (`.known_trace`) into a
    /// compiled inner loop-root trace outside the region. A productive short
    /// segment (`work > 0 and work < min_useful`) is a clean nested-loop
    /// handoff, not low-yield thrash (zero-work closes still strike).
    nested_loop_handoff,
};

/// A-vii-e.1: one proto's membership bitset for the observer fast path. Bit
/// `pc - base_pc` of `words` is set iff `{proto_id, pc}` is a member point of
/// the cached region. `words` is owned by TraceState (copied out of the def's
/// `member_points` at refresh time — never borrows def memory, so a later
/// `clearCache` def free cannot dangle it).
pub const ObserverSpan = struct {
    proto_id: u32,
    base_pc: u32,
    /// Exclusive pc bound (`base_pc + range`); pcs outside [base, limit) are
    /// non-members without touching `words`.
    limit_pc: u32,
    words: []u64,
};

/// A-vii-e.1: the single-accumulator fast path for `observeRegionProgramPoint`.
/// The observer runs PER INTERPRETED INSTRUCTION whenever `region_profit` is
/// non-empty — with A-vii-d's armable regions that is essentially the whole
/// run, and the original hashmap-iterator + linear `member_points` scan
/// measured 49% of nsieve wall time. This cache turns the survive verdict
/// (the overwhelmingly common one) into two integer compares and a bit test.
/// Valid only while `region_profit.count() == 1`; rebuilt by
/// `refreshObserverFast` at every map mutation (openRegion / closeRegion /
/// resetRegionProfit — the three funnels; clearCache resets via the third).
/// Pure accelerator: any refresh failure leaves it null and the observer takes
/// the original slow scan with identical semantics, so an OOM here cannot
/// diverge replay.
pub const ObserverFast = struct {
    key: RegionKey,
    root_frame_depth: u32,
    root_call_seq: u64,
    spans: []ObserverSpan,
    /// The def's `owner_loop`, for the departure verdict.
    owner_loop: ?OwnerLoop,
};

/// Doc 64 step 4 (1e): the static extent of a region owner's loop
/// (`bytecode.loopExtentFor` of the owner anchor), computed once when the
/// owner is elected. Null when the owner is no recognised loop header, so
/// every departure stays a `.departure`.
pub const OwnerLoop = struct {
    proto_id: u32,
    start: u32,
    end: u32,

    /// Is a tier-0 departure at `point`, in the activation's own frame
    /// (`depth`/`call_seq` against the accumulator's root), the owner loop's
    /// exit? It must lie in the owner's proto, outside the loop's extent.
    /// A departure inside the extent is a coverage gap; one in a callee or
    /// another call of the same frame depth is not this loop's exit.
    pub fn exitedAt(ol: ?OwnerLoop, point: ProgramPoint, ctx: RegionContext, root_frame_depth: u32, root_call_seq: u64) bool {
        const l = ol orelse return false;
        if (ctx.depth != root_frame_depth or ctx.call_seq != root_call_seq) return false;
        if (point.proto_id != l.proto_id) return false;
        return point.source_pc < l.start or point.source_pc > l.end;
    }
};

/// A-vii-e.2: the INLINE half of the observer fast path. `ObserverFast` removed
/// the hashmap walk but left the per-instruction *call*, and on nsieve that call
/// is the dominant cost of the whole run — `perf annotate` attributes ~70% of
/// `observeRegionProgramPoint`'s 43.5% to its prologue/epilogue (`push rbp` + five
/// callee-saved pushes + `sub rsp, 0x68`, sized by the cold slow path), not to the
/// verdict, which is a few compares and a `btq`.
///
/// So cache the ONE span the last survive verdict resolved through, keyed by the
/// exact query that produced it (`proto_id`, `depth`, `call_seq`). `observeFast`
/// re-checks all three plus the membership bit inline; the predicate in
/// `observeRegionProgramPoint` is a pure function of those inputs and the
/// `ObserverFast` cache, so identical inputs re-derive the identical verdict.
/// Only a `true` needs to be sound — a `false` merely falls through to the real
/// observer, which decides. Invalidated wholesale by `freeObserverFast` (the sole
/// owner of the borrowed `words`), so it can neither dangle nor go stale.
pub const ObserverHot = struct {
    /// Borrowed from the owning `ObserverFast` span; null = cache cold.
    words: ?[*]const u64 = null,
    proto_id: u32 = 0,
    base_pc: u32 = 0,
    /// `limit_pc - base_pc`, precomputed so the probe is one unsigned compare.
    span_pcs: u32 = 0,
    depth: u32 = 0,
    call_seq: u64 = 0,
    /// The cached accumulator's root frame depth. A point in any deeper
    /// frame survives, whatever its proto: the callees of a region's loop
    /// need no span. The maximum (no point is deeper) when there is no
    /// single accumulator to answer for.
    root_depth: u32 = std.math.maxInt(u32),
};

fn regionIdLess(_: void, a: RegionId, b: RegionId) bool {
    return @intFromEnum(a) < @intFromEnum(b);
}

/// Minimal region shape descriptor (doc 17 §A8-ii). A-vii reads `kind` to pick the
/// arming strategy; `member_count` is the anchor-node count of the cycle.
pub const RegionClassifier = struct {
    kind: enum { self_loop, cross_trace_cycle },
    member_count: u32,
};

/// Discovery-owned arm-time proof for one bridge-capable internal region edge.
/// The descriptor and both slot sets are canonical-sorted and owned by RegionDef.
pub const RegionBridgeDef = struct {
    edge: StructuralEdgeId,
    successor: AnchorKey,
    required_slots: []u16,
    invariant_slots: []u16,
};

/// Whether a region is in the latest published topology (`RegionDef.topology`).
pub const TopologyPresence = enum(u8) { unpublished, live, vanished };

/// A discovered region definition (doc 17 §A3.1 / §A3.5). Proto/VM-lifetime: kept in
/// `region_defs`, NEVER retirement-cleaned, cleared only on `clearCache`. Owns its
/// `members`/`member_points`/`anchors`/`bridges` slices.
pub const RegionDef = struct {
    /// The region's INTERNAL edges only (both endpoints in the SCC), canonical-sorted
    /// and deduped — the identity basis interned to the `RegionId`. Owned.
    members: []StructuralEdgeId,
    /// Membership program-point SET (doc 17 §A3.5): the union of member traces'
    /// recorded `{proto_id, source_pc}` paths (A-ii.3) plus each internal edge's
    /// validated handoff endpoints, sorted + deduped. Owned. A-iv's tier-0 region
    /// observer keys on this; A-ii uses it for the def-consistency rebind check.
    member_points: []ProgramPoint,
    /// Sorted SCC nodes, not the wider observer footprint. Derived once from
    /// the immutable internal edges that identify this region. Null only for
    /// hand-built definitions, which may supply a partial footprint.
    anchors: ?[]const ProgramPoint = null,
    /// Gate/penalty blast-radius key = the region's loop-root `{proto, root_pc}`
    /// (doc 17 §A2.6). Borrows a `*Proto` that outlives the region (proto lifetime ≥
    /// trace lifetime; both bounded by the `clearCache` epoch that frees `region_defs`).
    owner: AnchorKey,
    /// The owner loop's static extent (doc 64 step 4), kept in step with
    /// `owner` by every election and owner update.
    owner_loop: ?OwnerLoop = null,
    classifier: RegionClassifier,
    /// Bridge-capable internal edges and their whole-cycle liveness proofs. Owned;
    /// rebuilt on every successful discovery pass, including a same-id re-record.
    bridges: []RegionBridgeDef = &.{},
    /// Live arming eligibility, RECOMPUTED at every discovery rebind (A-vii-d.0):
    /// `armable = owner-unique ∧ membership-complete ∧ !tombstoned`. Recomputation
    /// is what makes armability reachable at all — a cycle is necessarily minted
    /// BEFORE its external-entry side trace records (the cycle triggers minting;
    /// the entry arrives later by hotguard), so first sight is always
    /// owner-not-unique and a frozen first-sight bit could never rise. Only
    /// `tombstoned` is sticky. The classification-index build excludes
    /// `armable == false` regions.
    armable: bool,
    /// The fail-closed sticky bit (split out of `armable` by A-vii-d.0): set by the
    /// runtime tombstone (`invalidateRegion` — validation failure, classification
    /// ambiguity, gate) AND by a def-inconsistent or truncated rebind (§A3.5
    /// finding 3). Never cleared for the lifetime of the `RegionId`; while set,
    /// recomputation can never re-arm the region. Distinguishes "the graph was
    /// incomplete when we looked" (recoverable) from "this region misbehaved"
    /// (permanent).
    tombstoned: bool = false,
    /// Doc 47 Increment B: true when the owner was elected by the CLOSED-SCC
    /// fallback tier (the unique loop-root destination of a continuation
    /// `.link_terminal` back-edge) rather than the primary external-entry /
    /// enclosing predicate. Refreshed per rebind alongside `armable`. Consumed
    /// by `applyWindowDecision`: a fallback-elected region that strikes out at
    /// `max_penalty` is TOMBSTONED (one-shot, back to the pre-inc-B status quo
    /// for that region) instead of repeatedly gating its owner anchor and
    /// tearing down every armed link — a dispatcher-entered closed cycle has no
    /// future entry edge that could ever change its yield, so low yield means
    /// the election itself was unprofitable (measured: fft's dual=1 butterfly
    /// phases, +96% wall from repeated gate+disarmAllLinks cycles).
    fallback_owner: bool = false,
    /// Doc 87 Phase 4 (R-b): true when the SCC contains a 1R1C cross-frame glue
    /// trace. Its activation is keyed by the CALLER frame's `(depth - 1, call_seq)`
    /// rather than the callee's ephemeral `call_seq`, so the entire cross-proto
    /// ring stays inside one activation and can promote to a silent (and resident)
    /// set. Member loops run one frame above `root_frame_depth`.
    caller_keyed: bool = false,
    /// Out of the receipt maps, opening no activations, until a full ledger
    /// proves a promotable set. Doc 89 §6.19: a primary region goes dormant
    /// when its accounting does not pay (`sleepRegion`).
    ///
    /// Doc 47 Increment B follow-up (demand-driven admission): a fallback-elected
    /// region mints DORMANT — excluded from the source/dest receipt maps so
    /// `receiptsInert()` keeps short-circuiting and receipts pay nothing for it.
    /// `tryDormantAdmission` clears the bit (once, per region lifetime, modulo an
    /// election-tier flip which resets all fallback learning) when a full-cap
    /// `.yielded` ledger proves a promotable set for the region — the exact
    /// evidence that the arming can amortize its per-receipt accounting tax.
    /// Measured: spectral-norm minted 2 armable-but-never-promoting regions and
    /// paid +16% wall in per-receipt classify/credit with zero payoff.
    dormant: bool = false,
    /// Doc 88 §3.3: the region owns a resident set published from a streak
    /// that spanned its activations. Like `dormant`, it keeps the region out
    /// of the receipt maps, so it opens no activations and its transitions
    /// pay no classify/credit walk; the set fires without reporting work to
    /// anyone (doc 52's drain rules). Set just before the publishing
    /// rebuild; cleared by the resident-demotion notice
    /// (`syncNativeInvalidation`), which also requests the rebuild that puts
    /// the region back in the maps. Not graph state: a rebind keeps it.
    resident: bool = false,
    /// Doc 88 §3.4: whether the latest published topology contains this
    /// region. A def whose cycle disappears from the graph (it merged into a
    /// larger cycle, which interns under a new id) keeps its id and fields
    /// but goes `.vanished`; a resident set fails revalidation on it, so its
    /// cells do not block the region that replaced it. A def no topology
    /// has published yet (a test fixture) is `.unpublished`.
    topology: TopologyPresence = .unpublished,
    /// Doc 88 §7.3: moves whenever a rebuild or an invalidation changes what
    /// this region's evidence was gathered under: its armability, election
    /// tier, dormancy or owner, or the region came back after vanishing or
    /// was tombstoned. Its membership cannot change (the id interns the edge
    /// set, and an incompatible rebind tombstones), so a rebuild that leaves
    /// the def alone leaves its candidate and its parked proof valid. A
    /// parked proof records the value it was parked under.
    defs_epoch: u32 = 0,
    /// Saturating count of promotions destroyed by an `.unfreeze` demotion (a
    /// window strike killing a live promotion — "we paid to patch, then
    /// immediately unpatched"). Decremented when a promotion instead survives to
    /// a clean `.region_close` lifecycle demotion. At
    /// `config.region_instability_tombstone` a fallback region is invalidated:
    /// promote/demote oscillation (scimark-lu: 175k cycles/run at ~35
    /// transitions per burst, +28% wall) costs more than the drains it saves.
    instability: u8 = 0,
    /// Saturating count of full-cap `.yielded` ledgers observed for this ACTIVE,
    /// frozen fallback region that produced no promotable candidate — the
    /// region was admitted on good evidence but its physical topology stopped
    /// being promotable. At `config.region_no_candidate_tombstone`, invalidate.
    no_candidate_runs: u8 = 0,
    /// Deterministic net-work ledger, DEBIT side: lifetime count of priced
    /// receipts — the unit the region accounting tax is actually paid in
    /// (classify/choose/open per receipt). Charged in `chargePayoffReceipt`
    /// whenever this region is the effective activation for a receipt (or
    /// the min-id open activation for an unresolved one). NEVER reset by a
    /// promotion — "promotion occurred" and "promotion repaid the
    /// accumulated cost" are different facts (grid_matmul: 203 steady
    /// promotions, net-negative anyway). Windows and activations were both
    /// tried and rejected as the unit: scimark-lu's surviving region runs
    /// tiny activations whose windows never complete, keeping both proxies
    /// at zero while paying 12% wall in the per-receipt pipeline.
    receipts_debit: u64 = 0,
    /// Deterministic net-work ledger, CREDIT side: lifetime silent
    /// transitions suppressed by this region's promoted sets, rolled up at
    /// the burst drain (`driveSilentBurst`). Once `receipts_debit` passes
    /// the `region_payoff_receipts` minimum sample, the region survives only
    /// while `transitions_credit × region_profit_weight ≥ receipts_debit` —
    /// cumulative deterministic benefit must keep repaying cumulative
    /// accounting cost, or the region is invalidated.
    transitions_credit: u64 = 0,
    /// Saturating count of failed dormant-admission probes. At
    /// `config.region_admission_probe_cap` the region stops being probed —
    /// terminal dormancy, bounding probe cost on shapes that never qualify.
    admission_failures: u8 = 0,
    /// Doc 52: signature of the last qualifying recurrent pure burst for this
    /// region — the full ledger's (trace id, exit, kind) rows as parallel
    /// scalar arrays. Identity is a fieldwise compare over
    /// `[0..recurrence_len]`, never a byte compare over padded storage.
    /// Kinds are the raw `trace_exec.LedgerKind` integer so this file needs
    /// no trace_exec import; `RECURRENCE_SIG_CAP` mirrors
    /// `trace_exec.LEDGER_CAP` (comptime-asserted at the use site in
    /// trace_link.zig). Qualifying bursts are strictly shorter than the cap.
    /// `recurrence_len == 0` ⇒ no signature. Transient tiering state — never
    /// serialized, like the rest of the def's learning counters.
    recurrence_len: u8 = 0,
    recurrence_ids: [RECURRENCE_SIG_CAP]u32 = undefined,
    recurrence_exits: [RECURRENCE_SIG_CAP]u32 = undefined,
    recurrence_kinds: [RECURRENCE_SIG_CAP]u32 = undefined,
    /// Doc 52: consecutive identical qualifying observed dispatcher ledgers
    /// (saturating — "held at threshold" while promotion is blocked).
    /// Promote at `config.recurrence_promote_after`. Reset by any observed
    /// non-qualifying or non-identical ledger (INCLUDING full-cap ledgers,
    /// reset at the top of that branch before dormant admission), by
    /// resident-set demotion, election-tier flip, and invalidation.
    recurrence_streak: u8 = 0,
    /// Doc 52: recurrence probe budget (see `config.recurrence_probe_cap`).
    /// Charged per expensive detector probe of this def, win or lose.
    recurrence_probe_charges: u8 = 0,
    /// Doc 88 §3.1: this region's silent-promotion candidate, the last
    /// promotable set detected from one of its full-cap forced-yield
    /// ledgers, in the detector's canonical order. Pointer-free (trace ids
    /// are never reused), so retirement has nothing to chase.
    /// `promotion_len == 0` ⇒ no candidate. Transient tiering state.
    promotion_len: u8 = 0,
    promotion_sig: [PROMOTION_SIG_CAP]PromotionSigEdge = undefined,
    /// Identical observations in a row (saturating, so a streak held at
    /// the threshold stays there).
    promotion_streak: u32 = 0,
    /// The episode (`episode`) of the latest observation, and how many of
    /// the streak's observations lie in it. `promotion_last_run == streak` ⇒
    /// the streak lies in one episode; smaller ⇒ it spans episodes (doc 88
    /// §3.1 item 4). The in-episode count is what activation-scoped
    /// promotion needs, so an earlier episode's partial streak never delays
    /// it.
    promotion_last_episode: u64 = 0,
    promotion_last_run: u32 = 0,
    /// Doc 88 §3.1: the region's episode, one per open-to-close span of an
    /// activation; `closeRegionBecause` moves it. Promotion evidence spans
    /// episodes, not calls: a close demotes the region's activation set
    /// whether the call goes on or not, so a loop that exits and is entered
    /// again inside one call (once per outer iteration) is the same shape as
    /// a loop entered once per call.
    episode: u64 = 0,
    /// The registry's evidence epoch at the latest observation. A slot
    /// mutation or a negative demotion anywhere bumps the epoch, and the next
    /// observation starts a new streak. A change to this region's own
    /// definition clears the candidate instead (`noteDefsChange`).
    promotion_epoch: u64 = 0,

    /// Record one detected promotable set. Returns the streak.
    pub fn observePromotionCandidate(self: *RegionDef, sig: []const PromotionSigEdge, episode: u64, epoch: u64) u32 {
        std.debug.assert(sig.len <= PROMOTION_SIG_CAP);
        if (self.promotion_len != 0 and self.promotion_epoch == epoch and
            PromotionSigEdge.sameSet(self.promotion_sig[0..self.promotion_len], sig))
        {
            self.promotion_streak +|= 1;
            if (self.promotion_last_episode == episode) {
                self.promotion_last_run +|= 1;
            } else {
                self.promotion_last_episode = episode;
                self.promotion_last_run = 1;
            }
            return self.promotion_streak;
        }
        @memcpy(self.promotion_sig[0..sig.len], sig);
        self.promotion_len = @intCast(sig.len);
        self.promotion_streak = 1;
        self.promotion_last_episode = episode;
        self.promotion_last_run = 1;
        self.promotion_epoch = epoch;
        return 1;
    }

    /// An armable, discovered region's footprint always includes all of its
    /// SCC endpoints. A recorded body-only point is not an anchor.
    pub fn hasArmableAnchor(self: *const RegionDef, point: ProgramPoint) bool {
        if (!self.armable) return false;
        if (self.anchors) |anchors| {
            return std.sort.binarySearch(ProgramPoint, anchors, point, compareProgramPoints) != null;
        }
        // Hand-built defs can leave members empty or disagree with their
        // footprint. Preserve the intersection used for those fixtures.
        for (self.member_points) |p| {
            if (p.proto_id != point.proto_id or p.source_pc != point.source_pc) continue;
            if (self.members.len == 0) return true;
            for (self.members) |e| {
                if ((e.anchor_proto_id == p.proto_id and e.anchor_pc == p.source_pc) or
                    (e.succ_anchor_proto_id == p.proto_id and e.succ_anchor_pc == p.source_pc)) return true;
            }
            return false;
        }
        return false;
    }

    pub fn deinit(self: *const RegionDef, gpa: std.mem.Allocator) void {
        gpa.free(self.members);
        gpa.free(self.member_points);
        if (self.anchors) |anchors| gpa.free(anchors);
        freeRegionBridges(gpa, self.bridges);
    }

    pub fn clearPromotionCandidate(self: *RegionDef) void {
        self.promotion_len = 0;
        self.promotion_streak = 0;
        self.promotion_last_run = 0;
    }

    /// Doc 88 §7.3: this region's definition changed (see `defs_epoch`):
    /// its candidate restarts and its parked proof goes stale.
    pub fn noteDefsChange(self: *RegionDef) void {
        self.defs_epoch +%= 1;
        self.clearPromotionCandidate();
    }
};

/// Doc 88 §3.1: one edge of a region's promotion candidate, the fields
/// promotion's identity check compares, with trace ids for pointers. The kinds are
/// the raw `nativegen.SilentSiteKind` / `ArmKind` integers, so this file
/// imports neither.
pub const PromotionSigEdge = struct {
    parent_id: u32,
    exit: u32,
    child_id: u32,
    resume_pc: u32,
    cell: u32,
    kind: u8,
    arm_kind: u8,

    /// Fieldwise, never a byte compare over padding.
    pub fn sameSet(a: []const PromotionSigEdge, b: []const PromotionSigEdge) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (x.parent_id != y.parent_id or x.exit != y.exit or x.child_id != y.child_id or
                x.resume_pc != y.resume_pc or x.cell != y.cell or x.kind != y.kind or x.arm_kind != y.arm_kind)
                return false;
        }
        return true;
    }
};

/// Doc 88: capacity of a region's promotion candidate. Must equal
/// `PROMOTED_SET_CAP`; asserted at comptime in trace_link.zig.
pub const PROMOTION_SIG_CAP: usize = 32;

/// Doc 52: capacity of the per-def recurrence signature arrays. Must equal
/// `trace_exec.LEDGER_CAP`; asserted at comptime in trace_link.zig (this file
/// deliberately does not import trace_exec).
pub const RECURRENCE_SIG_CAP: usize = 32;

pub fn freeRegionBridges(gpa: std.mem.Allocator, bridges: []RegionBridgeDef) void {
    for (bridges) |b| {
        gpa.free(b.required_slots);
        gpa.free(b.invariant_slots);
    }
    gpa.free(bridges);
}

pub fn cloneRegionBridges(gpa: std.mem.Allocator, src: []const RegionBridgeDef) ![]RegionBridgeDef {
    const out = try gpa.alloc(RegionBridgeDef, src.len);
    errdefer gpa.free(out);
    var initialized: usize = 0;
    errdefer for (out[0..initialized]) |b| {
        gpa.free(b.required_slots);
        gpa.free(b.invariant_slots);
    };
    for (src, out) |s, *d| {
        const required = try gpa.dupe(u16, s.required_slots);
        const invariants = gpa.dupe(u16, s.invariant_slots) catch |err| {
            gpa.free(required);
            return err;
        };
        d.* = .{
            .edge = s.edge,
            .successor = s.successor,
            .required_slots = required,
            .invariant_slots = invariants,
        };
        initialized += 1;
    }
    return out;
}

/// Interns a canonical-sorted `[]StructuralEdgeId` SET → a stable `RegionId`
/// (doc 17 §A3.3 / §A8-ii, A-ii.4). Hand-written (not `AutoHashMap`) because the key
/// is a variable-length slice compared by ELEMENT-WISE `StructuralEdgeId.eql` over the
/// sorted set — `std.mem.eql` would compare the padded tagged-union bytes. The 64-bit
/// fold of the per-edge hashes only selects the bucket; every hit is confirmed by set
/// equality, and a genuine hash collision (equal fold, unequal set) mints a DISTINCT
/// id. Owns a copy of each interned sorted slice. Buckets are `foldedHash → head entry
/// index`, chained intrusively through `Entry.next`, so a `internAssumeCapacity` after
/// `reserve(n)` is infallible (the transactional-publish requirement, §A8-ii).
pub const RegionInternMap = struct {
    pub const empty: RegionInternMap = .{};

    const Entry = struct { edges: []StructuralEdgeId, id: RegionId, next: i64 = -1 };

    entries: std.ArrayListUnmanaged(Entry) = .empty,
    buckets: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    fn foldHash(edges: []const StructuralEdgeId) u64 {
        var h = std.hash.Wyhash.init(0);
        for (edges) |e| {
            const eh = e.hash();
            h.update(std.mem.asBytes(&eh));
        }
        return h.final();
    }

    fn setsEqual(a: []const StructuralEdgeId, b: []const StructuralEdgeId) bool {
        if (a.len != b.len) return false;
        for (a, b) |ae, be| {
            if (!ae.eql(be)) return false;
        }
        return true;
    }

    /// Read-only lookup: the interned id for this sorted set, or null if absent. Used
    /// by discovery to distinguish rebind (existing id) from first-sight WITHOUT
    /// mutating (mutation is deferred to the infallible publish phase).
    pub fn lookup(self: *const RegionInternMap, edges: []const StructuralEdgeId) ?RegionId {
        const h = foldHash(edges);
        var idx: i64 = if (self.buckets.get(h)) |x| @intCast(x) else return null;
        while (idx >= 0) {
            const e = self.entries.items[@intCast(idx)];
            if (setsEqual(e.edges, edges)) return e.id;
            idx = e.next;
        }
        return null;
    }

    /// Reserve capacity for `n` new interns so the matching `internAssumeCapacity`
    /// calls are infallible (transactional publish). `n` is an upper bound —
    /// intra-pass hash collisions reuse a bucket slot.
    pub fn reserve(self: *RegionInternMap, gpa: std.mem.Allocator, n: usize) !void {
        try self.entries.ensureUnusedCapacity(gpa, n);
        try self.buckets.ensureUnusedCapacity(gpa, @intCast(n));
    }

    /// Insert a NEW region (caller has confirmed via `lookup` that it is absent) with
    /// a caller-owned duped edge slice + assigned id. Infallible after a covering
    /// `reserve`. Takes ownership of `owned_edges`.
    pub fn internAssumeCapacity(self: *RegionInternMap, owned_edges: []StructuralEdgeId, id: RegionId) void {
        const h = foldHash(owned_edges);
        const new_idx: u32 = @intCast(self.entries.items.len);
        const head: i64 = if (self.buckets.get(h)) |x| @intCast(x) else -1;
        self.entries.appendAssumeCapacity(.{ .edges = owned_edges, .id = id, .next = head });
        self.buckets.putAssumeCapacity(h, new_idx);
    }

    pub fn clear(self: *RegionInternMap, gpa: std.mem.Allocator) void {
        for (self.entries.items) |e| gpa.free(e.edges);
        self.entries.clearRetainingCapacity();
        self.buckets.clearRetainingCapacity();
    }

    pub fn deinit(self: *RegionInternMap, gpa: std.mem.Allocator) void {
        for (self.entries.items) |e| gpa.free(e.edges);
        self.entries.deinit(gpa);
        self.buckets.deinit(gpa);
    }
};

fn compareProgramPoints(a: ProgramPoint, b: ProgramPoint) std.math.Order {
    if (a.proto_id != b.proto_id) return if (a.proto_id < b.proto_id) .lt else .gt;
    if (a.source_pc != b.source_pc) return if (a.source_pc < b.source_pc) .lt else .gt;
    return .eq;
}

pub fn programPointLess(_: void, a: ProgramPoint, b: ProgramPoint) bool {
    return compareProgramPoints(a, b) == .lt;
}

pub fn programPointsEqual(a: []const ProgramPoint, b: []const ProgramPoint) bool {
    if (a.len != b.len) return false;
    for (a, b) |ae, be| {
        if (ae.proto_id != be.proto_id or ae.source_pc != be.source_pc) return false;
    }
    return true;
}

/// True iff every point in `sub` appears in `sup` (both sorted by
/// `programPointLess` and deduped). Adding a polymorphic sibling trace at an
/// existing cycle anchor grows `member_points` monotonically (`stored ⊂ cand`),
/// extending the region's footprint without tombstoning; losing a previously
/// recorded point (`!(stored ⊆ cand)`) still tombstones fail-closed.
pub fn programPointsSubset(sub: []const ProgramPoint, sup: []const ProgramPoint) bool {
    if (sub.len > sup.len) return false;
    var j: usize = 0;
    for (sub) |s| {
        while (j < sup.len and programPointLess({}, sup[j], s)) : (j += 1) {}
        if (j >= sup.len or sup[j].proto_id != s.proto_id or sup[j].source_pc != s.source_pc) return false;
        j += 1;
    }
    return true;
}

pub fn appendUniqueSlot(list: *std.ArrayListUnmanaged(u16), gpa: std.mem.Allocator, slot: u16) !bool {
    for (list.items) |s| if (s == slot) return false;
    try list.append(gpa, slot);
    return true;
}

/// A physical classification index `K → sorted []RegionId` (doc 17 §A3.1). Wholesale-
/// rebuilt per discovery pass; owns each value slice. `freeRegionSetMap` releases the
/// per-entry slices + the map backing.
pub fn freeRegionSetMap(comptime K: type, map: *std.AutoHashMapUnmanaged(K, []RegionId), gpa: std.mem.Allocator) void {
    var it = map.valueIterator();
    while (it.next()) |v| gpa.free(v.*);
    map.deinit(gpa);
}

/// Doc 88 §7.3 follow-up: reverse index of the receipt-map keys owned by one
/// indexed region, so quieting a region on resident publication removes only
/// its own entries in O(|keys(rid)|) instead of running a full O(R) topology
/// rebuild.
pub const RegionIndexKeys = struct {
    source_exits: []ExitKey = &.{},
    dest_entries: []u32 = &.{},
    arrival_entries: []u32 = &.{},

    pub fn deinit(self: *RegionIndexKeys, gpa: std.mem.Allocator) void {
        gpa.free(self.source_exits);
        gpa.free(self.dest_entries);
        gpa.free(self.arrival_entries);
        self.* = .{};
    }
};

pub const RegionIndexKeysMap = std.AutoHashMapUnmanaged(RegionId, RegionIndexKeys);

pub fn freeRegionIndexKeysMap(map: *RegionIndexKeysMap, gpa: std.mem.Allocator) void {
    var it = map.valueIterator();
    while (it.next()) |v| v.deinit(gpa);
    map.deinit(gpa);
}

/// Remove `rid` from `map[key]`. When `rid` is the sole member of `map[key]`
/// (the common case, since Tarjan SCCs are disjoint), frees the slice and
/// removes the entry with zero allocation; otherwise allocates a shrunk copy.
pub fn removeRegionFromSetMap(comptime K: type, map: *std.AutoHashMapUnmanaged(K, []RegionId), gpa: std.mem.Allocator, key: K, rid: RegionId) !void {
    const entry = map.getEntry(key) orelse return;
    const slice = entry.value_ptr.*;
    const pos = std.mem.indexOfScalar(RegionId, slice, rid) orelse return;
    if (slice.len == 1) {
        gpa.free(slice);
        _ = map.remove(key);
        return;
    }
    const shrunk = try gpa.alloc(RegionId, slice.len - 1);
    @memcpy(shrunk[0..pos], slice[0..pos]);
    @memcpy(shrunk[pos..], slice[pos + 1 ..]);
    gpa.free(slice);
    entry.value_ptr.* = shrunk;
}

/// Scratch accumulator for a physical classification index during discovery: appends
/// `RegionId`s per key (deduped), then `finalize`s into an owned-slice map.
pub fn RegionSetBuilder(comptime K: type) type {
    return struct {
        const Self = @This();
        m: std.AutoHashMapUnmanaged(K, std.ArrayListUnmanaged(RegionId)) = .empty,

        pub fn add(self: *Self, gpa: std.mem.Allocator, key: K, id: RegionId) !void {
            const gop = try self.m.getOrPut(gpa, key);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            for (gop.value_ptr.items) |x| {
                if (x == id) return; // dedup
            }
            try gop.value_ptr.append(gpa, id);
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            var it = self.m.valueIterator();
            while (it.next()) |v| v.deinit(gpa);
            self.m.deinit(gpa);
        }

        /// Materialize into an owned-slice map with each id list sorted. Fallible; the
        /// caller's `errdefer freeRegionSetMap` covers a mid-materialize OOM.
        pub fn finalize(self: *Self, gpa: std.mem.Allocator) !std.AutoHashMapUnmanaged(K, []RegionId) {
            var out: std.AutoHashMapUnmanaged(K, []RegionId) = .empty;
            errdefer freeRegionSetMap(K, &out, gpa);
            try out.ensureUnusedCapacity(gpa, self.m.count());
            var it = self.m.iterator();
            while (it.next()) |e| {
                std.mem.sort(RegionId, e.value_ptr.items, {}, regionIdLess);
                const owned = try gpa.dupe(RegionId, e.value_ptr.items);
                out.putAssumeCapacity(e.key_ptr.*, owned);
            }
            return out;
        }
    };
}
