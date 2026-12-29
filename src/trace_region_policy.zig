//! Logical region state and observer ownership. No coordinator or physical mutation authority.
const std = @import("std");
const region = @import("trace_region.zig");
const types = @import("trace_types.zig");
const RegionId = region.RegionId;
const RegionKey = region.RegionKey;
const RegionDef = region.RegionDef;
const RegionAccum = region.RegionAccum;
const RegionContext = region.RegionContext;
const RegionInternMap = region.RegionInternMap;
const ObserverFast = region.ObserverFast;
const ObserverHot = region.ObserverHot;
const ObserverSpan = region.ObserverSpan;
const ExitKey = types.ExitKey;
const ProgramPoint = types.ProgramPoint;
const StructuralEdgeId = types.StructuralEdgeId;
pub const MemberAccum = struct { key: RegionKey, accum: *RegionAccum };

pub const RegionPolicy = struct {
    const observer = @import("trace_region_observer.zig");
    pub const regionMemberPoint = observer.regionMemberPoint;
    pub const qualifiedActiveMember = observer.qualifiedActiveMember;
    pub const refreshActCache = observer.refreshActCache;
    pub const observeFast = observer.observeFast;
    pub const nextDeparture = observer.nextDeparture;
    pub const departureIsLoopExit = observer.departureIsLoopExit;

    /// Pure ephemeral structural-edge cache (doc 17 §A3.3 / §A8-ii, A-ii.2):
    /// `{Trace.id, exit_instr} → StructuralEdgeId`. Rebuilt WHOLESALE from the current
    /// cache at every commit AND every retirement (never surgically mutated), dropped
    /// in `clearCache`, freed in `deinit`. NOT a source of truth — consumed by the
    /// region classifier and region-bridge validation (`validateRegionBridge`).
    /// A rebuild reserves capacity BEFORE clearing the prior snapshot, so a
    /// commit-path OOM RETAINS it and a retirement-path OOM fail-closes to EMPTY
    /// (both region-neutral: an empty cache arms nothing).
    edge_cache: std.AutoHashMapUnmanaged(ExitKey, StructuralEdgeId) = .empty,
    /// Discovered region definitions keyed by interned `RegionId` (doc 17 §A3.1 /
    /// §A8-ii, A-ii.4). **Proto/VM-lifetime**: accumulated as traces commit, NEVER
    /// cleaned by `removeTrace` (a GC-physical retire must not diverge
    /// `gc_stress on/off`), cleared ONLY wholesale in `clearCache` (the epoch boundary
    /// where protos may be freed). Owns each `RegionDef`'s `members`/`member_points`.
    /// Consumed by the arming path (`armable` flips, `edgeMemberOfRegion`).
    region_defs: std.AutoHashMapUnmanaged(RegionId, RegionDef) = .empty,
    /// Invalidation generation for `Trace.region_memo_*` (freeze-after-qualify,
    /// task #70). Bumped at EVERY `region_defs` mutation — new/updated defs and
    /// every `armable` flip — so per-trace footprint-membership memos never
    /// outlive the def state they were computed against. Starts at 1 so a fresh
    /// trace's memo gen 0 can never spuriously match.
    region_defs_gen: u32 = 1,
    /// Single-slot cache of the qualified-live-activation resolution inside
    /// `qualifiedActiveMember` (task #70 seam work): the `activeRegionFor` map
    /// iteration + `region_profit.getPtr` + qualification check for one
    /// `call_seq`. `act_cache_gen == 0` means invalid; it is zeroed by
    /// `refreshObserverFast` (the single hook every `region_profit` mutation
    /// already runs through, so the cached `accum` pointer can never dangle) and
    /// by the `useful_window_seen` flip (which changes the cached verdict without
    /// mutating the map). The `region_defs_gen` half of the key covers footprint
    /// changes.
    act_cache_seq: u64 = 0,
    act_cache_gen: u32 = 0,
    act_cache: ?MemberAccum = null,
    /// Interns a region's canonical sorted INTERNAL edge SET → its `RegionId` (same
    /// Proto/VM lifetime as `region_defs`). Hash-bucketed; a hit confirmed by
    /// element-wise set equality (collision mints a distinct id).
    region_intern: RegionInternMap = .empty,
    /// Next `RegionId` to mint (monotonic; mirrors `next_trace_id`). A discovery pass
    /// that OOMs before publishing does NOT bump it — the tentative ids it staged are
    /// simply never used (ids need only be unique, not contiguous).
    next_region_id: u64 = 0,
    /// Physical classification index (doc 17 §A3.1 / §A3.3): a concrete trace exit
    /// `{Trace.id, exit_instr}` → the regions it belongs to (internal edges + boundary
    /// exits that LEAVE the region from a member anchor). **Physical + transient**:
    /// WHOLESALE-rebuilt per discovery pass AND per `removeTrace` from the surviving
    /// cache; excludes `armable == false` regions. Owns each `[]RegionId`. Queried by
    /// `classifyExit`, whose result feeds `tryArmRegionBridge`. A retirement-rebuild
    /// OOM publishes EMPTY (fail-closed — the prior set references a dead trace).
    source_exit_regions: std.AutoHashMapUnmanaged(ExitKey, []RegionId) = .empty,
    /// Physical classification index (doc 17 §A3.1): a concrete `Trace.id` → the
    /// regions entered by landing in it (destination of an internal edge; physical
    /// members only). Same lifetime/rebuild/ownership rules as `source_exit_regions`.
    /// This is the MEMBER PROOF (`traceInRegion` → bridge child selection); the
    /// activation's arrival classification reads `arrival_entry_regions`.
    dest_entry_regions: std.AutoHashMapUnmanaged(u32, []RegionId) = .empty,
    /// Doc 55 §2: `dest_entry_regions` closed over same-anchor sibling provenance
    /// links — the traces whose landing keeps an activation open (fft's `:193`
    /// loop-done lands in a sibling that only hands off to the back-edge's
    /// realizer). A superset of `dest_entry_regions`; read ONLY by
    /// `applyDestination`. Never a member proof: a linked sibling is not a
    /// bridge target (nsieve measured the bridge arming the deopting sibling
    /// when one map served both jobs). Same lifetime/ownership rules.
    arrival_entry_regions: std.AutoHashMapUnmanaged(u32, []RegionId) = .empty,
    /// Doc 88 §7.3 follow-up: reverse index of each indexed region's keys in
    /// the three maps above, for O(|keys(rid)|) removal when quieting a region
    /// on resident publication.
    region_index_keys: region.RegionIndexKeysMap = .empty,
    /// A-iv: persistent across physical trace retirement/re-arm, bounded by live
    /// activation lifetime and cleared on activation death / restore / epoch end.
    /// Opening a logical region is the only operation that may grow this map;
    /// the per-op observer only probes/removes existing entries.
    region_profit: std.AutoHashMapUnmanaged(RegionKey, RegionAccum) = .empty,
    /// The current activation's region context. Doc 54 P0: split into a plain
    /// payload + explicit validity byte (was `?RegionContext`) so the inline
    /// native push can maintain it with three plain stores (depth dword,
    /// call_seq qword, valid byte) — an optional's layout is unspecified and
    /// unencodable from emitted machine code. All readers go through
    /// `regionContext()`; writers through `setContext`/`clearContext` (plus
    /// `nextActivation`'s consume-on-match). Direct field access outside this
    /// file is reserved for the JIT offset descriptor.
    region_context: RegionContext = .{ .depth = 0, .call_seq = 0 },
    region_context_valid: bool = false,
    /// Doc 87 Phase 4 (R-b): parent frame's `(depth - 1, call_seq)` when
    /// `vm.depth >= 2`, invariant across an entire `1R1C` cross-proto glue
    /// ring. Used to key and look up `RegionDef.caller_keyed` activations.
    caller_context: RegionContext = .{ .depth = 0, .call_seq = 0 },
    caller_context_valid: bool = false,
    /// A-vii-e.1: single-accumulator observer fast path (see `ObserverFast`).
    observer_fast: ?ObserverFast = null,
    /// A-vii-e.2: inline hot-span cache over `observer_fast` (see `ObserverHot`).
    observer_hot: ObserverHot = .{},
    /// Inert diagnostics used by the A-iv guards to prove full-window and
    /// remainder flushes occurred. No tiering path consumes either counter.
    region_profit_flushes: u64 = 0,
    region_profit_flushed_work: u64 = 0,

    /// Allocation-free requests. The coordinator applies recovery, or demotion
    /// before a strike, then any resulting gate/condemn/disarm in that order.
    pub const WindowDecision = union(enum) {
        none,
        recover: types.AnchorKey,
        strike: types.AnchorKey,
    };

    pub fn flushWindow(self: *RegionPolicy, key: RegionKey, work: u64, min_useful: u64) WindowDecision {
        if (work == 0) return .none;
        self.region_profit_flushes +|= 1;
        self.region_profit_flushed_work +|= work;
        const def = self.region_defs.getPtr(key.region_id) orelse return .none;
        if (work >= min_useful) return .{ .recover = def.owner };
        if (self.region_profit.getPtr(key)) |accum| {
            accum.frozen = false;
            accum.useful_streak = 0;
        }
        return .{ .strike = def.owner };
    }

    pub fn beginCredit(accum: *RegionAccum, work: usize) void {
        accum.barren_run = 0;
        accum.outer_traversals +|= @intCast(work);
    }

    pub const CreditDecision = struct {
        window: WindowDecision,
        clear_members: bool,
    };

    /// One bounded decision per full window, or per run of full windows once
    /// the accumulator is frozen; no action queue grows with work. Caller
    /// applies each decision before requesting the next window.
    pub fn nextCreditWindow(self: *RegionPolicy, key: RegionKey, accum: *RegionAccum, n: u64, freeze_windows: u64, gates_empty: bool) ?CreditDecision {
        if (n == 0 or accum.outer_traversals - accum.window_base < n) return null;
        if (accum.frozen) {
            // Every whole window of a frozen accumulator is full, so none
            // strikes and none unfreezes it; each one's verdict is a
            // `.recover` of the owner, or none. The first recovery can
            // empty the gates, so the later windows would take the
            // gates-empty branch, which charges the same counters, and a
            // second recovery is a no-op either way (removing a penalty or
            // gate that is gone). So fold the run in one step, the counters
            // exactly as `k` single windows leave them, and a credit costs
            // O(1) rather than O(work / n). Pinned against the per-window
            // loop by "the frozen fold leaves exactly what per-window
            // crediting leaves".
            const k = (accum.outer_traversals - accum.window_base) / n;
            const window: WindowDecision = if (gates_empty) blk: {
                self.region_profit_flushes +|= 1;
                self.region_profit_flushed_work +|= n;
                break :blk .none;
            } else self.flushWindow(key, n, n);
            self.region_profit_flushes +|= k - 1;
            self.region_profit_flushed_work +|= (k - 1) * n;
            accum.useful_streak +|= std.math.lossyCast(u32, k);
            accum.window_base += k * n;
            return .{ .window = window, .clear_members = false };
        }
        const window = self.flushWindow(key, n, n);
        const qualify = !accum.useful_window_seen;
        if (qualify) {
            self.act_cache_gen = 0;
            self.act_cache = null;
        }
        accum.useful_window_seen = true;
        accum.window_base += n;
        accum.useful_streak +|= 1;
        if (accum.useful_streak >= freeze_windows) accum.frozen = true;
        return .{ .window = window, .clear_members = qualify };
    }

    pub fn barrenReceipt(self: *RegionPolicy, key: RegionKey, accum: *RegionAccum, max_barren_run: u64, min_useful: u64) WindowDecision {
        accum.barren_run +|= 1;
        if (accum.barren_run < max_barren_run) return .none;
        accum.barren_run = 0;
        return self.flushWindow(key, 1, min_useful);
    }

    pub const Selection = union(enum) { done: ?RegionKey, close: SelectionClose, invalidate: RegionId };
    pub const SelectionClose = struct { key: RegionKey, why: region.CloseReason };
    pub const SelectionCursor = struct { invalidation_index: usize = 0 };
    pub fn contextForRegion(self: *const RegionPolicy, id: RegionId, fallback_ctx: RegionContext) ?RegionContext {
        if (self.region_defs.getPtr(id)) |def| {
            if (def.caller_keyed) return self.callerContext();
        }
        return fallback_ctx;
    }
    /// Resolve the active region for `ctx` (the current frame, matching `regionContext()`):
    /// a `!caller_keyed` activation on `ctx.call_seq`, or else a `caller_keyed` activation
    /// on `callerContext().call_seq`.
    pub fn activeRegionForContext(self: *const RegionPolicy, ctx: RegionContext) ?RegionKey {
        if (self.activeRegionForKind(ctx.call_seq, false)) |active| return active;
        if (self.callerContext()) |cctx| {
            if (self.activeRegionForKind(cctx.call_seq, true)) |active| return active;
        }
        return null;
    }
    pub fn chooseSource(self: *RegionPolicy, gpa: std.mem.Allocator, candidates: []const RegionId, ctx: RegionContext, cursor: *SelectionCursor) Selection {
        if (self.activeRegionForContext(ctx)) |active| {
            const live = if (self.region_defs.getPtr(active.region_id)) |d| d.armable else false;
            if (!live) return .{ .close = .{ .key = active, .why = .source_not_armable } };
            for (candidates) |id| if (id == active.region_id) return .{ .done = active };
            if (candidates.len == 0) return .{ .done = null };
            return .{ .close = .{ .key = active, .why = .source_outside } };
        }
        return self.selectCandidates(gpa, candidates, ctx, cursor);
    }
    fn selectCandidates(self: *RegionPolicy, gpa: std.mem.Allocator, candidates: []const RegionId, ctx: RegionContext, cursor: *SelectionCursor) Selection {
        if (candidates.len == 1) {
            const eff_ctx = self.contextForRegion(candidates[0], ctx) orelse return .{ .done = null };
            if (self.openCollision(candidates[0], eff_ctx)) |key| return .{ .close = .{ .key = key, .why = .collision } };
            return .{ .done = self.openRegion(gpa, candidates[0], eff_ctx) };
        }
        if (cursor.invalidation_index < candidates.len) {
            const id = candidates[cursor.invalidation_index];
            cursor.invalidation_index += 1;
            return .{ .invalidate = id };
        }
        return .{ .done = null };
    }
    pub fn applyDestination(self: *RegionPolicy, gpa: std.mem.Allocator, selected: *?RegionKey, candidates: []const RegionId, deferred: bool, ctx: RegionContext, cursor: *SelectionCursor) Selection {
        if (deferred) return .{ .done = null };
        if (selected.*) |source| {
            for (candidates) |id| if (id == source.region_id) return .{ .done = source };
            selected.* = null;
            return .{ .close = .{ .key = source, .why = .destination_outside } };
        }
        return self.selectCandidates(gpa, candidates, ctx, cursor);
    }
    pub fn openCollision(self: *const RegionPolicy, id: RegionId, ctx: RegionContext) ?RegionKey {
        const def = self.region_defs.getPtr(id) orelse return null;
        if (!def.armable) return null;
        var it = self.region_profit.keyIterator();
        while (it.next()) |key| {
            if (key.activation != ctx.call_seq or key.region_id == id) continue;
            const old = self.region_defs.getPtr(key.region_id) orelse continue;
            if (std.meta.eql(old.owner, def.owner)) return key.*;
        }
        return null;
    }
    /// Caller applies close effects for openCollision before publishing.
    pub fn openRegion(self: *RegionPolicy, gpa: std.mem.Allocator, id: RegionId, ctx: RegionContext) ?RegionKey {
        const def = self.region_defs.getPtr(id) orelse return null;
        // A region just put to sleep stays in the receipt maps until the
        // next drain rebuilds them (`sleepRegion`).
        if (!def.armable or def.dormant) return null;
        if (std.debug.runtime_safety) std.debug.assert(self.openCollision(id, ctx) == null);
        const key: RegionKey = .{ .region_id = id, .activation = ctx.call_seq };
        // getOrPut may grow even for an existing key: borrowed pointers die first.
        self.act_cache_gen = 0;
        self.act_cache = null;
        const gop = self.region_profit.getOrPut(gpa, key) catch return null;
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .root_frame_depth = ctx.depth, .root_call_seq = ctx.call_seq };
            self.refreshObserverFast(gpa);
        }
        return key;
    }
    pub const Close = struct { work: u64, window: WindowDecision };
    pub fn beginClose(self: *RegionPolicy, key: RegionKey, min_useful: u64, why: region.CloseReason) ?Close {
        const accum = self.region_profit.get(key) orelse return null;
        const work = accum.outer_traversals - accum.window_base;
        // Doc 64 step 4 (1e): the owner loop finished. A short remainder is
        // the region analogue of an exit-side natural stop: neutral.
        if (why == .loop_exit and work < min_useful) return .{ .work = work, .window = .none };
        // Doc 88 §3.3: going resident ends the region's windows; its last
        // remainder is no verdict on its yield.
        // Going dormant has just had its verdict, on the region's whole
        // record.
        if (why == .resident or why == .dormant) return .{ .work = work, .window = .none };
        // Nested-loop handoff into a traced inner loop: productive short work
        // is neutral (zero-work closes still strike).
        if (why == .nested_loop_handoff and work > 0 and work < min_useful) return .{ .work = work, .window = .none };
        // Doc 55 §2: a remainder is low-yield evidence only for an activation
        // that never filled a window. After at least one full useful window the
        // remainder is the activation's TAIL: fft's middle loop runs 2^k − 1
        // laps per stage, so every long stage closed with remainder 7 after up
        // to 63 useful windows, struck, unfroze, and demoted its live silent
        // set (29/29 demotions were `.unfreeze`). A short activation (total
        // work < N) still strikes exactly as before.
        if (work > 0 and work < min_useful and accum.useful_window_seen) return .{ .work = work, .window = .none };
        return .{ .work = work, .window = self.flushWindow(key, work, min_useful) };
    }
    /// Called only after window and physical demotion effects have completed.
    pub fn finishClose(self: *RegionPolicy, gpa: std.mem.Allocator, key: RegionKey) void {
        _ = self.region_profit.remove(key);
        self.refreshObserverFast(gpa);
    }
    pub fn invalidateRegion(self: *RegionPolicy, id: RegionId) bool {
        const def = self.region_defs.getPtr(id) orelse return false;
        def.armable = false;
        def.tombstoned = true;
        // Doc 52 P1: the recurrence proof dies with the region (the
        // eligibility gate already excludes tombstoned defs; cleared for the
        // same reason as the tier-flip reset — stale evidence must not read
        // as live in dumps or a future un-tombstone path).
        def.recurrence_len = 0;
        def.recurrence_streak = 0;
        def.recurrence_probe_charges = 0;
        // Doc 88 §3.1: the promotion candidate goes the same way, and a
        // parked proof goes stale (§7.3).
        def.noteDefsChange();
        self.region_defs_gen +%= 1;
        if (self.region_defs_gen == 0) self.region_defs_gen = 1;
        return true;
    }
    pub fn nextInvalidated(self: *const RegionPolicy, id: RegionId) ?RegionKey {
        var it = self.region_profit.keyIterator();
        while (it.next()) |key| if (key.region_id == id) return key.*;
        return null;
    }
    pub fn nextActivation(self: *RegionPolicy, seq: u64) ?RegionKey {
        if (self.activeRegionFor(seq)) |key| return key;
        if (self.region_context_valid and self.region_context.call_seq == seq)
            self.region_context_valid = false;
        if (self.caller_context_valid and self.caller_context.call_seq == seq)
            self.caller_context_valid = false;
        return null;
    }
    pub fn resetProfit(self: *RegionPolicy, gpa: std.mem.Allocator) void {
        self.region_profit.clearRetainingCapacity();
        self.region_context_valid = false;
        self.caller_context_valid = false;
        self.freeObserverFast(gpa);
    }
    /// The current context, or null when none is set. The optional view every
    /// reader outside this file uses (doc 54 P0 field split).
    pub inline fn regionContext(self: *const RegionPolicy) ?RegionContext {
        return if (self.region_context_valid) self.region_context else null;
    }
    pub fn setContext(self: *RegionPolicy, depth: u32, seq: u64) void {
        self.region_context = .{ .depth = depth, .call_seq = seq };
        self.region_context_valid = true;
    }
    pub fn clearContext(self: *RegionPolicy) void {
        self.region_context_valid = false;
        self.caller_context_valid = false;
    }
    pub inline fn callerContext(self: *const RegionPolicy) ?RegionContext {
        return if (self.caller_context_valid) self.caller_context else null;
    }
    pub fn setCallerContext(self: *RegionPolicy, depth: u32, seq: u64) void {
        self.caller_context = .{ .depth = depth, .call_seq = seq };
        self.caller_context_valid = true;
    }
    pub fn clearCallerContext(self: *RegionPolicy) void {
        self.caller_context_valid = false;
    }
    /// Doc 87 Phase 4 (R-b): episode permission for inline glue frame motion.
    ///   2 = no open activation (both 1R1C and 1R0C glues permitted)
    ///   1 = single open activation is a `caller_keyed` region owned by the
    ///       parent frame `(depth - 1, parent_call_seq)` (1R1C glues permitted)
    ///   0 = disallowed (callee-frame or non-caller-keyed activation open)
    pub fn glueMotionPerm(self: *const RegionPolicy, depth: u32, parent_call_seq: u64) u8 {
        const count = self.region_profit.count();
        if (count == 0) return 2;
        if (count != 1 or depth < 2) return 0;
        var it = self.region_profit.iterator();
        const entry = it.next().?;
        const accum = entry.value_ptr.*;
        if (accum.root_frame_depth != depth - 1 or accum.root_call_seq != parent_call_seq) return 0;
        const def = self.region_defs.getPtr(entry.key_ptr.region_id) orelse return 0;
        return if (def.caller_keyed) 1 else 0;
    }
    /// True iff a concrete receipt is provably a no-op end to end, so the
    /// coordinator may skip the whole classify/choose/credit/destination
    /// pipeline: with all three maps empty, `classifyExit` yields no candidates
    /// (`source_exit_regions`), `activeRegionFor` yields no activation
    /// (`region_profit` — so nothing to close, credit, or barren-consume), and
    /// `applyDestination` finds no entry candidates (`arrival_entry_regions`, a
    /// superset of `dest_entry_regions` — so nothing to open or invalidate). Pure function of deterministic policy
    /// state; three O(1) size loads. This is the per-row cost floor for every
    /// program that has no live armable region — the common case — measured at
    /// ~1M no-op pipeline runs per scimark-fft execution without it.
    pub fn receiptsInert(self: *const RegionPolicy) bool {
        return self.region_profit.count() == 0 and
            self.source_exit_regions.count() == 0 and
            self.arrival_entry_regions.count() == 0;
    }

    /// True iff no region activation is open anywhere in the VM.
    ///
    /// This is the premise tier 0 itself runs a call and a return under when
    /// it does no region work for them: the per-instruction observer and
    /// `opRet`'s `dropRegionActivation` are both behind
    /// `region_profit.count() != 0`, and all that is left is the context
    /// set and clear. It is therefore the premise inline native frame motion
    /// needs (the descent gate, `NativeSeedCtx.descent_ok`), and it holds for
    /// a whole native episode once it holds at its start: `region_profit`
    /// grows only in `openRegion`, which the receipt pipeline reaches from
    /// the dispatcher, and guest code a trace's host call runs is run with
    /// the JIT suspended (doc 63 §5.9).
    ///
    /// It is deliberately narrower than `receiptsInert`. An admitted region
    /// keeps the two physical maps populated for as long as its traces
    /// live, so `receiptsInert` is false for the rest of the program once
    /// one nest has linked, whether or not that nest is running. A consumer
    /// that only handles one-shot traces does not need the maps empty:
    /// see `receiptInertFor`.
    pub fn noOpenActivation(self: *const RegionPolicy) bool {
        return self.region_profit.count() == 0;
    }

    /// True iff a receipt whose source is trace `trace_id` leaves the region
    /// machine untouched and unconsumed, whatever region context it is filed
    /// under, provided its destination is `.deferred`, no trace, or a trace
    /// this predicate also holds for.
    ///
    /// No activation is open, so `chooseSource` and the member-unclassified
    /// path find nothing to keep, credit, close or charge (`minOpenRegion`
    /// is null). The trace is in no admitted region's physical group, so its
    /// exits classify to nothing and landing in it opens nothing:
    /// `arrival_entry_regions` is the widest of the three indices (every
    /// member of an admitted region and every same-anchor sibling linked to
    /// one), and `source_exit_regions` keys only exits of members.
    ///
    /// A one-shot trace (a function head or a continuation after a return)
    /// is never in that index: `resolveSuccessorAnchor` gives it no
    /// structural edge, so it is in no cycle, and a member's linked siblings
    /// share the member's loop anchor. For those the first conjunct alone
    /// decides.
    pub fn receiptInertFor(self: *const RegionPolicy, trace_id: u32) bool {
        return self.region_profit.count() == 0 and
            (self.arrival_entry_regions.count() == 0 or !self.arrival_entry_regions.contains(trace_id));
    }

    /// Resolved logical membership, with no registry or physical trace reference.
    /// The single consumed bit is the exclusive legacy profitability boundary.
    pub const Receipt = struct { selected: ?RegionKey, unclassified_member: ?RegionKey, work: usize };
    pub const ReceiptDecision = struct { effective: ?RegionKey, consumed: bool = false, credit: bool = false, barren: bool = false };
    pub fn accountRegionProfit(self: *RegionPolicy, receipt: Receipt) ReceiptDecision {
        const effective = receipt.selected orelse receipt.unclassified_member;
        var result: ReceiptDecision = .{ .effective = effective };
        const key = effective orelse return result;
        const accum = self.region_profit.get(key) orelse return result;
        result.credit = receipt.work != 0;
        result.barren = receipt.work == 0 and accum.useful_window_seen;
        result.consumed = result.credit or result.barren;
        return result;
    }

    const topology = @import("trace_region_topology.zig");

    pub fn previousTopology(self: *const RegionPolicy) topology.Previous {
        return .{ .intern = &self.region_intern, .defs = &self.region_defs, .next_id = self.next_region_id };
    }

    pub fn publishEdges(self: *RegionPolicy, gpa: std.mem.Allocator, edges: topology.EdgeMap) void {
        self.edge_cache.deinit(gpa);
        self.edge_cache = edges;
    }

    pub fn clearEdges(self: *RegionPolicy) void {
        self.edge_cache.clearRetainingCapacity();
    }

    /// Epoch teardown: coordinator demotes physical sets before this call.
    pub fn clearEpochTopology(self: *RegionPolicy, gpa: std.mem.Allocator) void {
        var it = self.region_defs.valueIterator();
        while (it.next()) |def| {
            gpa.free(def.members);
            gpa.free(def.member_points);
            region.freeRegionBridges(gpa, def.bridges);
        }
        self.region_defs.clearRetainingCapacity();
        self.region_defs_gen +%= 1;
        if (self.region_defs_gen == 0) self.region_defs_gen = 1;
        self.region_intern.clear(gpa);
        self.clearPhysicalIndices(gpa);
    }

    pub fn resetDiagnostics(self: *RegionPolicy) void {
        self.region_profit_flushes = 0;
        self.region_profit_flushed_work = 0;
    }

    pub fn clearPhysicalIndices(self: *RegionPolicy, gpa: std.mem.Allocator) void {
        region.freeRegionSetMap(ExitKey, &self.source_exit_regions, gpa);
        region.freeRegionSetMap(u32, &self.dest_entry_regions, gpa);
        region.freeRegionSetMap(u32, &self.arrival_entry_regions, gpa);
        region.freeRegionIndexKeysMap(&self.region_index_keys, gpa);
        self.source_exit_regions = .empty;
        self.dest_entry_regions = .empty;
        self.arrival_entry_regions = .empty;
        self.region_index_keys = .empty;
    }

    /// Doc 88 §7.3 follow-up: remove `rid` from the three physical receipt
    /// maps in O(|keys(rid)|) when `rid` becomes quiet (resident) without any
    /// graph change. Leaves `region_index_keys[rid]` intact on OOM so the
    /// caller can fall back to a full rebuild.
    pub fn quietRegionInReceiptMaps(self: *RegionPolicy, gpa: std.mem.Allocator, rid: RegionId) !void {
        var keys = self.region_index_keys.get(rid) orelse return;
        for (keys.source_exits) |k| try region.removeRegionFromSetMap(ExitKey, &self.source_exit_regions, gpa, k, rid);
        for (keys.dest_entries) |k| try region.removeRegionFromSetMap(u32, &self.dest_entry_regions, gpa, k, rid);
        for (keys.arrival_entries) |k| try region.removeRegionFromSetMap(u32, &self.arrival_entry_regions, gpa, k, rid);
        _ = self.region_index_keys.remove(rid);
        keys.deinit(gpa);
    }

    /// Last fallible step; changes capacity only, never logical contents or ids.
    pub fn reserveTopology(self: *RegionPolicy, gpa: std.mem.Allocator, staged: *const topology.Rebuild) !void {
        try self.region_intern.reserve(gpa, staged.staged_interns.items.len);
        try self.region_defs.ensureUnusedCapacity(gpa, @intCast(staged.staged_defs.items.len));
    }

    /// Coordinator must demote physical sets BEFORE this infallible ownership transfer.
    pub fn publishTopology(self: *RegionPolicy, gpa: std.mem.Allocator, staged: *topology.Rebuild) void {
        // Doc 88 §3.4: every region this topology does not rebind or mint
        // has vanished from the graph; the rebind loop below marks the
        // survivors live again, and new defs mint live.
        var defs_it = self.region_defs.valueIterator();
        while (defs_it.next()) |d| {
            if (d.topology == .live) d.topology = .vanished;
        }
        for (staged.staged_interns.items) |s| self.region_intern.internAssumeCapacity(s.edges, s.id);
        staged.staged_interns.clearRetainingCapacity();
        for (staged.staged_defs.items) |s| self.region_defs.putAssumeCapacity(s.id, s.def);
        staged.staged_defs.clearRetainingCapacity();
        for (staged.staged_owner_updates.items) |u| {
            if (self.region_defs.getPtr(u.id)) |d| {
                // Doc 88 §7.3: a moved owner changes the region's evidence
                // context; an unchanged one leaves it alone.
                if (!std.meta.eql(d.owner, u.owner) or !std.meta.eql(d.owner_loop, u.owner_loop))
                    d.noteDefsChange();
                d.owner = u.owner;
                d.owner_loop = u.owner_loop;
            }
            // The observer's copy follows a moved owner (its member spans
            // cannot change: same id, same edges).
            if (self.observer_fast) |*f| {
                if (f.key.region_id == u.id) f.owner_loop = u.owner_loop;
            }
        }
        for (staged.staged_armable_updates.items) |u| {
            if (self.region_defs.getPtr(u.id)) |d| {
                // Doc 88 §7.3: the rebind changes this region's evidence
                // context only if one of these moved. (A tier flip is one:
                // `reset_learning` implies `fallback_owner` changed.)
                if (u.returned or d.armable != u.armable or d.fallback_owner != u.fallback_owner or
                    d.caller_keyed != u.caller_keyed or d.dormant != u.dormant)
                    d.noteDefsChange();
                d.topology = .live;
                d.armable = u.armable;
                d.fallback_owner = u.fallback_owner;
                d.caller_keyed = u.caller_keyed;
                d.dormant = u.dormant;
                if (u.reset_learning) {
                    // Election tier flipped primary↔fallback: stale fallback
                    // evidence must not survive into (or return from) a
                    // primary-owned phase.
                    d.instability = 0;
                    d.no_candidate_runs = 0;
                    d.admission_failures = 0;
                    d.receipts_debit = 0;
                    d.transitions_credit = 0;
                    // Doc 52 P1: the recurrence proof is fallback evidence of
                    // the same class — signature, streak, and probe budget
                    // all reset with the tier flip.
                    d.recurrence_len = 0;
                    d.recurrence_streak = 0;
                    d.recurrence_probe_charges = 0;
                    // Doc 88 §3.1: and so is the promotion candidate
                    // (cleared above by `noteDefsChange`).
                }
            }
        }
        for (staged.staged_bridge_updates.items) |u| {
            const d = self.region_defs.getPtr(u.id).?;
            region.freeRegionBridges(gpa, d.bridges);
            d.bridges = u.bridges;
        }
        staged.staged_bridge_updates.clearRetainingCapacity();
        var refresh_observer = false;
        for (staged.staged_member_points_updates.items) |u| {
            const d = self.region_defs.getPtr(u.id).?;
            gpa.free(d.member_points);
            d.member_points = u.member_points;
            d.noteDefsChange();
            if (self.observer_fast) |f| {
                if (f.key.region_id == u.id) refresh_observer = true;
            }
        }
        staged.staged_member_points_updates.clearRetainingCapacity();
        if (refresh_observer) self.refreshObserverFast(gpa);
        for (staged.staged_tombstones.items) |id| {
            if (self.region_defs.getPtr(id)) |d| {
                if (!d.tombstoned) d.noteDefsChange();
                d.armable = false;
                d.tombstoned = true;
            }
        }
        self.next_region_id = staged.next_id;
        self.region_defs_gen +%= 1;
        if (self.region_defs_gen == 0) self.region_defs_gen = 1;
        self.clearPhysicalIndices(gpa);
        self.source_exit_regions = staged.source;
        self.dest_entry_regions = staged.dest;
        self.arrival_entry_regions = staged.arrival;
        self.region_index_keys = staged.region_keys;
        staged.source = .empty;
        staged.dest = .empty;
        staged.arrival = .empty;
        staged.region_keys = .empty;
    }

    pub fn deinit(self: *RegionPolicy, gpa: std.mem.Allocator) void {
        self.edge_cache.deinit(gpa); // A-ii.2 (values are plain structs; no per-entry free)
        // A-ii.4: region model. `region_defs` values own members/member_points; the
        // intern map owns its edge slices; the physical indices own their []RegionId.
        var rd_it = self.region_defs.valueIterator();
        while (rd_it.next()) |d| {
            gpa.free(d.members);
            gpa.free(d.member_points);
            region.freeRegionBridges(gpa, d.bridges);
        }
        self.region_defs.deinit(gpa);
        self.region_intern.deinit(gpa);
        region.freeRegionSetMap(ExitKey, &self.source_exit_regions, gpa);
        region.freeRegionSetMap(u32, &self.dest_entry_regions, gpa);
        region.freeRegionSetMap(u32, &self.arrival_entry_regions, gpa);
        region.freeRegionIndexKeysMap(&self.region_index_keys, gpa);
        self.region_profit.deinit(gpa);
        self.freeObserverFast(gpa); // A-vii-e.1: owned bitset copies
    }
    pub fn freeObserverFast(self: *RegionPolicy, gpa: std.mem.Allocator) void {
        // Every `region_profit` mutation funnels through here (refreshObserverFast
        // and resetRegionProfit both call it) — the cached `accum` pointer in
        // `act_cache` must not survive any of them (see `act_cache_*`).
        self.act_cache_gen = 0;
        self.act_cache = null;
        // The inline cache borrows a span's `words`, so it dies with the owner —
        // unconditionally, even when there is nothing to free (a null
        // `observer_fast` still means "no valid hot span").
        self.observer_hot = .{};
        if (self.observer_fast) |f| {
            for (f.spans) |s| gpa.free(s.words);
            gpa.free(f.spans);
            self.observer_fast = null;
        }
    }

    /// A-vii-e.1: rebuild the observer fast path from the current single
    /// accumulator (null it otherwise). Cold path — runs only when the
    /// `region_profit` map mutates. See `ObserverFast` for the contract.
    pub fn refreshObserverFast(self: *RegionPolicy, gpa: std.mem.Allocator) void {
        self.freeObserverFast(gpa);
        if (self.region_profit.count() != 1) return;
        var it = self.region_profit.iterator();
        const entry = it.next().?;
        const def = self.region_defs.getPtr(entry.key_ptr.region_id) orelse return; // slow path closes it
        const points = def.member_points; // sorted by (proto_id, source_pc), deduped
        if (points.len == 0) return;
        // Group by consecutive proto_id runs. Discovery publishes member_points
        // sorted by (proto_id, source_pc), but hand-built test defs may not be —
        // so take min/max per run instead of first/last, and let the probe below
        // check every span (a non-contiguous proto grouping just yields more
        // spans, never a wrong verdict).
        var nspans: usize = 1;
        for (points[1..], points[0 .. points.len - 1]) |cur, prev| {
            if (cur.proto_id != prev.proto_id) nspans += 1;
        }
        const spans = gpa.alloc(ObserverSpan, nspans) catch return;
        var filled: usize = 0;
        var i: usize = 0;
        while (i < points.len) {
            const pid = points[i].proto_id;
            var j = i;
            var base = points[i].source_pc;
            var max_pc = base;
            while (j < points.len and points[j].proto_id == pid) : (j += 1) {
                base = @min(base, points[j].source_pc);
                max_pc = @max(max_pc, points[j].source_pc);
            }
            // Size the bitset in u64 (codex e.1 review, MAJOR): `(limit - base) + 63`
            // in u32 overflows for a near-maxInt(u32) pc range, and even a
            // non-overflowing pathological range (hand-built defs; real member pcs
            // are bounded by proto code length) would allocate an absurd bitset.
            // Cap the per-proto range; over the cap (or at the u32 wrap point) the
            // cache stays null and the slow path runs — same verdicts either way.
            const range: u64 = @as(u64, max_pc) - base + 1;
            const observer_span_max_range: u64 = 1 << 22; // 4M pcs → 512 KiB bitset, far above any real proto
            if (range > observer_span_max_range or max_pc == std.math.maxInt(u32)) {
                for (spans[0..filled]) |s| gpa.free(s.words);
                gpa.free(spans);
                return;
            }
            const limit = max_pc + 1;
            const nwords: usize = @intCast((range + 63) / 64);
            const words = gpa.alloc(u64, nwords) catch {
                for (spans[0..filled]) |s| gpa.free(s.words);
                gpa.free(spans);
                return;
            };
            @memset(words, 0);
            for (points[i..j]) |pp| {
                const off = pp.source_pc - base;
                words[off >> 6] |= @as(u64, 1) << @intCast(off & 63);
            }
            spans[filled] = .{ .proto_id = pid, .base_pc = base, .limit_pc = limit, .words = words };
            filled += 1;
            i = j;
        }
        self.observer_fast = .{
            .key = entry.key_ptr.*,
            .root_frame_depth = entry.value_ptr.root_frame_depth,
            .root_call_seq = entry.value_ptr.root_call_seq,
            .spans = spans,
            .owner_loop = def.owner_loop,
        };
        self.observer_hot.root_depth = entry.value_ptr.root_frame_depth;
    }

    // pub for trace_link.zig (file-split pass)
    pub fn activeRegionFor(self: *const RegionPolicy, activation: u64) ?RegionKey {
        var best: ?RegionKey = null;
        var it = self.region_profit.keyIterator();
        while (it.next()) |key| {
            if (key.activation != activation) continue;
            if (best == null or @intFromEnum(key.region_id) < @intFromEnum(best.?.region_id))
                best = key.*;
        }
        return best;
    }

    /// Resolve the lowest-id open activation on `activation` matching `caller_keyed`.
    /// Prevents a callee's `caller_keyed` region from matching when executing in the
    /// caller frame itself, and prevents a caller's own `!caller_keyed` region from
    /// shadowing a coexisting `caller_keyed` region on the same activation key.
    pub fn activeRegionForKind(self: *const RegionPolicy, activation: u64, caller_keyed: bool) ?RegionKey {
        var best: ?RegionKey = null;
        var it = self.region_profit.keyIterator();
        while (it.next()) |key| {
            if (key.activation != activation) continue;
            const is_ck = if (self.region_defs.getPtr(key.region_id)) |d| d.caller_keyed else false;
            if (is_ck != caller_keyed) continue;
            if (best == null or @intFromEnum(key.region_id) < @intFromEnum(best.?.region_id))
                best = key.*;
        }
        return best;
    }
};

test "policy window missing definition is diagnostic only; zero is inert" {
    var policy: RegionPolicy = .{};
    defer policy.deinit(std.testing.allocator);
    const key: RegionKey = .{ .region_id = @enumFromInt(1), .activation = 2 };
    try std.testing.expect(policy.flushWindow(key, 0, 4) == .none);
    try std.testing.expectEqual(@as(u64, 0), policy.region_profit_flushes);
    try std.testing.expect(policy.flushWindow(key, 3, 4) == .none);
    try std.testing.expectEqual(@as(u64, 3), policy.region_profit_flushed_work);
}

test "policy credits bounded windows and qualification without allocation" {
    var policy: RegionPolicy = .{};
    defer policy.deinit(std.testing.allocator);
    const key: RegionKey = .{ .region_id = @enumFromInt(1), .activation = 2 };
    var accum: RegionAccum = .{ .root_frame_depth = 1, .root_call_seq = 2 };
    RegionPolicy.beginCredit(&accum, 9);
    const first = policy.nextCreditWindow(key, &accum, 4, 2, true).?;
    try std.testing.expect(first.clear_members);
    try std.testing.expect(!accum.frozen);
    const second = policy.nextCreditWindow(key, &accum, 4, 2, true).?;
    try std.testing.expect(!second.clear_members);
    try std.testing.expect(accum.frozen);
    try std.testing.expect(policy.nextCreditWindow(key, &accum, 4, 2, true) == null);
    try std.testing.expectEqual(@as(u64, 8), accum.window_base);
    try std.testing.expectEqual(@as(u64, 2), policy.region_profit_flushes);
    try std.testing.expect(policy.barrenReceipt(key, &accum, 2, 4) == .none);
    try std.testing.expectEqual(@as(u64, 1), accum.barren_run);
    RegionPolicy.beginCredit(&accum, 1);
    try std.testing.expectEqual(@as(u64, 0), accum.barren_run);
}

/// The gates a test credit runs against: the owner's penalty/gate, which a
/// `.recover` of the owner removes (as `applyWindowDecision` does), and an
/// unrelated anchor's, which nothing here removes.
const FoldGates = struct {
    owner: types.AnchorKey,
    owner_gated: bool,
    unrelated_gated: bool,
    removals: u32 = 0,
    clears: u32 = 0,

    fn empty(self: *const FoldGates) bool {
        return !self.owner_gated and !self.unrelated_gated;
    }

    fn apply(self: *FoldGates, d: RegionPolicy.CreditDecision) void {
        if (d.clear_members) self.clears += 1;
        switch (d.window) {
            .recover => |k| if (k.pc == self.owner.pc and self.owner_gated) {
                self.owner_gated = false;
                self.removals += 1;
            },
            .none => {},
            .strike => unreachable, // a full window never strikes
        }
    }
};

/// `nextCreditWindow` as it was before the frozen fold: one window per call,
/// the gates-pending frozen case falling through to the unfrozen path.
fn perWindowCreditWindow(self: *RegionPolicy, key: RegionKey, accum: *RegionAccum, n: u64, freeze_windows: u64, gates_empty: bool) ?RegionPolicy.CreditDecision {
    if (n == 0 or accum.outer_traversals - accum.window_base < n) return null;
    if (accum.frozen and gates_empty) {
        self.region_profit_flushes +|= 1;
        self.region_profit_flushed_work +|= n;
        accum.useful_streak +|= 1;
        accum.window_base += n;
        return .{ .window = .none, .clear_members = false };
    }
    const window = self.flushWindow(key, n, n);
    const qualify = !accum.useful_window_seen;
    if (qualify) {
        self.act_cache_gen = 0;
        self.act_cache = null;
    }
    accum.useful_window_seen = true;
    accum.window_base += n;
    accum.useful_streak +|= 1;
    if (accum.useful_streak >= freeze_windows) accum.frozen = true;
    return .{ .window = window, .clear_members = qualify };
}

/// One credit as `creditRegionWork` drives it: each decision applied before
/// the next window is asked for, the gates re-read every time.
fn foldCredit(comptime next: anytype, policy: *RegionPolicy, key: RegionKey, accum: *RegionAccum, gates: *FoldGates, work: usize, n: u64, freeze_windows: u64) u32 {
    RegionPolicy.beginCredit(accum, work);
    var calls: u32 = 0;
    while (next(policy, key, accum, n, freeze_windows, gates.empty())) |d| {
        calls += 1;
        gates.apply(d);
    }
    return calls;
}

test "policy: the frozen fold leaves exactly what per-window crediting leaves" {
    const gpa = std.testing.allocator;
    var proto: @import("bytecode.zig").Proto = undefined; // identity only; never dereferenced
    const owner: types.AnchorKey = .{ .proto = &proto, .pc = 5, .proto_id = proto.id };
    const Case = struct {
        with_def: bool,
        owner_gated: bool,
        unrelated_gated: bool,
        /// Starts frozen (`useful_window_seen`, as every frozen accumulator
        /// is), or unqualified, so the credit qualifies and freezes midway.
        frozen: bool,
        streak: u32,
        flushes: u64,
        work: usize,
    };
    const max32 = std.math.maxInt(u32);
    const max64 = std.math.maxInt(u64);
    const cases = [_]Case{
        // Only the owner gated: the first window recovers it and empties
        // the gates, the rest take the gates-empty path.
        .{ .with_def = true, .owner_gated = true, .unrelated_gated = false, .frozen = true, .streak = 2, .flushes = 0, .work = 4 * 1000 + 3 },
        // An unrelated gate stays: every window recovers the owner again.
        .{ .with_def = true, .owner_gated = true, .unrelated_gated = true, .frozen = true, .streak = 2, .flushes = 0, .work = 4 * 1000 + 3 },
        .{ .with_def = true, .owner_gated = false, .unrelated_gated = true, .frozen = true, .streak = 2, .flushes = 0, .work = 4 * 9 },
        .{ .with_def = true, .owner_gated = false, .unrelated_gated = false, .frozen = true, .streak = 2, .flushes = 0, .work = 4 * 9 + 1 },
        // No definition: nothing to recover.
        .{ .with_def = false, .owner_gated = true, .unrelated_gated = true, .frozen = true, .streak = 2, .flushes = 0, .work = 4 * 50 },
        // Qualifies, freezes after three windows, folds the rest.
        .{ .with_def = true, .owner_gated = true, .unrelated_gated = true, .frozen = false, .streak = 0, .flushes = 0, .work = 4 * 10 + 2 },
        .{ .with_def = true, .owner_gated = true, .unrelated_gated = false, .frozen = false, .streak = 0, .flushes = 0, .work = 4 * 10 + 2 },
        // A single window, and less than one.
        .{ .with_def = true, .owner_gated = true, .unrelated_gated = false, .frozen = true, .streak = 2, .flushes = 0, .work = 4 },
        .{ .with_def = true, .owner_gated = true, .unrelated_gated = false, .frozen = true, .streak = 2, .flushes = 0, .work = 3 },
        // Saturation: the streak and the diagnostic counters.
        .{ .with_def = true, .owner_gated = false, .unrelated_gated = true, .frozen = true, .streak = max32 - 2, .flushes = max64 - 5, .work = 4 * 1000 },
    };
    for (cases) |cs| {
        var a: RegionPolicy = .{};
        defer a.deinit(gpa);
        var b: RegionPolicy = .{};
        defer b.deinit(gpa);
        const id: RegionId = @enumFromInt(1);
        if (cs.with_def) {
            try a.region_defs.put(gpa, id, testDefinition(owner));
            try b.region_defs.put(gpa, id, testDefinition(owner));
        }
        a.region_profit_flushes = cs.flushes;
        b.region_profit_flushes = cs.flushes;
        a.region_profit_flushed_work = cs.flushes;
        b.region_profit_flushed_work = cs.flushes;
        const key: RegionKey = .{ .region_id = id, .activation = 2 };
        const start: RegionAccum = .{ .root_frame_depth = 1, .root_call_seq = 2, .frozen = cs.frozen, .useful_window_seen = cs.frozen, .useful_streak = cs.streak };
        var fa = start;
        var fb = start;
        var ga: FoldGates = .{ .owner = owner, .owner_gated = cs.owner_gated, .unrelated_gated = cs.unrelated_gated };
        var gb = ga;
        const folded_calls = foldCredit(RegionPolicy.nextCreditWindow, &a, key, &fa, &ga, cs.work, 4, 3);
        const window_calls = foldCredit(perWindowCreditWindow, &b, key, &fb, &gb, cs.work, 4, 3);
        try std.testing.expectEqual(fb, fa);
        try std.testing.expectEqual(b.region_profit_flushes, a.region_profit_flushes);
        try std.testing.expectEqual(b.region_profit_flushed_work, a.region_profit_flushed_work);
        try std.testing.expectEqual(gb.owner_gated, ga.owner_gated);
        try std.testing.expectEqual(gb.removals, ga.removals);
        try std.testing.expectEqual(gb.clears, ga.clears);
        // The remainder stays for the next credit.
        try std.testing.expectEqual(@as(u64, cs.work % 4), fa.outer_traversals - fa.window_base);
        // Frozen windows cost one call however many there are.
        const unfrozen: u32 = if (cs.frozen) 0 else 3;
        const whole: u32 = @intCast(cs.work / 4);
        try std.testing.expectEqual(whole, window_calls);
        try std.testing.expectEqual(if (whole > unfrozen) unfrozen + 1 else whole, folded_calls);
    }
}

test "policy folds a frozen accumulator's whole windows into one decision" {
    var policy: RegionPolicy = .{};
    defer policy.deinit(std.testing.allocator);
    const key: RegionKey = .{ .region_id = @enumFromInt(1), .activation = 2 };
    var accum: RegionAccum = .{ .root_frame_depth = 1, .root_call_seq = 2, .frozen = true, .useful_window_seen = true, .useful_streak = 2 };
    RegionPolicy.beginCredit(&accum, 4 * 1000 + 3);
    const d = policy.nextCreditWindow(key, &accum, 4, 2, true).?;
    try std.testing.expect(d.window == .none);
    try std.testing.expect(!d.clear_members);
    try std.testing.expect(policy.nextCreditWindow(key, &accum, 4, 2, true) == null);
    try std.testing.expectEqual(@as(u64, 4000), accum.window_base);
    try std.testing.expectEqual(@as(u64, 1002), accum.useful_streak);
    try std.testing.expectEqual(@as(u64, 1000), policy.region_profit_flushes);
    try std.testing.expectEqual(@as(u64, 4000), policy.region_profit_flushed_work);
    // Gates pending: still one decision for the run, the same counters.
    RegionPolicy.beginCredit(&accum, 4 * 7);
    const g = policy.nextCreditWindow(key, &accum, 4, 2, false).?;
    try std.testing.expect(g.window == .none); // no def for the region: nothing to recover
    try std.testing.expect(policy.nextCreditWindow(key, &accum, 4, 2, false) == null);
    try std.testing.expectEqual(@as(u64, 1007), policy.region_profit_flushes);
    try std.testing.expectEqual(@as(u64, 4028), policy.region_profit_flushed_work);
}

fn testDefinition(owner: types.AnchorKey) RegionDef {
    return .{ .members = &.{}, .member_points = &.{}, .owner = owner, .classifier = .{ .kind = .self_loop, .member_count = 1 }, .armable = true };
}

test "policy: a short activation strikes on departure, but its owner loop's exit is neutral (doc 64 step 4, 1e)" {
    const gpa = std.testing.allocator;
    var policy: RegionPolicy = .{};
    defer policy.deinit(gpa);
    var proto: @import("bytecode.zig").Proto = undefined; // identity only; never dereferenced
    const owner: types.AnchorKey = .{ .proto = &proto, .pc = 5, .proto_id = proto.id };
    const id: RegionId = @enumFromInt(1);
    try policy.region_defs.put(gpa, id, testDefinition(owner));
    for ([_]region.CloseReason{ .departure, .loop_exit }, 0..) |why, i| {
        const key = policy.openRegion(gpa, id, .{ .depth = 1, .call_seq = 7 + i }).?;
        RegionPolicy.beginCredit(policy.region_profit.getPtr(key).?, 3);
        const close = policy.beginClose(key, 4, why).?;
        try std.testing.expectEqual(@as(u64, 3), close.work);
        switch (why) {
            .departure => try std.testing.expectEqual(RegionPolicy.WindowDecision{ .strike = owner }, close.window),
            else => try std.testing.expect(close.window == .none),
        }
        policy.finishClose(gpa, key);
    }
    // A full window still recovers on a loop exit: only the short remainder
    // changes meaning.
    const key = policy.openRegion(gpa, id, .{ .depth = 1, .call_seq = 9 }).?;
    RegionPolicy.beginCredit(policy.region_profit.getPtr(key).?, 6);
    try std.testing.expectEqual(RegionPolicy.WindowDecision{ .recover = owner }, policy.beginClose(key, 4, .loop_exit).?.window);
    policy.finishClose(gpa, key);
}

test "policy receipt consumed bit exclusively selects regional or legacy pricing" {
    var policy: RegionPolicy = .{};
    defer policy.deinit(std.testing.allocator);
    const key: RegionKey = .{ .region_id = @enumFromInt(1), .activation = 2 };
    try policy.region_profit.put(std.testing.allocator, key, .{ .root_frame_depth = 1, .root_call_seq = 2 });
    for ([_]bool{ false, true }) |qualified| {
        policy.region_profit.getPtr(key).?.useful_window_seen = qualified;
        for ([_]bool{ false, true }) |classified| {
            for ([_]usize{ 0, 1 }) |work| {
                const decision = policy.accountRegionProfit(.{
                    .selected = if (classified) key else null,
                    .unclassified_member = if (classified) null else key,
                    .work = work,
                });
                try std.testing.expectEqual(key, decision.effective.?);
                try std.testing.expectEqual(work != 0, decision.credit);
                try std.testing.expectEqual(work == 0 and qualified, decision.barren);
                try std.testing.expectEqual(work != 0 or qualified, decision.consumed);
                try std.testing.expect(!(decision.credit and decision.barren));
            }
        }
    }
    const missing = policy.accountRegionProfit(.{ .selected = null, .unclassified_member = null, .work = 9 });
    try std.testing.expect(!missing.consumed and !missing.credit and !missing.barren);
    const stale = policy.accountRegionProfit(.{ .selected = .{ .region_id = @enumFromInt(99), .activation = 2 }, .unclassified_member = key, .work = 9 });
    try std.testing.expect(!stale.consumed); // selected wins; never silently prices a different member
}

test "policy source and destination request close before replacement opens" {
    const gpa = std.testing.allocator;
    var policy: RegionPolicy = .{};
    defer policy.deinit(gpa);
    var proto: @import("bytecode.zig").Proto = undefined; // identity only; never dereferenced
    const first: RegionId = @enumFromInt(1);
    const second: RegionId = @enumFromInt(2);
    try policy.region_defs.put(gpa, first, testDefinition(.{ .proto = &proto, .pc = 0, .proto_id = proto.id }));
    try policy.region_defs.put(gpa, second, testDefinition(.{ .proto = &proto, .pc = 0, .proto_id = proto.id }));
    const ctx: RegionContext = .{ .depth = 1, .call_seq = 7 };
    const initial = policy.openRegion(gpa, first, ctx).?;
    var cursor: RegionPolicy.SelectionCursor = .{};
    try std.testing.expect(policy.chooseSource(gpa, &.{}, ctx, &cursor).done == null);
    try std.testing.expectEqual(initial, policy.chooseSource(gpa, &.{second}, ctx, &cursor).close.key);
    try std.testing.expectEqual(initial, policy.activeRegionFor(ctx.call_seq).?);
    try std.testing.expectEqual(@as(u32, 1), policy.region_profit.count());
    _ = policy.beginClose(initial, 4, .direct).?;
    policy.finishClose(gpa, initial);
    const replacement = policy.chooseSource(gpa, &.{second}, ctx, &cursor).done.?;
    try std.testing.expectEqual(second, replacement.region_id);
    var selected: ?RegionKey = replacement;
    try std.testing.expect(policy.applyDestination(gpa, &selected, &.{first}, true, ctx, &cursor).done == null);
    try std.testing.expectEqual(replacement, selected.?); // deferred destination preserves source
    try std.testing.expectEqual(replacement, policy.applyDestination(gpa, &selected, &.{first}, false, ctx, &cursor).close.key);
    try std.testing.expect(selected == null);
    try std.testing.expectEqual(replacement, policy.activeRegionFor(ctx.call_seq).?);
    policy.finishClose(gpa, replacement);
    try std.testing.expectEqual(first, policy.applyDestination(gpa, &selected, &.{first}, false, ctx, &cursor).done.?.region_id);
    policy.resetProfit(gpa);
    cursor = .{};
    try std.testing.expectEqual(second, policy.chooseSource(gpa, &.{ second, first }, ctx, &cursor).invalidate);
    try std.testing.expectEqual(first, policy.chooseSource(gpa, &.{ second, first }, ctx, &cursor).invalidate);
    try std.testing.expect(policy.chooseSource(gpa, &.{ second, first }, ctx, &cursor).done == null);
}

test "policy open OOM invalidates cached accumulator before attempted map growth" {
    const gpa = std.testing.allocator;
    var policy: RegionPolicy = .{};
    defer policy.deinit(gpa);
    var proto: @import("bytecode.zig").Proto = undefined;
    const id: RegionId = @enumFromInt(1);
    try policy.region_defs.put(gpa, id, testDefinition(.{ .proto = &proto, .pc = 0, .proto_id = proto.id }));
    const initial = policy.openRegion(gpa, id, .{ .depth = 1, .call_seq = 1 }).?;
    policy.region_profit.getPtr(initial).?.useful_window_seen = true;
    // Fill existing capacity without allocating, until the next open must grow.
    var fail = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0, .resize_fail_index = 0 });
    var seq: u64 = 2;
    while (true) : (seq += 1) {
        policy.refreshActCache(1);
        try std.testing.expect(policy.act_cache != null);
        if (policy.openRegion(fail.allocator(), id, .{ .depth = 1, .call_seq = seq }) == null) break;
    }
    try std.testing.expect(fail.has_induced_failure);
    try std.testing.expect(policy.act_cache == null);
    try std.testing.expectEqual(@as(u32, 0), policy.act_cache_gen);
    try std.testing.expect(policy.activeRegionFor(seq) == null);
    policy.refreshActCache(1);
    try std.testing.expectEqual(initial, policy.act_cache.?.key);
    try std.testing.expectEqual(policy.region_profit.getPtr(initial).?, policy.act_cache.?.accum);
    policy.finishClose(gpa, initial);
    try std.testing.expect(policy.act_cache == null);
}

test "policy activeRegionForContext separates caller_keyed from caller frame and coexisting regions" {
    const gpa = std.testing.allocator;
    var policy: RegionPolicy = .{};
    defer policy.deinit(gpa);

    var caller_proto: @import("bytecode.zig").Proto = undefined;
    caller_proto.id = 101;
    var callee_proto: @import("bytecode.zig").Proto = undefined;
    callee_proto.id = 102;

    const ck_low: RegionId = @enumFromInt(1);
    const local_mid: RegionId = @enumFromInt(2);
    const ck_high: RegionId = @enumFromInt(3);

    var def_ck_low = testDefinition(.{ .proto = &callee_proto, .pc = 5, .proto_id = callee_proto.id });
    def_ck_low.caller_keyed = true;
    def_ck_low.member_points = try gpa.dupe(ProgramPoint, &.{
        .{ .proto_id = caller_proto.id, .source_pc = 40 },
        .{ .proto_id = callee_proto.id, .source_pc = 5 },
    });
    try policy.region_defs.put(gpa, ck_low, def_ck_low);

    var def_local = testDefinition(.{ .proto = &caller_proto, .pc = 40, .proto_id = caller_proto.id });
    def_local.member_points = try gpa.dupe(ProgramPoint, &.{
        .{ .proto_id = caller_proto.id, .source_pc = 40 },
    });
    try policy.region_defs.put(gpa, local_mid, def_local);

    var def_ck_high = testDefinition(.{ .proto = &callee_proto, .pc = 12, .proto_id = callee_proto.id });
    def_ck_high.caller_keyed = true;
    def_ck_high.member_points = try gpa.dupe(ProgramPoint, &.{
        .{ .proto_id = callee_proto.id, .source_pc = 12 },
    });
    try policy.region_defs.put(gpa, ck_high, def_ck_high);

    const caller_ctx: RegionContext = .{ .depth = 1, .call_seq = 10 };
    const callee_ctx: RegionContext = .{ .depth = 2, .call_seq = 20 };

    // Case 1: Only callee's caller_keyed region (id=1) is open on activation 10.
    const k_ck_low = policy.openRegion(gpa, ck_low, caller_ctx).?;
    policy.region_profit.getPtr(k_ck_low).?.useful_window_seen = true;

    // Executing in the caller frame itself must NOT resolve callee's caller_keyed region.
    policy.setContext(caller_ctx.depth, caller_ctx.call_seq);
    policy.clearCallerContext();
    try std.testing.expect(policy.activeRegionForContext(caller_ctx) == null);
    try std.testing.expect(policy.qualifiedActiveMember(.{ .proto_id = caller_proto.id, .source_pc = 40 }) == null);

    // Executing in the callee frame resolves callee's caller_keyed region via callerContext.
    policy.setContext(callee_ctx.depth, callee_ctx.call_seq);
    policy.setCallerContext(caller_ctx.depth, caller_ctx.call_seq);
    try std.testing.expectEqual(k_ck_low, policy.activeRegionForContext(callee_ctx).?);
    try std.testing.expectEqual(k_ck_low, policy.qualifiedActiveMember(.{ .proto_id = callee_proto.id, .source_pc = 5 }).?.key);

    // Case 2: Caller ALSO opens its own !caller_keyed region (id=2 > id=1) on activation 10.
    const k_local = policy.openRegion(gpa, local_mid, caller_ctx).?;
    policy.region_profit.getPtr(k_local).?.useful_window_seen = true;

    // Caller frame resolves its own !caller_keyed region (not shadowed by lower-id caller_keyed id=1).
    policy.setContext(caller_ctx.depth, caller_ctx.call_seq);
    policy.clearCallerContext();
    try std.testing.expectEqual(k_local, policy.activeRegionForContext(caller_ctx).?);
    try std.testing.expectEqual(k_local, policy.qualifiedActiveMember(.{ .proto_id = caller_proto.id, .source_pc = 40 }).?.key);

    // Callee frame resolves its caller_keyed region (id=1).
    policy.setContext(callee_ctx.depth, callee_ctx.call_seq);
    policy.setCallerContext(caller_ctx.depth, caller_ctx.call_seq);
    try std.testing.expectEqual(k_ck_low, policy.activeRegionForContext(callee_ctx).?);

    // Case 3: Reverse id order — !caller_keyed (id=2) coexists with higher-id caller_keyed (id=3).
    policy.finishClose(gpa, k_ck_low);
    const k_ck_high = policy.openRegion(gpa, ck_high, caller_ctx).?;
    policy.region_profit.getPtr(k_ck_high).?.useful_window_seen = true;

    // Callee frame must resolve caller_keyed id=3, not be shadowed by lower-id !caller_keyed id=2.
    policy.setContext(callee_ctx.depth, callee_ctx.call_seq);
    policy.setCallerContext(caller_ctx.depth, caller_ctx.call_seq);
    try std.testing.expectEqual(k_ck_high, policy.activeRegionForContext(callee_ctx).?);
    try std.testing.expectEqual(k_ck_high, policy.qualifiedActiveMember(.{ .proto_id = callee_proto.id, .source_pc = 12 }).?.key);

    // Teardown lookup (`activeRegionFor`) still sees all activations on seq=10.
    try std.testing.expectEqual(k_local, policy.activeRegionFor(caller_ctx.call_seq).?);
    policy.finishClose(gpa, k_local);
    try std.testing.expectEqual(k_ck_high, policy.activeRegionFor(caller_ctx.call_seq).?);
    policy.finishClose(gpa, k_ck_high);
    try std.testing.expect(policy.activeRegionFor(caller_ctx.call_seq) == null);
}
