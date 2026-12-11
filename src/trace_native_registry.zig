//! Physical native deployment owner. No coordinator or region-policy authority.
//! Arena is borrowed per transaction; records and published metadata stay stable.
const std = @import("std");
const nativegen = @import("nativegen.zig");
const slab_facts = @import("nativegen_facts.zig");
const trace_code = @import("trace_code.zig");
const Trace = @import("trace_record.zig").TraceRecord;
const StructuralEdgeId = @import("trace_types.zig").StructuralEdgeId;
const RetireWork = @import("trace_types.zig").RetireWork;
const RegionId = @import("trace_region.zig").RegionId;
const RegionKey = @import("trace_region.zig").RegionKey;
pub const PROMOTED_SET_CAP: usize = 32;
pub const ArmKind = enum {
    /// `.link`-terminal handoff (2.3b-1). The terminal is a `.link` op, never a guard.
    link_terminal,
    /// Ordinary source-branch guard slot (2.3c-1). Must not be a loop-done guard.
    ordinary_guard,
    /// The loop-done linked-materialized exit (2.3c-2). Must be a loop-done guard.
    loop_done_linked,
    /// Part A edge-4 bridge: a composite ordinary guard whose stub commits the
    /// dominance-scoped phi snapshot before entering the child's ordinary entry.
    region_bridge,
    /// Part S (doc 17): native SIBLING HANDOFF. An anchor-coherent ordinary deopt
    /// exit whose child is a trace at the SAME anchor as the parent — the native
    /// compilation of doc 16's coherent-anchor chain. The parent's carried-home
    /// flush leaves regs coherent at the shared anchor, so the child's ordinary
    /// entry (its own compiled prologue guards re-validating types) is exactly the
    /// state an ordinary dispatcher re-entry would have produced. Reuses the
    /// ordinary-guard slot and stub verbatim; only the arm kind and the replay
    /// production are new.
    sibling_handoff,
    /// Return-page dynamic resume-PC slot (four per compiled page).
    ret_cont,
    /// Continuation-page self-call slot into the proto head page.
    call_head,
    /// Doc 56 Phase 5: an attachable exit's EXIT ADAPTER jumps into a
    /// continuation anchored at the exit's resume pc `P` (LuaJIT's patched
    /// side-exit branch). The adapter left the slab coherent at `P`, so the
    /// child enters at its `ordinary_entry`. Logical key: the exit's IR
    /// index; physical cell: the page's exit-side cell for it
    /// (`CompiledTrace.exitSideSlot`), never the ordinary cell `slots[ei]`,
    /// which may hold an anchor-coherent arm of the same exit.
    exit_side,
    /// Doc 87 Phase 5c: polymorphic caller-miss dispatch chain between sibling
    /// Shape A glue traces anchored at the same `(proto, post_pc)`. When a
    /// glue's inline entry wall misses its caller pin, it tail-jumps through
    /// its trailing `glue_caller_next_slot` cell into the next sibling glue's
    /// `ordinary_entry` (defaulting to its own `glue_prologue_fail` stub on
    /// init and teardown).
    glue_caller_next,

    /// Doc 67 §6: the write contract of the parent exit an arm of this kind
    /// jumps from, or null for the kinds v1 never targets at a proven entry
    /// (frame motion and exit adapters, §7).
    pub fn provenShape(kind: ArmKind) ?slab_facts.ExitShape {
        return switch (kind) {
            .link_terminal => .writeback,
            .ordinary_guard, .sibling_handoff => .carried,
            .loop_done_linked => .loop_done_linked,
            .region_bridge => .region_bridge,
            .ret_cont, .call_head, .exit_side, .glue_caller_next => null,
        };
    }
};

/// Doc 89 §6.15 part 1b (doc 67 P2): per arm kind, how often the funnel
/// ran, how many arms it published (changed relations), and how many of
/// those took the child's proven entry.
pub const ProvenArms = struct {
    attempts: std.EnumArray(ArmKind, u64) = .initFill(0),
    arms: std.EnumArray(ArmKind, u64) = .initFill(0),
    proven: std.EnumArray(ArmKind, u64) = .initFill(0),
};

/// Doc 89 §6.15 part 1b: whether arm `kind` from `parent`'s exit
/// `slot_index` into `child` may target the child's proven entry: the kind
/// has a write contract (`provenShape`), the child has a proven stub, and
/// the parent exit's facts prove the child's need list `R`. False when
/// either page has no fact tables or the exit has none.
pub fn provenEligible(kind: ArmKind, parent: *const nativegen.CompiledTrace, slot_index: u32, child: *const nativegen.CompiledTrace) bool {
    const shape = kind.provenShape() orelse return false;
    if (linkTarget(kind, child, true) == null) return false;
    const pf = parent.facts orelse return false;
    const cf = child.facts orelse return false;
    const have = pf.exitFacts(shape, slot_index) orelse return false;
    return slab_facts.proves(have, cf.need());
}

/// Doc 89 §6.15 part 1b: the address an arm of `kind` into `child` writes
/// into its slot: the proven twin when `proven`, else the checked stub
/// (`.link_terminal` enters linked, every other kind ordinary). Null when
/// that stub is missing. The one derivation the registry's arm, its
/// identical-republication compare and silent promotion all use, so a
/// slot's target always agrees with its record's `proven`.
pub fn linkTarget(kind: ArmKind, child: *const nativegen.CompiledTrace, proven: bool) ?usize {
    if (proven) {
        std.debug.assert(kind.provenShape() != null);
        return if (kind == .link_terminal) child.linked_proven_entry else child.ordinary_proven_entry;
    }
    return if (kind == .link_terminal) child.linked_entry else child.ordinary_entry;
}
pub const NativeLink = struct {
    parent: *Trace,
    /// Logical key: IR exit for ordinary links; resume PC for `.ret_cont`;
    /// terminal IR index for `.call_head`.
    slot_index: u32,
    /// Actual cell in `CompiledTrace.slots`, kept separate from the logical key.
    physical_slot: u32 = std.math.maxInt(u32),
    child: *Trace,
    /// A-vii-d.1: the arm kind is part of the record so replay can validate a
    /// `.region_bridge` row against the exact provenance that armed it (review
    /// blocker 3: never a global historical `region_defs` scan).
    kind: ArmKind,
    /// Set only for `.region_bridge` arms: the exact live region the arm was
    /// proven against. Every discovery rebuild disarms region-bridge links whose
    /// region is no longer live-armable (fail-closed on topology transitions).
    region_id: ?RegionId = null,
    /// `region_defs_gen` at the moment the `.region_bridge` arm pipeline last
    /// fully validated this link (`tryArmRegionBridge` stamps it with
    /// `region_id`). The already-armed early-out in `maybeArmCompositeExit`
    /// honors the arm only while this gen is current: a discovery rebuild
    /// replaces `def.bridges`/membership under the same region id without
    /// touching the link (the stale-link sweep checks region LIVENESS, not the
    /// exact bridge proof — codex review of f613c98), so a gen mismatch forces
    /// one full re-validation instead of trusting obsolete provenance forever.
    armed_gen: u32 = 0,
    /// Replay-walk memo for `.region_bridge` rows: the unique registered edge the
    /// slow resolution (provAt → def lookup → members scan, all release-panicking)
    /// produced, stamped with `region_defs_gen`. On a gen match the row grammar
    /// validates the successor against this edge directly — the defs have not
    /// changed since the full proof ran, so every slow-path verdict is unchanged
    /// by construction. Gen 0 = never resolved (state gens start at 1).
    bridge_edge: ?StructuralEdgeId = null,
    bridge_edge_gen: u32 = 0,
    /// Doc 64 §15 (1d): marked by a region teardown (`disarmRegionLinks`) and
    /// removed by `disarmCondemned` — at once, or at `drainBarrier` when the
    /// request came mid-replay-walk. Nothing in the walk reads it, so marking
    /// is safe while the registry must not change shape.
    condemned: bool = false,
    /// Doc 89 §6.15 part 1b: the slot holds the child's proven twin
    /// (`linkTarget(kind, child, true)`), written only when the parent
    /// exit's facts proved the child's need list.
    proven: bool = false,
};
/// Doc 89 §6.15 item 9: an `.exit_side` arm or edge whose parent exit is
/// no longer `.attached`. The batch retirement's logical step revives an
/// exit whose server retired (`reviveExitsServedByDoomed`) even when the
/// exit is armed to a surviving twin, so the teardown treats such an arm
/// like one with a doomed end. Every other way off `.attached` disarms
/// first, and `.wanted`/`.gave_up` exits are never armed, so outside a
/// batch this is always false.
pub fn orphanedExitSide(kind: ArmKind, parent: *const Trace, exit: u32) bool {
    return kind == .exit_side and parent.exitSideAt(exit) != .attached;
}

pub const PromotedEdge = struct {
    parent: *Trace,
    /// The logical exit every ledger row carries.
    exit: u32,
    kind: nativegen.SilentSiteKind,
    child: *Trace,
    arm_kind: ArmKind,
    resume_pc: u32,
    /// Doc 56 Phase 6 (P6-Q2, "key by cell"): the physical `slots` index
    /// the silent path jumps through — `exit` for every ordinary kind,
    /// `exitSideSlot(exit)` for `.exit_side`. One exit can own a sibling
    /// handoff and an exit-side arm at once, so ownership, the duplicate
    /// test and parked-proof invalidation key on `(parent, cell)`.
    cell: u32,
    /// Doc 89 §6.15 part 1b: the arm's record put the child's proven twin
    /// in the cell (`NativeLink.proven`). Re-validation derives the target
    /// from it, so it must travel with the edge.
    proven: bool = false,
};
/// Doc 56 Phase 6: the promotion ownership key — one physical cell, one
/// owner.
pub const CellKey = struct {
    trace_id: u32,
    cell: u32,
};
/// The physical `slots` index a promoted edge of `arm_kind` at logical exit
/// `exit` jumps through, or null when the page has no such cell.
pub fn promotedCell(compiled: *const nativegen.CompiledTrace, arm_kind: ArmKind, exit: u32) ?u32 {
    return switch (arm_kind) {
        .exit_side => compiled.exitSideSlot(exit),
        else => exit,
    };
}
/// Doc 56 Phase 6: a promotable silent site resolved to its physical parts.
/// The ordinary kinds live on the parent's page and test
/// `metadata_cells[exit]`; `.exit_side` lives on the exit adapter's page and
/// tests `exit_side_metadata_cells[exit]`.
pub const ResolvedSilentSite = struct {
    site: *nativegen.SilentSite,
    /// Base address of the page holding the site's code.
    page_base: usize,
    /// The cell the silent path jumps through (`slots[edge.cell]`).
    slot: *usize,
};
/// Doc 52 P1: the RESIDENT sentinel activation. A resident promoted set is
/// keyed `RegionKey{ .region_id, .activation = RESIDENT_ACTIVATION }` —
/// unreachable by real activations (call creation panics long before
/// `call_seq` could get there). The sentinel is the STORAGE representation
/// only; every policy site goes through `isResidentKey`/`PromotedSet.
/// isResident`, never a raw compare.
pub const RESIDENT_ACTIVATION: u64 = std.math.maxInt(u64);

pub fn isResidentKey(key: RegionKey) bool {
    return key.activation == RESIDENT_ACTIVATION;
}

pub const PromotedSet = struct {
    edges: []PromotedEdge,
    summary: []nativegen.SilentSummaryCell,
    metadata: []nativegen.SilentExitMetadata,
    region_key: RegionKey,
    id: u32,
    /// Doc 88 §3.6: the registry's `disuse_clock` at the set's last firing
    /// (or its publication). Read only for resident sets.
    last_fired_clock: u64 = 0,
    /// Doc 88 §7.2: the registry's `drain_seq` of the last drain whose
    /// touched chain named this set — dedupes the chain's edges to sets.
    drain_stamp: u64 = 0,

    /// Doc 52 P1: region-lifetime resident set (dormant region, no
    /// activation). Exempt from the activation sweep, the frozen-accumulator
    /// drain rules, and barren accounting.
    pub fn isResident(self: *const PromotedSet) bool {
        return isResidentKey(self.region_key);
    }
};
/// Parked physical-set evidence (doc 47 Increment B follow-up, codex C′
/// "parked promotion proofs"): the edge set of a promotion demoted by a clean
/// `.region_close`, retained keyed by RegionId so the region's next
/// activation can re-promote through the full fail-closed `promoteSet`
/// validation without re-earning the `promote_after` observation streak.
/// Activation-scoped AUTHORIZATION is untouched — a parked proof never
/// executes; it only lets a new frozen activation of the SAME region skip the
/// observational re-detection its physical set already passed. The edges hold
/// *Trace pointers and validation dereferences them, so proofs are eagerly
/// dropped whenever a referenced trace retires (`resetLinksTouching`) and
/// conservatively on link/defs-wide invalidation and teardown; the policy
/// owner additionally drops on region invalidation and topology rebuild.
pub const ParkedProof = struct {
    region_id: RegionId,
    edges: []PromotedEdge,
    /// The region's `RegionDef.defs_epoch` when parked (doc 88 §7.3): a
    /// proof taken under another value is stale and dropped.
    defs_epoch: u32,
};
/// Doc 88 §7.2: what the touched chain of one native call names — the
/// sets with at least one edge that fired, as indices into `promoted_sets`
/// in storage order (the order the drain used to visit every set, so
/// walking them changes no counter, credit or staged verdict), and how many
/// edges the chain linked (one per fired edge; the drain checks it against
/// the cells it finds fired).
pub const TouchedSets = struct {
    sets: []const u32,
    edges: usize,
};
/// Doc 88 §7.2: fold one fired edge into its parent's
/// `silent_latest_out` for drain `seq` — the latest ordinal of any edge that
/// fired out of that trace in the call being drained (`silentSiblingEvidence`'s
/// return evidence). A stamp from an earlier drain is stale, never cleared:
/// the first fold of a drain overwrites it.
pub fn noteFiringOutOfParent(edge: PromotedEdge, cell: nativegen.SilentSummaryCell, seq: u64) void {
    const p = edge.parent;
    if (p.silent_latest_seq != seq) {
        p.silent_latest_seq = seq;
        p.silent_latest_out = cell.last_ordinal;
    } else {
        p.silent_latest_out = @max(p.silent_latest_out, cell.last_ordinal);
    }
}
/// The latest ordinal of any edge that fired out of `parent` in drain `seq`,
/// or 0 (ordinals are one-based) when none did.
pub fn latestFiringOutOf(parent: *const Trace, seq: u64) u64 {
    return if (parent.silent_latest_seq == seq) parent.silent_latest_out else 0;
}
/// A deferred link teardown, ordered: a global one swallows a targeted one.
/// One field, so `drainBarrier`'s inline gate and the quiet head path test
/// "anything pending" with a single load.
pub const PendingTeardown = enum(u8) {
    none,
    /// Doc 64 §15: sweep the links marked `condemned` (`disarmCondemned`).
    condemned,
    /// `disarmAllLinks`.
    all,
};
/// `region_defs` (doc 88 §7.3): a region-defs mutation demoted an activation
/// set. A region whose own definition changed restarts its evidence through
/// `RegionDef.noteDefsChange`; for every other region the demotion says
/// nothing against its relations.
pub const DemotionReason = enum { activation, region_close, slot_mutation, trace_invalidation, teardown, unfreeze, membership_growth, disuse, region_defs };
pub const PendingDemotion = struct { id: u32, reason: DemotionReason };
pub const SlotMutationReason = enum { arm, rearm, retire, disarm_all, disarm_one };
pub const PreparedSlotMutation = struct { compiled: *nativegen.CompiledTrace, exit: u32 };
pub const RegionArmProof = struct {
    id: RegionId,
    generation: u32,
};
pub const ArmRequest = struct {
    parent: *Trace,
    slot_index: u32,
    child: *Trace,
    kind: ArmKind,
    region: ?RegionArmProof = null,
};
pub fn silentSiteAt(compiled: *nativegen.CompiledTrace, exit: u32) ?*nativegen.SilentSite {
    for (compiled.silent_sites) |*site| if (site.exit_instr == exit) return site;
    return null;
}
/// Doc 56 Phase 6: exit `exit`'s silent site of `kind`, resolved, or null
/// when the page carries none that tests exactly that exit's data cell. The
/// returned `site` points into the page's storage (the adapter list for
/// `.exit_side`) and is only for immediate use: building an adapter can
/// move it.
pub fn resolveSilentSite(compiled: *nativegen.CompiledTrace, kind: nativegen.SilentSiteKind, exit: u32) ?ResolvedSilentSite {
    if (kind == .exit_side) {
        if (exit >= compiled.exit_side_metadata_cells.len) return null;
        const p = compiled.exitSideSlot(exit) orelse return null;
        const ad = compiled.exitAdapterMut(exit) orelse return null;
        const site: *nativegen.SilentSite = if (ad.site) |*s| s else return null;
        if (site.kind != .exit_side or site.exit_instr != exit or
            site.metadata_cell != &compiled.exit_side_metadata_cells[exit]) return null;
        return .{ .site = site, .page_base = @intFromPtr(ad.page.code.ptr), .slot = &compiled.slots[p] };
    }
    if (exit >= compiled.metadata_cells.len or exit >= compiled.slots.len) return null;
    const site = silentSiteAt(compiled, exit) orelse return null;
    if (site.kind != kind or site.metadata_cell != &compiled.metadata_cells[exit]) return null;
    return .{ .site = site, .page_base = @intFromPtr(compiled.page.code.ptr), .slot = &compiled.slots[exit] };
}
/// The data cell a promoted edge's silent check tests.
fn edgeDataCell(edge: PromotedEdge) *usize {
    const compiled = &edge.parent.native.compiled;
    return if (edge.kind == .exit_side)
        &compiled.exit_side_metadata_cells[edge.exit]
    else
        &compiled.metadata_cells[edge.exit];
}
pub const SilentSiteError = error{ SilentSiteNotCompiled, SilentSiteMissing, SilentSiteKindMismatch };
fn physicalSlot(link: NativeLink) u32 {
    return if (link.physical_slot == std.math.maxInt(u32)) link.slot_index else link.physical_slot;
}

// Transition keys are page-lifetime allocation metadata, not arm state. A
// disarm resets only the executable target; retaining the first four distinct
// resume PCs makes allocation deterministic and prevents eviction-by-disarm.
pub fn clearSiblingLatch(link: NativeLink) void {
    if (link.kind != .sibling_handoff) return;
    link.parent.sibling_arms -|= 1;
    link.parent.sibling_watch_exit = std.math.maxInt(u32);
    link.parent.sibling_watch_count = 0;
    // The arm set touching this trace changed — the ineligible memo may have
    // been the armed-slot exclusion, so it must be re-derived.
    link.parent.sibling_reject_exit = std.math.maxInt(u32);
}

const PromotionDemotions = struct {
    activation: u64 = 0,
    region_close: u64 = 0,
    slot_mutation: u64 = 0,
    trace_invalidation: u64 = 0,
    teardown: u64 = 0,
    /// B-3d.1 (doc 17 §B3.17 R2): a low-yield window verdict unfroze the region's
    /// accumulator, so its live promotion was demoted in the same act — published
    /// cells never outlive the frozen state that justified them, and the drain's
    /// frozen-accumulator check stays a true invariant instead of a latent crash.
    unfreeze: u64 = 0,
    /// B-3d (§B3.17 R1): a NEW armable member edge armed into a region that owns
    /// a live set — the set no longer covers the region's armed-edge population,
    /// so it demotes and candidacy regrows with the region-total candidate.
    membership_growth: u64 = 0,
    /// Doc 88 §3.6: a resident set fired in none of the last
    /// `resident_disuse_ledgers` dispatcher ledgers.
    disuse: u64 = 0,
    /// Doc 88 §7.3: a rebuild or a region invalidation demoted an activation
    /// set (`DemotionReason.region_defs`).
    region_defs: u64 = 0,
};

pub const NativePhysicalRegistry = struct {
    gpa: std.mem.Allocator,
    provenance_invalidated: bool = false,
    /// Synchronized by the coordinator before physical transactions; no owner back-pointer.
    debug_log: bool = false,
    /// Armed native links (P-E, doc 17 Increment 2.3). Each record is a `parent`
    /// trace whose frameless exit slot `parent.native.compiled.slots[slot_index]`
    /// has been written to jump directly into `child`'s body. Kept so a retiring
    /// trace can be made lifetime-safe: when `child` is destroyed its arena slot
    /// returns to the reuse free-list and could be overwritten by unrelated code,
    /// so every parent slot pointing at it must first be reset to `shared_exit`;
    /// and when `parent` is destroyed its slot array is freed, so its records
    /// must be dropped before any child-retire tries to write through them.
    /// `resetLinksTouching` handles both directions by trace *identity* (never a
    /// raw slot pointer), so it is correct regardless of retire order.
    armed_links: std.ArrayListUnmanaged(NativeLink) = .empty,
    /// B-3b.2 silent-cycle registry; `promotedSets()` is the readers' view.
    promoted_sets: std.ArrayListUnmanaged(PromotedSet) = .empty,
    /// The exclusive physical-cell ownership index required by §B3.9(4),
    /// keyed by `(trace, cell)` since doc 56 Phase 6 (`PromotedEdge.cell`);
    /// ids, rather than list indices, remain stable across swap-removal.
    promoted_cell_owners: std.AutoHashMapUnmanaged(CellKey, u32) = .empty,
    /// Doc 88 §7.2: live set id → its index in `promoted_sets`, maintained at
    /// the one append (`promoteSet`) and the one removal (`demoteSetReason`),
    /// so a metadata cell, a cell owner or a queued demotion resolves to its
    /// set without a scan.
    set_index_by_id: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Doc 88 §7.2: ids of the live activation-scoped sets, the only sets
    /// the native-entry sweep can demote (a handful at most; the sweep keeps
    /// it at one at native-call time).
    activation_set_ids: std.ArrayListUnmanaged(u32) = .empty,
    /// Doc 88 §7.2: edges across every live set. A native call fires at most
    /// this many distinct edges, so it sizes the drain's scratch.
    published_edge_count: usize = 0,
    /// Doc 88 §7.2: the drain's scratch — the call's touched sets —
    /// reserved at publication to the live set count, so a drain never
    /// allocates; `drain_seq` numbers the drains for `PromotedSet.drain_stamp`.
    touched_scratch: std.ArrayListUnmanaged(u32) = .empty,
    drain_seq: u64 = 0,
    next_promoted_set_id: u32 = 1,
    /// Doc 88 §3.1: candidate streaks live per region on `RegionDef`, and
    /// count only observations made under one value of this epoch. Every
    /// real relation change (fresh arm, changed re-arm, retire, disarm),
    /// every negative demotion and every region-membership change bumps it,
    /// so "consecutive" still means "with no relation change in between"
    /// without the registry reaching into region state.
    promotion_evidence_epoch: u64 = 0,
    /// Cycle ids queued while replay is validating the armed-link registry.
    /// Capacity is reserved before promotion publication, so queuing is
    /// infallible.
    pending_demote: std.ArrayListUnmanaged(PendingDemotion) = .empty,
    replay_walk_depth: u32 = 0,
    /// A teardown requested mid-replay-walk, applied by `drainBarrier`.
    pending_teardown: PendingTeardown = .none,
    /// Parked promotion proofs, one at most per RegionId (few regions live at
    /// once — a linear scan; see `ParkedProof`).
    parked_proofs: std.ArrayListUnmanaged(ParkedProof) = .empty,
    /// Doc 52 P1: cached counts of live sets by keying, maintained strictly at
    /// PHYSICAL publication/removal — incremented when a set's cells are
    /// actually published (`promoteSet` append), decremented when they are
    /// actually zeroed and the set swap-removed (`demoteSetReason`'s removal
    /// path) — never when a deferred demotion is merely queued, since the cells
    /// stay published until `drainBarrier` applies it and the count-gated
    /// staging/sweep fast paths must agree with the published reality.
    activation_set_count: usize = 0,
    resident_set_count: usize = 0,
    /// Doc 52 P1: resident-demotion notices. The demotion owner has no
    /// `RegionDef` access, and a demoted resident set's recurrence proof must
    /// be re-earned against the post-demotion world — the coordinator drains
    /// these in `syncNativeInvalidation`, zeroes each def's streak/signature
    /// and wakes the region (doc 88 §3.3). Doc 88 §7.3: reserved at each
    /// resident publication to one entry per live resident set, so a
    /// demotion never allocates. The wake is idempotent, so a region may be
    /// listed twice. Every resident publication drains first, so a full list
    /// needs more removals between two drains than there are live sets; if
    /// it happens anyway, `resident_demotion_overflow` makes the drain visit
    /// every resident def instead.
    resident_demotion_notices: std.ArrayListUnmanaged(RegionId) = .empty,
    resident_demotion_overflow: bool = false,
    /// Doc 88 §7.3: the live resident set of each region that owns one (by
    /// set id), so "does this region own a resident set" is a lookup with any
    /// number of them. Reserved at publication; removal never allocates.
    resident_set_by_region: std.AutoHashMapUnmanaged(RegionId, u32) = .empty,
    /// Doc 88 §3.6: dispatcher ledgers observed since init, the clock
    /// resident disuse is measured on (deterministic: one tick per drained
    /// dispatcher ledger). `disuse_next_check` is the earliest clock at which
    /// a live resident set can have gone unused for the threshold; the sweep
    /// runs only then.
    disuse_clock: u64 = 0,
    disuse_next_check: u64 = std.math.maxInt(u64),
    silent_promotions: u64 = 0,
    proven_arms: ProvenArms = .{},
    silent_demotions: u64 = 0,
    silent_demotion_reasons: PromotionDemotions = .{},
    native_link_disarms: u64 = 0,
    native_link_peak: usize = 0,
    pub fn init(gpa: std.mem.Allocator) NativePhysicalRegistry {
        return .{ .gpa = gpa };
    }
    inline fn dbg(self: *const NativePhysicalRegistry, comptime fmt: []const u8, args: anytype) void {
        const jitdbg = @import("jitdbg.zig");
        if (comptime jitdbg.enabled) {
            if (self.debug_log) jitdbg.log(fmt, args);
        }
    }
    pub fn armedLinks(self: *const NativePhysicalRegistry) []const NativeLink {
        return self.armed_links.items;
    }
    /// The live record of the arm in `parent`'s physical cell `cell`, if
    /// any (at most one exists, `publishValidatedLinkImpl`).
    pub fn linkAtCell(self: *const NativePhysicalRegistry, parent: *const Trace, cell: u32) ?NativeLink {
        for (self.armed_links.items) |l| {
            const physical = if (l.physical_slot == std.math.maxInt(u32)) l.slot_index else l.physical_slot;
            if (l.parent == parent and physical == cell) return l;
        }
        return null;
    }
    /// Replay-barrier bracket (A-vii-d.1): while a ledger walk is in flight,
    /// destructive link mutation is deferred or panics (every guard in this
    /// owner validates against the depth). Drivers bracket the walk with
    /// enter/exit; `replay_walk_depth` is owner state — never written directly
    /// by callers.
    pub fn enterReplayWalk(self: *NativePhysicalRegistry) void {
        self.replay_walk_depth += 1;
    }
    pub fn exitReplayWalk(self: *NativePhysicalRegistry) void {
        std.debug.assert(self.replay_walk_depth > 0);
        self.replay_walk_depth -= 1;
    }
    pub fn inReplayWalk(self: *const NativePhysicalRegistry) bool {
        return self.replay_walk_depth != 0;
    }
    /// Update only the memo of the exact relation/proof the reader validated.
    pub fn memoizeBridgeEdge(self: *NativePhysicalRegistry, parent: *Trace, slot: u32, child: *Trace, expected: RegionArmProof, edge: StructuralEdgeId, generation: u32) bool {
        for (self.armed_links.items) |*link| {
            if (link.parent != parent or link.slot_index != slot or link.child != child) continue;
            // Doc 56 Phase 5: an exit-side arm shares the exit's logical key
            // but lives in its own cell; it is never the bridge relation.
            if (link.kind == .exit_side) continue;
            if (link.kind != .region_bridge or link.region_id != expected.id or link.armed_gen != expected.generation) return false;
            link.bridge_edge = edge;
            link.bridge_edge_gen = generation;
            return true;
        }
        return false;
    }
    /// Const view of the live promoted sets, mirroring `armedLinks`: readers
    /// iterate this; mutation goes through promote/demote/mailbox owner
    /// operations.
    pub fn promotedSets(self: *const NativePhysicalRegistry) []const PromotedSet {
        return self.promoted_sets.items;
    }
    /// Whether a live promoted set already owns this physical `(trace,
    /// cell)` relation (`PromotedEdge.cell`).
    pub fn cellIsPromoted(self: *const NativePhysicalRegistry, trace_id: u32, cell: u32) bool {
        return self.promoted_cell_owners.contains(.{ .trace_id = trace_id, .cell = cell });
    }
    /// Doc 88 §7.2: the live set with this id, by index.
    pub fn setIndex(self: *const NativePhysicalRegistry, id: u32) ?usize {
        return if (self.set_index_by_id.get(id)) |idx| idx else null;
    }
    /// Doc 88 §7.2: resolve a metadata address to its live set's index,
    /// or null unless the address is exactly that set's cell for its phase.
    pub fn metadataSetIndex(self: *const NativePhysicalRegistry, md: *const nativegen.SilentExitMetadata) ?usize {
        const idx: usize = md.set_index;
        if (idx >= self.promoted_sets.items.len) return null;
        const set = &self.promoted_sets.items[idx];
        if (md.phase >= set.metadata.len or &set.metadata[md.phase] != md) return null;
        return idx;
    }
    /// Doc 88 §7.2: the sets named by the call whose touched chain starts
    /// at `head` (`ExecResult.silent_touched`). Each chain entry is resolved
    /// to its live set and checked to be that set's own cell; the entries
    /// are deduped to sets by `drain_stamp` and the sets sorted into storage
    /// order (usually there is one, and nothing to sort). Unlinks the chain
    /// as it goes. The chain is native-written, so every inconsistency fails
    /// closed; a chain longer than the published edge count (a cycle) cannot
    /// loop forever.
    pub fn collectTouched(self: *NativePhysicalRegistry, head: u64) TouchedSets {
        self.touched_scratch.clearRetainingCapacity();
        self.drain_seq += 1;
        var edges: usize = 0;
        var sorted = true;
        var addr = head;
        while (addr != 0) {
            const md: *nativegen.SilentExitMetadata = @ptrFromInt(@as(usize, @intCast(addr)));
            const idx = self.metadataSetIndex(md) orelse
                @panic("silent touched chain: metadata is not a live set's cell");
            if (edges == self.published_edge_count)
                @panic("silent touched chain: more edges than are published");
            edges += 1;
            const set = &self.promoted_sets.items[idx];
            if (set.drain_stamp != self.drain_seq) {
                set.drain_stamp = self.drain_seq;
                const items = self.touched_scratch.items;
                // The chain is newest first, so storage order is descending.
                if (items.len != 0 and items[items.len - 1] < idx) sorted = false;
                self.touched_scratch.appendAssumeCapacity(@intCast(idx));
            }
            addr = md.touched_next;
            md.touched_next = 0;
        }
        const sets = self.touched_scratch.items;
        if (sets.len < 2) {
            // Nothing to order.
        } else if (sorted) {
            std.mem.reverse(u32, sets);
        } else {
            std.sort.pdq(u32, sets, {}, std.sort.asc(u32));
        }
        return .{ .sets = sets, .edges = edges };
    }
    /// Doc 88 §7.2: stamp the parent of every edge that fired in a touched
    /// set with the latest firing out of it in this drain
    /// (`TraceRecord.silent_latest_out`, read by `latestFiringOutOfParent`).
    /// Only a fired edge has a nonzero ordinal, so this is the same answer a
    /// scan over every live cell gives.
    pub fn stampLatestFiringsOutOfParents(self: *NativePhysicalRegistry, sets: []const u32) void {
        for (sets) |si| {
            const set = &self.promoted_sets.items[si];
            for (set.edges, set.summary) |edge, cell| {
                if (cell.firings != 0) noteFiringOutOfParent(edge, cell, self.drain_seq);
            }
        }
    }
    /// The latest firing out of `parent` in the current drain, once
    /// `stampLatestFiringsOutOfParents` has run.
    pub fn latestFiringOutOfParent(self: *const NativePhysicalRegistry, parent: *const Trace) u64 {
        return latestFiringOutOf(parent, self.drain_seq);
    }
    /// Clear the per-call summary mailbox of every touched set. Native
    /// epilogues only add; the burst driver calls this once after consuming
    /// the complete image. A set no edge of which fired has all-zero cells
    /// already (checked in safety builds).
    pub fn clearTouchedSummaries(self: *NativePhysicalRegistry, sets: []const u32) void {
        for (sets) |si| {
            @memset(self.promoted_sets.items[si].summary, std.mem.zeroes(nativegen.SilentSummaryCell));
        }
        if (std.debug.runtime_safety) {
            for (self.promoted_sets.items) |*c| {
                for (c.summary, c.metadata) |cell, md| {
                    std.debug.assert(cell.firings == 0 and cell.last_ordinal == 0);
                    std.debug.assert(md.touched_next == 0);
                }
            }
        }
    }
    pub fn takeInvalidation(self: *NativePhysicalRegistry) bool {
        const result = self.provenance_invalidated;
        self.provenance_invalidated = false;
        return result;
    }
    /// Whether `rid` owns a live resident set.
    pub fn regionHasResidentSet(self: *const NativePhysicalRegistry, rid: RegionId) bool {
        return self.resident_set_by_region.contains(rid);
    }
    /// Whether a live activation set is published under exactly `key` (an
    /// activation key: a resident set's key is the sentinel, never a live
    /// activation's). Walks the activation sets only, so the resident sets
    /// cost nothing; asked once per frozen full-cap ledger.
    pub fn keyOwnsSet(self: *const NativePhysicalRegistry, key: RegionKey) bool {
        std.debug.assert(!isResidentKey(key));
        for (self.activation_set_ids.items) |id| {
            const idx = self.setIndex(id) orelse @panic("keyOwnsSet: activation set id has no live set");
            if (std.meta.eql(self.promoted_sets.items[idx].region_key, key)) return true;
        }
        return false;
    }
    /// Whether a resident-demotion notice is waiting for the coordinator.
    /// An overflow implies a full list, never an empty one: the list is
    /// reserved before any resident set can demote.
    pub fn residentDemotionNoticePending(self: *const NativePhysicalRegistry) bool {
        if (std.debug.runtime_safety)
            std.debug.assert(!self.resident_demotion_overflow or self.resident_demotion_notices.items.len != 0);
        return self.resident_demotion_notices.items.len != 0;
    }
    /// Doc 52 P1: the waiting resident-demotion notices (see field doc). The
    /// coordinator reads them, then `clearResidentDemotionNotices`.
    pub fn residentDemotionNotices(self: *const NativePhysicalRegistry) []const RegionId {
        return self.resident_demotion_notices.items;
    }
    pub fn clearResidentDemotionNotices(self: *NativePhysicalRegistry) void {
        self.resident_demotion_notices.clearRetainingCapacity();
        self.resident_demotion_overflow = false;
    }
    fn noteResidentDemotion(self: *NativePhysicalRegistry, rid: RegionId) void {
        if (self.resident_demotion_notices.items.len == self.resident_demotion_notices.capacity) {
            self.resident_demotion_overflow = true;
            return;
        }
        self.resident_demotion_notices.appendAssumeCapacity(rid);
    }
    /// Doc 88 §3.6: the resident set at `idx` fired in the native call being
    /// drained.
    pub fn noteResidentFired(self: *NativePhysicalRegistry, idx: usize) void {
        self.promoted_sets.items[idx].last_fired_clock = self.disuse_clock;
    }
    /// Doc 88 §3.6: one drained dispatcher ledger. Demotes every resident
    /// set that fired in none of the last `threshold` ledgers. Runs at a
    /// mutation safe point (the drain tail). The common path is an add and a
    /// compare; the sweep runs once per `disuse_next_check`.
    pub fn tickResidentDisuse(self: *NativePhysicalRegistry, threshold: u64) void {
        self.disuse_clock += 1;
        if (self.disuse_clock < self.disuse_next_check) return;
        self.sweepResidentDisuse(threshold);
    }
    noinline fn sweepResidentDisuse(self: *NativePhysicalRegistry, threshold: u64) void {
        std.debug.assert(self.replay_walk_depth == 0);
        var next: u64 = std.math.maxInt(u64);
        var i = self.promoted_sets.items.len;
        while (i > 0) {
            i -= 1;
            const set = &self.promoted_sets.items[i];
            if (!set.isResident()) continue;
            const deadline = set.last_fired_clock +| threshold;
            if (self.disuse_clock >= deadline) {
                self.demoteSetReason(i, .disuse);
            } else {
                next = @min(next, deadline);
            }
        }
        self.disuse_next_check = next;
    }
    /// Doc 55 §2d: the edge's compiled silent switch. The edge must name a live
    /// compiled parent whose exit carries a silent check of the edge's kind that
    /// tests exactly that exit's cell. Promotion publishes into the cell, so
    /// every check here comes before any publication. Doc 56 Phase 6: an
    /// `.exit_side` edge resolves to its exit adapter's site, and the edge's
    /// `cell` must be the physical cell its kind jumps through.
    pub fn silentSiteFor(edge: PromotedEdge) SilentSiteError!ResolvedSilentSite {
        const compiled = switch (edge.parent.native) {
            .compiled => |*c| c,
            else => return error.SilentSiteNotCompiled,
        };
        if ((edge.kind == .exit_side) != (edge.arm_kind == .exit_side)) return error.SilentSiteKindMismatch;
        const cell = promotedCell(compiled, edge.arm_kind, edge.exit) orelse return error.SilentSiteMissing;
        if (cell != edge.cell or cell >= compiled.slots.len) return error.SilentSiteMissing;
        if (edge.kind != .exit_side) {
            if (edge.exit >= compiled.metadata_cells.len) return error.SilentSiteMissing;
            const site = silentSiteAt(compiled, edge.exit) orelse return error.SilentSiteMissing;
            if (site.kind != edge.kind) return error.SilentSiteKindMismatch;
        }
        return resolveSilentSite(compiled, edge.kind, edge.exit) orelse error.SilentSiteMissing;
    }
    /// Ends every region's candidate streak (see `promotion_evidence_epoch`).
    pub fn invalidatePromotionEvidence(self: *NativePhysicalRegistry) void {
        self.promotion_evidence_epoch +%= 1;
    }
    pub fn queueDemote(self: *NativePhysicalRegistry, id: u32, reason: DemotionReason) void {
        for (self.pending_demote.items) |pending| if (pending.id == id) return;
        self.pending_demote.appendAssumeCapacity(.{ .id = id, .reason = reason });
    }
    /// Park a copy of `edges` as this region's proof, replacing any earlier
    /// one. OOM skips the park — a proof is an optimization, never load
    /// correctness state, so failing to retain it merely re-earns the streak.
    pub fn parkPromotionProof(self: *NativePhysicalRegistry, region_id: RegionId, edges: []const PromotedEdge, defs_epoch: u32) void {
        const copy = self.gpa.dupe(PromotedEdge, edges) catch return;
        self.dropParkedProof(region_id);
        self.parked_proofs.append(self.gpa, .{ .region_id = region_id, .edges = copy, .defs_epoch = defs_epoch }) catch {
            self.gpa.free(copy);
            return;
        };
        self.dbg("silent-park: rid={d} len={d}", .{ @intFromEnum(region_id), edges.len });
    }
    /// Remove and return the region's parked proof (caller owns/frees), or
    /// null. Removal on take is deliberate: a proof that fails re-validation
    /// must not be retried forever. A proof parked under another
    /// `defs_epoch` (the region's definition changed since, doc 88 §7.3) is
    /// dropped and reads as none.
    pub fn takeParkedProof(self: *NativePhysicalRegistry, region_id: RegionId, defs_epoch: u32) ?[]PromotedEdge {
        for (self.parked_proofs.items, 0..) |p, i| {
            if (p.region_id == region_id) {
                _ = self.parked_proofs.swapRemove(i);
                if (p.defs_epoch != defs_epoch) {
                    self.gpa.free(p.edges);
                    return null;
                }
                return p.edges;
            }
        }
        return null;
    }
    pub fn dropParkedProof(self: *NativePhysicalRegistry, region_id: RegionId) void {
        for (self.parked_proofs.items, 0..) |p, i| {
            if (p.region_id == region_id) {
                self.gpa.free(p.edges);
                _ = self.parked_proofs.swapRemove(i);
                return;
            }
        }
    }
    pub fn dropAllParkedProofs(self: *NativePhysicalRegistry) void {
        for (self.parked_proofs.items) |p| self.gpa.free(p.edges);
        self.parked_proofs.clearRetainingCapacity();
    }
    /// A physical (parent, cell) relation is being mutated; every parked
    /// proof naming that cell is falsified and dropped. `cell` is the
    /// physical slot `prepareSlotMutation` was handed (`PromotedEdge.cell`).
    pub fn dropParkedProofsTouchingCell(self: *NativePhysicalRegistry, parent: *Trace, cell: u32) void {
        var i = self.parked_proofs.items.len;
        while (i > 0) {
            i -= 1;
            for (self.parked_proofs.items[i].edges) |edge| {
                if (edge.parent == parent and edge.cell == cell) {
                    self.gpa.free(self.parked_proofs.items[i].edges);
                    _ = self.parked_proofs.swapRemove(i);
                    break;
                }
            }
        }
    }
    /// A retiring trace's memory is about to be reused; every parked proof
    /// whose edges point at it becomes a dangling-pointer hazard (validation
    /// dereferences `edge.parent`/`edge.child`) and is dropped eagerly.
    pub fn dropParkedProofsTouching(self: *NativePhysicalRegistry, t: *Trace) void {
        var i = self.parked_proofs.items.len;
        while (i > 0) {
            i -= 1;
            for (self.parked_proofs.items[i].edges) |edge| {
                if (edge.parent == t or edge.child == t) {
                    self.gpa.free(self.parked_proofs.items[i].edges);
                    _ = self.parked_proofs.swapRemove(i);
                    break;
                }
            }
        }
    }
    /// Batch form of `dropParkedProofsTouching` (doc 61 §7.1 item 5 step 3):
    /// one pass over the parked proofs, testing each edge's endpoints
    /// against the `Trace.doomed` bit (and `orphanedExitSide`).
    pub fn dropParkedProofsTouchingDoomed(self: *NativePhysicalRegistry, work: *RetireWork) void {
        var i = self.parked_proofs.items.len;
        while (i > 0) {
            i -= 1;
            for (self.parked_proofs.items[i].edges) |edge| {
                work.getPtr(.parked_proofs).* += 1;
                if (edge.parent.doomed or edge.child.doomed or orphanedExitSide(edge.arm_kind, edge.parent, edge.exit)) {
                    self.gpa.free(self.parked_proofs.items[i].edges);
                    _ = self.parked_proofs.swapRemove(i);
                    break;
                }
            }
        }
    }
    pub fn demoteSet(self: *NativePhysicalRegistry, idx: usize) void {
        self.demoteSetReason(idx, .trace_invalidation);
    }
    /// Doc 52 P1: the cached by-keying counts must always agree with the live
    /// list — they gate the native-entry sweep and staging fast paths.
    fn assertSetCountsConsistent(self: *const NativePhysicalRegistry) void {
        if (std.debug.runtime_safety) {
            var residents: usize = 0;
            var activations: usize = 0;
            for (self.promoted_sets.items) |*s| {
                if (s.isResident()) residents += 1 else activations += 1;
            }
            std.debug.assert(residents == self.resident_set_count);
            std.debug.assert(activations == self.activation_set_count);
        }
    }
    pub fn demoteSetReason(self: *NativePhysicalRegistry, idx: usize, reason: DemotionReason) void {
        const set = self.promoted_sets.items[idx];
        if (self.replay_walk_depth > 0) {
            // Deferred: the set (its published cells and the summary/metadata
            // storage the walk may still read) stays live until `drainBarrier`
            // re-enters this funnel at depth 0 — counts and notices move only on
            // the physical removal below (doc 52 P1).
            self.queueDemote(set.id, reason);
            return;
        }
        // Teardown order is the inverse publication order: cells first (each
        // exit's silent check falls through to reporting from here on — doc 55
        // §2d, no code is touched), then ownership/storage. Each edge zeroes
        // its own data cell (the adapter's for `.exit_side`, doc 56 Phase 6).
        for (set.edges) |edge| edgeDataCell(edge).* = 0;
        for (set.edges) |edge| {
            if (!self.promoted_cell_owners.remove(.{ .trace_id = edge.parent.id, .cell = edge.cell }))
                @panic("demoteSet: missing physical-cell ownership");
        }
        self.gpa.free(set.edges);
        self.gpa.free(set.summary);
        self.gpa.free(set.metadata);
        _ = self.promoted_sets.swapRemove(idx);
        // Doc 88 §7.2: the id → index map and the moved set's metadata
        // follow the swap.
        if (!self.set_index_by_id.remove(set.id)) @panic("demoteSet: set id not indexed");
        if (idx < self.promoted_sets.items.len) {
            const moved = &self.promoted_sets.items[idx];
            self.set_index_by_id.getPtr(moved.id).?.* = @intCast(idx);
            for (moved.metadata) |*md| md.set_index = @intCast(idx);
        }
        self.published_edge_count -= set.edges.len;
        if (!isResidentKey(set.region_key)) {
            const pos = std.mem.indexOfScalar(u32, self.activation_set_ids.items, set.id) orelse
                @panic("demoteSet: activation set id not listed");
            _ = self.activation_set_ids.swapRemove(pos);
        }
        // Doc 52 P1: physical removal — decrement the keying count and, for a
        // resident set, record the notice so the coordinator re-earns the
        // recurrence proof (any demotion reason; the post-demotion world is a
        // different promotion target).
        if (isResidentKey(set.region_key)) {
            self.resident_set_count -= 1;
            if (!self.resident_set_by_region.remove(set.region_key.region_id))
                @panic("demoteSet: resident set not indexed by region");
            self.noteResidentDemotion(set.region_key.region_id);
        } else {
            self.activation_set_count -= 1;
        }
        self.assertSetCountsConsistent();
        self.silent_demotions +|= 1;
        switch (reason) {
            .activation => self.silent_demotion_reasons.activation +|= 1,
            .region_close => self.silent_demotion_reasons.region_close +|= 1,
            .slot_mutation => self.silent_demotion_reasons.slot_mutation +|= 1,
            .trace_invalidation => self.silent_demotion_reasons.trace_invalidation +|= 1,
            .teardown => self.silent_demotion_reasons.teardown +|= 1,
            .unfreeze => self.silent_demotion_reasons.unfreeze +|= 1,
            .membership_growth => self.silent_demotion_reasons.membership_growth +|= 1,
            .disuse => self.silent_demotion_reasons.disuse +|= 1,
            .region_defs => self.silent_demotion_reasons.region_defs +|= 1,
        }
        // Doc 88 §3.1: a lifecycle demotion (the activation or region ended)
        // says nothing against the relation, so it keeps the streaks a later
        // activation continues; every other reason is negative evidence.
        // Disuse (§3.6) is a phase ending, also nothing against the relation.
        // A region-defs demotion (§7.3) resets per region, not globally.
        switch (reason) {
            .activation, .region_close, .disuse, .region_defs => {},
            else => self.invalidatePromotionEvidence(),
        }
    }
    /// `cell` is the physical slot (`PromotedEdge.cell`).
    pub fn demoteSetsTouching(self: *NativePhysicalRegistry, parent: *Trace, cell: u32) void {
        const id = self.promoted_cell_owners.get(.{ .trace_id = parent.id, .cell = cell }) orelse return;
        const i = self.setIndex(id) orelse @panic("demoteSetsTouching: owner names no live set");
        self.demoteSetReason(i, .slot_mutation);
    }
    pub fn demoteSetsTouchingTrace(self: *NativePhysicalRegistry, trace: *Trace) void {
        self.invalidatePromotionEvidence();
        var i = self.promoted_sets.items.len;
        while (i > 0) {
            i -= 1;
            var touches = false;
            for (self.promoted_sets.items[i].edges) |edge| {
                if (edge.parent == trace or edge.child == trace) {
                    touches = true;
                    break;
                }
            }
            if (touches) self.demoteSetReason(i, .trace_invalidation);
        }
    }
    /// Batch form of `demoteSetsTouchingTrace` over every `doomed` trace.
    pub fn demoteSetsTouchingDoomed(self: *NativePhysicalRegistry, work: *RetireWork) void {
        self.invalidatePromotionEvidence();
        var i = self.promoted_sets.items.len;
        while (i > 0) {
            i -= 1;
            var touches = false;
            for (self.promoted_sets.items[i].edges) |edge| {
                work.getPtr(.promoted_sets).* += 1;
                if (edge.parent.doomed or edge.child.doomed or orphanedExitSide(edge.arm_kind, edge.parent, edge.exit)) {
                    touches = true;
                    break;
                }
            }
            if (!touches) continue;
            // The teardown walks the set's edges twice (cells, ownership).
            work.getPtr(.promoted_sets).* += 2 * self.promoted_sets.items[i].edges.len;
            self.demoteSetReason(i, .trace_invalidation);
        }
    }
    pub fn demoteAllSets(self: *NativePhysicalRegistry) void {
        var i = self.promoted_sets.items.len;
        while (i > 0) {
            i -= 1;
            self.demoteSetReason(i, .teardown);
        }
    }
    pub fn demoteSetsForRegionDefsMutation(self: *NativePhysicalRegistry) void {
        self.demoteSetsForRegionDefsMutationKeeping(false);
    }
    /// Doc 88 §3.4: as `demoteSetsForRegionDefsMutation`, but resident sets
    /// stay published. The coordinator must revalidate them against the new
    /// definitions (`revalidateResidentSets`) before any native code runs.
    pub fn demoteActivationSetsForRegionDefsMutation(self: *NativePhysicalRegistry) void {
        self.demoteSetsForRegionDefsMutationKeeping(true);
    }
    fn demoteSetsForRegionDefsMutationKeeping(self: *NativePhysicalRegistry, keep_residents: bool) void {
        // Doc 88 §7.3: a rebuild or a region invalidation (`keep_residents`)
        // restarts evidence per region, only where a definition changed
        // (`RegionDef.noteDefsChange` clears the candidate and makes a parked
        // proof stale). A region id interns its edge set, so no rebuild
        // changes a live region's membership; ending every region's streak
        // and dropping every proof here made each resident publication
        // restart every other region, and they went resident one at a time.
        // A wholesale reset (an epoch clear) still ends everything.
        if (!keep_residents) {
            self.dropAllParkedProofs();
            self.invalidatePromotionEvidence();
        }
        var i = self.promoted_sets.items.len;
        while (i > 0) {
            i -= 1;
            // Region membership is part of every promotion proof, and a bridge
            // additionally freezes its exact structural edge. Any defs mutation
            // invalidates both facts, so no activation set may survive the gen
            // bump. A resident set's proof holds no accumulator; its
            // membership and links are re-proved against the new definitions
            // instead (doc 88 §3.4), so a second resident region's
            // publication does not evict the first.
            if (keep_residents and self.promoted_sets.items[i].isResident()) continue;
            self.demoteSetReason(i, if (keep_residents) .region_defs else .trace_invalidation);
        }
    }
    /// `exit` is the PHYSICAL slot being written (an exit-side arm passes
    /// its `exitSideSlot`), which is exactly `PromotedEdge.cell`.
    pub fn prepareSlotMutation(self: *NativePhysicalRegistry, parent: *Trace, exit: u32, reason: SlotMutationReason) !PreparedSlotMutation {
        // Sole physical slot-write funnel; identical convergence re-arms
        // short-circuit before reaching it, so every call is a REAL relation
        // mutation. A parked proof naming this cell is falsified by it —
        // dropped here so a later equivalent re-arm cannot resurrect evidence
        // that negative provenance invalidated (codex round-4 blocker).
        self.dropParkedProofsTouchingCell(parent, exit);
        switch (reason) {
            .retire, .disarm_all, .disarm_one => self.invalidatePromotionEvidence(),
            .arm, .rearm => {}, // caller distinguishes identical convergence re-arms
        }
        const compiled = switch (parent.native) {
            .compiled => |*c| c,
            else => return error.NativeTraceUnavailable,
        };
        if (exit >= compiled.slots.len) return error.InvalidNativeSlot;
        self.demoteSetsTouching(parent, exit);
        if (self.promoted_cell_owners.contains(.{ .trace_id = parent.id, .cell = exit }))
            return error.DemotionDeferred;
        return .{ .compiled = compiled, .exit = exit };
    }
    /// Doc 54 P2 amendment: the paired slot+gate commit, order-pinned under
    /// the single-runner model (slot mutation never runs while a native
    /// episode executes in this VM — arm/disarm/retire are all runtime
    /// code). `rowless_ok` is the per-slot rowless-follow gate: true only
    /// for a `.sibling_handoff` arm between one-shot pages (the caller
    /// classifies via `rowlessOkFor`). Ordering: an ARMING commit publishes
    /// the gate BEFORE the target (an emitted reader that sees the new
    /// target sees the right gate); a disarm/refusing commit publishes the
    /// target BEFORE clearing the gate (a reader that sees gate=1 still
    /// sees either the old eligible target or `shared_exit`, both sound —
    /// `shared_exit` reads as unarmed and never follows).
    pub fn commitSlotMutation(_: *NativePhysicalRegistry, prepared: PreparedSlotMutation, target: usize, rowless_ok: bool) void {
        const c = prepared.compiled;
        if (rowless_ok) {
            if (prepared.exit < c.slot_rowless_ok.len) c.slot_rowless_ok[prepared.exit] = 1;
            c.slots[prepared.exit] = target;
        } else {
            c.slots[prepared.exit] = target;
            if (prepared.exit < c.slot_rowless_ok.len) c.slot_rowless_ok[prepared.exit] = 0;
        }
    }

    /// Doc 54 P2 amendment: classify an arm relation for the rowless-follow
    /// gate — eligible iff it is a `.sibling_handoff` between one-shot
    /// (non-loop) pages. `.ret_cont`/`.call_head` keep their dedicated
    /// frame-motion paths; every other kind is loop-page machinery and
    /// stays gate-clear even when its child happens to be one-shot (the
    /// zero-work proof rests on this publication boundary).
    fn rowlessOkFor(kind: ArmKind, parent: *Trace, child: *Trace) bool {
        return kind == .sibling_handoff and
            trace_code.anchorKind(parent.code.anchor.pc) != .loop and
            trace_code.anchorKind(child.code.anchor.pc) != .loop;
    }

    /// Doc 87 Phase 5c: default target written back on disarm/retire. Ordinary
    /// exit slots reset to the shared trampoline exit; a glue trace's
    /// `glue_caller_next` cell resets to its own `prologue_fail` stub so a
    /// caller-pin miss at the tail of the chain reports `.prologue_fail`.
    fn resetTargetFor(kind: ArmKind, c: *const nativegen.CompiledTrace, shared_exit: usize) usize {
        return if (kind == .glue_caller_next) c.glue_prologue_fail else shared_exit;
    }
    pub fn resetLinksTouching(self: *NativePhysicalRegistry, arena: *nativegen.McodeArena, t: *Trace) void {
        if (self.replay_walk_depth != 0) @panic("resetLinksTouching during replay");
        self.dropParkedProofsTouching(t);
        self.demoteSetsTouchingTrace(t);
        const shared_exit = arena.*.trampoline_exit orelse 0;
        var i: usize = self.armed_links.items.len;
        while (i > 0) {
            i -= 1;
            const link = self.armed_links.items[i];
            if (link.child != t and link.parent != t) continue;
            self.dbg("retire-reset: link parent id={d} slot={d} child id={d} (retiring id={d})", .{
                link.parent.id, link.slot_index, link.child.id, t.id,
            });
            clearSiblingLatch(link);
            if (link.child == t and link.parent != t) {
                const p = physicalSlot(link);
                switch (link.parent.native) {
                    .compiled => |*c| if (p < c.slots.len) {
                        const prepared = self.prepareSlotMutation(link.parent, p, .retire) catch
                            @panic("resetLinksTouching: invalid native slot mutation");
                        self.commitSlotMutation(prepared, resetTargetFor(link.kind, c, shared_exit), false);
                    },
                    else => {},
                }
            }
            _ = self.armed_links.swapRemove(i);
            // A removed arm may be re-publishable from a surviving provenance
            // edge — let the drain re-evaluate at the next safe point.
            self.provenance_invalidated = true;
        }
    }
    /// Batch form of `resetLinksTouching` over every `doomed` trace (doc 61
    /// §7.1 item 5 step 3): one pass each over parked proofs, promoted sets
    /// and armed links. A surviving parent's slot into a doomed child is
    /// rewritten to `shared_exit` through `commitSlotMutation`, prepared by
    /// `prepareSlotMutationNoProofScan` because the proof pass has already
    /// dropped every proof that names a doomed endpoint, and only such a
    /// proof can name these cells. Armed links are compacted in order.
    pub fn resetLinksTouchingDoomed(self: *NativePhysicalRegistry, arena: *nativegen.McodeArena, work: *RetireWork) void {
        if (self.replay_walk_depth != 0) @panic("resetLinksTouchingDoomed during replay");
        self.dropParkedProofsTouchingDoomed(work);
        self.demoteSetsTouchingDoomed(work);
        const shared_exit = arena.*.trampoline_exit orelse 0;
        var w: usize = 0;
        for (self.armed_links.items) |link| {
            work.getPtr(.armed_links).* += 1;
            if (!link.child.doomed and !link.parent.doomed and !orphanedExitSide(link.kind, link.parent, link.slot_index)) {
                self.armed_links.items[w] = link;
                w += 1;
                continue;
            }
            self.dbg("retire-reset: link parent id={d} slot={d} child id={d}", .{ link.parent.id, link.slot_index, link.child.id });
            clearSiblingLatch(link);
            if (!link.parent.doomed) {
                const p = physicalSlot(link);
                switch (link.parent.native) {
                    .compiled => |*c| if (p < c.slots.len) {
                        const prepared = self.prepareSlotMutationNoProofScan(link.parent, p, work) catch
                            @panic("resetLinksTouchingDoomed: invalid native slot mutation");
                        self.commitSlotMutation(prepared, resetTargetFor(link.kind, c, shared_exit), false);
                    },
                    else => {},
                }
            }
            // A removed arm may be re-publishable from a surviving provenance
            // edge — let the drain re-evaluate at the next safe point.
            self.provenance_invalidated = true;
        }
        self.armed_links.shrinkRetainingCapacity(w);
    }
    /// `prepareSlotMutation(.retire)` minus its parked-proof rescan, for the
    /// batch teardown only (see `resetLinksTouchingDoomed`).
    fn prepareSlotMutationNoProofScan(self: *NativePhysicalRegistry, parent: *Trace, exit: u32, work: *RetireWork) !PreparedSlotMutation {
        self.invalidatePromotionEvidence();
        const compiled = switch (parent.native) {
            .compiled => |*c| c,
            else => return error.NativeTraceUnavailable,
        };
        if (exit >= compiled.slots.len) return error.InvalidNativeSlot;
        // One ownership lookup; an owned cell also scans the sets for its
        // owner. After `demoteSetsTouchingDoomed` no owned cell is left on a
        // link into a doomed child, so the scan should never run here.
        work.getPtr(.set_lookups).* += 1;
        if (self.promoted_cell_owners.contains(.{ .trace_id = parent.id, .cell = exit }))
            work.getPtr(.set_lookups).* += self.promoted_sets.items.len;
        self.demoteSetsTouching(parent, exit);
        if (self.promoted_cell_owners.contains(.{ .trace_id = parent.id, .cell = exit }))
            return error.DemotionDeferred;
        return .{ .compiled = compiled, .exit = exit };
    }
    pub fn disarmAllLinks(self: *NativePhysicalRegistry, arena: *nativegen.McodeArena) void {
        // Parked proofs drop FIRST, unconditionally — before the deferred
        // branch and before the empty-links early return (codex round-4
        // blocker: `TraceRegistry.clear` reaches this with zero armed links
        // and then DESTROYS every trace, so a surviving proof would dangle;
        // and a blackout must never let pre-blackout evidence be resurrected
        // by an equivalent later re-arm). Dropping is pointer-safe mid-walk —
        // no code patching is involved.
        self.dropAllParkedProofs();
        // A-vii-d.1: never mutate the registry mid-`replayLedger` walk — later
        // rows validate against it (see `replay_walk_depth`). Defer; the ledger
        // driver applies it right after the walk, before any native re-entry.
        if (self.replay_walk_depth > 0) {
            self.pending_teardown = .all;
            return;
        }
        // Whatever was pending (marked links included) goes with the rest.
        self.pending_teardown = .none;
        if (self.armed_links.items.len == 0) return;
        self.dbg("disarmAllLinks: resetting {d} armed links", .{self.armed_links.items.len});
        self.native_link_disarms +|= @intCast(self.armed_links.items.len);
        const shared_exit = arena.*.trampoline_exit orelse 0;
        for (self.armed_links.items) |link| {
            clearSiblingLatch(link);
            const p = physicalSlot(link);
            switch (link.parent.native) {
                .compiled => |*c| if (p < c.slots.len) {
                    const prepared = self.prepareSlotMutation(link.parent, p, .disarm_all) catch
                        @panic("disarmAllLinks: invalid native slot mutation");
                    self.commitSlotMutation(prepared, resetTargetFor(link.kind, c, shared_exit), false);
                },
                else => {},
            }
        }
        self.armed_links.clearRetainingCapacity();
        // See resetLinksTouching: removed arms re-open provenance publication.
        self.provenance_invalidated = true;
    }
    /// Doc 64 §15 (1d): remove every armed link marked `condemned`. Defers
    /// mid-replay-walk exactly like `disarmAllLinks` (later rows validate
    /// against the registry); the marks stay on the links, so the deferred
    /// sweep needs no region lookup.
    pub fn disarmCondemned(self: *NativePhysicalRegistry, arena: *nativegen.McodeArena) void {
        if (self.replay_walk_depth > 0) {
            if (self.pending_teardown == .none) self.pending_teardown = .condemned;
            return;
        }
        // A global teardown still pending swallows this one.
        if (self.pending_teardown == .all) return self.disarmAllLinks(arena);
        self.pending_teardown = .none;
        var i = self.armed_links.items.len;
        while (i > 0) {
            i -= 1;
            if (self.armed_links.items[i].condemned) self.disarmLinkAt(arena, i);
        }
    }
    pub fn disarmLinkAt(self: *NativePhysicalRegistry, arena: *nativegen.McodeArena, idx: usize) void {
        if (self.replay_walk_depth != 0) @panic("disarmLinkAt during replay");
        const link = self.armed_links.items[idx];
        self.native_link_disarms +|= 1;
        clearSiblingLatch(link);
        const shared_exit = arena.*.trampoline_exit orelse 0;
        const p = physicalSlot(link);
        switch (link.parent.native) {
            .compiled => |*c| if (p < c.slots.len) {
                const prepared = self.prepareSlotMutation(link.parent, p, .disarm_one) catch
                    @panic("disarmLinkAt: invalid native slot mutation");
                self.commitSlotMutation(prepared, resetTargetFor(link.kind, c, shared_exit), false);
            },
            else => {},
        }
        _ = self.armed_links.swapRemove(idx);
        // See resetLinksTouching: a removed arm re-opens provenance publication.
        // Deliberately conservative: `.region_bridge` disarms (e.g. via
        // disarmStaleRegionBridgeLinks) also pass through here and re-open
        // publication even though no sibling arm changed — one wasted drain
        // scan per stale-bridge teardown, accepted for a single invariant
        // ("any physical disarm re-opens") instead of per-kind exceptions.
        self.provenance_invalidated = true;
    }
    /// The physical promotability prologue, shared with the coordinator's
    /// policy wrapper so error precedence lives in exactly one place: bounds
    /// and id space, then one-live-set-per-region, then exit ownership.
    /// `promoteSet` re-runs it before mutating (fail-closed even on a direct
    /// owner call).
    ///
    /// B-3d (§B3.17 R1): ONE live set per region key, enforced — not assumed.
    /// The reachable race this closes: a growth demote queued mid-walk has not
    /// applied yet when a promotion-eligible candidate arrives; accepting the
    /// second set would put two overlapping promotions on one region and
    /// share its exits between them. The reject resets the
    /// candidate streak (caller), costing one extra 4-window round —
    /// deterministic and accepted (§B3.18 R7 churn note).
    pub fn checkPromotable(self: *const NativePhysicalRegistry, edges: []const PromotedEdge, region_key: RegionKey) !void {
        if (edges.len == 0 or edges.len > PROMOTED_SET_CAP) return error.InvalidPromotionSet;
        if (self.next_promoted_set_id == std.math.maxInt(u32)) return error.PromotionIdExhausted;
        for (self.promoted_sets.items) |s| {
            if (std.meta.eql(s.region_key, region_key)) return error.PromotionRegionOwned;
            // Doc 52 P1 invariant 3: per-RegionId uniqueness ACROSS keyings —
            // a sentinel key and a real activation key for the same RegionId
            // must never coexist (fail-closed backstop; resident regions are
            // dormant and never open activations, so this is near-impossible
            // in practice).
            if (s.region_key.region_id == region_key.region_id)
                return error.PromotionRegionIdOwned;
        }
        for (edges, 0..) |edge, i| {
            if (self.promoted_cell_owners.contains(.{ .trace_id = edge.parent.id, .cell = edge.cell })) return error.PromotionExitOwned;
            // Doc 55 §2d: one cell, one owner. A set naming a cell twice
            // would publish it twice and double-insert its owner. The
            // code-patching path used to refuse that by accident (the second
            // patch saw already-patched bytes); now it is an explicit
            // precondition, O(N²) with N ≤ PROMOTED_SET_CAP. Doc 56 Phase 6:
            // keyed by the physical cell, so one exit's sibling handoff and
            // its exit-side arm are two cells and may share a set.
            for (edges[0..i]) |prev| {
                if (prev.parent == edge.parent and prev.cell == edge.cell) return error.InvalidPromotionSet;
            }
        }
    }
    pub fn promoteSet(self: *NativePhysicalRegistry, edges: []const PromotedEdge, region_key: RegionKey, min_useful: usize) !void {
        try self.checkPromotable(edges, region_key);
        // Every edge's silent site is proven before anything is allocated or
        // published: publication below is a cell write that cannot fail, so
        // there is nothing to unwind once it starts.
        // Resolved sites point into page storage; nothing below builds an
        // adapter, so they stay valid until publication.
        var sites: [PROMOTED_SET_CAP]ResolvedSilentSite = undefined;
        for (edges, 0..) |edge, i| {
            sites[i] = try silentSiteFor(edge);
            // `checkPromotable` proved no live set owns this cell, and the data
            // cell is published only by a live set.
            std.debug.assert(sites[i].site.metadata_cell.* == 0);
        }
        const owned_edges = try self.gpa.dupe(PromotedEdge, edges);
        errdefer self.gpa.free(owned_edges);
        const summary = try self.gpa.alloc(nativegen.SilentSummaryCell, edges.len);
        errdefer self.gpa.free(summary);
        @memset(summary, std.mem.zeroes(nativegen.SilentSummaryCell));
        const metadata = try self.gpa.alloc(nativegen.SilentExitMetadata, edges.len);
        errdefer self.gpa.free(metadata);

        for (sites[0..edges.len], 0..) |rs, i| {
            metadata[i] = .{
                .summary = &summary[i],
                // `slots[edge.cell]`: the exit-side cell for `.exit_side`.
                .slot = rs.slot,
                .min_useful = min_useful,
                // The check's fall-through: the unchanged reporting path for
                // every kind (for `.deopt`, its `jmp deopt_exit`), on the page
                // that holds the site (the adapter's for `.exit_side`).
                .reporting_target = rs.page_base + rs.site.resume_off,
                // Doc 52 P1: residency is decided at promotion time, per set —
                // resident edges neither advance nor reset the barren run.
                .barren_exempt = @intFromBool(isResidentKey(region_key)),
                // The index `appendAssumeCapacity` below gives the set.
                .set_index = @intCast(self.promoted_sets.items.len),
                .phase = @intCast(i),
            };
        }

        try self.promoted_sets.ensureUnusedCapacity(self.gpa, 1);
        try self.set_index_by_id.ensureUnusedCapacity(self.gpa, 1);
        if (!isResidentKey(region_key)) try self.activation_set_ids.ensureUnusedCapacity(self.gpa, 1);
        try self.touched_scratch.ensureTotalCapacity(self.gpa, self.promoted_sets.items.len + 1);
        try self.promoted_cell_owners.ensureUnusedCapacity(self.gpa, @intCast(edges.len));
        // At most one queued id per live set. Reserve against the registry
        // size (not the pending list's current length, normally zero), so a
        // global sweep during replay can queue every set without allocation.
        try self.pending_demote.ensureTotalCapacity(self.gpa, self.promoted_sets.items.len + 1);
        if (isResidentKey(region_key)) {
            // Doc 88 §7.3: one notice per live resident set, and the region's
            // entry in the resident index.
            try self.resident_demotion_notices.ensureTotalCapacity(self.gpa, self.resident_set_count + 1);
            try self.resident_set_by_region.ensureUnusedCapacity(self.gpa, 1);
        }

        // Publication (doc 55 §2d): initialized metadata first, then the pointer
        // cells — each cell write switches its exit's compiled silent check on.
        // No code is touched; every fallible step is above this line.
        for (sites[0..edges.len], 0..) |rs, i| rs.site.metadata_cell.* = @intFromPtr(&metadata[i]);

        const id = self.next_promoted_set_id;
        self.next_promoted_set_id += 1;
        self.promoted_sets.appendAssumeCapacity(.{
            .edges = owned_edges,
            .summary = summary,
            .metadata = metadata,
            .region_key = region_key,
            .id = id,
        });
        for (owned_edges) |edge| self.promoted_cell_owners.putAssumeCapacityNoClobber(
            .{ .trace_id = edge.parent.id, .cell = edge.cell },
            id,
        );
        self.set_index_by_id.putAssumeCapacityNoClobber(id, @intCast(self.promoted_sets.items.len - 1));
        self.published_edge_count += owned_edges.len;
        if (!isResidentKey(region_key)) self.activation_set_ids.appendAssumeCapacity(id);
        // Doc 52 P1: physical publication — the set is live as of the cell
        // writes above, so the keying count moves here (and only here).
        if (isResidentKey(region_key)) {
            self.resident_set_count += 1;
            // `checkPromotable` proved no live set has this region id.
            self.resident_set_by_region.putAssumeCapacityNoClobber(region_key.region_id, id);
            // Doc 88 §3.6: publication counts as a firing; the next tick's
            // sweep schedules the set's deadline.
            self.promoted_sets.items[self.promoted_sets.items.len - 1].last_fired_clock = self.disuse_clock;
            self.disuse_next_check = @min(self.disuse_next_check, self.disuse_clock +| 1);
        } else {
            self.activation_set_count += 1;
        }
        self.assertSetCountsConsistent();
        self.silent_promotions +|= 1;
    }
    pub const ArmOutcome = enum { declined, unchanged, changed };
    pub fn publishValidatedLink(self: *NativePhysicalRegistry, request: ArmRequest) !ArmOutcome {
        var proven = false;
        const outcome = try self.publishValidatedLinkImpl(request, &proven);
        // An unchanged republication reuses the decision made when the
        // relation changed, so `proves` runs only on a change.
        self.proven_arms.attempts.getPtr(request.kind).* +|= 1;
        if (outcome == .changed) {
            self.proven_arms.arms.getPtr(request.kind).* +|= 1;
            if (proven) {
                self.proven_arms.proven.getPtr(request.kind).* +|= 1;
            } else self.dbgProvenMiss(request, &request.parent.native.compiled, &request.child.native.compiled);
        }
        return outcome;
    }
    /// Doc 67 P0: why a published arm did not take a proven entry.
    fn dbgProvenMiss(self: *const NativePhysicalRegistry, request: ArmRequest, parent_c: *const nativegen.CompiledTrace, child_c: *const nativegen.CompiledTrace) void {
        const jitdbg = @import("jitdbg.zig");
        if (comptime !jitdbg.enabled) return;
        if (!self.debug_log) return;
        const shape = request.kind.provenShape() orelse return;
        const why: []const u8 = if (linkTarget(request.kind, child_c, true) == null) "child has no proven stub" else if (parent_c.facts == null) "parent has no tables" else if (child_c.facts == null) "child has no tables" else if (parent_c.facts.?.exitFacts(shape, request.slot_index) == null) "exit has no list" else "unproven";
        const miss: ?slab_facts.Fact = if (parent_c.facts) |pf| if (child_c.facts) |cf| if (pf.exitFacts(shape, request.slot_index)) |have| slab_facts.firstUnproven(have, cf.need()) else null else null else null;
        if (miss) |f| {
            // Of the child's unproven facts, how many are about slots the
            // parent's exit list does not mention at all (untouched by the
            // parent page) versus slots it mentions differently.
            var unproven: usize = 0;
            var untouched: usize = 0;
            const have = parent_c.facts.?.exitFacts(shape, request.slot_index).?;
            for (child_c.facts.?.need()) |need| {
                if (slab_facts.proves(have, &.{need})) continue;
                unproven += 1;
                var seen = false;
                for (have) |h| {
                    if (h.mentions(need.a) or (need.kind == .nov and !need.b_const and h.mentions(need.b))) seen = true;
                }
                if (!seen) untouched += 1;
            }
            self.dbg("proven-miss: parent id={d} slot={d} kind={s} child id={d}: {s} {s}(a={d} b={d}{s} k={d} byte={d}) unproven={d} untouched={d}", .{
                request.parent.id, request.slot_index, @tagName(request.kind), request.child.id, why, @tagName(f.kind), f.a, f.b, if (f.b_const) "c" else "", f.k, f.byte, unproven, untouched,
            });
        } else self.dbg("proven-miss: parent id={d} slot={d} kind={s} child id={d}: {s}", .{
            request.parent.id, request.slot_index, @tagName(request.kind), request.child.id, why,
        });
    }
    fn publishValidatedLinkImpl(self: *NativePhysicalRegistry, request: ArmRequest, proven_out: *bool) !ArmOutcome {
        const parent = request.parent;
        const child = request.child;
        const kind = request.kind;
        const slot_index = request.slot_index;
        const region_id: ?RegionId = if (request.region) |proof| proof.id else null;
        const armed_gen: u32 = if (request.region) |proof| proof.generation else 0;
        const c = switch (parent.native) {
            .compiled => |*cc| cc,
            else => return .declined,
        };
        const ir_slots: u32 = @intCast(parent.code.instrs.len);
        var physical_slot: u32 = slot_index;
        switch (kind) {
            .ret_cont => {
                if (c.ret_cont_keys.len != nativegen.RET_CONT_SLOTS) return .declined;
                var free: ?u32 = null;
                for (c.ret_cont_keys, 0..) |key, i| {
                    if (key == slot_index) {
                        physical_slot = ir_slots + @as(u32, @intCast(i));
                        free = null;
                        break;
                    }
                    if (key == std.math.maxInt(u32) and free == null) free = @intCast(i);
                } else if (free) |i| {
                    physical_slot = ir_slots + i;
                } else return .declined;
            },
            .call_head => physical_slot = ir_slots + @as(u32, nativegen.RET_CONT_SLOTS),
            // Doc 56 Phase 5: the exit's own exit-side cell — never
            // `slots[ei]`, the ordinary deopt cell of the same exit.
            .exit_side => physical_slot = c.exitSideSlot(slot_index) orelse return .declined,
            .glue_caller_next => physical_slot = c.glue_caller_next_slot orelse return .declined,
            else => {},
        }
        if (physical_slot >= c.slots.len) return .declined;
        const child_c = switch (child.native) {
            .compiled => |*cc| cc,
            else => return .declined,
        };
        // A re-arm of this exact slot supersedes any prior child it pointed at.
        // Mutate the existing record IN PLACE (no allocation) — the earlier
        // remove-then-append ordering could OOM after dropping the old record,
        // stranding the slot armed-but-untracked (2.3a review BUG-1). Because at
        // most one record exists per (parent, slot_index) — this loop guarantees
        // it — the first match is the only match.
        const existing: ?*NativeLink = for (self.armed_links.items) |*l| {
            const existing_physical = if (l.physical_slot == std.math.maxInt(u32)) l.slot_index else l.physical_slot;
            if (l.parent == parent and existing_physical == physical_slot) break l;
        } else null;
        // Doc 89 §6.15 part 1b: an identical republication keeps the
        // decision its record made; only a changed relation (another child,
        // kind, or a child recompiled under the same `*Trace`, whose stubs
        // moved) runs `proves` again.
        const reuse: ?bool = if (existing) |l|
            if (l.child == child and l.kind == kind and linkTarget(kind, child_c, l.proven) == c.slots[physical_slot]) l.proven else null
        else
            null;
        const proven = reuse orelse provenEligible(kind, c, slot_index, child_c);
        proven_out.* = proven;
        const target = linkTarget(kind, child_c, proven) orelse
            if (kind == .region_bridge) @panic("armNativeLink(.region_bridge): child has no ordinary_entry") else return .declined;
        if (existing) |l| {
            // B-3d.1 R6 (doc 17 §B3.18, the convergent round-2 MAJOR): an
            // IDENTICAL re-publication — same child, same kind, same slot
            // target — is a no-op on the physical state and must not reach
            // `prepareSlotMutation`, whose owned-exit demotion would tear a
            // live promoted set down for a re-arm that changes nothing (the
            // forced-yield `is_last` convergence arms re-publish exactly such
            // relations). The target compare is load-bearing: a recompiled
            // child has a NEW `ordinary_entry`, so its re-arm takes the full
            // path below and correctly demotes. `.sibling_handoff` is
            // EXCLUDED: `publishSiblingArm` increments the parent latch after
            // every true return, balanced by `clearSiblingLatch` below —
            // short-circuiting the clear would leak the latch +1 per
            // identical republication (the codex post-landing blocker this
            // branch's comment memorializes).
            if (l.child == child and l.kind == kind and c.slots[physical_slot] == target and
                kind != .sibling_handoff)
            {
                // Refresh proof metadata within the publication owner, including
                // convergence re-arms that leave physical code unchanged.
                if (request.region != null) {
                    if (l.region_id != region_id or l.armed_gen != armed_gen) {
                        l.bridge_edge = null;
                        l.bridge_edge_gen = 0;
                    }
                    l.region_id = region_id;
                    l.armed_gen = armed_gen;
                }
                // P2 amendment: the short-circuit skips `commitSlotMutation`,
                // so the published rowless gate byte must already agree with
                // the recomputed relation (this branch excludes
                // `.sibling_handoff`, so the relation is always false and
                // the gate must read 0). Assert instead of trusting it.
                if (physical_slot < c.slot_rowless_ok.len)
                    std.debug.assert((c.slot_rowless_ok[physical_slot] != 0) ==
                        rowlessOkFor(kind, parent, child));
                self.dbg("arm (identical re-arm short-circuit): parent id={d} pc={d} slot={d} kind={s}", .{
                    parent.id, parent.code.anchor.pc, slot_index, @tagName(kind),
                });
                return .unchanged;
            }
            // Convergence sites re-publish an identical relation on every
            // terminal observation. Keep that from breaking the consecutive
            // detection streak; a changed relation invalidates the candidate.
            if (l.child != child or l.kind != kind or c.slots[physical_slot] != target)
                self.invalidatePromotionEvidence();
            const prepared = self.prepareSlotMutation(parent, physical_slot, .rearm) catch return .declined;
            // A re-arm can displace a provenance-published sibling arm with
            // a different kind/child — re-open publication so the drain can
            // re-evaluate the surviving edges at the next safe point. And
            // when the OLD record was a `.sibling_handoff`, its parent-side
            // latch must be released here exactly as on removal (codex
            // post-landing blocker: without this, sibling_arms leaks +1 on
            // every displace→republish cycle and the watch fast-reject
            // stops being exact). `publishSiblingArm` re-increments if the
            // new kind is again a sibling handoff.
            if (l.kind == .sibling_handoff or kind == .sibling_handoff)
                self.provenance_invalidated = true;
            if (l.kind == .sibling_handoff)
                clearSiblingLatch(l.*);
            l.child = child;
            l.kind = kind;
            l.physical_slot = physical_slot;
            l.region_id = region_id;
            l.armed_gen = armed_gen;
            l.bridge_edge = null; // drop the replay memo with the old child
            l.bridge_edge_gen = 0;
            l.proven = proven;
            self.commitSlotMutation(prepared, target, rowlessOkFor(kind, parent, child));
            self.dbg("arm (re-arm): parent id={d} pc={d} slot={d} -> child id={d} pc={d} kind={s} proven={}", .{
                parent.id, parent.code.anchor.pc, slot_index, child.id, child.code.anchor.pc, @tagName(kind), proven,
            });

            return .changed;
        }
        // Fresh slot: append the record BEFORE writing the slot, so a failed append
        // leaves the slot at its prior `shared_exit` value with no dangling record.
        self.invalidatePromotionEvidence();
        const prepared = self.prepareSlotMutation(parent, physical_slot, .arm) catch return .declined;
        try self.armed_links.append(self.gpa, .{ .parent = parent, .slot_index = slot_index, .physical_slot = physical_slot, .child = child, .kind = kind, .region_id = region_id, .armed_gen = armed_gen, .proven = proven });
        if (kind == .ret_cont) c.ret_cont_keys[physical_slot - ir_slots] = slot_index;
        if (self.armed_links.items.len > self.native_link_peak) self.native_link_peak = self.armed_links.items.len;
        self.commitSlotMutation(prepared, target, rowlessOkFor(kind, parent, child));
        self.dbg("arm: parent id={d} pc={d} slot={d} -> child id={d} pc={d} kind={s} proven={}", .{
            parent.id, parent.code.anchor.pc, slot_index, child.id, child.code.anchor.pc, @tagName(kind), proven,
        });

        return .changed;
    }
    /// Runs after every ledger: the gate is inline (three loads), the work
    /// stays out of line so its growth never drags into the dispatcher path
    /// (the `drainPendingBridgeArm` split).
    pub inline fn drainBarrier(self: *NativePhysicalRegistry, arena: *nativegen.McodeArena) bool {
        if (self.replay_walk_depth != 0) @panic("drainBarrier during replay");
        if (self.pending_demote.items.len == 0 and self.pending_teardown == .none) return false;
        return self.drainBarrierSlow(arena);
    }
    noinline fn drainBarrierSlow(self: *NativePhysicalRegistry, arena: *nativegen.McodeArena) bool {
        while (self.pending_demote.items.len > 0) {
            const pending = self.pending_demote.pop().?;
            if (self.setIndex(pending.id)) |i| self.demoteSetReason(i, pending.reason);
        }
        switch (self.pending_teardown) {
            .none => return false,
            .condemned => self.disarmCondemned(arena),
            .all => self.disarmAllLinks(arena),
        }
        return true;
    }
    pub fn deinit(self: *NativePhysicalRegistry, arena: *nativegen.McodeArena) void {
        if (self.replay_walk_depth != 0) @panic("native registry teardown during replay");
        self.demoteAllSets();
        self.disarmAllLinks(arena);
        self.armed_links.deinit(self.gpa);
        self.pending_demote.deinit(self.gpa);
        self.dropAllParkedProofs();
        self.parked_proofs.deinit(self.gpa);
        self.promoted_cell_owners.deinit(self.gpa);
        self.promoted_sets.deinit(self.gpa);
        self.set_index_by_id.deinit(self.gpa);
        self.activation_set_ids.deinit(self.gpa);
        self.touched_scratch.deinit(self.gpa);
        self.resident_demotion_notices.deinit(self.gpa);
        self.resident_set_by_region.deinit(self.gpa);
    }
};

test "frame link physical cells disarm without recycling the first four return keys" {
    var arena = nativegen.McodeArena.init(std.testing.allocator);
    defer arena.deinit();
    var registry = NativePhysicalRegistry.init(std.testing.allocator);
    defer registry.deinit(&arena);
    var proto: @import("bytecode.zig").Proto = .{ .code = &.{} };
    var instrs = [_]@import("trace_ir.zig").IrInstr{.{ .op = .terminal }};
    var slots = [_]usize{ 0, 0, 0, 0, 0, 0 };
    const unset = std.math.maxInt(u32);
    var keys = [_]u32{ unset, unset, unset, unset };
    var parent: Trace = .{
        .id = 100,
        .code = .{ .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, .instrs = &instrs, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} },
        .native = .{ .compiled = .{ .page = undefined, .gpa = std.testing.allocator, .slots = &slots, .ret_cont_keys = &keys } },
    };
    var child: Trace = .{
        .id = 101,
        .code = .{ .anchor = parent.code.anchor, .instrs = &.{}, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} },
        .native = .{ .compiled = .{ .page = undefined, .gpa = std.testing.allocator, .ordinary_entry = 0xCAFE } },
    };
    // No executable code is needed: the physical owner mutates data cells only.
    for (0..4) |i| {
        const pc: u32 = @intCast(1000 + i);
        try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &child, .slot_index = pc, .kind = .ret_cont }) == .changed);
        try std.testing.expect(keys[i] == pc and slots[i + 1] == 0xCAFE);
    }
    try std.testing.expect(slots[0] == 0);
    registry.disarmAllLinks(&arena);
    for (slots) |target| try std.testing.expect(target == 0);
    for (keys, 0..) |pc, i| try std.testing.expect(pc == 1000 + i);
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &child, .slot_index = 2000, .kind = .ret_cont }) == .declined);
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &child, .slot_index = 1002, .kind = .ret_cont }) == .changed);
    try std.testing.expect(slots[3] == 0xCAFE);
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &child, .slot_index = 0, .kind = .call_head }) == .changed);
    try std.testing.expect(slots[5] == 0xCAFE);
    registry.resetLinksTouching(&arena, &child);
    for (slots) |target| try std.testing.expect(target == 0);
    for (keys, 0..) |pc, i| try std.testing.expect(pc == 1000 + i);
    try std.testing.expect(registry.armedLinks().len == 0);
}

test "doc 56 Phase 5: an exit-side arm owns its own cell and lives beside a sibling arm on the same exit" {
    var arena = nativegen.McodeArena.init(std.testing.allocator);
    defer arena.deinit();
    var registry = NativePhysicalRegistry.init(std.testing.allocator);
    defer registry.deinit(&arena);
    var proto: @import("bytecode.zig").Proto = .{ .code = &.{} };
    var instrs = [_]@import("trace_ir.zig").IrInstr{ .{ .op = .terminal }, .{ .op = .terminal } };
    const n = instrs.len;
    const T = nativegen.NATIVE_TRANSITION_SLOTS;
    // Layout: n ordinary cells, the transition cells, then n exit-side cells.
    const slot_count = n + T + n;
    var slots: [slot_count]usize = @splat(0);
    var cells: [n]usize = @splat(0);
    var parent: Trace = .{
        .id = 100,
        .code = .{ .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id }, .instrs = &instrs, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} },
        .native = .{ .compiled = .{ .page = undefined, .gpa = std.testing.allocator, .slots = &slots, .exit_side_cells = &cells } },
    };
    const side_code: @import("trace_code.zig").TraceCode = .{ .anchor = .{ .proto = &proto, .pc = 7, .proto_id = proto.id }, .instrs = &.{}, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} };
    var side: Trace = .{ .id = 101, .code = side_code, .native = .{ .compiled = .{ .page = undefined, .gpa = std.testing.allocator, .ordinary_entry = 0xCAFE } } };
    var other: Trace = .{ .id = 102, .code = side_code, .native = .{ .compiled = .{ .page = undefined, .gpa = std.testing.allocator, .ordinary_entry = 0xF00D } } };
    var sibling: Trace = .{
        .id = 103,
        .code = .{ .anchor = parent.code.anchor, .instrs = &.{}, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} },
        .native = .{ .compiled = .{ .page = undefined, .gpa = std.testing.allocator, .ordinary_entry = 0xBEEF } },
    };
    const pc = &parent.native.compiled;
    const cell0 = pc.exitSideSlot(0).?;
    try std.testing.expectEqual(n + T, cell0);
    try std.testing.expectEqual(@as(?u32, null), pc.exitSideSlot(n));

    // The exit-side arm writes only its exit-side cell.
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &side, .slot_index = 0, .kind = .exit_side }) == .changed);
    try std.testing.expectEqual(@as(usize, 0xCAFE), slots[cell0]);
    for (slots, 0..) |target, i| if (i != cell0) try std.testing.expectEqual(@as(usize, 0), target);
    // A sibling arm on the SAME exit takes the ordinary cell; both records live.
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &sibling, .slot_index = 0, .kind = .sibling_handoff }) == .changed);
    try std.testing.expectEqual(@as(usize, 0xBEEF), slots[0]);
    try std.testing.expectEqual(@as(usize, 0xCAFE), slots[cell0]);
    try std.testing.expectEqual(@as(usize, 2), registry.armedLinks().len);
    // An identical re-arm changes nothing; a re-arm to another child replaces
    // the one record in place and leaves the sibling alone.
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &side, .slot_index = 0, .kind = .exit_side }) == .unchanged);
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &other, .slot_index = 0, .kind = .exit_side }) == .changed);
    try std.testing.expectEqual(@as(usize, 0xF00D), slots[cell0]);
    try std.testing.expectEqual(@as(usize, 0xBEEF), slots[0]);
    try std.testing.expectEqual(@as(usize, 2), registry.armedLinks().len);
    // No exit-side cell past the page's exits.
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &side, .slot_index = n, .kind = .exit_side }) == .declined);

    // Disarming one record resets only its own cell.
    const es_idx = for (registry.armedLinks(), 0..) |l, i| {
        if (l.kind == .exit_side) break i;
    } else unreachable;
    registry.disarmLinkAt(&arena, es_idx);
    try std.testing.expectEqual(@as(usize, 0), slots[cell0]);
    try std.testing.expectEqual(@as(usize, 0xBEEF), slots[0]);
    // Retiring the exit-side child resets its cell and keeps the sibling;
    // retiring the sibling then resets the ordinary cell.
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &side, .slot_index = 1, .kind = .exit_side }) == .changed);
    try std.testing.expectEqual(@as(usize, 0xCAFE), slots[pc.exitSideSlot(1).?]);
    registry.resetLinksTouching(&arena, &side);
    try std.testing.expectEqual(@as(usize, 0), slots[pc.exitSideSlot(1).?]);
    try std.testing.expectEqual(@as(usize, 0xBEEF), slots[0]);
    registry.resetLinksTouching(&arena, &sibling);
    try std.testing.expectEqual(@as(usize, 0), slots[0]);
    try std.testing.expectEqual(@as(usize, 0), registry.armedLinks().len);
    // Retiring the PARENT drops its records (its page dies with it); a
    // blackout resets every cell.
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &side, .slot_index = 0, .kind = .exit_side }) == .changed);
    registry.resetLinksTouching(&arena, &parent);
    try std.testing.expectEqual(@as(usize, 0), registry.armedLinks().len);
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &side, .slot_index = 0, .kind = .exit_side }) == .changed);
    try std.testing.expect(try registry.publishValidatedLink(.{ .parent = &parent, .child = &sibling, .slot_index = 0, .kind = .sibling_handoff }) == .changed);
    registry.disarmAllLinks(&arena);
    for (slots) |target| try std.testing.expectEqual(@as(usize, 0), target);
    try std.testing.expectEqual(@as(usize, 0), registry.armedLinks().len);
}

test "native owner barrier cancels policy arm even with no live links" {
    var arena = nativegen.McodeArena.init(std.testing.allocator);
    defer arena.deinit();
    var registry = NativePhysicalRegistry.init(std.testing.allocator);
    defer registry.deinit(&arena);
    registry.replay_walk_depth = 1;
    registry.disarmAllLinks(&arena);
    try std.testing.expectEqual(PendingTeardown.all, registry.pending_teardown);
    registry.replay_walk_depth = 0;
    try std.testing.expect(registry.drainBarrier(&arena));
    try std.testing.expect(!registry.drainBarrier(&arena));
}

test "native owner invalidation is consumed exactly once" {
    var registry = NativePhysicalRegistry.init(std.testing.allocator);
    registry.provenance_invalidated = true;
    try std.testing.expect(registry.takeInvalidation());
    try std.testing.expect(!registry.takeInvalidation());
}

test "native owner bridge memo requires exact relation and proof" {
    var registry = NativePhysicalRegistry.init(std.testing.allocator);
    defer registry.armed_links.deinit(std.testing.allocator);
    var parent: Trace = undefined;
    var child: Trace = undefined;
    var other: Trace = undefined;
    const proof = RegionArmProof{ .id = @enumFromInt(1), .generation = 2 };
    try registry.armed_links.append(std.testing.allocator, .{ .parent = &parent, .child = &child, .slot_index = 3, .kind = .region_bridge, .region_id = proof.id, .armed_gen = proof.generation });
    const edge = StructuralEdgeId{ .anchor_proto_id = 0, .anchor_pc = 0, .exit = .{ .link_terminal = std.mem.zeroes(@import("trace_types.zig").LinkTerminalProvenance) }, .succ_anchor_proto_id = 0, .succ_anchor_pc = 0 };
    try std.testing.expect(!registry.memoizeBridgeEdge(&other, 3, &child, proof, edge, 4));
    try std.testing.expect(!registry.memoizeBridgeEdge(&parent, 4, &child, proof, edge, 4));
    try std.testing.expect(!registry.memoizeBridgeEdge(&parent, 3, &other, proof, edge, 4));
    try std.testing.expect(!registry.memoizeBridgeEdge(&parent, 3, &child, .{ .id = proof.id, .generation = 3 }, edge, 4));
    try std.testing.expect(!registry.memoizeBridgeEdge(&parent, 3, &child, .{ .id = @enumFromInt(2), .generation = 2 }, edge, 4));
    try std.testing.expectEqual(@as(u32, 0), registry.armedLinks()[0].bridge_edge_gen);
    try std.testing.expect(registry.memoizeBridgeEdge(&parent, 3, &child, proof, edge, 4));
    try std.testing.expectEqual(@as(u32, 4), registry.armedLinks()[0].bridge_edge_gen);
}

/// Doc 89 §6.15 part 1b test harness: a parent page with exit tables for
/// every proven shape and a child page with checked and proven stubs. No
/// executable code is needed: an arm only writes data cells.
const ProvenHarness = struct {
    const n = 5;
    const GLUE_NEXT: u32 = n + nativegen.NATIVE_TRANSITION_SLOTS + n;
    const T_INT: u8 = @intFromEnum(@import("value.zig").Tag.int);
    proto: @import("bytecode.zig").Proto = .{ .code = &.{} },
    instrs: [n]@import("trace_ir.zig").IrInstr = @splat(.{ .op = .terminal }),
    // The ordinary cells, the transition cells, the exit-side cells, then
    // one glue caller-next cell.
    slots: [n + nativegen.NATIVE_TRANSITION_SLOTS + n + 1]usize = @splat(0),
    keys: [nativegen.RET_CONT_SLOTS]u32 = @splat(std.math.maxInt(u32)),
    exit_side_cells: [n]usize = @splat(0),
    // One list per shape, each `tag(0) == int`: carried (every ordinary
    // exit), writeback at exit 0, loop_done_linked at 2, region_bridge at 3.
    parent_facts: [4]slab_facts.Fact = @splat(slab_facts.Fact.tag(0, T_INT)),
    parent_rows: [4]slab_facts.PageFacts.ExitRow = .{
        .{ .shape = .carried, .exit_instr = slab_facts.PageFacts.CARRIED_EXIT, .start = 0, .len = 1 },
        .{ .shape = .writeback, .exit_instr = 0, .start = 1, .len = 1 },
        .{ .shape = .loop_done_linked, .exit_instr = 2, .start = 2, .len = 1 },
        .{ .shape = .region_bridge, .exit_instr = 3, .start = 3, .len = 1 },
    },
    // The child checks slots 0 and 1; slot 1 is seeded, so its proven
    // entry skips only slot 0's check and needs only that.
    child_facts: [3]slab_facts.Fact = .{ slab_facts.Fact.tag(0, T_INT), slab_facts.Fact.tag(1, T_INT), slab_facts.Fact.tag(0, T_INT) },
    parent: Trace = undefined,
    child: Trace = undefined,

    fn init(self: *ProvenHarness) void {
        const anchor: trace_code.TraceCode = .{ .anchor = .{ .proto = &self.proto, .pc = 0, .proto_id = self.proto.id }, .instrs = &self.instrs, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} };
        self.parent = .{ .id = 100, .code = anchor, .native = .{ .compiled = .{
            .page = undefined,
            .gpa = std.testing.allocator,
            .slots = &self.slots,
            .ret_cont_keys = &self.keys,
            .exit_side_cells = &self.exit_side_cells,
            .glue_caller_next_slot = GLUE_NEXT,
            .facts = .{ .facts = &self.parent_facts, .entry_len = 0, .exits = &self.parent_rows },
        } } };
        var child_code = anchor;
        child_code.instrs = &.{};
        self.child = .{ .id = 101, .code = child_code, .native = .{ .compiled = .{
            .page = undefined,
            .gpa = std.testing.allocator,
            .linked_entry = 0xA1,
            .ordinary_entry = 0xA2,
            .linked_proven_entry = 0xB1,
            .ordinary_proven_entry = 0xB2,
            .facts = .{ .facts = &self.child_facts, .entry_len = 2, .need_start = 2, .need_len = 1, .exits = &.{} },
        } } };
    }

    fn arm(self: *ProvenHarness, registry: *NativePhysicalRegistry, kind: ArmKind, slot_index: u32) !NativePhysicalRegistry.ArmOutcome {
        return registry.publishValidatedLink(.{ .parent = &self.parent, .child = &self.child, .slot_index = slot_index, .kind = kind });
    }
};

test "doc 89 §6.15 part 1b: an arm whose exit proves the child's need list takes the proven stub, per kind" {
    var arena = nativegen.McodeArena.init(std.testing.allocator);
    defer arena.deinit();
    var registry = NativePhysicalRegistry.init(std.testing.allocator);
    defer registry.deinit(&arena);
    var h: ProvenHarness = .{};
    h.init();
    // The child's seeded slot 1 is in its entry list but not its need
    // list, and no parent list mentions it: the arm is still proven.
    try std.testing.expect(try h.arm(&registry, .link_terminal, 0) == .changed);
    try std.testing.expectEqual(@as(usize, 0xB1), h.slots[0]);
    try std.testing.expect(try h.arm(&registry, .ordinary_guard, 1) == .changed);
    try std.testing.expectEqual(@as(usize, 0xB2), h.slots[1]);
    try std.testing.expect(try h.arm(&registry, .loop_done_linked, 2) == .changed);
    try std.testing.expectEqual(@as(usize, 0xB2), h.slots[2]);
    try std.testing.expect(try h.arm(&registry, .region_bridge, 3) == .changed);
    try std.testing.expectEqual(@as(usize, 0xB2), h.slots[3]);
    try std.testing.expect(try h.arm(&registry, .sibling_handoff, 4) == .changed);
    try std.testing.expectEqual(@as(usize, 0xB2), h.slots[4]);
    // Frame motion, exit adapters and glue dispatch never take a proven
    // entry, even with every table there.
    try std.testing.expect(try h.arm(&registry, .ret_cont, 1000) == .changed);
    try std.testing.expectEqual(@as(usize, 0xA2), h.slots[ProvenHarness.n]);
    try std.testing.expect(try h.arm(&registry, .call_head, 0) == .changed);
    try std.testing.expectEqual(@as(usize, 0xA2), h.slots[ProvenHarness.n + nativegen.RET_CONT_SLOTS]);
    try std.testing.expect(try h.arm(&registry, .exit_side, 1) == .changed);
    try std.testing.expectEqual(@as(usize, 0xA2), h.slots[h.parent.native.compiled.exitSideSlot(1).?]);
    try std.testing.expect(try h.arm(&registry, .glue_caller_next, 0) == .changed);
    try std.testing.expectEqual(@as(usize, 0xA2), h.slots[ProvenHarness.GLUE_NEXT]);
    for (registry.armedLinks()) |l| {
        const want = l.kind.provenShape() != null;
        try std.testing.expectEqual(want, l.proven);
        try std.testing.expectEqual(l.parent.native.compiled.slots[l.physical_slot], linkTarget(l.kind, &l.child.native.compiled, l.proven).?);
    }
    inline for (.{ .link_terminal, .ordinary_guard, .loop_done_linked, .region_bridge, .sibling_handoff }) |k|
        try std.testing.expectEqual(@as(u64, 1), registry.proven_arms.proven.get(k));
    try std.testing.expectEqual(@as(u64, 0), registry.proven_arms.proven.get(.ret_cont));
    try std.testing.expectEqual(@as(u64, 1), registry.proven_arms.arms.get(.ret_cont));
}

test "doc 89 §6.15 part 1b: an arm the exit cannot prove takes the checked stub" {
    var arena = nativegen.McodeArena.init(std.testing.allocator);
    defer arena.deinit();
    var registry = NativePhysicalRegistry.init(std.testing.allocator);
    defer registry.deinit(&arena);
    var h: ProvenHarness = .{};
    h.init();
    // An exit with no list of its shape proves nothing: the writeback
    // table exists only for exit 0.
    try std.testing.expect(try h.arm(&registry, .link_terminal, 1) == .changed);
    try std.testing.expectEqual(@as(usize, 0xA1), h.slots[1]);
    // The carried list says slot 0 holds a float: unproven.
    h.parent_facts[0] = slab_facts.Fact.tag(0, ProvenHarness.T_INT + 1);
    try std.testing.expect(try h.arm(&registry, .ordinary_guard, 2) == .changed);
    try std.testing.expectEqual(@as(usize, 0xA2), h.slots[2]);
    h.parent_facts[0] = slab_facts.Fact.tag(0, ProvenHarness.T_INT);
    // A child without a proven stub, or without tables, is entered checked.
    h.child.native.compiled.ordinary_proven_entry = null;
    try std.testing.expect(try h.arm(&registry, .sibling_handoff, 3) == .changed);
    try std.testing.expectEqual(@as(usize, 0xA2), h.slots[3]);
    h.child.native.compiled.ordinary_proven_entry = 0xB2;
    h.child.native.compiled.facts = null;
    try std.testing.expect(try h.arm(&registry, .ordinary_guard, 4) == .changed);
    try std.testing.expectEqual(@as(usize, 0xA2), h.slots[4]);
    for (registry.armedLinks()) |l| try std.testing.expect(!l.proven);
    try std.testing.expectEqual(@as(u64, 0), registry.proven_arms.proven.get(.ordinary_guard));
    try std.testing.expectEqual(@as(u64, 2), registry.proven_arms.arms.get(.ordinary_guard));
}

test "doc 89 §6.15 part 1b: an identical republication keeps its decision; a recompiled child decides again" {
    var arena = nativegen.McodeArena.init(std.testing.allocator);
    defer arena.deinit();
    var registry = NativePhysicalRegistry.init(std.testing.allocator);
    defer registry.deinit(&arena);
    var h: ProvenHarness = .{};
    h.init();
    try std.testing.expect(try h.arm(&registry, .ordinary_guard, 1) == .changed);
    try std.testing.expectEqual(@as(usize, 0xB2), h.slots[1]);
    // The parent's table no longer proves the need list, but the relation
    // is identical: the record's decision stands and nothing is written.
    h.parent_facts[0] = slab_facts.Fact.tag(0, ProvenHarness.T_INT + 1);
    try std.testing.expect(try h.arm(&registry, .ordinary_guard, 1) == .unchanged);
    try std.testing.expectEqual(@as(usize, 0xB2), h.slots[1]);
    try std.testing.expect(registry.linkAtCell(&h.parent, 1).?.proven);
    // The child recompiles under the same `*Trace` without tables: its
    // stubs moved, so the relation changed and the arm falls back.
    h.child.native.compiled.ordinary_entry = 0xC2;
    h.child.native.compiled.ordinary_proven_entry = 0xD2;
    const child_facts = h.child.native.compiled.facts;
    h.child.native.compiled.facts = null;
    h.parent_facts[0] = slab_facts.Fact.tag(0, ProvenHarness.T_INT);
    try std.testing.expect(try h.arm(&registry, .ordinary_guard, 1) == .changed);
    try std.testing.expectEqual(@as(usize, 0xC2), h.slots[1]);
    try std.testing.expect(!registry.linkAtCell(&h.parent, 1).?.proven);
    // Tables appearing on the same stubs is no change: the checked
    // decision stands too.
    h.child.native.compiled.facts = child_facts;
    try std.testing.expect(try h.arm(&registry, .ordinary_guard, 1) == .unchanged);
    try std.testing.expectEqual(@as(usize, 0xC2), h.slots[1]);
    // A recompile with tables decides proven again.
    h.child.native.compiled.ordinary_entry = 0xE2;
    h.child.native.compiled.ordinary_proven_entry = 0xF2;
    try std.testing.expect(try h.arm(&registry, .ordinary_guard, 1) == .changed);
    try std.testing.expectEqual(@as(usize, 0xF2), h.slots[1]);
    try std.testing.expect(registry.linkAtCell(&h.parent, 1).?.proven);
    try std.testing.expectEqual(@as(u64, 5), registry.proven_arms.attempts.get(.ordinary_guard));
    try std.testing.expectEqual(@as(u64, 3), registry.proven_arms.arms.get(.ordinary_guard));
    try std.testing.expectEqual(@as(u64, 2), registry.proven_arms.proven.get(.ordinary_guard));

    // `.sibling_handoff` never takes the unchanged short-circuit (its
    // latch), but its identical republication still keeps the decision.
    try std.testing.expect(try h.arm(&registry, .sibling_handoff, 4) == .changed);
    try std.testing.expectEqual(@as(usize, 0xF2), h.slots[4]);
    h.parent_facts[0] = slab_facts.Fact.tag(0, ProvenHarness.T_INT + 1);
    try std.testing.expect(try h.arm(&registry, .sibling_handoff, 4) == .changed);
    try std.testing.expectEqual(@as(usize, 0xF2), h.slots[4]);
    try std.testing.expect(registry.linkAtCell(&h.parent, 4).?.proven);
    // Retiring the child resets both cells and drops the records; the
    // next arm decides afresh (now unproven: the table says float).
    registry.resetLinksTouching(&arena, &h.child);
    try std.testing.expectEqual(@as(usize, 0), h.slots[1]);
    try std.testing.expectEqual(@as(usize, 0), h.slots[4]);
    try std.testing.expectEqual(@as(usize, 0), registry.armedLinks().len);
    try std.testing.expect(try h.arm(&registry, .ordinary_guard, 1) == .changed);
    try std.testing.expectEqual(@as(usize, 0xE2), h.slots[1]);
    try std.testing.expect(!registry.linkAtCell(&h.parent, 1).?.proven);
}
