//! Immutable topology discovery. No registry, coordinator, callbacks, or native mutation.
const std = @import("std");
const region = @import("trace_region.zig");
const types = @import("trace_types.zig");
const api = @import("trace_region_topology.zig");
const bytecode = @import("bytecode.zig");
const Proto = bytecode.Proto;
const AnchorKey = types.AnchorKey;
const ExitKey = types.ExitKey;
const StructuralEdgeId = types.StructuralEdgeId;
const ProgramPoint = types.ProgramPoint;
const RegionId = region.RegionId;
const RegionDef = region.RegionDef;
const RegionBridgeDef = region.RegionBridgeDef;
const RegionClassifier = region.RegionClassifier;
const OwnerLoop = region.OwnerLoop;
const RegionSetBuilder = region.RegionSetBuilder;
const freeRegionBridges = region.freeRegionBridges;
const cloneRegionBridges = region.cloneRegionBridges;
const programPointLess = region.programPointLess;
const programPointsEqual = region.programPointsEqual;
const programPointsSubset = region.programPointsSubset;
const freeRegionSetMap = region.freeRegionSetMap;
const StagedIntern = api.StagedIntern;
const StagedDef = api.StagedDef;
const StagedBridgeUpdate = api.StagedBridgeUpdate;
const StagedMemberPointsUpdate = api.StagedMemberPointsUpdate;
const StagedOwnerUpdate = api.StagedOwnerUpdate;
const StagedArmableUpdate = api.StagedArmableUpdate;
pub fn build(gpa: std.mem.Allocator, view: api.View, old: api.Previous, edge_cache: *const api.EdgeMap) !api.Rebuild {
    for (view.traces) |t| if (!t.code.exit_prov_complete) return error.IncompleteRegionGraph;
    // Guest-logical anchor node identity {proto_id, pc} — NOT a concrete `Trace`
    // pointer (round-11 finding 1: node identity must not depend on mutable
    // `hit_count` / `findTrace` selection).
    const AnchorId = struct { proto_id: u32, pc: u32 };
    const Edge = struct { from: u32, to: u32, eid: StructuralEdgeId, key: ExitKey };

    // proto_id → *Proto (1:1 within an epoch), for the owner `AnchorKey` + the
    // `hasInnerRootAt` loop-root predicate. Every graph node is an anchor of a bound
    // trace, so every node's proto_id is present.
    var proto_by_id: std.AutoHashMapUnmanaged(u32, *const Proto) = .empty;
    defer proto_by_id.deinit(gpa);
    for (view.traces) |t| try proto_by_id.put(gpa, t.code.anchor.proto.id, t.code.anchor.proto);

    // 1. Nodes + edges from the ephemeral structural-edge cache.
    var nodes: std.ArrayListUnmanaged(AnchorId) = .empty;
    defer nodes.deinit(gpa);
    var node_index: std.AutoHashMapUnmanaged(AnchorId, u32) = .empty;
    defer node_index.deinit(gpa);
    var edges: std.ArrayListUnmanaged(Edge) = .empty;
    defer edges.deinit(gpa);

    var ec_it = edge_cache.iterator();
    while (ec_it.next()) |kv| {
        const eid = kv.value_ptr.*;
        const from_id = AnchorId{ .proto_id = eid.anchor_proto_id, .pc = eid.anchor_pc };
        const to_id = AnchorId{ .proto_id = eid.succ_anchor_proto_id, .pc = eid.succ_anchor_pc };
        const fi = blk: {
            const gop = try node_index.getOrPut(gpa, from_id);
            if (!gop.found_existing) {
                gop.value_ptr.* = @intCast(nodes.items.len);
                try nodes.append(gpa, from_id);
            }
            break :blk gop.value_ptr.*;
        };
        const ti = blk: {
            const gop = try node_index.getOrPut(gpa, to_id);
            if (!gop.found_existing) {
                gop.value_ptr.* = @intCast(nodes.items.len);
                try nodes.append(gpa, to_id);
            }
            break :blk gop.value_ptr.*;
        };
        try edges.append(gpa, .{ .from = fi, .to = ti, .eid = eid, .key = kv.key_ptr.* });
    }
    const nnodes = nodes.items.len;

    // Doc 89 §6.19 E9: where each node sits in its proto's code. A framed
    // anchor's pc is no bytecode pc; its trace runs under the call the
    // outermost inlined frame returns to, so that is its place. Several nodes
    // may share one. Only loop extents and dominance are asked about places;
    // the anchor pc stays the identity.
    const places = try gpa.alloc(u32, nnodes);
    defer gpa.free(places);
    for (nodes.items, places) |a, *place| place.* = a.pc;
    for (view.traces) |t| {
        if (t.code.entry_frames.isEmpty()) continue;
        const ni = node_index.get(.{ .proto_id = t.code.anchor.proto.id, .pc = t.code.anchor.pc }) orelse continue;
        places[ni] = t.code.rootPc();
    }

    // Doc 87 Phase 4 (R-b): if any glue-bearing SCC has more internal edges
    // than a promoted silent set can hold (`PROMOTION_SIG_CAP`), strip the
    // glue `.link_terminal` edges inside that oversized SCC before finalizing
    // components so its inner per-proto cycles remain intact and promotable
    // (e.g. a 12-helper ring whose helpers each have their own doc-88 resident
    // branch cycle).
    var edge_active = try gpa.alloc(bool, edges.items.len);
    defer gpa.free(edge_active);
    @memset(edge_active, true);
    var tarjan_pass: u8 = 0;

    // 2. CSR adjacency (edge indices per from-node), then iterative Tarjan SCC.
    var offsets = try gpa.alloc(u32, nnodes + 1);
    defer gpa.free(offsets);
    var adj = try gpa.alloc(u32, edges.items.len);
    defer gpa.free(adj);
    const comp = try gpa.alloc(u32, nnodes);
    defer gpa.free(comp);
    var ncomp: u32 = 0;
    {
        const UNVISITED: i64 = -1;
        const idx_of = try gpa.alloc(i64, nnodes);
        defer gpa.free(idx_of);
        const lowlink = try gpa.alloc(i64, nnodes);
        defer gpa.free(lowlink);
        const on_stack = try gpa.alloc(bool, nnodes);
        defer gpa.free(on_stack);
        var tstack: std.ArrayListUnmanaged(u32) = .empty;
        defer tstack.deinit(gpa);
        const Frame = struct { v: u32, cursor: u32 };
        var dfs: std.ArrayListUnmanaged(Frame) = .empty;
        defer dfs.deinit(gpa);
        const cursor_buf = try gpa.alloc(u32, nnodes);
        defer gpa.free(cursor_buf);

        while (true) {
            @memset(offsets, 0);
            for (edges.items, 0..) |e, ei| {
                if (edge_active[ei]) offsets[e.from + 1] += 1;
            }
            for (1..nnodes + 1) |i| offsets[i] += offsets[i - 1];
            for (0..nnodes) |i| cursor_buf[i] = offsets[i];
            for (edges.items, 0..) |e, ei| {
                if (!edge_active[ei]) continue;
                adj[cursor_buf[e.from]] = @intCast(ei);
                cursor_buf[e.from] += 1;
            }

            ncomp = 0;
            @memset(idx_of, UNVISITED);
            @memset(on_stack, false);
            tstack.clearRetainingCapacity();
            dfs.clearRetainingCapacity();
            var next_index: i64 = 0;

            for (0..nnodes) |s| {
                if (idx_of[s] != UNVISITED) continue;
                idx_of[s] = next_index;
                lowlink[s] = next_index;
                next_index += 1;
                try tstack.append(gpa, @intCast(s));
                on_stack[s] = true;
                try dfs.append(gpa, .{ .v = @intCast(s), .cursor = 0 });
                while (dfs.items.len > 0) {
                    const top = &dfs.items[dfs.items.len - 1];
                    const v = top.v;
                    const start = offsets[v];
                    const end = offsets[v + 1];
                    if (top.cursor < end - start) {
                        const ei = adj[start + top.cursor];
                        top.cursor += 1;
                        const w = edges.items[ei].to;
                        if (idx_of[w] == UNVISITED) {
                            idx_of[w] = next_index;
                            lowlink[w] = next_index;
                            next_index += 1;
                            try tstack.append(gpa, w);
                            on_stack[w] = true;
                            try dfs.append(gpa, .{ .v = w, .cursor = 0 });
                        } else if (on_stack[w]) {
                            lowlink[v] = @min(lowlink[v], idx_of[w]);
                        }
                    } else {
                        if (lowlink[v] == idx_of[v]) {
                            while (true) {
                                const w = tstack.pop().?;
                                on_stack[w] = false;
                                comp[w] = ncomp;
                                if (w == v) break;
                            }
                            ncomp += 1;
                        }
                        _ = dfs.pop();
                        if (dfs.items.len > 0) {
                            const parent = dfs.items[dfs.items.len - 1].v;
                            lowlink[parent] = @min(lowlink[parent], lowlink[v]);
                        }
                    }
                }
            }

            // Pass 0 check: if any glue-bearing SCC has more internal edges
            // than `PROMOTION_SIG_CAP`, disable its glue edges and rerun
            // Tarjan once so its inner per-proto cycles survive intact.
            if (tarjan_pass > 0) break;
            tarjan_pass = 1;
            const c_edge_cnt = try gpa.alloc(u32, ncomp);
            defer gpa.free(c_edge_cnt);
            @memset(c_edge_cnt, 0);
            const c_has_glue = try gpa.alloc(bool, ncomp);
            defer gpa.free(c_has_glue);
            @memset(c_has_glue, false);
            for (edges.items, 0..) |e, ei| {
                if (!edge_active[ei]) continue;
                const cc = comp[e.from];
                if (cc != comp[e.to]) continue;
                c_edge_cnt[cc] += 1;
                if (view.traceById(e.key.trace_id)) |t| {
                    if (t.code.isGlue()) c_has_glue[cc] = true;
                }
            }
            var stripped = false;
            for (edges.items, 0..) |e, ei| {
                if (!edge_active[ei]) continue;
                const cc = comp[e.from];
                if (cc != comp[e.to]) continue;
                if (c_has_glue[cc] and c_edge_cnt[cc] > region.PROMOTION_SIG_CAP) {
                    if (view.traceById(e.key.trace_id)) |t| {
                        if (t.code.isGlue()) {
                            edge_active[ei] = false;
                            stripped = true;
                        }
                    }
                }
            }
            if (!stripped) break;
        }
    }

    // Component sizes + self-edge flags → cycle-bearing candidates.
    const comp_size = try gpa.alloc(u32, ncomp);
    defer gpa.free(comp_size);
    @memset(comp_size, 0);
    for (0..nnodes) |n| comp_size[comp[n]] += 1;
    const has_self = try gpa.alloc(bool, ncomp);
    defer gpa.free(has_self);
    @memset(has_self, false);
    for (edges.items, 0..) |e, ei| {
        if (!edge_active[ei]) continue;
        if (e.from == e.to) has_self[comp[e.from]] = true;
    }

    // Per-component node and internal-edge lists (CSR, each in ascending
    // node / edge order) and the per-node facts the candidate loop reads, so
    // one candidate costs O(its own nodes + edges), never O(graph): the
    // whole build stays linear in the graph however many cycles it holds.
    const comp_node_off = try gpa.alloc(u32, ncomp + 1);
    defer gpa.free(comp_node_off);
    @memset(comp_node_off, 0);
    for (0..nnodes) |n| comp_node_off[comp[n] + 1] += 1;
    for (1..ncomp + 1) |i| comp_node_off[i] += comp_node_off[i - 1];
    const comp_nodes = try gpa.alloc(u32, nnodes);
    defer gpa.free(comp_nodes);
    // `local_of[n]`: n's position in its component's node list.
    const local_of = try gpa.alloc(u32, nnodes);
    defer gpa.free(local_of);
    const comp_edge_off = try gpa.alloc(u32, ncomp + 1);
    defer gpa.free(comp_edge_off);
    @memset(comp_edge_off, 0);
    for (edges.items, 0..) |e, ei| {
        if (!edge_active[ei]) continue;
        if (comp[e.from] == comp[e.to]) comp_edge_off[comp[e.from] + 1] += 1;
    }
    for (1..ncomp + 1) |i| comp_edge_off[i] += comp_edge_off[i - 1];
    const comp_edges = try gpa.alloc(u32, comp_edge_off[ncomp]);
    defer gpa.free(comp_edges);
    {
        const cursor = try gpa.alloc(u32, ncomp);
        defer gpa.free(cursor);
        @memcpy(cursor, comp_node_off[0..ncomp]);
        for (0..nnodes) |n| {
            const c = comp[n];
            comp_nodes[cursor[c]] = @intCast(n);
            local_of[n] = cursor[c] - comp_node_off[c];
            cursor[c] += 1;
        }
        @memcpy(cursor, comp_edge_off[0..ncomp]);
        for (edges.items, 0..) |e, ei| {
            if (!edge_active[ei]) continue;
            const c = comp[e.from];
            if (c != comp[e.to]) continue;
            comp_edges[cursor[c]] = @intCast(ei);
            cursor[c] += 1;
        }
    }
    // `ext_dest[n]`: n is the destination of a boundary (cross-component) edge.
    const ext_dest = try gpa.alloc(bool, nnodes);
    defer gpa.free(ext_dest);
    @memset(ext_dest, false);
    for (edges.items, 0..) |e, ei| {
        if (!edge_active[ei]) continue;
        if (comp[e.from] != comp[e.to]) ext_dest[e.to] = true;
    }
    // `inner_root[n]`: a trace of inner-loop-root shape is bound at n. A node
    // whose proto is unknown reads false here; the candidate loop still
    // fails closed on it before reading this.
    const inner_root = try gpa.alloc(bool, nnodes);
    defer gpa.free(inner_root);
    for (nodes.items, inner_root) |a, *r| {
        r.* = if (proto_by_id.get(a.proto_id)) |p| view.hasInnerRootAt(p, a.pc) else false;
    }
    // Each cycle-internal edge's bridge emission set E (the slots its parent's
    // dominating slot-bound φs define at the edge's exit; the one definition is
    // `TraceCode.bridgeEmissions`), sorted and deduped, plus whether the
    // edge's parent trace is still bound. Gathered once per build: the
    // liveness fixed point (3d) and the bridge descriptors ask "does this
    // edge emit slot s" per live slot per round, and asking the trace
    // (`bridgeEmitsSlot`, a scan of every IR instruction) cost
    // O(rounds · edges · slots · trace length) — 76% of exit_pressure once its
    // 64 branch exits each grew a child (doc 89 Phase 4b). Built this way it
    // is O(Σ trace length) for the scan and O(log |E|) per question.
    const edge_kill_off = try gpa.alloc(u32, edges.items.len + 1);
    defer gpa.free(edge_kill_off);
    const edge_parent = try gpa.alloc(bool, edges.items.len);
    defer gpa.free(edge_parent);
    var edge_kill: std.ArrayListUnmanaged(u16) = .empty;
    defer edge_kill.deinit(gpa);
    for (edges.items, 0..) |e, ei| {
        edge_kill_off[ei] = @intCast(edge_kill.items.len);
        edge_parent[ei] = false;
        if (!edge_active[ei]) continue;
        const cc = comp[e.from];
        if (cc != comp[e.to] or !(comp_size[cc] >= 2 or has_self[cc])) continue;
        const parent = view.traceById(e.key.trace_id) orelse continue;
        edge_parent[ei] = true;
        const begin = edge_kill.items.len;
        var emitted = parent.code.bridgeEmissions(e.key.exit_instr);
        while (emitted.next()) |p| {
            // A φ's slot never exceeds u16; one that did could match no slot.
            if (p.aux < 0 or p.aux > std.math.maxInt(u16)) continue;
            try edge_kill.append(gpa, @intCast(p.aux));
        }
        const run = edge_kill.items[begin..];
        std.mem.sort(u16, run, {}, std.sort.asc(u16));
        var w: usize = 0;
        for (run) |s| {
            if (w != 0 and run[w - 1] == s) continue;
            run[w] = s;
            w += 1;
        }
        edge_kill.shrinkRetainingCapacity(begin + w);
    }
    edge_kill_off[edges.items.len] = @intCast(edge_kill.items.len);
    const Kills = struct {
        off: []const u32,
        slots: []const u16,
        fn of(k: @This(), ei: u32) []const u16 {
            return k.slots[k.off[ei]..k.off[ei + 1]];
        }
        fn emits(k: @This(), ei: u32, slot: u16) bool {
            const xs = k.of(ei);
            var lo: usize = 0;
            var hi: usize = xs.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (xs[mid] < slot) lo = mid + 1 else hi = mid;
            }
            return lo < xs.len and xs[lo] == slot;
        }
    };

    // Per-candidate scratch, reused across candidates.
    var live_bits: std.ArrayListUnmanaged(u64) = .empty;
    defer live_bits.deinit(gpa);
    var kill_bits: std.ArrayListUnmanaged(u64) = .empty;
    defer kill_bits.deinit(gpa);
    var slot_scratch: std.ArrayListUnmanaged(u16) = .empty;
    defer slot_scratch.deinit(gpa);
    var comp_pcs: std.ArrayListUnmanaged(u32) = .empty;
    defer comp_pcs.deinit(gpa);
    var qualifies_local: std.ArrayListUnmanaged(bool) = .empty;
    defer qualifies_local.deinit(gpa);
    var bridge_edges: std.ArrayListUnmanaged(u32) = .empty;
    defer bridge_edges.deinit(gpa);

    // 3. Gather one Candidate per cycle-bearing SCC (all scratch, fallible).
    const Candidate = struct {
        comp: u32,
        sorted_internal: []StructuralEdgeId,
        member_points: []ProgramPoint,
        member_trace_ids: []u32,
        bridges: []RegionBridgeDef,
        owner: AnchorKey,
        owner_loop: ?OwnerLoop,
        classifier: RegionClassifier,
        armable_owner: bool,
        /// Doc 47 Increment B: the owner above was elected by the closed-SCC
        /// FALLBACK tier, not the primary external-entry/enclosing predicate.
        /// Threaded into `RegionDef.fallback_owner` (mint + rebind) so the
        /// window-strike policy can tombstone instead of gate+disarm.
        fallback_owner: bool,
        /// Doc 87 Phase 4 (R-b): caller-keyed 1R1C glue ring.
        caller_keyed: bool,
        /// Finding 3 (recorder-path completeness): true iff every physical member
        /// trace was found by id AND carries a complete recorded path
        /// (`rec_path_complete`). A truncated/absent membership must never mint or keep
        /// an armable region — the discovered `member_points` would be a subset of the
        /// real footprint, so arming on it could patch an exit whose region the def
        /// under-describes. Gates `armable` on first-sight AND forces a rebind tombstone.
        membership_complete: bool,
    };
    var candidates: std.ArrayListUnmanaged(Candidate) = .empty;
    defer {
        for (candidates.items) |c| {
            gpa.free(c.sorted_internal);
            gpa.free(c.member_points);
            gpa.free(c.member_trace_ids);
            freeRegionBridges(gpa, c.bridges);
        }
        candidates.deinit(gpa);
    }

    // Doc 58 §4.8: the multi-root fallback tie-break's qualifier list, reused
    // across candidates. Its dominance facts are the proto's own
    // (`Proto.dom`, computed once at compile time), never rebuilt here.
    var fallback_qualifiers: std.ArrayListUnmanaged(u32) = .empty;
    defer fallback_qualifiers.deinit(gpa);

    for (0..ncomp) |cc| {
        const c: u32 = @intCast(cc);
        if (!(comp_size[c] >= 2 or has_self[c])) continue;
        const c_nodes = comp_nodes[comp_node_off[c]..comp_node_off[c + 1]];
        const c_edges = comp_edges[comp_edge_off[c]..comp_edge_off[c + 1]];

        // 3a. Internal edges (both endpoints in c), sorted + deduped → identity set.
        var internal_list: std.ArrayListUnmanaged(StructuralEdgeId) = .empty;
        defer internal_list.deinit(gpa);
        var mt_list: std.ArrayListUnmanaged(u32) = .empty;
        defer mt_list.deinit(gpa);
        for (c_edges) |ei| {
            const e = edges.items[ei];
            try internal_list.append(gpa, e.eid);
            try mt_list.append(gpa, e.key.trace_id);
        }
        std.mem.sort(StructuralEdgeId, internal_list.items, {}, StructuralEdgeId.lessThan);
        var uniq_internal: std.ArrayListUnmanaged(StructuralEdgeId) = .empty;
        defer uniq_internal.deinit(gpa);
        for (internal_list.items) |eid| {
            if (uniq_internal.items.len == 0 or !uniq_internal.items[uniq_internal.items.len - 1].eql(eid))
                try uniq_internal.append(gpa, eid);
        }
        const sorted_internal = try gpa.dupe(StructuralEdgeId, uniq_internal.items);
        errdefer gpa.free(sorted_internal);

        // 3b. Physical member trace ids = the realizers of the internal edges.
        std.mem.sort(u32, mt_list.items, {}, std.sort.asc(u32));
        var uniq_mt: std.ArrayListUnmanaged(u32) = .empty;
        defer uniq_mt.deinit(gpa);
        for (mt_list.items) |tid| {
            if (uniq_mt.items.len == 0 or uniq_mt.items[uniq_mt.items.len - 1] != tid)
                try uniq_mt.append(gpa, tid);
        }
        const member_trace_ids = try gpa.dupe(u32, uniq_mt.items);
        errdefer gpa.free(member_trace_ids);

        // 3c. Membership program-points: internal-edge handoff endpoints ∪ member
        // traces' recorded paths (A-ii.3), sorted + deduped.
        var mp_list: std.ArrayListUnmanaged(ProgramPoint) = .empty;
        defer mp_list.deinit(gpa);
        for (uniq_internal.items) |eid| {
            try mp_list.append(gpa, .{ .proto_id = eid.anchor_proto_id, .source_pc = eid.anchor_pc });
            try mp_list.append(gpa, .{ .proto_id = eid.succ_anchor_proto_id, .source_pc = eid.succ_anchor_pc });
        }
        // membership_complete (finding 3): every member trace must be findable AND
        // carry a complete recorded path, else the collected `member_points` are a
        // subset of the true footprint and the region must not be armable.
        var membership_complete = true;
        for (member_trace_ids) |tid| {
            if (view.traceById(tid)) |t| {
                if (!t.code.rec_path_complete) membership_complete = false;
                for (t.code.rec_path) |pp| try mp_list.append(gpa, pp);
            } else {
                membership_complete = false;
            }
        }
        std.mem.sort(ProgramPoint, mp_list.items, {}, programPointLess);
        var uniq_mp: std.ArrayListUnmanaged(ProgramPoint) = .empty;
        defer uniq_mp.deinit(gpa);
        for (mp_list.items) |pp| {
            if (uniq_mp.items.len == 0 or !(uniq_mp.items[uniq_mp.items.len - 1].proto_id == pp.proto_id and uniq_mp.items[uniq_mp.items.len - 1].source_pc == pp.source_pc))
                try uniq_mp.append(gpa, pp);
        }
        const member_points = try gpa.dupe(ProgramPoint, uniq_mp.items);
        errdefer gpa.free(member_points);

        // 3d. Whole-cycle backward liveness.  Seed each anchor with the union of
        // its physical member traces' entry slots, then propagate successor live-in
        // sets backwards over every internal edge until stable. A dominating
        // slot-bound phi defines (kills) that slot on the edge; the shared A-v E
        // query is the one definition of that dominance fact. Thus live_in[to] is
        // exactly successor entry_slots union values live through later cycle edges.
        // Indexed by component-local node (`local_of`).
        //
        // The sets are bitsets one word per 64 slots, as wide as the highest
        // seeded slot (only seeds ever become live), so one edge visit is
        // `from |= to & ~E` over a few words rather than a per-slot membership
        // question and a linear de-dup per insert.
        var max_slot: usize = 0;
        for (member_trace_ids) |tid| {
            const t = view.traceById(tid) orelse continue;
            for (t.code.entry_slots) |slot| max_slot = @max(max_slot, slot);
        }
        const words = max_slot / 64 + 1;
        try live_bits.resize(gpa, c_nodes.len * words);
        @memset(live_bits.items, 0);
        try kill_bits.resize(gpa, c_edges.len * words);
        @memset(kill_bits.items, 0);
        for (member_trace_ids) |tid| {
            const t = view.traceById(tid) orelse continue;
            const ni = node_index.get(.{ .proto_id = t.code.anchor.proto.id, .pc = t.code.anchor.pc }) orelse
                return error.RegionGraphInconsistent;
            // A realizer of an internal edge anchors at that edge's source.
            std.debug.assert(comp[ni] == c);
            const live = live_bits.items[local_of[ni] * words ..][0..words];
            for (t.code.entry_slots) |slot| live[slot / 64] |= @as(u64, 1) << @intCast(slot % 64);
        }
        const kills: Kills = .{ .off = edge_kill_off, .slots = edge_kill.items };
        for (c_edges, 0..) |ei, k| {
            const kb = kill_bits.items[k * words ..][0..words];
            for (kills.of(ei)) |slot| {
                if (slot > max_slot) break; // ascending: nothing past here is live
                kb[slot / 64] |= @as(u64, 1) << @intCast(slot % 64);
            }
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (c_edges, 0..) |ei, k| {
                if (!edge_parent[ei]) continue;
                const e = edges.items[ei];
                const to = live_bits.items[local_of[e.to] * words ..][0..words];
                const from = live_bits.items[local_of[e.from] * words ..][0..words];
                const kb = kill_bits.items[k * words ..][0..words];
                for (from, to, kb) |*fw, tw, kw| {
                    const add = tw & ~kw & ~fw.*;
                    if (add != 0) {
                        fw.* |= add;
                        changed = true;
                    }
                }
            }
        }

        // Retain one canonical descriptor per bridge-capable structural edge.
        // `required_slots` is the successor fixed-point set. A required slot is
        // edge-invariant iff no realization of this structural edge emits it.
        var bridge_list: std.ArrayListUnmanaged(RegionBridgeDef) = .empty;
        defer bridge_list.deinit(gpa);
        errdefer for (bridge_list.items) |b| {
            gpa.free(b.required_slots);
            gpa.free(b.invariant_slots);
        };
        // Bridge-capable internal edges in `StructuralEdgeId` order: the
        // realizations of one logical edge are then adjacent, so a repeat can
        // only match the last descriptor, and `bridge_list` comes out sorted.
        bridge_edges.clearRetainingCapacity();
        for (c_edges) |ei| {
            const e = edges.items[ei];
            const parent = view.traceById(e.key.trace_id) orelse continue;
            if (!parent.code.isBridgeCandidate(e.key.exit_instr)) continue;
            try bridge_edges.append(gpa, ei);
        }
        std.mem.sort(u32, bridge_edges.items, edges.items, struct {
            fn less(es: []const Edge, a: u32, b: u32) bool {
                return es[a].eid.order(es[b].eid) == .lt;
            }
        }.less);
        for (bridge_edges.items) |ei| {
            const e = edges.items[ei];
            // Gathered above only for edges whose parent is bound.
            std.debug.assert(edge_parent[ei]);

            const existing: ?*RegionBridgeDef = if (bridge_list.items.len != 0 and
                bridge_list.items[bridge_list.items.len - 1].edge.eql(e.eid))
                &bridge_list.items[bridge_list.items.len - 1]
            else
                null;
            if (existing) |b| {
                // Multiple physical realizations of one logical edge: retain only
                // invariants proven unchanged by every realization.
                var common: std.ArrayListUnmanaged(u16) = .empty;
                defer common.deinit(gpa);
                for (b.invariant_slots) |slot| {
                    if (!kills.emits(ei, slot))
                        try common.append(gpa, slot);
                }
                const replacement = try gpa.dupe(u16, common.items);
                gpa.free(b.invariant_slots);
                b.invariant_slots = replacement;
                continue;
            }

            slot_scratch.clearRetainingCapacity();
            try appendSetSlots(gpa, live_bits.items[local_of[e.to] * words ..][0..words], &slot_scratch);
            const required = try gpa.dupe(u16, slot_scratch.items);
            errdefer gpa.free(required);
            // A required slot outside E is "invariant" across the bridge in the
            // sense that the stub leaves its slab value as the guest's: the
            // stub flushes every carried home before E
            // (`emitCompositeBridgeSnapshot`), and non-carried slots are
            // unchanged or already written back.
            var inv_list: std.ArrayListUnmanaged(u16) = .empty;
            defer inv_list.deinit(gpa);
            for (required) |slot| {
                if (!kills.emits(ei, slot))
                    try inv_list.append(gpa, slot);
            }
            const invariants = try gpa.dupe(u16, inv_list.items);
            errdefer gpa.free(invariants);
            const succ_node = nodes.items[e.to];
            const succ_proto = proto_by_id.get(succ_node.proto_id) orelse
                return error.RegionGraphInconsistent;
            try bridge_list.append(gpa, .{
                .edge = e.eid,
                .successor = .{ .proto = succ_proto, .pc = succ_node.pc, .proto_id = succ_proto.id },
                .required_slots = required,
                .invariant_slots = invariants,
            });
        }
        const bridges = try gpa.dupe(RegionBridgeDef, bridge_list.items);
        bridge_list.clearRetainingCapacity();
        errdefer freeRegionBridges(gpa, bridges);

        // 3e. Owner predicate (round-12 finding 4): the unique SCC anchor that is
        // both external-entry (dest of an incoming boundary edge) AND loop-root
        // (a bound trace of inner-root shape); else a deterministic placeholder +
        // armable=false.
        var both_count: usize = 0;
        var owner_node: u32 = 0;
        var enclosing_count: usize = 0;
        var enclosing_node: u32 = 0;
        var smallest: ?AnchorId = null;
        // The component's proto (when it has one) and its sorted member pcs:
        // the `enclosing` test below is then two binary searches per node.
        var single_proto: ?u32 = null;
        var multi_proto = false;
        var open = false; // some member is the destination of a boundary edge
        // Doc 87 Phase 4 (R-b): detect whether this SCC crosses frames via glue
        // traces. Even a same-proto glue ring (`f -> glue(caller=main) -> f`,
        // e.g. `resident_alternate`) must be caller-keyed so callee `call_seq`
        // rotation does not close the activation on every hop.
        var has_glue = false;
        var all_glues_1r1c = true;
        for (member_trace_ids) |tid| {
            const t = view.traceById(tid) orelse continue;
            if (t.code.glue) |gm| {
                has_glue = true;
                if (!gm.is1R1C()) all_glues_1r1c = false;
            }
        }
        comp_pcs.clearRetainingCapacity();
        for (c_nodes) |n| {
            const a = nodes.items[n];
            try comp_pcs.append(gpa, places[n]);
            if (single_proto) |p| {
                if (p != a.proto_id) multi_proto = true;
            } else single_proto = a.proto_id;
            if (ext_dest[n]) open = true;
        }
        std.mem.sort(u32, comp_pcs.items, {}, std.sort.asc(u32));
        for (c_nodes) |n| {
            const a = nodes.items[n];
            if (smallest == null or a.proto_id < smallest.?.proto_id or (a.proto_id == smallest.?.proto_id and a.pc < smallest.?.pc))
                smallest = a;
            const is_ext = ext_dest[n];
            const proto = proto_by_id.get(a.proto_id) orelse return error.RegionGraphInconsistent;
            const has_root = inner_root[n];
            // A-vii-d.1: a fully-CLOSED cycle (the whole traced kernel is one
            // SCC — exactly what closing edge 4 produces) has NO incoming
            // boundary edge at all: the region is entered by the DISPATCHER,
            // which creates no structural edge. Generalize "external entry"
            // with a static enclosure test: a member is dispatcher-entry-
            // shaped if its numeric loop's body span contains every other
            // same-proto member (the outermost loop root of the cycle).
            // Cross-proto members conservatively fail the test — the region
            // then simply stays unarmable, the pre-d.1 status quo.
            //
            // Doc 58 §4.6: the extent comes from `loopExtentFor`, which handles
            // all three loop shapes, so `while`/`repeat` roots are no longer
            // conservatively refused. A `while` member sitting in the condition
            // has `pc < anchor` and is still inside the loop, which is why the
            // member test below compares against both ends of the extent rather
            // than ordering against the anchor (review r2 finding 8).
            //
            // Every OTHER member must share the proto and lie in
            // [ext.start, ext.end]. Count the members placed in range and
            // discount `a` itself.
            const enclosing = !is_ext and !has_glue and blk: {
                const ext = bytecode.loopExtentFor(proto, a.pc) orelse break :blk false;
                if (multi_proto) break :blk false;
                const pcs = comp_pcs.items;
                const in_range = lowerBound(pcs, ext.end +| 1) - lowerBound(pcs, ext.start);
                const self_in = @intFromBool(places[n] >= ext.start and places[n] <= ext.end);
                break :blk in_range - self_in == pcs.len - 1;
            };
            if ((is_ext or enclosing) and has_root) {
                both_count += 1;
                owner_node = @intCast(n);
                if (enclosing) {
                    enclosing_count += 1;
                    enclosing_node = @intCast(n);
                }
            }
        }
        // When a single loop root statically encloses the entire same-proto SCC
        // (`enclosing_count == 1`) and every incoming boundary edge into the SCC
        // originates INSIDE that enclosing loop's extent (e.g. an orphaned
        // inner-loop side trace targeting an inner header inside the outer loop
        // body), those edges are internal to the enclosing loop, not external
        // entries — the enclosing root is the unique outermost owner.
        if (both_count >= 2 and !has_glue and !multi_proto and enclosing_count == 1) {
            const enc_a = nodes.items[enclosing_node];
            if (proto_by_id.get(enc_a.proto_id)) |enc_proto| {
                if (bytecode.loopExtentFor(enc_proto, enc_a.pc)) |enc_ext| {
                    var all_in_extent = true;
                    for (edges.items) |e| {
                        if (comp[e.to] != c or comp[e.from] == c) continue;
                        const src_a = nodes.items[e.from];
                        const src_pc = places[e.from];
                        if (src_a.proto_id != enc_a.proto_id or src_pc < enc_ext.start or src_pc > enc_ext.end) {
                            all_in_extent = false;
                            break;
                        }
                    }
                    if (all_in_extent) {
                        owner_node = enclosing_node;
                        both_count = 1;
                    }
                }
            }
        }
        // 3e-b (doc 47 Increment B): fully-CLOSED SCC fallback. A cycle whose
        // every entry comes from the dispatcher (no incoming boundary edge at
        // all) has no member the primary predicate can elect: `is_ext` is
        // structurally false everywhere, and `enclosing` fails whenever a
        // continuation anchor lies OUTSIDE the loop root's body span (sparse:
        // post-inner cont pc34 vs inner root pc21 — the exact doc 47 shape).
        // Elect the unique loop-root DESTINATION of a continuation back-edge:
        // an internal `.link_terminal`-provenance edge from a non-root member
        // into a root. Identified by the edge's structural provenance, never
        // by anchor shape alone (review tightening: "source has no root" also
        // matches ordinary side anchors). v1 scope is deliberately same-proto
        // and top-level (`inline_depth == 0`, local source proto), matching
        // `enclosing`'s conservative posture — cross-proto cycles stay
        // unarmable. Qualification counts destination NODES, not edges, so
        // several physical `.link` continuations targeting one root still
        // elect exactly that root. Zero qualifiers keep the deterministic
        // placeholder + armable=false. Runs strictly as a fallback tier
        // (`both_count == 0`), so every region that elects an owner under the
        // primary predicate is untouched by construction.
        //
        // Several qualifiers (doc 58 §4.8): a closed cycle through sequential
        // loops of one enclosing loop — fft's `repeat` body, root → cont →
        // root → cont → root — has a link-fed root per loop. Elect the one
        // whose loop GATE (`bytecode.loopGateOf`) dominates every other member
        // anchor in the proto's CFG: the loop every entry into the rest of the
        // region passes through. Dominance is a tie-break only — the single
        // qualifier keeps today's rule (a legitimate continuation may precede
        // a sole root's gate), and the path is chosen by the structural
        // qualifier count, so a root without a gate can never collapse an
        // ambiguous case into the single-qualifier shortcut. No dominant root,
        // or several, stays unarmable (sibling-branch loops).
        const primary_count = both_count;
        var caller_keyed = false;
        if (has_glue) {
            // Doc 87 Phase 4 (R-b): cross-frame 1R1C glue ring election.
            // A `1R0C` glue inside an SCC changes frame depth and stays unarmable.
            both_count = 0;
            if (all_glues_1r1c) glue_elect: {
                if (open and primary_count == 1) {
                    both_count = 1;
                    caller_keyed = true;
                    break :glue_elect;
                }
                if (open) break :glue_elect;
                // Elect the canonical smallest `(proto_id, pc)` inner-root node
                // targeted by an internal glue `.link_terminal` edge.
                var best_node: ?u32 = null;
                var best_id: AnchorId = undefined;
                for (c_edges) |ei| {
                    const e = edges.items[ei];
                    if (!inner_root[e.to]) continue;
                    switch (e.eid.exit) {
                        .link_terminal => {},
                        .guard => continue,
                    }
                    const src_t = view.traceById(e.key.trace_id) orelse continue;
                    if (!src_t.code.isGlue()) continue;
                    const dst = nodes.items[e.to];
                    if (best_node == null or dst.proto_id < best_id.proto_id or
                        (dst.proto_id == best_id.proto_id and dst.pc < best_id.pc))
                    {
                        best_node = e.to;
                        best_id = dst;
                    }
                }
                if (best_node) |bn| {
                    owner_node = bn;
                    both_count = 1;
                    caller_keyed = true;
                }
            }
        } else if (both_count == 0) closed: {
            if (open) break :closed; // open SCC: incoming boundary edge
            if (multi_proto) break :closed; // cross-proto: out of v1 scope
            const pid = single_proto orelse break :closed;
            const proto = proto_by_id.get(pid) orelse return error.RegionGraphInconsistent;
            // One pass over the internal edges marks the qualifying
            // destinations; collecting them in node order keeps the
            // qualifier list in the same (ascending) order as before.
            try qualifies_local.resize(gpa, c_nodes.len);
            @memset(qualifies_local.items, false);
            for (c_edges) |ei| {
                const e = edges.items[ei];
                if (e.from == e.to) continue;
                if (!inner_root[e.to] or inner_root[e.from]) continue;
                switch (e.eid.exit) {
                    .link_terminal => |lt| {
                        if (lt.inline_depth != 0) continue;
                        if (lt.source_proto_id != pid) continue;
                        qualifies_local.items[local_of[e.to]] = true;
                    },
                    .guard => continue,
                }
            }
            fallback_qualifiers.clearRetainingCapacity();
            for (c_nodes) |n| {
                if (qualifies_local.items[local_of[n]]) try fallback_qualifiers.append(gpa, n);
            }
            const qualifiers = fallback_qualifiers.items;
            both_count = qualifiers.len;
            if (qualifiers.len == 1) {
                owner_node = qualifiers[0];
            } else if (qualifiers.len >= 2) {
                // No tree (a hand-built proto): nothing dominates — fail closed.
                const dom = proto.dom;
                // Dominance is DFS-interval containment, so "the gate
                // dominates every other member" is "the gate's interval holds
                // the others' envelope, and none is unreachable". The two
                // extremes per side give the envelope without any one member
                // in O(1), so this is O(members + qualifiers).
                var env: DomEnvelope = .{};
                for (c_nodes) |m| env.add(dom, places[m], m);
                var dominant: usize = 0;
                for (qualifiers) |q| {
                    const gate = bytecode.loopGateOf(proto, nodes.items[q].pc) orelse continue;
                    if (!env.gatesAllBut(dom, gate, q, places[q])) continue;
                    dominant += 1;
                    owner_node = q;
                }
                // Exactly one dominant root elects; otherwise `both_count`
                // stays the (≥2) qualifier count → placeholder, unarmable.
                if (dominant == 1) both_count = 1;
            }
        }
        const owner_anchor: AnchorId = if (both_count == 1) nodes.items[owner_node] else (smallest orelse return error.RegionGraphInconsistent);
        const owner_proto = proto_by_id.get(owner_anchor.proto_id) orelse return error.RegionGraphInconsistent;
        const owner: AnchorKey = .{ .proto = owner_proto, .pc = owner_anchor.pc, .proto_id = owner_proto.id };
        const owner_loop: ?OwnerLoop = if (caller_keyed)
            null
        else if (bytecode.loopExtentFor(owner_proto, owner_anchor.pc)) |ext|
            .{ .proto_id = owner_proto.id, .start = ext.start, .end = ext.end }
        else
            null;

        try candidates.append(gpa, .{
            .comp = c,
            .sorted_internal = sorted_internal,
            .member_points = member_points,
            .member_trace_ids = member_trace_ids,
            .bridges = bridges,
            .owner = owner,
            .owner_loop = owner_loop,
            .classifier = .{
                .kind = if (comp_size[c] == 1) .self_loop else .cross_trace_cycle,
                .member_count = comp_size[c],
            },
            .armable_owner = both_count == 1,
            .fallback_owner = (primary_count == 0 or caller_keyed) and both_count == 1,
            .caller_keyed = caller_keyed,
            .membership_complete = membership_complete,
        });
    }

    // Deterministic tentative-id assignment: sort candidates by their canonical
    // internal edge set, so a pass that first-sees ≥2 NEW regions mints ids in a
    // graph-order-independent order (replay-stable).
    std.mem.sort(Candidate, candidates.items, {}, struct {
        fn less(_: void, a: Candidate, b: Candidate) bool {
            var i: usize = 0;
            while (i < a.sorted_internal.len and i < b.sorted_internal.len) : (i += 1) {
                switch (a.sorted_internal[i].order(b.sorted_internal[i])) {
                    .lt => return true,
                    .gt => return false,
                    .eq => {},
                }
            }
            return a.sorted_internal.len < b.sorted_internal.len;
        }
    }.less);

    // 4. Intern + stage (all scratch, fallible). Reserve staged capacity up front so
    // the per-candidate appends are infallible AFTER the ownership-transferring dupes
    // (no half-transferred double-free window).
    // `quiet`: out of the receipt maps — dormant (doc 47) or resident (doc 88).
    const ActiveRegion = struct { id: RegionId, comp: u32, armable: bool, quiet: bool, member_trace_ids: []u32 };
    var staged_interns: std.ArrayListUnmanaged(StagedIntern) = .empty;
    errdefer {
        for (staged_interns.items) |s| gpa.free(s.edges);
        staged_interns.deinit(gpa);
    }
    var staged_defs: std.ArrayListUnmanaged(StagedDef) = .empty;
    errdefer {
        for (staged_defs.items) |s| s.def.deinit(gpa);
        staged_defs.deinit(gpa);
    }
    var staged_bridge_updates: std.ArrayListUnmanaged(StagedBridgeUpdate) = .empty;
    errdefer {
        for (staged_bridge_updates.items) |s| freeRegionBridges(gpa, s.bridges);
        staged_bridge_updates.deinit(gpa);
    }
    var staged_member_points_updates: std.ArrayListUnmanaged(StagedMemberPointsUpdate) = .empty;
    errdefer {
        for (staged_member_points_updates.items) |s| gpa.free(s.member_points);
        staged_member_points_updates.deinit(gpa);
    }
    var staged_tombstones: std.ArrayListUnmanaged(RegionId) = .empty;
    errdefer staged_tombstones.deinit(gpa);
    var staged_owner_updates: std.ArrayListUnmanaged(StagedOwnerUpdate) = .empty;
    errdefer staged_owner_updates.deinit(gpa);
    // A-vii-d.0: rebind-recomputed armability, staged like the owner updates so
    // a fallible mid-pass failure publishes nothing.
    var staged_armable_updates: std.ArrayListUnmanaged(StagedArmableUpdate) = .empty;
    errdefer staged_armable_updates.deinit(gpa);
    var active_regions: std.ArrayListUnmanaged(ActiveRegion) = .empty;
    defer {
        for (active_regions.items) |a| gpa.free(a.member_trace_ids);
        active_regions.deinit(gpa);
    }
    try staged_interns.ensureUnusedCapacity(gpa, candidates.items.len);
    try staged_defs.ensureUnusedCapacity(gpa, candidates.items.len);
    try staged_tombstones.ensureUnusedCapacity(gpa, candidates.items.len);
    try staged_owner_updates.ensureUnusedCapacity(gpa, candidates.items.len);
    try staged_armable_updates.ensureUnusedCapacity(gpa, candidates.items.len);
    try staged_bridge_updates.ensureUnusedCapacity(gpa, candidates.items.len);
    try staged_member_points_updates.ensureUnusedCapacity(gpa, candidates.items.len);
    try active_regions.ensureUnusedCapacity(gpa, candidates.items.len);

    var new_id_counter: u64 = old.next_id;
    for (candidates.items) |cand| {
        if (old.intern.lookup(cand.sorted_internal)) |existing_id| {
            // Rebind: confirm compatible membership or fail closed (§A3.5).
            // A polymorphic sibling trace joining an existing anchor grows
            // `member_points` monotonically (`stored ⊂ cand`), which extends
            // the region's footprint without tombstoning; dropping or replacing
            // a previously recorded point (`!(stored ⊆ cand)`) still tombstones.
            const stored = old.defs.get(existing_id) orelse return error.RegionGraphInconsistent;
            const points_equal = programPointsEqual(stored.member_points, cand.member_points);
            const compatible = points_equal or programPointsSubset(stored.member_points, cand.member_points);
            // Finding 3: an incomplete membership tombstones the region too — the
            // stored def may have been minted from a complete pass and must not stay
            // armable once a truncated pass appears (fail-closed, sticky).
            if (!compatible or !cand.membership_complete) {
                staged_tombstones.appendAssumeCapacity(existing_id);
            } else if (!points_equal and !stored.tombstoned) {
                const mp_copy = try gpa.dupe(ProgramPoint, cand.member_points);
                staged_member_points_updates.appendAssumeCapacity(.{ .id = existing_id, .member_points = mp_copy });
            }
            // Finding 5 (review, boundary-edge evolution) + A-vii-d.0 correction:
            // armability is RECOMPUTED from the current graph on every rebind, in
            // BOTH directions. Boundary edges are excluded from `RegionId`, so a
            // graph change flips `both_count` without changing the id: 1→2 must
            // disarm (a stale `stored.armable=true` would wrong-arm — finding 5's
            // original point), and 0→1 must ARM — the case the original
            // `stored.armable and …` conjunction made unreachable. A cycle is
            // necessarily first seen BEFORE its external-entry side trace records
            // (the internal cycle is what triggers minting; the entry source is a
            // guard-hot side trace recorded later), so first sight is always
            // owner-not-unique and a monotone-decreasing bit could never rise:
            // measured on nsieve, `both_count` goes 0→0→1 across rebuilds while
            // the frozen bit stayed false. Only `tombstoned` is sticky — an
            // incompatible or truncated rebind, or any runtime `invalidateRegion`,
            // permanently pins the region off regardless of what the graph says.
            const eff_armable = compatible and cand.membership_complete and
                cand.armable_owner and !stored.tombstoned;
            // Doc 47 Increment B follow-up: dormancy is admission state, not
            // graph state — a rebind keeps the stored bit (an admitted region
            // stays admitted) UNLESS the election tier flipped, which resets
            // ALL fallback learning: dormancy re-arms (a re-fallback region
            // needs fresh admission evidence) and publish zeroes the counters.
            const tier_changed = stored.fallback_owner != cand.fallback_owner or stored.caller_keyed != cand.caller_keyed;
            // A primary region sleeps too (`sleepRegion`), and a flip to the
            // primary tier wakes it.
            const eff_dormant = if (tier_changed) cand.fallback_owner else stored.dormant;
            staged_armable_updates.appendAssumeCapacity(.{
                .id = existing_id,
                .armable = eff_armable,
                .fallback_owner = cand.fallback_owner,
                .caller_keyed = cand.caller_keyed,
                .dormant = eff_dormant,
                .reset_learning = tier_changed,
                .returned = stored.topology == .vanished,
            });
            // Keep the stored owner fresh: the unique external-entry loop-root can MOVE
            // to a different anchor with the internal edge set (hence the id) unchanged,
            // so the arm site must track the current owner, not the first-sight one.
            staged_owner_updates.appendAssumeCapacity(.{ .id = existing_id, .owner = cand.owner, .owner_loop = cand.owner_loop });
            const bridge_copy = try cloneRegionBridges(gpa, cand.bridges);
            staged_bridge_updates.appendAssumeCapacity(.{ .id = existing_id, .bridges = bridge_copy });
            const mt_copy = try gpa.dupe(u32, cand.member_trace_ids);
            active_regions.appendAssumeCapacity(.{ .id = existing_id, .comp = cand.comp, .armable = eff_armable, .quiet = eff_dormant or stored.resident, .member_trace_ids = mt_copy });
        } else {
            // First sight: mint an id and stage the intern + def (armable per owner).
            const new_id: RegionId = @enumFromInt(new_id_counter);
            // Finding 3: an incomplete membership can never mint an armable region.
            const first_armable = cand.armable_owner and cand.membership_complete;
            const edges_copy = try gpa.dupe(StructuralEdgeId, cand.sorted_internal);
            errdefer gpa.free(edges_copy);
            const members_copy = try gpa.dupe(StructuralEdgeId, cand.sorted_internal);
            errdefer gpa.free(members_copy);
            const points_copy = try gpa.dupe(ProgramPoint, cand.member_points);
            errdefer gpa.free(points_copy);
            // Components hold unique logical anchor IDs. Sort once when the
            // region is minted; the same interned edges imply the same nodes
            // on a rebind even if the broader recorded footprint grows.
            const component_nodes = comp_nodes[comp_node_off[cand.comp]..comp_node_off[cand.comp + 1]];
            const anchors = try gpa.alloc(ProgramPoint, component_nodes.len);
            errdefer gpa.free(anchors);
            for (component_nodes, anchors) |index, *point| {
                const anchor = nodes.items[index];
                point.* = .{ .proto_id = anchor.proto_id, .source_pc = anchor.pc };
            }
            std.mem.sort(ProgramPoint, anchors, {}, programPointLess);
            const bridge_copy = try cloneRegionBridges(gpa, cand.bridges);
            errdefer freeRegionBridges(gpa, bridge_copy);
            const mt_copy = try gpa.dupe(u32, cand.member_trace_ids);
            errdefer gpa.free(mt_copy);
            staged_interns.appendAssumeCapacity(.{ .edges = edges_copy, .id = new_id });
            staged_defs.appendAssumeCapacity(.{
                .id = new_id,
                .def = .{
                    .members = members_copy,
                    .member_points = points_copy,
                    .anchors = anchors,
                    .owner = cand.owner,
                    .owner_loop = cand.owner_loop,
                    .classifier = cand.classifier,
                    .bridges = bridge_copy,
                    .armable = first_armable,
                    .fallback_owner = cand.fallback_owner,
                    .caller_keyed = cand.caller_keyed,
                    // Demand-driven admission: fallback regions mint dormant and
                    // stay out of the receipt maps until a full-cap yielded ledger
                    // proves a promotable set (`tryDormantAdmission`).
                    .dormant = cand.fallback_owner,
                    .topology = .live,
                },
            });
            active_regions.appendAssumeCapacity(.{ .id = new_id, .comp = cand.comp, .armable = first_armable, .quiet = cand.fallback_owner, .member_trace_ids = mt_copy });
            new_id_counter += 1;
        }
    }

    // 5. Physical classification indices (scratch, fallible), then finalize.
    var src_builder = RegionSetBuilder(ExitKey){};
    defer src_builder.deinit(gpa);
    var dst_builder = RegionSetBuilder(u32){};
    defer dst_builder.deinit(gpa);

    // Component → its active region (each component yields at most one
    // candidate, hence at most one region).
    const no_region = std.math.maxInt(u32);
    const comp_region = try gpa.alloc(u32, ncomp);
    defer gpa.free(comp_region);
    @memset(comp_region, no_region);
    for (active_regions.items, 0..) |a, i| comp_region[a.comp] = @intCast(i);

    // source_exit: every RESOLVED exit of a physical member of an armable region —
    // internal edges AND boundary exits that leave the region from a member anchor.
    for (edges.items) |e| {
        const ri = comp_region[comp[e.from]];
        if (ri == no_region) continue;
        const R = active_regions.items[ri];
        // Dormant fallback regions stay OUT of the receipt maps — the whole
        // point of demand admission is that `receiptsInert()` keeps
        // short-circuiting until a ledger proves the region can pay for the
        // per-receipt accounting this map entry would enable. A resident
        // region (doc 88 §3.3) stays out while its set is published.
        if (!R.armable or R.quiet) continue;
        // `member_trace_ids` is sorted ascending (3b).
        const mi = lowerBound(R.member_trace_ids, e.key.trace_id);
        const is_member = mi < R.member_trace_ids.len and R.member_trace_ids[mi] == e.key.trace_id;
        if (!is_member) continue; // sibling non-member exit at a member anchor
        try src_builder.add(gpa, e.key, R.id);
    }
    // dest_entry: every physical member of an armable region (in a strongly-connected
    // component every member anchor is the destination of an internal edge). This is
    // the member proof — bridge child selection (`traceInRegion`) reads it.
    //
    // arrival_entry: dest_entry CLOSED over same-anchor sibling provenance links
    // (doc 55 §2), read only by the activation's destination step. A physical member
    // is a realizer of an internal edge (round-12 finding 3), but with same-anchor
    // siblings the trace an internal edge physically LANDS in need not be one: fft's
    // inner loop-done lands in the `:193` sibling that only hands off (t7) through
    // its armed provenance edge to the realizer of the back-edge (t8). Excluding t7
    // read every lap's landing as a departure, closed the activation with work=1,
    // and tombstoned the region in warm-up. A sibling joined to a member by a
    // provenance edge (side trace recorded off a member's exit, or a member recorded
    // off its exit) is part of the member's physical group at that anchor; a sibling
    // with no such link (A-ii.4's A′, which only leaves) stays excluded.
    //
    // Arrival only: the closure does NOT extend `member_points` (a linked sibling's
    // recorded path can run outside the cycle — t7 walks into the stage transition),
    // nor `source_exit_regions` (a linked sibling's rows credit through the
    // anchor-keyed unclassified-member path, exactly as before), nor `dest_entry`
    // (a linked sibling is not a bridge target: when one map served both jobs,
    // nsieve's bridge armed into the sibling that deopts on entry — 364 → 10k
    // trace entries, seam 8.7% → 45.8%).
    var arr_builder = RegionSetBuilder(u32){};
    defer arr_builder.deinit(gpa);
    // The sibling links as an undirected adjacency over trace ids: two
    // half-links per link, chained per id from `sib_first`. Each region's
    // closure is then a BFS over its own group's links — the same fixpoint as
    // sweeping every link until nothing grows, at O(group + its links).
    const no_link = std.math.maxInt(u32);
    var sib_first: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer sib_first.deinit(gpa);
    const sib_next = try gpa.alloc(u32, 2 * view.sibling_links.len);
    defer gpa.free(sib_next);
    const sib_other = try gpa.alloc(u32, 2 * view.sibling_links.len);
    defer gpa.free(sib_other);
    for (view.sibling_links, 0..) |l, li| {
        const halves = [2][2]u32{ .{ l.parent_id, l.child_id }, .{ l.child_id, l.parent_id } };
        for (halves, 0..) |half, k| {
            const h: u32 = @intCast(2 * li + k);
            const gop = try sib_first.getOrPut(gpa, half[0]);
            sib_next[h] = if (gop.found_existing) gop.value_ptr.* else no_link;
            gop.value_ptr.* = h;
            sib_other[h] = half[1];
        }
    }
    var group: std.ArrayListUnmanaged(u32) = .empty;
    defer group.deinit(gpa);
    var in_group: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer in_group.deinit(gpa);
    for (active_regions.items) |a| {
        if (!a.armable or a.quiet) continue;
        for (a.member_trace_ids) |tid| try dst_builder.add(gpa, tid, a.id);
        group.clearRetainingCapacity();
        in_group.clearRetainingCapacity();
        try group.appendSlice(gpa, a.member_trace_ids);
        for (a.member_trace_ids) |tid| try in_group.put(gpa, tid, {});
        var qi: usize = 0;
        while (qi < group.items.len) : (qi += 1) {
            var h = sib_first.get(group.items[qi]) orelse continue;
            while (h != no_link) : (h = sib_next[h]) {
                const add = sib_other[h];
                if (in_group.contains(add)) continue;
                const t = view.traceById(add) orelse continue;
                const ni = node_index.get(.{ .proto_id = t.code.anchor.proto.id, .pc = t.code.anchor.pc }) orelse continue;
                if (comp[ni] != a.comp) continue;
                try in_group.put(gpa, add, {});
                try group.append(gpa, add);
            }
        }
        for (group.items) |tid| try arr_builder.add(gpa, tid, a.id);
    }

    var new_source = try src_builder.finalize(gpa);
    errdefer freeRegionSetMap(ExitKey, &new_source, gpa);
    var new_dest = try dst_builder.finalize(gpa);
    errdefer freeRegionSetMap(u32, &new_dest, gpa);
    var new_arrival = try arr_builder.finalize(gpa);
    errdefer freeRegionSetMap(u32, &new_arrival, gpa);

    // Doc 88 §7.3 follow-up: reverse index from each indexed RegionId to its
    // keys in `new_source`, `new_dest`, and `new_arrival`, enabling O(|keys|)
    // in-place removal when a region quiets on resident publication.
    var new_region_keys: region.RegionIndexKeysMap = .empty;
    errdefer region.freeRegionIndexKeysMap(&new_region_keys, gpa);
    {
        const ScratchKeys = struct {
            src: std.ArrayListUnmanaged(ExitKey) = .empty,
            dst: std.ArrayListUnmanaged(u32) = .empty,
            arr: std.ArrayListUnmanaged(u32) = .empty,
            fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
                self.src.deinit(alloc);
                self.dst.deinit(alloc);
                self.arr.deinit(alloc);
            }
        };
        var scratch_keys: std.AutoHashMapUnmanaged(RegionId, ScratchKeys) = .empty;
        defer {
            var it = scratch_keys.valueIterator();
            while (it.next()) |v| v.deinit(gpa);
            scratch_keys.deinit(gpa);
        }
        var sit = new_source.iterator();
        while (sit.next()) |e| {
            for (e.value_ptr.*) |rid| {
                const gop = try scratch_keys.getOrPut(gpa, rid);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                try gop.value_ptr.src.append(gpa, e.key_ptr.*);
            }
        }
        var dit = new_dest.iterator();
        while (dit.next()) |e| {
            for (e.value_ptr.*) |rid| {
                const gop = try scratch_keys.getOrPut(gpa, rid);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                try gop.value_ptr.dst.append(gpa, e.key_ptr.*);
            }
        }
        var ait = new_arrival.iterator();
        while (ait.next()) |e| {
            for (e.value_ptr.*) |rid| {
                const gop = try scratch_keys.getOrPut(gpa, rid);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                try gop.value_ptr.arr.append(gpa, e.key_ptr.*);
            }
        }
        try new_region_keys.ensureUnusedCapacity(gpa, scratch_keys.count());
        var kit = scratch_keys.iterator();
        while (kit.next()) |e| {
            const src_owned = try e.value_ptr.src.toOwnedSlice(gpa);
            errdefer gpa.free(src_owned);
            const dst_owned = try e.value_ptr.dst.toOwnedSlice(gpa);
            errdefer gpa.free(dst_owned);
            const arr_owned = try e.value_ptr.arr.toOwnedSlice(gpa);
            new_region_keys.putAssumeCapacity(e.key_ptr.*, .{
                .source_exits = src_owned,
                .dest_entries = dst_owned,
                .arrival_entries = arr_owned,
            });
        }
    }

    // A-vii-d.1 (review blocker 3): the live-armable region-id set for the
    // stale-bridge disarm sweep in the publish phase (fallible scratch).
    // `active_regions[i].armable` already reflects this pass's tombstones —
    // `eff_armable` conjoins `compatible ∧ membership_complete`, the exact
    // tombstone conditions — so this set equals post-publish armability.
    var live_armable_ids: std.ArrayListUnmanaged(RegionId) = .empty;
    errdefer live_armable_ids.deinit(gpa);
    try live_armable_ids.ensureUnusedCapacity(gpa, active_regions.items.len);
    for (active_regions.items) |a| {
        if (a.armable) live_armable_ids.appendAssumeCapacity(a.id);
    }

    return .{
        .staged_interns = staged_interns,
        .staged_defs = staged_defs,
        .staged_bridge_updates = staged_bridge_updates,
        .staged_member_points_updates = staged_member_points_updates,
        .staged_tombstones = staged_tombstones,
        .staged_owner_updates = staged_owner_updates,
        .staged_armable_updates = staged_armable_updates,
        .live_armable_ids = live_armable_ids,
        .source = new_source,
        .dest = new_dest,
        .arrival = new_arrival,
        .region_keys = new_region_keys,
        .next_id = new_id_counter,
    };
}

/// The DFS-interval envelope of a set of pcs in one proto's dominator tree,
/// keeping the two most extreme values per side so the envelope without any
/// single member is O(1). Members may share a pc (doc 89 §6.19 E9): the tie
/// then fills the second value, so leaving either one out changes nothing.
const DomEnvelope = struct {
    const none = bytecode.DomTree.none;
    unreachable_count: u32 = 0,
    /// The two smallest `pre` values, ascending; `min_node` owns `min_pre[0]`.
    min_pre: [2]u32 = .{ none, none },
    min_node: u32 = none,
    /// The two largest `post` values, descending; `max_node` owns `max_post[0]`.
    max_post: [2]u32 = .{ 0, 0 },
    max_node: u32 = none,

    fn add(self: *DomEnvelope, dom: bytecode.DomTree, pc: u32, node: u32) void {
        if (!dom.reachable(pc)) {
            self.unreachable_count += 1;
            return;
        }
        const pre = dom.pre[pc];
        if (pre < self.min_pre[0]) {
            self.min_pre = .{ pre, self.min_pre[0] };
            self.min_node = node;
        } else if (pre < self.min_pre[1]) self.min_pre[1] = pre;
        const post = dom.post[pc];
        if (post > self.max_post[0]) {
            self.max_post = .{ post, self.max_post[0] };
            self.max_node = node;
        } else if (post > self.max_post[1]) self.max_post[1] = post;
    }

    /// Does `gate` dominate every member except `q` (at `q_pc`)? Exactly
    /// `dominates(gate, m)` for each other member `m`, over a non-empty rest.
    fn gatesAllBut(self: DomEnvelope, dom: bytecode.DomTree, gate: u32, q: u32, q_pc: u32) bool {
        if (!dom.reachable(gate)) return false;
        if (self.unreachable_count - @intFromBool(!dom.reachable(q_pc)) != 0) return false;
        const lo = if (self.min_node == q) self.min_pre[1] else self.min_pre[0];
        const hi = if (self.max_node == q) self.max_post[1] else self.max_post[0];
        return dom.pre[gate] <= lo and hi <= dom.post[gate];
    }
};

/// Append the set bits of `bits` (bit `i` of word `w` is slot `64w + i`) to
/// `out` as slots, ascending.
fn appendSetSlots(gpa: std.mem.Allocator, bits: []const u64, out: *std.ArrayListUnmanaged(u16)) !void {
    for (bits, 0..) |word, wi| {
        var w = word;
        while (w != 0) : (w &= w - 1)
            try out.append(gpa, @intCast(wi * 64 + @ctz(w)));
    }
}

/// Index of the first element of ascending `xs` that is ≥ `x` (`xs.len` if none).
fn lowerBound(xs: []const u32, x: u32) usize {
    var lo: usize = 0;
    var hi: usize = xs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (xs[mid] < x) lo = mid + 1 else hi = mid;
    }
    return lo;
}
