//! Native-link arming, exit-branch patching, promotion/demotion, entry
//! patches, and cache lifecycle — carved out of `trace.zig` (file-split pass).
//!
//! Every function here is a `TraceState` method body moved verbatim: free
//! functions taking `self: *TraceState`, re-exported inside `TraceState` as
//! forwarding decls (`pub const armNativeLink = trace_link.armNativeLink;`)
//! so every `self.armNativeLink(...)` spelling keeps working. Pure code
//! motion — behaviour identical by construction.

const std = @import("std");
const native_physical = @import("trace_native_registry.zig");
const trace_mod = @import("trace.zig");
const bytecode = @import("bytecode.zig");
const value = @import("value.zig");
const regwindow = @import("regwindow.zig");
const RegWindow = regwindow.RegWindow;
const io = @import("io.zig");
const tropt = @import("tropt.zig");
const execlog = @import("execlog.zig");
const nativegen = @import("nativegen.zig");
const irinterp = @import("irinterp.zig");
const trace_exec = @import("trace_exec.zig");
const trace_recorder = @import("trace_recorder.zig");
const jitdbg = @import("jitdbg.zig");
const table_mod = @import("table.zig");
const arr = @import("array.zig");
const function = @import("function.zig");
const CompositeWalk = @import("trace_code.zig").CompositeWalk;
const trace_region = @import("trace_region.zig");
const trace_exit_attach = @import("trace_exit_attach.zig");
const Value = value.Value;
const Proto = bytecode.Proto;
const Instr = bytecode.Instr;
const OpCode = bytecode.OpCode;

const TraceState = trace_mod.TraceState;
const Trace = trace_mod.Trace;
const NativeLink = trace_mod.NativeLink;
const PromotedEdge = trace_mod.PromotedEdge;
const ArmKind = trace_mod.ArmKind;
const EntryPatch = trace_mod.EntryPatch;
const EntryPatchState = trace_mod.EntryPatchState;
const EntryRegistryT = trace_mod.trace_entry_registry.EntryRegistry;
const Gate = trace_mod.Gate;
const GateReason = trace_mod.GateReason;
const AnchorKey = trace_mod.AnchorKey;
const ExitKey = trace_mod.ExitKey;
const ProgramPoint = trace_mod.ProgramPoint;
const StructuralEdgeId = trace_mod.StructuralEdgeId;
const RegionId = trace_mod.RegionId;
const RegionKey = trace_mod.RegionKey;
const RegionDef = trace_mod.RegionDef;
const RegionBridgeDef = trace_mod.RegionBridgeDef;
const ExitProvenance = trace_mod.ExitProvenance;
const ExitProvEntry = trace_mod.ExitProvEntry;
const GuardKey = trace_mod.GuardKey;
const ChargeKind = trace_mod.ChargeKind;
const IrOp = trace_mod.IrOp;
const IrInstr = trace_mod.IrInstr;
const Ref = trace_mod.Ref;
const PHI_INTERNAL = trace_mod.PHI_INTERNAL;
const guardExitPc = trace_mod.guardExitPc;
const isSideExitGuardOp = trace_mod.isSideExitGuardOp;
const isLoopDoneGuardIndex = trace_mod.isLoopDoneGuardIndex;
const ProvenanceEdge = trace_mod.ProvenanceEdge;
const ProvenanceAction = trace_mod.ProvenanceAction;
const ProvenanceVerdict = trace_mod.ProvenanceVerdict;
const hotIndex = trace_mod.hotIndex;

const exitOrder = trace_mod.exitOrder;
// pub'd in trace.zig for trace_link.zig (file-split pass):
const isInnerLoopRoot = TraceState.isInnerLoopRoot;
const exitIsPreEffect = TraceState.exitIsPreEffect;
const bumpGen = TraceState.bumpGen;
const freeRegionBridges = trace_mod.freeRegionBridges;

/// True when a native trace has a link-terminated continuation waiting at one
/// of its numeric-for loop-done exits. The dispatcher uses this before native
/// entry so the original run can commit the final iteration in linked mode;
/// after a normal native deopt the pre-run snapshot needed for that commit is
/// already gone.
///
/// Inline: the kind test and the memo hit are the whole cost of a native
/// dispatch whose trace cache has not changed since the last one.
pub inline fn hasNativeLoopDoneLink(self: *const TraceState, failed: *Trace, proto: *const Proto) bool {
    // Doc 44 D9 (review round 3) / D12b: a one-shot trace (head or cont) has
    // no loop-done exits by construction — its guards deopt to its entry pc,
    // never to a post-loop pc. The body scan below matches `guard_true` exit
    // pcs against `proto.code` shapes and could collide with a coincident
    // link-terminated trace; refuse the kind explicitly (the D1
    // discipline), BEFORE the memo, so both entry paths structurally
    // select ordinary mode for one-shot anchors.
    if (trace_mod.isOneShotAnchor(failed.code.anchor.pc)) return false;
    // Doc 89 §6.15 item 8: a committed page never links a loop-done (its
    // exit restores the post-loop record and the exit side takes it on), so
    // linked mode buys it nothing. Fixed at commit, so before the memo.
    // An `inline_effects` page neither emits the linked branch nor is armed
    // for one (`arm`).
    if (failed.code.deopt_mode == .committed) return false;
    // Memoized under `cache_gen` (see `Trace.ldl_memo_*`): the answer only
    // changes when the trace cache does (`nextTraceExcluding` reads it), and
    // this runs once per native dispatch.
    if (failed.ldl_memo_gen == self.registry.cache_gen) return failed.ldl_memo;
    return refreshNativeLoopDoneLink(self, failed, proto);
}

noinline fn refreshNativeLoopDoneLink(self: *const TraceState, failed: *Trace, proto: *const Proto) bool {
    const answer = self.computeNativeLoopDoneLink(failed, proto);
    failed.ldl_memo = answer;
    failed.ldl_memo_gen = self.registry.cache_gen;
    return answer;
}

pub fn computeNativeLoopDoneLink(self: *const TraceState, failed: *const Trace, proto: *const Proto) bool {
    for (failed.code.instrs, 0..) |ins, ii| {
        if (ins.op != .guard_true) continue;
        const exit_pc = guardExitPc(ins) orelse continue;
        if (exit_pc == failed.code.anchor.pc) continue;
        const src = failed.code.anchorSourceInstr(ii) orelse continue;
        if (src.op != .for_loop) continue;
        // Doc 57 P3: a mid-trip loop-test copy never links as a loop-done.
        if (failed.code.isLoopTestCopy(ii)) continue;

        var visited: [8]*Trace = undefined;
        var nvisited: usize = 0;
        var st: ?*Trace = self.nextTraceExcluding(proto, exit_pc, visited[0..0]);
        while (st) |sct| : (st = if (nvisited < visited.len)
            self.nextTraceExcluding(proto, exit_pc, visited[0..nvisited])
        else
            null)
        {
            if (nvisited < visited.len) {
                visited[nvisited] = sct;
                nvisited += 1;
            }
            if (sct.code.instrs.len != 0 and sct.code.instrs[sct.code.instrs.len - 1].op == .link) {
                if (!sct.code.isGlue() or sct.native != .unsupported) return true;
            }
        }
    }
    return false;
}

/// **Nested-loop continuation arming (Phase 1).** Called on a *productive*
/// (`completed > 0`) side-exit of a numeric-`for` trace whose terminal
/// loop-continuation `guard_true` failed — i.e. the inner loop ran to
/// completion. When that exit can reach an enclosing loop's back-edge (either
/// immediately, or after straight-line outer-body work like nsieve's count
/// update), this is a 2-level nest: arm a *continuation* recording anchored at
/// `exit_pc`, the post-inner-loop pc, so it records the outer body forward and
/// links back to this inner root instead of unrolling it.
///
/// The recording does **not** begin here. tier-0 must first deopt-replay the
/// inner loop's final iteration (the productive exit side-exits before
/// committing it); `maybeStartContinuation` activates the recording once
/// `cur_pc` reaches `exit_pc`, so the recorder's first op is the outer body,
/// never a stray inner iteration.
///
/// Conservative + self-limiting, and output-preserving: the scan is bounded,
/// stops at returns, and only accepts a later back-edge whose target encloses
/// the inner anchor; an already-traced, gated, or already-pending anchor is
/// skipped. See `docs/design/15-nested-loop-linking.md`.
pub fn maybeArmContinuation(self: *TraceState, failed: *const Trace, exit_instr: u32, proto: *const Proto) void {
    if (exit_instr == std.math.maxInt(u32)) return; // no guard identity
    // The static half, a fact of the committed code
    // (`TraceCode.isContinuationSeed`, one load from the commit-time memo;
    // this runs on every productive exit of a loop trace):
    //  - only a loop-continuation `guard_true` failing marks "loop ran to
    //    completion"; a body type-guard (`guard_int`/…) failing is a
    //    different, mid-iteration exit and must not seed a continuation;
    //  - doc 57 P3: a loop-test copy left mid-trip by an instability unroll
    //    is not "the loop ran to completion" — tier-0 replays the trip from
    //    the anchor, so no continuation is owed there;
    //  - doc 58: only a numeric `for` seeds a continuation from its
    //    loop-done guard, at the guard's exit PC (the `for_loop`
    //    fall-through). A `while`/`repeat` root's condition guard is an
    //    ordinary exit whose resume pc is already the post-loop pc, so the
    //    EXIT-SIDE route records and arms the continuation there (doc 56) —
    //    the same way LuaJIT grows a side trace from the exit;
    //  - the exit pc must reach an enclosing loop's back-edge.
    // The fact is about the anchor's proto, which is the dispatching frame's.
    std.debug.assert(proto == failed.code.anchor.proto);
    if (!failed.code.isContinuationSeed(exit_instr)) {
        if (comptime jitdbg.enabled) {
            // A loop-done guard that is not a seed has no enclosing
            // back-edge within reach (or names no pc of this proto).
            if (failed.code.isNumericForLoopDoneGuard(exit_instr))
                self.dbg("cont-arm refuse: no enclosing back-edge from exit={d} (inner anchor {d})", .{ exit_instr, failed.code.anchor.pc });
        }
        return;
    }
    if (self.rec.active or self.pending_exit_anchor != null) return;
    const cont_pc: u32 = guardExitPc(failed.code.instrs[exit_instr]).?;
    const key = AnchorKey{ .proto = proto, .pc = cont_pc, .proto_id = proto.id };
    // Don't fight the normal machinery: a trace already cached here, or a gated
    // anchor (a prior continuation aborted → back off), is left alone.
    // NB: evaluate the map lookups ONCE into locals — `dbg` is comptime-off
    // in normal builds but its ARGUMENTS are still evaluated, and a lookup
    // inside the arg tuple re-hashes on every steady-state completion (a
    // measured ~3.7% of a scimark-lu run before this was hoisted).
    const has = self.hasTrace(key);
    const barred = !has and self.recordingBarred(key);
    if (has or barred) {
        self.dbg("cont-arm refuse: pc={d} has_trace={} barred={}", .{ cont_pc, has, barred });
        return;
    }
    self.dbg("cont-arm: pending at pc={d} (inner anchor {d})", .{ cont_pc, failed.code.anchor.pc });
    self.setPendingExitAnchor(key);
}

/// Doc 56 §4.3 moved this gate to `trace_exit_attach`, which exit
/// attachability shares with the loop-done continuation arm.
pub const continuationReachesEnclosingBackEdge = @import("trace_exit_attach.zig").continuationReachesEnclosingBackEdge;

/// Dispatch-prologue hook (Phase 1): activate a pending continuation recording
/// the instant tier-0 reaches its (non-header) anchor pc. By construction this
/// is *after* the inner loop's final-iteration deopt-replay, so the recorder's
/// first instruction is the outer body. A no-op (one optional read) when
/// nothing is pending — the common case. On allocator OOM the arm is dropped
/// (recording simply doesn't start; tier-0 is unaffected).
/// Doc 87 Phase 1/5b, doc 89 §6.15 link contract part 3: the highest-hit
/// cached glue trace at `(proto, post_pc)` that matches the live call. A
/// glue matches when its pops match (caller proto, resume pc, return
/// wiring), its ancestor window is valid, and, for a `.typed` match, its
/// entry contract fits that window. Validity comes first, since sibling
/// glues can pop different depths: each popped frame sits at its parent's
/// base plus the pop's shift (the native wall's adjacency check), and the
/// ancestor's window (`entrySlotBound`, the window every run reads) lies
/// inside the register file. The contract is read at the ancestor's base;
/// seeded slots are in no contract. One pass over the traces at the pc.
/// `blackout` (a run under the doc 24 D8 observation blackout) skips
/// allocating glues before their contract is read, so a run that cannot
/// take one pays no contract check for it and a non-allocating sibling
/// still serves the call.
pub fn findGlue(
    self: *const TraceState,
    proto: *const Proto,
    post_pc: u32,
    /// A `LiveCall.FrameCall` or `LiveCall.PopsCall`.
    live: anytype,
    match: trace_mod.GlueMatch,
    blackout: bool,
) trace_mod.GlueLookup {
    var out: trace_mod.GlueLookup = .{};
    var best_hits: u64 = 0;
    var it = self.registry.tracesAt(.{ .proto = proto, .pc = post_pc, .proto_id = proto.id });
    while (it.next()) |t| {
        // By pointer: a copy of the whole `GlueMeta` per candidate costs a
        // store-forwarding stall on the first field read.
        const gm: *const @import("trace_code.zig").GlueMeta = if (t.code.glue) |*g| g else continue;
        out.reach(.caller);
        if (gm.pop_count > live.count()) continue;
        var matched = true;
        var adjacent = true;
        var pi: usize = 0;
        while (pi < gm.pop_count) : (pi += 1) {
            const pop = &gm.pops[pi];
            const lp = live.pop(pi);
            if (lp.parent_proto != pop.parent_proto or
                lp.parent_resume_pc != pop.parent_resume_pc or
                lp.ret_dest != pop.ret_dest or
                lp.ret_count != pop.ret_count)
            {
                matched = false;
                break;
            }
            if (live.base(pi) != live.base(pi + 1) + pop.shift) adjacent = false;
        }
        if (!matched) continue;
        out.reach(.adjacency);
        if (!adjacent) continue;
        out.reach(.capacity);
        const ancestor_base = live.base(gm.pop_count);
        const bound: usize = gm.entrySlotBound(live.callee_nreg);
        if (ancestor_base + bound > live.slab.len()) continue;
        out.reach(.blackout);
        if (blackout and t.code.alloc_bound > 0) continue;
        if (match == .typed) {
            out.reach(.fingerprint);
            if (!t.code.matchesFingerprint(live.slab.sub(ancestor_base, bound))) continue;
        }
        if (out.glue == null or t.hit_count > best_hits) {
            out.glue = t;
            best_hits = t.hit_count;
        }
    }
    return out;
}

/// Doc 87 Phase 1: whether any glue trace (for any caller) is cached at `(proto, post_pc)`.
pub fn hasAnyGlueTraceAt(self: *const TraceState, proto: *const Proto, post_pc: u32) bool {
    var it = self.registry.tracesAt(.{ .proto = proto, .pc = post_pc, .proto_id = proto.id });
    while (it.next()) |t| {
        if (t.code.isGlue()) return true;
    }
    return false;
}

/// Doc 87 Phase 1: arm a Shape A glue recording at the post-loop exit pc of a
/// numeric `for` loop that has no enclosing back-edge in `proto` and whose
/// post-loop code can reach a `ret`. Checked after `maybeArmContinuation`
/// leaves `pending_exit_anchor == null`.
pub fn maybeArmGlue(
    self: *TraceState,
    failed: *const Trace,
    exit_instr: u32,
    proto: *const Proto,
    ctx: trace_mod.GlueArmCtx,
) void {
    if (exit_instr == std.math.maxInt(u32)) return;
    if (!failed.code.isGlueSeed(exit_instr)) return;
    if (self.rec.active or self.pending_exit_anchor != null) return;
    if (ctx.pop_count == 0 or !ctx.frame_ctl_ok or ctx.open_upvals) return;
    const pops = ctx.pops[0..ctx.pop_count];
    if (!@import("trace_exit_attach.zig").ancestorChainReachesGlueTarget(pops)) return;
    const total_regs: u32 = @as(u32, ctx.reserved_shift) + proto.num_registers;
    if (total_regs > std.math.maxInt(u16)) return;
    const cont_pc: u32 = if (failed.code.isNumericForLoopDoneGuard(exit_instr))
        guardExitPc(failed.code.instrs[exit_instr]) orelse return
    else
        failed.code.exitResumePc(exit_instr) orelse return;
    const key = AnchorKey{ .proto = proto, .pc = cont_pc, .proto_id = proto.id };
    // Doc 89 §6.15 link contract part 3: a glue that matches this call
    // (typed where the slab is coherent) already serves it. A float state
    // at a call site whose only glue is int-typed records a float sibling,
    // bounded by `max_traces_per_anchor` below.
    const live = trace_mod.LiveCall.fromPops(pops, ctx.callee_base, proto.num_registers, ctx.slab);
    if (findGlue(self, proto, cont_pc, &live, ctx.match, false).glue != null) return;
    if (self.countTracesAt(key) >= self.config.max_traces_per_anchor) return;
    if (self.recordingBarred(key)) return;
    self.glue_stats.wants +|= 1;
    self.dbg("glue-arm: pending at {s}:{d} caller={s}:{d} avail_pops={d}", .{ proto.name, cont_pc, pops[0].parent_proto.name, pops[0].parent_resume_pc, ctx.pop_count });
    self.pending_glue = .{
        .pops = ctx.pops,
        .pop_count = ctx.pop_count,
        .reserved_shift = ctx.reserved_shift,
        .callee_call_seq = ctx.callee_call_seq,
    };
    self.pending_exit_src = ctx.exit_src;
    self.pending_anchor_base = ctx.callee_base;
    self.setPendingExitAnchor(key);
}

pub fn maybeStartContinuation(self: *TraceState, proto: *const Proto, cur_pc: u32) void {
    self.maybeStartContinuationWithSeq(proto, cur_pc, null);
}

pub fn maybeStartContinuationWithSeq(self: *TraceState, proto: *const Proto, cur_pc: u32, call_seq: ?u64) void {
    const key = self.pending_exit_anchor orelse return;
    if (self.rec.active) return; // never clobber an in-flight recording
    if (trace_mod.isFramedAnchor(key.pc)) return startFramedContinuation(self, key, proto, cur_pc, call_seq);
    if (key.proto != proto or key.pc != cur_pc) return;
    const src = self.pending_exit_src;
    const pg = self.pending_glue;
    self.setPendingExitAnchor(null);
    self.pending_exit_src = null;
    // Doc 31 D1 (review B3): final eligibility check at the actual start —
    // the request may have been gated between creation and activation.
    // An exit-side request (`maybeArmExitSide`) answers to the dispatch gate
    // only, as it did when it was made.
    if (if (src != null and pg == null) self.isGated(key) else self.recordingBarred(key)) return;
    if (pg) |g| {
        if (call_seq) |seq| {
            if (seq != g.callee_call_seq) return;
        }
        const total_regs: u16 = g.reserved_shift + proto.num_registers;
        if (!self.startRecording(key, total_regs)) return;
        self.rec.base_off = g.reserved_shift;
        self.rec.anchor_abs_base = self.pending_anchor_base - g.reserved_shift;
        self.rec.kind = .glue;
        self.rec.glue_avail_pops = g.pops;
        self.rec.glue_avail_pop_count = g.pop_count;
        self.rec.glue_reserved_shift = g.reserved_shift;
        self.rec.glue_pops_used = 0;
        self.rec.glue_unused_shift = 0;
        self.rec.side_src = src;
        return;
    }
    if (!self.startRecording(key, proto.num_registers)) return;
    // Doc 43 P0a: seed the anchor's absolute slab base (same as armWithPolicy).
    // Missing this left `anchor_abs_base = 0`, making the open-upvalue aliasing
    // guard fire on ALL open upvalues regardless of frame depth.
    self.rec.anchor_abs_base = self.pending_anchor_base;
    // Mark this recording a continuation so `recForPrepLink` may close it with a
    // `.link` at the inner `for_prep` (a root recording, armed via `arm`, leaves
    // this `.root` and instead LINNER-aborts there — LuaJIT's model).
    self.rec.kind = .continuation;
    // Doc 56 Phase 3: an exit-side request names its wanted exit, so the
    // commit (`finishSideTraceProvenance`) can bind it.
    self.rec.side_src = src;
}

/// Doc 89 §6.19 E3, E8: `maybeStartContinuationWithSeq` for a request at
/// framed anchor `key`. The run that asked resumed tier 0 at the anchor's
/// leaf pc in the frames it had just pushed, so the very next dispatch is
/// there. Any other place (another frame, an earlier pc) means that something
/// ran in between, and the request is dropped: a framed request never waits.
fn startFramedContinuation(self: *TraceState, key: AnchorKey, proto: *const Proto, cur_pc: u32, call_seq: ?u64) void {
    const src = self.pending_exit_src;
    const leaf_seq = self.pending_framed_seq;
    self.setPendingExitAnchor(null);
    self.pending_exit_src = null;
    const frames = self.frame_anchors.framesOf(key.pc).*;
    if (frames.leaf().proto.? != proto or frames.leaf_pc != cur_pc or call_seq != leaf_seq) {
        self.dbg("framed continuation dropped: anchor #{d} not reached", .{trace_mod.frameAnchorIndex(key.pc)});
        return;
    }
    if (self.isGated(key)) return;
    if (!self.startFramedRecording(key, &frames)) return;
    self.rec.anchor_abs_base = self.pending_anchor_base;
    self.rec.kind = .continuation;
    self.rec.side_src = src;
}

/// Doc 89 §6.19 E7, E8: ask for a recording at framed anchor `pc` of root
/// proto `proto`, whose frames the caller is about to push over root base
/// `base`, for exit `src` or (a refused entry) for none. The caller stamps the pushed
/// leaf (`stampFramedRequest`). False when refused, as `maybeArmExitSide`.
pub fn requestFramedRecording(self: *TraceState, proto: *const Proto, pc: u32, base: usize) bool {
    const key = AnchorKey{ .proto = proto, .pc = pc, .proto_id = proto.id };
    if (continuationRefusal(self, key)) |why| {
        self.dbg("framed anchor #{d}: recording refused: {s}", .{ trace_mod.frameAnchorIndex(pc), why });
        return false;
    }
    if (self.isRecordGated(key)) return false;
    self.setPendingExitAnchor(key);
    self.pending_exit_src = null;
    self.pending_anchor_base = base;
    self.exit_side_records +|= 1;
    self.dbg("framed anchor #{d}: record a sibling", .{trace_mod.frameAnchorIndex(pc)});
    return true;
}

/// Whether framed anchor `pc` of `parent`'s proto can still get another
/// trace: its refusals ask for one at `hotexit` (`Vm.refuseAtFramedAnchor`).
fn framedAnchorOpen(self: *const TraceState, parent: *const Trace, pc: u32) bool {
    const key = AnchorKey{ .proto = parent.code.anchor.proto, .pc = pc, .proto_id = parent.code.anchor.proto.id };
    return !self.recordingBarred(key) and self.countTracesAt(key) < self.config.max_traces_per_anchor;
}

/// Pin a pending framed request to the activation just pushed for it.
pub fn stampFramedRequest(self: *TraceState, leaf_call_seq: u64) void {
    const key = self.pending_exit_anchor orelse return;
    if (trace_mod.isFramedAnchor(key.pc)) self.pending_framed_seq = leaf_call_seq;
}

/// Why no continuation recording can be requested at `key` now, or null.
fn continuationRefusal(self: *const TraceState, key: AnchorKey) ?[]const u8 {
    if (self.rec.active) return "recording active";
    if (self.pending_exit_anchor != null or self.pending_replay_anchor != null) return "another recording pending";
    if (self.isGated(key)) return "anchor barred";
    if (self.countTracesAt(key) >= self.config.max_traces_per_anchor) return "anchor full";
    return null;
}

/// Doc 56 Phase 3 (§4.4 "Next firing"): request a continuation recording at
/// the resume pc `p` of wanted exit `exit_instr` of `parent`, which just
/// materialized there. Tier-0 resumes AT `p`, so the dispatch prologue's
/// `maybeStartContinuation` starts the recording on its first instruction.
/// `base` is the resuming frame's absolute slab base (R5-F1: the recorder's
/// open-upvalue alias test must never see a stale base from an unrelated
/// back-edge). Refused, returning false, while another recording or request
/// is in flight, when `p` is dispatch-gated, or when `p` already holds
/// `max_traces_per_anchor` traces (a continuation there that did not fit is
/// why we are recording a sibling). Deterministic.
///
/// The record gate at `p` does not refuse it (doc 89 review round 18). Its
/// strikes come from any recording anchored at `p`: a root recording at a
/// loop header that aborts at an inner `for_prep` (LINNER) strikes the
/// header, and says nothing about a continuation from this exit, which
/// links there. The cooldown counts tier-0 back-edges, which stop once
/// the loop runs natively, so a struck header stayed barred while the
/// exit spent its `tryside` attempts on refusals and gave up for good.
/// What bounds this exit's recordings is its own count of requests, as
/// LuaJIT bounds a side trace by `tryside` on the exit's snapshot and
/// keeps the blacklist for root starts (`lj_trace.c`, `trace_abort`).
/// Private: `requestExitSideRecording` is the one way to ask, so no
/// caller can request a recording without that count.
///
/// Doc 89 §6.19 E8: for an exit inside inlined frames `p` is its framed
/// anchor pc, `proto` the root's proto and `base` the root frame's base.
fn maybeArmExitSide(self: *TraceState, parent: *const Trace, exit_instr: u32, proto: *const Proto, p: u32, base: usize) bool {
    const key = AnchorKey{ .proto = proto, .pc = p, .proto_id = proto.id };
    if (continuationRefusal(self, key)) |why| {
        self.dbg("exit-side: trace={d} exit={d} record at pc={d} refused: {s}", .{ parent.id, exit_instr, p, why });
        return false;
    }
    self.setPendingExitAnchor(key);
    self.pending_exit_src = .{ .trace_id = parent.id, .exit_instr = exit_instr };
    // Doc 56 round 5: hand the recorder the exit frame's slab base here, at
    // the arm, rather than trusting the back-edge stash. Today they agree
    // (the direct route enters the parent at a back-edge of this same
    // frame, which stashed `st.base` just before), so this keeps the
    // contract local instead of resting on that ordering.
    self.pending_anchor_base = base;
    self.exit_side_records +|= 1;
    self.dbg("exit-side: trace={d} exit={d} record at pc={d}", .{ parent.id, exit_instr, p });
    return true;
}

/// Doc 56 Phase 3: a recording requested by wanted exit `src` just
/// committed as `child`. A `.link` continuation at the exit's resume pc
/// serves the exit from now on: bind it. So does (doc 89 Phase 8) a loop
/// root the recording closed at that pc (`exitSideTarget`). Anything else
/// cannot serve `P`, so the exit gives up.
/// Either way the caller's DONE latch follows, as for any cross-anchor side
/// trace. A no-op unless the exit is still wanted and `child` sits at its
/// resume pc (a legacy-route child of the same exit, recorded off a native
/// run, leaves the exit-side state alone).
pub fn noteExitSideCommit(self: *TraceState, parent: *Trace, exit_instr: u32, child: *const Trace) void {
    if (parent.exitSideAt(exit_instr) != .wanted) return;
    const p = parent.code.exitServePc(exit_instr) orelse return;
    if (child.code.anchor.proto != parent.code.anchor.proto or child.code.anchor.pc != p) return;
    if (exitSideTarget(parent, exit_instr, child) != null) {
        self.bindExitSide(parent, exit_instr, .commit, child);
    } else {
        parent.exit_side[exit_instr] = .gave_up;
        unpublishExitAdapter(parent, exit_instr);
        self.exit_side_giveups +|= 1;
        self.dbg("exit-side: trace={d} exit={d} gave up (child t={d} cannot serve its resume pc)", .{ parent.id, exit_instr, child.id });
        awaitExitSideRevival(self, parent, exit_instr);
    }
}

/// Dispatch-prologue hook (doc 16, Phase 2): activate a pending *prime
/// side-trace* recording the instant tier-0 reaches its anchor pc. Unlike
/// `maybeStartContinuation`, the anchor is the failed trace's OWN coherent
/// anchor (the outer header): the registers are already coherent there from the
/// productive exit, so tier-0 re-enters at the anchor with no deopt-replay and the
/// recorder's first instruction is the outer body's taken (prime) branch. Records
/// forward through the inner `for_prep`; `recForPrepLink` closes it with a `.link`
/// to the inner root (permitted because `kind == .side`). A no-op (one optional
/// read) when nothing is pending. On allocator OOM the arm is dropped.
pub fn maybeStartReplaySide(self: *TraceState, proto: *const Proto, cur_pc: u32) void {
    const key = self.pending_replay_anchor orelse return;
    if (self.rec.active) return; // never clobber an in-flight recording
    if (key.proto != proto or key.pc != cur_pc) return;
    const src = self.pending_replay_src;
    self.setPendingReplayAnchor(null);
    self.pending_replay_src = null;
    // Doc 31 D1 (review B3): final eligibility check at the actual start —
    // the request may have been gated between creation and activation.
    if (self.recordingBarred(key)) return;
    if (!self.startRecording(key, proto.num_registers)) return;
    // Doc 43 P0a: seed the anchor's absolute slab base (same as armWithPolicy).
    self.rec.anchor_abs_base = self.pending_anchor_base;
    self.rec.kind = .side;
    self.rec.side_src = src;
}

/// Drop pending `.full`-pinning arms (continuation *and* prime-side replay).
/// Used when VM execution leaves the dispatch loop before the `.full` prologue
/// can consume them (error, suspension, or frame unwind), so the VM cannot stay
/// pinned in `.full` mode behind a stale pending anchor.
pub fn clearPendingExitAnchor(self: *TraceState) void {
    // Every finished exec calls this, and almost always nothing is pending.
    // Each `*_src` is set only right after its anchor and cleared with it, so
    // both bits clear means all four fields are already null: skip the
    // stores (~20 instructions per call, doc 60 §5.6).
    const FastBit = TraceState.FastBit;
    if ((self.fast_block & (FastBit.exit_anchor | FastBit.replay_anchor)) == 0) {
        std.debug.assert(self.pending_exit_src == null and self.pending_replay_src == null);
        return;
    }
    // Doc 63 §5.9: a suspended callback's exec leaves the anchors to the code
    // that set them, which consumes or clears them once the call returns.
    if (self.suspended()) return;
    self.setPendingExitAnchor(null);
    self.pending_exit_src = null;
    self.setPendingReplayAnchor(null);
    self.pending_replay_src = null;
}

/// Pall's `trace_hotside` (lj_trace.c:798), the exit half of tiering: called
/// on EVERY taken side exit — productive or not — with the exiting trace and
/// its failing instruction index. `++count >= hotexit` wants a side trace at
/// the trace's anchor, carrying `(trace, exit)` provenance so the commit can
/// DONE-latch the exit (`SNAPCOUNT_DONE`). This replaces the old
/// zero-progress-only `countGuardFailure` charges: under Pall's model an
/// exit's hotness is a property of how often it is TAKEN, not of how little
/// the segment before it achieved — a short-but-productive segment whose
/// exit fires every entry is exactly a side-trace candidate (nsieve's scan
/// loop at small sieve sizes: prime-gap segments of 1–5 iterations, every
/// receipt below `min_useful`, the anchor gated before any hotness accrued
/// and 88% of the N=3 run stayed tier-0 with a trace available).
///
/// Deterministic: a pure function of the receipt stream and cache state.
/// Loop-done exits are excluded AT THE CALL SITES — they are productive
/// completions owned by the continuation machinery (`maybeArmContinuation`),
/// not alternate paths.
///
/// **Routing (the shape-fidelity rule).** Pall's side trace starts recording
/// AT the exit, so it captures the alternate path by construction. We cannot
/// record from an arbitrary mid-body exit, so a hot exit is routed to
/// whichever of our recorders captures the RIGHT shape:
///   * **source-branch guard** (`isSourceBranchGuardExit`) → `wants_prime_side`
///     — the doc-16 immediate replay: regs are coherent at the anchor on a
///     branch exit, tier-0 re-enters there and records THIS iteration's taken
///     branch. This is the faithful record-from-the-exit analog.
///   * **any other guard, zero-progress receipt** → `wants_side_trace` —
///     consumed at the deopt RESUME (`consumeSideTraceWantAtResume`), which
///     records the re-run of the failing iteration: again the right shape by
///     construction (this is what caught nsieve's append→overwrite flip).
///   * **any other guard, productive receipt** → count only, no want. The
///     only recorder we could offer is the next-back-edge one, which records
///     the NEXT iteration — on an alternating loop that is ~always the
///     already-traced shape, and the resulting duplicate siblings burn the
///     anchor's trace capacity and lock out the chain machinery (measured:
///     routing branch exits there collapsed nsieve's fusion entirely —
///     bridge arms 25 940 → 0, +53% wall).
///
/// **Doc 56 Phases 3–4: the exit-side route.** `route == .tier1a_direct`
/// marks a firing from the dispatcher's direct tier-1a run, whose executor
/// honours `TraceRecord.exit_side`; `.native_direct` one from its direct
/// native entry with `exit_side_native` on, where a published exit adapter
/// does the same. There, a hot attachable exit becomes wanted and owns every
/// later firing until it binds a child or gives up (`routeExitSide`); the
/// routes above never see it meanwhile. Every other caller (native bursts
/// and chains, ledger replay, `driveChain` hops) passes `.legacy` and keeps
/// today's routes.
pub fn noteTakenExit(self: *TraceState, t: *Trace, exit_instr: u32, completed: usize, route: ExitRoute) void {
    if (exit_instr >= t.exit_counts.len) return; // hand-built / fail-soft commit
    const c = &t.exit_counts[exit_instr];
    // Doc 24 D3 / doc 89 Phase 7: a budget failure is tier-0's to serve (it
    // collects), not a path the trace missed. A side trace at its resume pc
    // would fail the same budget, and a same-anchor sibling is the same
    // loop again, so its counter is latched DONE at commit (LuaJIT never
    // patches its GC exit, `lj_asm_patchexit`) and the test below drops it.
    if (std.debug.runtime_safety) std.debug.assert(!t.code.isBudgetExit(exit_instr) or c.* == Trace.EXIT_COUNT_DONE);
    if (c.* == Trace.EXIT_COUNT_DONE) return;
    // Count EVERY non-DONE taken exit (Pall: `trace_hotside` increments
    // unconditionally) — capacity must suppress ARMING only, never
    // accounting, else an anchor at cap stops accruing hotness and a later
    // eviction restarts the exit cold (codex review of 84c86bc).
    if (c.* < Trace.EXIT_COUNT_DONE - 1) c.* += 1;
    if (c.* < self.config.hotexit) return;
    // Doc 89 §6.15 item 4: an own-record exit heats on every route, a chain
    // or burst included (its record leaves the slab coherent at `P` there
    // too); only a firing that could take its adapter is an attempt.
    // A given-up exit routes nothing (`routeExitSide`), so its firings skip
    // the own-record decode: a hot one fires on every entry.
    const attempt = route != .legacy;
    if (t.exitSideAt(exit_instr) != .gave_up and (attempt or ownRecordExit(t, exit_instr)) and
        routeExitSide(self, t, exit_instr, c.*, attempt)) return;
    // Doc 58 §4.3 (review r3 finding 1): a loop's own test feeds ONLY
    // exit-side. Falling through would reach the `completed == 0` same-anchor
    // side want below, which unpatches the entry and records a pass that can
    // only end in LLEAVE. This is the one place that rule lives: the
    // dispatcher counts such exits (B2 review blocker 2 — they are how the
    // post-loop continuation warms), and chains/bursts reach here too.
    if (t.code.isOwnLoopTest(exit_instr)) return;
    // Doc 89 §6.19 E7: a refused framed anchor asks for its sibling itself
    // (`Vm.resumeAt`), so its traces use none of the want slots below.
    if (trace_mod.isFramedAnchor(t.code.anchor.pc)) return;
    // Both loop wants below record at the anchor, so they take only an exit
    // that resumes there, whose failing iteration that recording re-runs. A
    // committed exit restored its record and goes on past the anchor: a want
    // would record the next iteration, the wrong shape, or stand for good at
    // a continuation's anchor, which no back-edge reaches. Once such an exit
    // gave up, nothing is left to route: it is latched, so the firings that
    // go on for the rest of the run stop at the first test. A revival starts
    // the count again (`resetExitSide`).
    const one_shot = trace_mod.isOneShotAnchor(t.code.anchor.pc);
    if (!one_shot and !t.code.exitReplaysEntry(exit_instr)) {
        if (t.exitSideAt(exit_instr) == .gave_up) c.* = Trace.EXIT_COUNT_DONE;
        return;
    }
    // Everything below is arming-only, so it runs behind the cheapest
    // possible gates: `isSourceBranchGuardExit` (provenance decode) and
    // `countTracesAt` (an O(cache) scan) must NOT run per receipt on a
    // saturated exit — the seam profile showed exactly that (2% of nsieve
    // in this function, nearly all in the scan). Route first on the free
    // checks (want occupancy, `completed`), then decode/scan only when a
    // want could actually be set. Capacity refusals mirror the mechanisms
    // each route feeds: the prime side keeps its historical one-ramp bound
    // (`countTracesAt >= 2` — once skip + ramp coexist, arming stops and
    // never re-fires); generic siblings stop at `max_traces_per_anchor`.
    // Route on the POSITIVE branch property (source opcode is a real
    // conditional branch), mirroring `siblingHandoffEligible`'s hardening:
    // `isSourceBranchGuardExit` alone only excludes `for_loop`-sourced
    // guards, so a `for_prep`-sourced zero-trip check (nsieve t=4 ei=18)
    // was misrouted to the prime-side want, hit its 2-trace anchor cap,
    // and never accrued side-trace hotness — 304k walks/run with no way
    // to ever tier up the skip path. A zero-trip guard's alternate path
    // is NEW code (skip the loop body), i.e. generic side-trace
    // territory, not a branch alternation between existing siblings.
    // Doc 31 D1 (review B3): want PRODUCTION is gated, not just
    // consumption — creating a want also unpatches the anchor's entry
    // (`markEntryPatchesAt` below), so with a standing record gate every
    // qualifying hot exit would re-unpatch a healthy trace forever. The
    // exit counter above keeps saturating, so the first exit after the
    // cooldown re-creates the want without losing hotness.
    if (self.recordingBarred(t.code.anchor)) return;
    // Doc 44 D8 (P1a) / D12b: ONE-SHOT route (head + cont), before the
    // branch/generic routes. A one-shot guard fail is coherent at the entry
    // pc — the alternate path is a same-anchor SIBLING, so raise the
    // sibling want (an EXACT AnchorKey; the consumer matches it exactly)
    // and, decisively, do NOT `markEntryPatchesAt`: the patched pc is the
    // SOLE entry for every sibling (no virgin back-edge walk to re-arm
    // through). Consumed on the CURRENT activation by `enterPatchedTrace`
    // after the whole sibling walk declines.
    //
    // The want is ONE slot for the whole program, so a standing want blocks
    // only its own anchor. A want is consumed on a walk at its anchor; one
    // that is still standing when another anchor's exit gets hot was not
    // (its anchor got gated and unpatched in the receipt that raised it, or
    // the failing path never came back), and nothing else would ever clear
    // it. Left in place it bars every other anchor's sibling for the rest of
    // the run (binary-trees: `BottomUpTree`'s want, raised and gated in one
    // receipt, held the slot for the whole program). Displacing it loses
    // nothing: its source counter stays saturated, so the first zero exit
    // of a walk that could consume it raises it again. Same rule as
    // `fileRetContArm`.
    if (one_shot) {
        if (self.wants_head_sibling) |standing| {
            if (standing.proto == t.code.anchor.proto and standing.pc == t.code.anchor.pc) return;
        }
        if (self.countTracesAt(t.code.anchor) >= self.config.max_traces_per_anchor) return;
        if (self.wants_head_sibling) |stale|
            self.dbg("head want displaced: anchor pc={d} (src t={?})", .{ stale.pc, if (self.head_want_src) |s| s.trace_id else null });
        self.dbg("hotexit: trace id={d} exit={d} count={d} -> want HEAD sibling", .{ t.id, exit_instr, c.* });
        self.wants_head_sibling = t.code.anchor;
        self.head_want_src = .{ .trace_id = t.id, .exit_instr = exit_instr };
        return;
    }
    const branch = self.isSourceBranchGuardExit(t, exit_instr) and
        t.code.anchorCondBranch(exit_instr) != null;
    if (branch) {
        if (self.wants_prime_side != null) return;
        if (self.countTracesAt(t.code.anchor) >= 2) return;
        self.dbg("hotexit: trace id={d} exit={d} count={d} -> want PRIME side at pc={d}", .{ t.id, exit_instr, c.*, t.code.anchor.pc });
        self.wants_prime_side = t.code.anchor;
        self.prime_want_src = .{ .trace_id = t.id, .exit_instr = exit_instr };
        // Doc 20 unpatch trigger (same rationale as `wants_side_trace`):
        // prime-side arming also runs through the virgin `onBackEdge` path.
        self.markEntryPatchesAt(t.code.anchor);
    } else if (completed == 0) {
        // One slot for the whole program, so a standing want blocks only its
        // own anchor and gives way to any other: the head want's rule above.
        if (self.wants_side_trace) |standing| {
            if (standing.proto == t.code.anchor.proto and standing.pc == t.code.anchor.pc) return;
        }
        if (self.countTracesAt(t.code.anchor) >= self.config.max_traces_per_anchor) return;
        if (self.wants_side_trace) |stale|
            self.dbg("side want displaced: anchor pc={d} (src t={?})", .{ stale.pc, if (self.side_want_src) |s| s.trace_id else null });
        self.dbg("hotexit: trace id={d} exit={d} count={d} -> want side at pc={d}", .{ t.id, exit_instr, c.*, t.code.anchor.pc });
        self.wants_side_trace = t.code.anchor;
        self.side_want_src = .{ .trace_id = t.id, .exit_instr = exit_instr };
        // Doc 20 unpatch trigger: side-arming needs the virgin `onBackEdge`
        // path at this anchor next execution — mark any patch pending.
        self.markEntryPatchesAt(t.code.anchor);
    }
}

/// Who reports a taken exit to `noteTakenExit` (doc 56 Phase 3).
pub const ExitRoute = enum {
    /// Native bursts and chains, ledger replay, `driveChain` hops: today's
    /// routes only.
    legacy,
    /// The dispatcher's direct tier-1a run, which passes the trace's
    /// exit-side state to the executor.
    tier1a_direct,
    /// Doc 56 Phase 4: the dispatcher's direct native entry with
    /// `exit_side_native` on — the one native call that lets an exit take
    /// its published adapter.
    native_direct,
};

/// Doc 89 §6.15: whether exit `exit_instr` of `t` attaches at a pc its
/// firings already leave the slab coherent at, from its own committed record
/// (`trace_exit_attach.usesOwnRecord`). So it heats on every route. The memoised
/// attachability fact goes first, so a non-attachable exit pays no decode.
pub fn ownRecordExit(t: *const Trace, exit_instr: u32) bool {
    return t.exit_side.len != 0 and t.code.exitAttachable(exit_instr) and
        trace_exit_attach.usesOwnRecord(&t.code, exit_instr);
}

/// Whether exit `exit_instr` of `t` has its adapter published on a native
/// page: only then can a firing take it.
fn adapterPublished(t: *const Trace, exit_instr: u32) bool {
    return switch (t.native) {
        .compiled => |*c| c.exitSidePublished(exit_instr),
        .unattempted, .unsupported => false,
    };
}

/// Doc 89 §6.15 item 4 (correction, review round 11): an attempt is a
/// firing the exit side was offered. With the exit's adapter published,
/// that is a firing that could take it (`attempt`), and an indirect one
/// (served by the resume action) never strikes. With none published (a
/// tier-1a trace, a page without exit adapters, or a page whose adapter
/// build was refused) the resume action is the exit's only service, on
/// every route, so each run of it is the attempt. This says which firings
/// of `t`'s own-record exit, inside that service, count.
fn ownRecordStrikes(t: *const Trace, exit_instr: u32, attempt: bool) bool {
    return attempt or !adapterPublished(t, exit_instr);
}

/// Doc 56 Phases 3–4: the receipts of a direct `.exit_side` exit of `ct`
/// after `completed` whole laps (`Vm.consumeExitSide`). The firing is
/// counted first (a wanted exit may give up on it), then charged as
/// productive whatever that count did to the exit: `completed + 1`, the
/// interrupted iteration being committed forward at the exit's resume pc,
/// for selection and region work alike. Returns that charge.
pub fn exitSideDirectReceipt(self: *TraceState, ct: *Trace, exit_instr: u32, completed: usize, route: ExitRoute) usize {
    const done = completed + 1;
    noteTakenExit(self, ct, exit_instr, done, route);
    self.onSideExitReceipt(ct, done, exit_instr, done, .deferred, .entered);
    return done;
}

/// Doc 56 Phase 5: the receipt left for an unarmed exit adapter's row that
/// ended a replayed ledger (`Vm.consumeExitSideTerminal`). The replay
/// charged the row (`replayLedger`); the hot count waits for the walk to
/// end, because it can give the exit up.
pub fn exitSideTerminalReceipt(self: *TraceState, es: trace_mod.ExitSideTerminal) void {
    noteTakenExit(self, es.trace, es.exit, es.done, .native_direct);
}

/// Doc 89 §6.15 item 4 (correction, review round 11): charge one run of the
/// resume action (`Vm.routeExitSide` with `attempt` false) to own-record
/// exit `exit_instr` of `t`, when no adapter is published for it: that run
/// is the attempt (`ownRecordStrikes`), charged where the service is
/// offered, so a firing the action never reaches (a routing hop limit, a
/// burst that ends in another frame) is not charged. False when this
/// attempt gave a wanted exit up: the caller then resumes at `P` unserved,
/// as the `tryside`-th attempt does on the adapter path.
pub fn chargeResumeAttempt(self: *TraceState, t: *Trace, exit_instr: u32) bool {
    if (std.debug.runtime_safety) std.debug.assert(ownRecordExit(t, exit_instr));
    if (t.exitSideAt(exit_instr) != .wanted or adapterPublished(t, exit_instr)) return true;
    return !spendExitSideAttempt(self, t, exit_instr);
}

/// Doc 89 review round 18 (Codex): the resume action's recording request
/// for wanted exit `exit_instr` of `t` (`maybeArmExitSide`), bounded by
/// the exit's own count of them: at most `tryside` requests, then the exit
/// gives up without asking. The recording strikes no gate if it aborts,
/// so this count is its bound, and it is kept apart from the firing
/// charges on purpose. Those miss some firings that still reach here: an
/// indirect firing of an own-record exit whose adapter is published
/// (`chargeResumeAttempt`), any firing whose hot count is latched done
/// (`noteTakenExit` returns before the exit side), and an entry-replay
/// exit whose give-up count saturates below `hotexit + tryside`. A firing
/// that requests nothing moves nothing here, and neither does a request
/// that is refused (another recording in flight, the resume pc
/// dispatch-gated or full): the count bounds recordings, and a refusal
/// spent none. The exit stays `.wanted`, so a cached child at `P` that
/// fits a later firing still binds it, and the first request after the
/// gate expires or a slot frees arms (review round 18: giving up on
/// refusals stranded the exit, since a gate expiring wakes no given-up
/// one and a cached child is never offered to one; a slot freeing at `P`
/// revives it only when the retired trace statically served it,
/// `reviveExitsServedByDoomed`). False when no recording was requested.
pub fn requestExitSideRecording(self: *TraceState, t: *Trace, exit_instr: u32, proto: *const Proto, p: u32, base: usize) bool {
    if (exit_instr >= t.exit_side_budget.len) return false;
    const b = &t.exit_side_budget[exit_instr];
    const owed = b.retryOwed();
    if (!owed and b.requests >= self.config.tryside) {
        giveUpWanted(self, t, exit_instr, b.requests);
        return false;
    }
    if (!maybeArmExitSide(self, t, exit_instr, proto, p, base)) {
        // An owed retry outlives `tryside` refusals and no more, or a
        // resume pc that stays gated or full would keep the exit wanted,
        // and materializing, for good.
        if (owed) {
            b.retry_refusals -= 1;
            if (b.retry_refusals == 0) b.dropRetry();
        }
        return false;
    }
    // An owed retry stands in for the request whose recording the link
    // peel aborted, which was counted when it was made.
    if (owed) b.dropRetry() else b.requests +|= 1;
    return true;
}

/// Doc 47 increment A (doc 89 review round 20, eighth pass): the recording
/// wanted exit `src` requested ended `.link_peel`, which is the peel's
/// failure and no evidence against the exit; the anchor is memoized and the
/// exit's next request records it without a peel. Until that request arms,
/// the exit does not give up, whatever its attempts, firings or requests
/// have reached: the firing that would spend the last of them is the one
/// that asks. No count moves, so nothing is handed back that was not
/// spent. The owed retry is bounded on both of its paths
/// (`ExitSideBudget`): it outlives `tryside` refused arms
/// (`requestExitSideRecording`) and keeps `tryside` firings from giving
/// the exit up (`owedRetryOutlivesFiring`), which need not be the same
/// firings, since one can end before it asks (a chain at the resume pc
/// that leaves elsewhere) and another asks without being charged. After
/// either, nothing is owed and the exit is where any wanted exit at its
/// limits is: the owed retry keeps it wanted no longer than that. (A
/// firing no limit sees, such as an indirect one with the adapter
/// published, moves nothing, owed or not: round 18.) Once per memoized
/// anchor. Nothing happens unless the exit is still
/// wanted.
pub fn oweExitSideRetry(self: *TraceState, src: ExitKey) void {
    const t = self.traceById(src.trace_id) orelse return;
    const e = src.exit_instr;
    if (t.exitSideAt(e) != .wanted or e >= t.exit_side_budget.len) return;
    t.exit_side_budget[e].retry_refusals = self.config.tryside;
    t.exit_side_budget[e].retry_firings = self.config.tryside;
    self.dbg("exit-side: trace={d} exit={d} retry owed (link peel)", .{ t.id, e });
}

/// Whether an owed retry keeps this firing, which is at its limit, from
/// giving the exit up: `tryside` such firings, and the one after them
/// drops the retry.
fn owedRetryOutlivesFiring(b: *trace_mod.ExitSideBudget) bool {
    if (!b.retryOwed()) return false;
    if (b.retry_firings == 0) {
        b.dropRetry();
        return false;
    }
    b.retry_firings -= 1;
    return true;
}

/// Advance wanted own-record exit `exit_instr`'s attempt count and give it
/// up at `tryside`, unless a retry is owed (`oweExitSideRetry`). True when
/// it gave up.
fn spendExitSideAttempt(self: *TraceState, t: *Trace, exit_instr: u32) bool {
    if (exit_instr >= t.exit_side_budget.len) return false;
    const b = &t.exit_side_budget[exit_instr];
    b.attempts +|= 1;
    if (b.attempts < self.config.tryside or owedRetryOutlivesFiring(b)) return false;
    giveUpWanted(self, t, exit_instr, b.attempts);
    return true;
}

/// `.wanted → .gave_up` for exit `exit_instr` of `t` after `firings`.
fn giveUpWanted(self: *TraceState, t: *Trace, exit_instr: u32, firings: u8) void {
    t.exit_side[exit_instr] = .gave_up;
    unpublishExitAdapter(t, exit_instr);
    resetExitSideAttempts(t, exit_instr);
    self.exit_side_giveups +|= 1;
    self.dbg("exit-side: trace={d} exit={d} gave up after {d} firings", .{ t.id, exit_instr, firings });
    awaitExitSideRevival(self, t, exit_instr);
}

/// Doc 56 Phase 4: whether native pages carry the exit-side stub.
pub fn exitSideNative(self: *const TraceState) bool {
    return self.config.exit_side and self.config.exit_side_native;
}

/// Doc 56 Phase 4: publish exit `exit_instr`'s adapter on `t`'s native page,
/// building it the first time. False when there is no native page, the
/// feature is off, or the build was refused (counted per reason).
fn publishExitAdapter(self: *TraceState, t: *Trace, exit_instr: u32) bool {
    if (!self.exitSideNative()) return false;
    const ct = switch (t.native) {
        .compiled => |*c| c,
        .unattempted, .unsupported => return false,
    };
    const built_before = ct.exit_adapters.items.len;
    const refused = nativegen.adapter.publish(&self.registry.mcode_arena, &t.code, t.id, ct, exit_instr) catch
        nativegen.adapter.Refused{ .why = .out_of_memory };
    if (refused) |r| {
        self.exit_adapter_refusals[@backingInt(r.why)] +|= 1;
        if (r.ref) |ref| {
            self.dbg("exit-adapter: trace={d} exit={d} refused: {s} (%{d})", .{ t.id, exit_instr, @tagName(r.why), ref });
        } else {
            self.dbg("exit-adapter: trace={d} exit={d} refused: {s}", .{ t.id, exit_instr, @tagName(r.why) });
        }
        return false;
    }
    if (ct.exit_adapters.items.len != built_before) {
        self.exit_adapter_builds +|= 1;
        self.dbg("exit-adapter: trace={d} exit={d} built ({d} bytes)", .{ t.id, exit_instr, ct.exitAdapter(exit_instr).?.page.code.len });
    }
    return true;
}

/// Doc 56 Phase 4: send exit `exit_instr` of `t`'s native page back to the
/// ordinary exit (its adapter stays built until the page dies).
fn unpublishExitAdapter(t: *Trace, exit_instr: u32) void {
    switch (t.native) {
        .compiled => |*c| nativegen.adapter.unpublish(c, exit_instr),
        .unattempted, .unsupported => {},
    }
}

/// Doc 56 Phase 3: the exit-side state machine for one hot (`count >=
/// hotexit`) taken exit on a direct tier-1a run. Returns true when the
/// exit-side path owns this firing, so the routes in `noteTakenExit` must not
/// run.
///   * `.none` → `.wanted` for an attachable exit while the parent has fewer
///     than `maxside` children. The firing that crosses `hotexit` still took
///     the ordinary deopt (the executor saw `.none`); the next one
///     materializes at `P`.
///   * `.wanted` firings materialized, so they are owned even when this one
///     gives up at `hotexit + tryside` (it resumes at `P`; the next firing
///     sees `.gave_up`, deopts ordinarily and reaches today's routes).
///   * `.gave_up` returns to today's routes for good.
/// `.attached` exits are DONE-latched and never reach here.
/// Deterministic: a pure function of the receipt stream.
///
/// Doc 56 Phase 4: the state is the trace's, shared by both tiers, and a
/// native page mirrors it in its exit-side cells: `.none → .wanted` first
/// publishes the exit's adapter (a refused build gives up at once, so a
/// wanted exit's native firings always materialize), `.wanted → .gave_up`
/// unpublishes it. A page compiled later publishes its wanted and attached
/// exits in `nativeFor`.
///
/// Doc 89 §6.15 item 4: an own-record exit (`ownRecordExit`) reaches here
/// from every route and gives up on ATTEMPTS, counted in
/// `exit_side_budget`, never on firings. An attempt is a firing the exit
/// side was offered: with the exit's adapter published, a firing that could
/// take it (`attempt`), so an indirect firing (a chain or burst, where no
/// adapter runs) never strikes; with none published, each run of the
/// resume action, charged by `chargeResumeAttempt` (review round 11).
fn routeExitSide(self: *TraceState, t: *Trace, exit_instr: u32, count: u8, attempt: bool) bool {
    if (!self.config.exit_side or exit_instr >= t.exit_side.len) return false;
    const s = &t.exit_side[exit_instr];
    switch (s.*) {
        .gave_up => return false,
        .attached => return true,
        .wanted => {
            // An own-record exit's attempt is a firing that could take its
            // adapter; without one published, the resume action charges
            // its own runs instead (`chargeResumeAttempt`).
            if (ownRecordExit(t, exit_instr)) {
                if (attempt) _ = spendExitSideAttempt(self, t, exit_instr);
            } else if (count >= self.config.hotexit +| self.config.tryside and
                !(exit_instr < t.exit_side_budget.len and owedRetryOutlivesFiring(&t.exit_side_budget[exit_instr])))
            {
                giveUpWanted(self, t, exit_instr, count);
            }
            return true;
        },
        .none => {
            if (t.side_children >= self.config.maxside) return false;
            if (!t.code.exitAttachable(exit_instr)) return false;
            // §4.8.3 R1: an exit whose ordinary cell is armed is served
            // natively already; its stub takes that arm first, so wanting
            // it would record nothing the arm does not run.
            if (ordinaryArmLive(self, t, exit_instr)) return false;
            // Before the adapter, which names the anchor in its metadata.
            if (!internExitAnchor(self, t, exit_instr)) {
                s.* = .gave_up;
                self.exit_side_giveups +|= 1;
                self.dbg("exit-side: trace={d} exit={d} gave up (no framed anchor)", .{ t.id, exit_instr });
                return false;
            }
            if (self.exitSideNative() and t.native == .compiled and !publishExitAdapter(self, t, exit_instr)) {
                s.* = .gave_up;
                self.exit_side_giveups +|= 1;
                self.dbg("exit-side: trace={d} exit={d} gave up (no native adapter)", .{ t.id, exit_instr });
                return false;
            }
            s.* = .wanted;
            self.exit_side_wants +|= 1;
            self.dbg("exit-side: trace={d} exit={d} wanted (resume pc={d})", .{ t.id, exit_instr, t.code.exitResumePc(exit_instr).? });
            return true;
        },
    }
}

/// Doc 89 §6.19 E1: name the anchor the children of attachable exit
/// `exit_instr` of `t` are found by, before the exit becomes wanted. An exit
/// in the root's frame has one already (its resume pc). False when an exit
/// inside inlined frames cannot get one: no recording could start there
/// (`EntryFrames.fitsSlots`), the table is full, or an OOM left the exit
/// facts unbuilt.
fn internExitAnchor(self: *TraceState, t: *Trace, exit_instr: u32) bool {
    if (t.code.exitServePc(exit_instr) != null) return true;
    if (!t.code.exitIsFramed(exit_instr)) return false;
    const rec = t.code.exit_snapshots[t.code.exitSideSnapIdx(exit_instr).? - 1];
    const frames: trace_mod.EntryFrames = .ofRecord(rec, t.code.exit_frames);
    if (!frames.fitsSlots()) return false;
    const pc = self.frame_anchors.intern(self.gpa, t.code.anchor.proto.id, &frames) orelse return false;
    t.code.exit_facts[exit_instr].frame_anchor = @intCast(trace_mod.frameAnchorIndex(pc) + 1);
    self.dbg("exit-side: trace={d} exit={d} framed anchor #{d}: p{d} pc={d} depth={d}", .{
        t.id, exit_instr, trace_mod.frameAnchorIndex(pc), frames.leaf().proto_id, frames.leaf_pc, frames.len,
    });
    return true;
}

/// Doc 56 §4.8.3 R1: whether exit `exit_instr`'s ORDINARY cell on `t`'s
/// native page holds a live arm (anything but the shared exit) — the same
/// test the exit-side stub makes before its adapter branch. False without a
/// native page.
pub fn ordinaryArmLive(self: *const TraceState, t: *const Trace, exit_instr: u32) bool {
    const ct = switch (t.native) {
        .compiled => |*c| c,
        .unattempted, .unsupported => return false,
    };
    if (exit_instr >= ct.slots.len) return false;
    const shared_exit = self.registry.mcode_arena.trampoline_exit orelse 0;
    return ct.slots[exit_instr] != shared_exit;
}

/// Doc 56 Phase 3: bind wanted exit `src` of `parent` to a child now serving
/// it (a continuation at its resume pc, found by a chain or just committed
/// from its recording): mark it attached, DONE-latch its counter (LuaJIT's
/// `SNAPCOUNT_DONE`) and count the child against `maxside`. A no-op unless
/// the exit is wanted. Records `child`'s entry as the exit's bound target
/// (doc 64 step 3, `setExitSideEntry`).
pub fn bindExitSide(self: *TraceState, parent: *Trace, exit_instr: u32, via: ExitSideBind, child: *const Trace) void {
    if (exit_instr >= parent.exit_side.len) return;
    const s = &parent.exit_side[exit_instr];
    if (s.* != .wanted) return;
    s.* = .attached;
    if (exit_instr < parent.exit_counts.len) parent.exit_counts[exit_instr] = Trace.EXIT_COUNT_DONE;
    resetExitSideAttempts(parent, exit_instr);
    parent.side_children +|= 1;
    self.exit_side_binds +|= 1;
    if (via == .chain) self.exit_side_chain_binds +|= 1;
    self.dbg("exit-side: trace={d} exit={d} attached by {s} (children={d})", .{ parent.id, exit_instr, @tagName(via), parent.side_children });
    setExitSideEntry(self, parent, exit_instr, child);
}

/// Doc 64 §10 step 3: record that attached exit `exit_instr` of `parent` is
/// now served by `child` (null: by nothing, e.g. it gave up). The region
/// topology's successor for the exit is this entry
/// (`resolveSuccessorAnchor`), so a change requests a rebuild at the next
/// post-walk drain tail (`drainPendingRegionRebuild`) — never mid-walk.
/// A continuation and a root behind the same marker enter at different
/// anchors; which one serves an exit depends on its slab types, so only
/// the binding knows. Deterministic: binding events only.
pub fn setExitSideEntry(self: *TraceState, parent: *Trace, exit_instr: u32, child: ?*const Trace) void {
    if (exit_instr >= parent.exit_side_entry.len) return;
    const entry: u32 = if (child) |c|
        (exitSideTarget(parent, exit_instr, c) orelse return).entry_pc
    else
        Trace.NO_EXIT_SIDE_ENTRY;
    const slot = &parent.exit_side_entry[exit_instr];
    if (slot.* == entry) return;
    self.dbg("exit-side: trace={d} exit={d} bound entry {d} -> {d}", .{ parent.id, exit_instr, slot.*, entry });
    // Unbound, the topology falls back to `P` itself, so a continuation
    // binding (entry `P`) or its loss changes no successor: no rebuild.
    const p = parent.code.exitServePc(exit_instr) orelse return;
    const before = if (slot.* == Trace.NO_EXIT_SIDE_ENTRY) p else slot.*;
    const after = if (entry == Trace.NO_EXIT_SIDE_ENTRY) p else entry;
    slot.* = entry;
    if (before != after) self.pending_region_rebuild = true;
}

/// Doc 56 Phase 3: how a wanted exit found its child — a chain into a
/// continuation already at `P`, the commit of the recording it armed, or
/// (doc 64 step 3) the loop root behind the `.loop` marker at `P`.
pub const ExitSideBind = enum { chain, commit, root };

/// Doc 56 Phase 5 (LuaJIT's `lj_asm_patchexit` at side-trace commit): point
/// attached exit `exit_instr`'s adapter straight at the continuation that
/// serves its resume pc `p`, so the next firing runs the child natively
/// instead of returning to the runtime. Called after a chain into the
/// continuation `child` at the exit's resume pc ran to its `.link`.
/// §4.8.3 R2 (G1): the target is the continuation that LINKED, not the
/// canonical pick at `P` (`resolveLoopDoneCont`, which ranks by hit count
/// and id and knows nothing of entry types): at bit-reverse's zero-trip
/// exit the canonical pick is the float twin, which refuses the exit's int
/// `k`. The exit's snapshot types are fixed by the parent's IR, so the
/// child that linked once keeps fitting. Every shape gate lives in `arm`.
/// An identical re-arm is a no-op in the registry.
pub fn armExitSide(self: *TraceState, parent: *Trace, exit_instr: u32, child: *Trace, safe_to_arm: bool) void {
    if (!safe_to_arm) return;
    if (parent.exitSideAt(exit_instr) != .attached) return;
    // `arm`'s `stubEnterable` never compiles. A bound child may have no
    // other way in: a glue trace, or (doc 89 Phase 8) a loop root the
    // exit-side recording closed at a `for_loop` back-edge, which no
    // dispatcher entry ever reaches. Compile it here, as the chain walk
    // does for the continuations it enters.
    _ = self.nativeFor(child) orelse return;
    if (child.code.isGlue()) {
        for (self.registry.native_physical.armedLinks()) |l| {
            if (l.parent == parent and l.slot_index == exit_instr and l.kind == .exit_side) {
                if (l.child == child) return;
                if (l.child.code.isGlue()) {
                    if (glueCallerReaches(self, child, l.child)) break;
                    _ = armGlueCallerChain(self, l.child, child);
                    return;
                }
            }
        }
    }
    const armed = self.armNativeLink(parent, exit_instr, child, .exit_side) catch false;
    if (armed) {
        self.exit_side_arms +|= 1;
        if (child.code.isGlue()) self.glue_stats.arms +|= 1;
        setExitSideEntry(self, parent, exit_instr, child);
    }
    self.dbg("exit-side: trace={d} exit={d} arm -> child={d} at pc={d}: {s}", .{ parent.id, exit_instr, child.id, child.code.anchor.pc, if (armed) "armed" else "refused" });
}

/// Doc 64 §10 step 3 (3b): where an exit-side exit enters the child that
/// serves it. The adapter always leaves the slab coherent at the exit's
/// resume pc `P` (`resume_pc`, the exit's `exitServePc`, so a framed anchor's
/// pc for an exit inside inlined frames); the child is entered at its own anchor
/// (`entry_pc`). The two differ only for a loop root behind a `.loop`
/// marker at `P`: the marker writes nothing, so the slab coherent at `P`
/// is coherent at the header too — the same entry tier-0's patched marker
/// makes. Arming, replay, promotion and topology all read this one
/// description.
pub const ExitSideTarget = struct { resume_pc: u32, entry_pc: u32 };

/// Doc 64 §10 step 3: can `child` serve exit `exit_instr` of `parent`, and
/// where does it enter? Three shapes:
///  - a `.link` continuation anchored at `P` (doc 56), entered at `P`;
///  - a loop root (`.loop` terminal) at the header of the `.loop` marker at
///    `P`, entered at the header;
///  - doc 89 Phase 8: a loop root anchored AT `P`, entered at `P`. A
///    committed continuation's exit can resume at a numeric `for`'s
///    back-edge (nsieve's "next i is composite" exit resumes at the outer
///    `for_loop`), and the exit-side recording there closes a loop at that
///    pc. Its entry contract is the slab coherent at its anchor, which is
///    exactly what the exit leaves.
/// A root is never `parent`'s own anchor (that is a sibling, not a child),
/// never peeled (its entry guards are the types of its run-once iteration,
/// doc 56 review finding 5), never precise. Null otherwise. Static: the
/// caller checks entry types and enterability. Doc 89 §6.19: for an exit
/// inside inlined frames `P` is a framed anchor, where only the first shape
/// exists.
pub fn exitSideTarget(parent: *const Trace, exit_instr: u32, child: *const Trace) ?ExitSideTarget {
    const proto = parent.code.anchor.proto;
    if (child.code.anchor.proto != proto) return null;
    const p = parent.code.exitServePc(exit_instr) orelse return null;
    const n = child.code.instrs.len;
    if (n == 0) return null;
    if (child.code.anchor.pc == p and child.code.instrs[n - 1].op == .link)
        return .{ .resume_pc = p, .entry_pc = p };
    const h = if (child.code.anchor.pc == p) p else markerHeaderAt(proto, p) orelse return null;
    if (child.code.anchor.pc != h or h == parent.code.anchor.pc) return null;
    // Doc 89 Phase 4b: a committed root serves the route too (its entry
    // contract is the anchor's); an `inline_effects` one never links.
    if (child.code.instrs[n - 1].op != .loop or child.code.peeled or child.code.inline_effects) return null;
    return .{ .resume_pc = p, .entry_pc = h };
}

/// The header of the `.loop` marker at `pc`, or null when `pc` holds no
/// marker (doc 58: `while`/`repeat` bodies start behind one).
fn markerHeaderAt(proto: *const Proto, pc: u32) ?u32 {
    if (pc >= proto.code.len or proto.code[pc].op != .loop) return null;
    return bytecode.loopHeaderOf(proto.code[pc], pc);
}

/// Doc 64 §10 step 3 (3b with 3a's runtime path): a routed firing of exit
/// `exit_instr` of `parent`, materialized at its resume pc `P`, finds a
/// loop root behind the `.loop` marker at `P`, or (doc 89 Phase 8)
/// anchored at `P` itself, whose entry types the slab already satisfies.
/// Among such roots the pick is `nextTraceExcluding`'s: most hits, then
/// lowest id. Every sibling at the header is a candidate (doc 89 §6.15
/// item 8, round 14): the most-hit one not fitting does not mean none
/// does. The root is offered BEFORE any continuation at `P` (Codex, doc 64
/// §9): a composite at `P` can mutate the slab before a later candidate
/// runs. A `.link` continuation at `P` is the chain's to run, not a root.
/// Null when no root fits; the caller then walks the continuations at `P`
/// as before.
pub fn exitSideRootServes(self: *const TraceState, parent: *const Trace, exit_instr: u32, regs: RegWindow) ?*Trace {
    const proto = parent.code.anchor.proto;
    const p = parent.code.exitServePc(exit_instr) orelse return null;
    const h = markerHeaderAt(proto, p) orelse p;
    var best: ?*Trace = null;
    var it = self.registry.tracesAt(.{ .proto = proto, .pc = h, .proto_id = proto.id });
    while (it.next()) |t| {
        if (t.code.instrs.len == 0 or t.code.instrs[t.code.instrs.len - 1].op != .loop) continue;
        if (best) |b| {
            if (t.hit_count < b.hit_count or (t.hit_count == b.hit_count and t.id > b.id)) continue;
        }
        if (exitSideTarget(parent, exit_instr, t) == null) continue;
        if (!trace_recorder.entryGuardsMatch(t.code.entry_guards, regs)) continue;
        best = t;
    }
    return best;
}

/// Doc 64 §10 step 2: how an exit-side chain at `P` ended.
pub const ChainOutcome = enum {
    /// A continuation ran to its `.link` (`ChainResult.linked_trace`).
    served,
    /// The chain's last candidate deopted at the exit of a loop that
    /// encloses `P` (`chainEndsEnclosingLoop`): the guest left that loop.
    /// Not proof the continuation fits (its iteration is replayed by
    /// tier-0), and not evidence that it does not.
    natural_stop,
    /// Anything else: no candidate, a refusal, or a deopt that is not a
    /// loop exit.
    misfit,
};

/// Doc 64 §10 step 2: classify the chain `driveChain` ran for exit
/// `exit_instr` of `parent` (null when no candidate ran).
pub fn exitSideChainOutcome(self: *const TraceState, parent: *const Trace, exit_instr: u32, chained: ?trace_mod.ChainResult) ChainOutcome {
    const c = chained orelse return .misfit;
    if (c.linked_trace != null or c.glue_exit != null or c.committed_progress != null) return .served;
    const term = c.terminal orelse {
        self.dbg("exit-side outcome: trace={d} exit={d} misfit (no single-candidate terminal)", .{ parent.id, exit_instr });
        return .misfit;
    };
    const t = self.traceById(term.trace_id) orelse return .misfit;
    const natural = chainEndsEnclosingLoop(parent, exit_instr, t, term.exit_instr);
    self.dbg("exit-side outcome: trace={d} exit={d} terminal t={d} e={d} for_done={} own_test={} -> {s}", .{
        parent.id,                                         exit_instr,                            t.id,                                      term.exit_instr,
        t.code.isNumericForLoopDoneGuard(term.exit_instr), t.code.isOwnLoopTest(term.exit_instr), if (natural) "natural_stop" else "misfit",
    });
    return if (natural) .natural_stop else .misfit;
}

/// Doc 64 §10 step 2: does exit `e` of `t` leave a loop that encloses the
/// resume pc `P` of `parent`'s exit `exit_instr`? Two exits qualify, both at
/// inline depth 0 in `parent`'s own proto:
///  - a numeric-`for` loop-done guard (`isNumericForLoopDoneGuard`: a
///    `guard_true` on the `for_loop` test, which fails exactly when the
///    loop ends), for the loop whose back-edge is that `for_loop`;
///  - the test of `t`'s own loop (`isOwnLoopTest`) when the direction it
///    fails into, `resumeOf`, lies outside that loop. An unrolled copy and
///    a recorded loop exit (whose failure STAYS in the loop) do not.
/// `P` must lie inside the loop's static extent (`loopExtentFor`). A
/// guard of any other loop, or of an inlined callee's, is a misfit.
pub fn chainEndsEnclosingLoop(parent: *const Trace, exit_instr: u32, t: *const Trace, e: u32) bool {
    const proto = parent.code.anchor.proto;
    if (t.code.anchor.proto != proto) return false;
    // Inside inlined frames, `P`'s place in this proto is where the
    // outermost call returns (doc 89 §6.19 E1).
    const frames = trace_exit_attach.exitFrames(&parent.code, exit_instr);
    const p = if (frames.len != 0) frames[0].caller_pc else parent.code.exitResumePc(exit_instr) orelse return false;
    if (e >= t.code.instrs.len) return false;
    const header: u32 = blk: {
        if (t.code.isNumericForLoopDoneGuard(e)) {
            const src = t.code.anchorSourcePc(e) orelse return false;
            break :blk bytecode.loopHeaderOf(proto.code[src], src) orelse return false;
        }
        if (t.code.isOwnLoopTest(e)) {
            const h = t.code.anchor.pc;
            const ext = bytecode.loopExtentFor(proto, h) orelse return false;
            const q = switch (@import("trace_exit_attach.zig").resumeOf(&t.code, e)) {
                .pc => |q| q,
                .refused => return false,
            };
            if (q >= ext.start and q <= ext.end) return false; // fails back into the loop
            break :blk h;
        }
        return false;
    };
    const ext = bytecode.loopExtentFor(proto, header) orelse return false;
    return p >= ext.start and p <= ext.end;
}

/// Doc 56 §4.8.3 R4 (G4), doc 64 §10 step 2: account one routed firing of
/// exit `exit_instr` by how its chain at the resume pc ended. Only ATTACHED
/// exits count (a wanted exit has its own `hotexit + tryside` bound). A
/// served chain resets the miss count; a natural stop leaves it alone (2b:
/// the guest left an enclosing loop, which says nothing either way about
/// the fit); a misfit counts. `tryside` consecutive misfits mean no
/// continuation at `P` fits what this exit brings — nsieve's init-loop exit
/// bound a child recorded while the array grew, whose own `guard_append`
/// then fails at its first instruction on every later call — so the exit
/// gives up: its exit-side arm is disarmed, the adapter unpublished, the
/// state set to `.gave_up`, and its DONE latch cleared so today's routes see
/// it again once it re-heats. Deterministic: a pure function of receipts.
///
/// Doc 89 §6.15 item 4: `attempt` is the firing's origin. An own-record
/// exit's firing from a chain or burst (`!attempt`) is routed too, and its
/// misfit does not strike while the exit's adapter is published: only a
/// firing that could take it does. With none published, every misfit
/// strikes (`ownRecordStrikes`, review round 11).
pub fn noteExitSideChain(self: *TraceState, parent: *Trace, exit_instr: u32, outcome: ChainOutcome, attempt: bool) void {
    if (parent.exitSideAt(exit_instr) != .attached) return;
    if (exit_instr >= parent.exit_side_misses.len) return;
    const m = &parent.exit_side_misses[exit_instr];
    switch (outcome) {
        .served => {
            m.* = 0;
            return;
        },
        .natural_stop => {
            self.exit_side_natural_stops +|= 1;
            return;
        },
        .misfit => {},
    }
    if (!ownRecordStrikes(parent, exit_instr, attempt) and ownRecordExit(parent, exit_instr)) return;
    // Doc 89 §6.19 E7: a misfit at a framed anchor is a refusal there, and
    // enough of them record the sibling that fits. Striking first would give
    // the exit up before that. Once the anchor takes no more traces, the
    // misfits count as everywhere else.
    if (parent.code.exitIsFramed(exit_instr) and framedAnchorOpen(self, parent, parent.code.exitServePc(exit_instr).?)) return;
    m.* +|= 1;
    if (m.* < self.config.tryside) return;
    for (self.registry.native_physical.armedLinks(), 0..) |l, i| {
        if (l.kind != .exit_side or l.parent != parent or l.slot_index != exit_instr) continue;
        self.disarmLinkAt(i);
        self.exit_side_disarms +|= 1;
        break;
    }
    unpublishExitAdapter(parent, exit_instr);
    parent.exit_side[exit_instr] = .gave_up;
    setExitSideEntry(self, parent, exit_instr, null);
    m.* = 0;
    if (exit_instr < parent.exit_counts.len) parent.exit_counts[exit_instr] = 0;
    resetExitSideAttempts(parent, exit_instr);
    self.exit_side_giveups +|= 1;
    self.exit_side_miss_giveups +|= 1;
    self.dbg("exit-side: trace={d} exit={d} gave up after {d} unlinked chains", .{ parent.id, exit_instr, self.config.tryside });
    awaitExitSideRevival(self, parent, exit_instr);
}

/// Doc 64 §10 step 2 (2d): file given-up exit `exit_instr` of `parent` under
/// its resume point, so the next continuation committed there gets one more
/// chance (`reviveExitSideAt`). Fail-soft: on OOM the give-up is final, as
/// before 2d.
fn awaitExitSideRevival(self: *TraceState, parent: *const Trace, exit_instr: u32) void {
    const p = parent.code.exitServePc(exit_instr) orelse return;
    self.exit_side_waiting.append(self.gpa, .{
        .proto_id = parent.code.anchor.proto.id,
        .pc = p,
        .exit = .{ .trace_id = parent.id, .exit_instr = exit_instr },
    }) catch {};
}

/// Doc 64 2d: return given-up exit `e` of `parent` to `.none` so it
/// re-heats through `hotexit` like a fresh exit. The counter restarts even
/// when DONE-latched: a give-up at commit (`noteExitSideCommit`, the
/// recording at `P` was not a `.link` continuation) always latches DONE, so
/// keeping the latch made every such revival a no-op — the exit stayed
/// `.none` at DONE, never counted again and never routed to the root that
/// revived it (scimark-fft with committed exits: a peeled root at the
/// header, a loop at the marker, then the real root; 61k unlinked exits).
/// The latch's job — never record from this exit again — is kept by the
/// revival's own bound: one revival per commit that can serve the exit.
fn reviveExitSide(self: *TraceState, parent: *Trace, e: u32) void {
    resetExitSide(parent, e);
    self.exit_side_revivals +|= 1;
}

/// Return exit `e` of `parent` to a fresh `.none`: its miss, hotness and
/// attempt counts restart (the DONE latch included).
fn resetExitSide(parent: *Trace, e: u32) void {
    parent.exit_side[e] = .none;
    if (e < parent.exit_side_misses.len) parent.exit_side_misses[e] = 0;
    if (e < parent.exit_counts.len) parent.exit_counts[e] = 0;
    resetExitSideAttempts(parent, e);
}

/// Doc 89 §6.15 item 9 (replacement at `P`): `removeTraces`' logical step.
/// Every exit of a surviving trace, glue seeds aside, that is `.attached`,
/// or `.gave_up` and waiting, and whose resume point a doomed trace served
/// (`doomedServesExit`) returns to `.none`: it re-heats, and its first
/// wanted firing chains into a continuation at `P` or records one there.
/// LuaJIT never strands an exit this way (a side trace dies with its root);
/// this is its `trace_unpatch` for a single retired server. A surviving
/// trace that also fits `P` does not keep the exit attached: the test is
/// static, so it cannot tell the server from a twin of other entry types,
/// and a twin that fits re-binds through the chain. The exit's arm, proofs
/// and sets go with the batch teardown (`orphanedExitSide`); unpublishing
/// the adapter here sends its firings to the restore until then. The entry
/// is cleared directly: `setExitSideEntry`'s region-rebuild request could
/// run before a suspended batch's teardown, and the batch rebuilds the
/// regions itself. `side_children` keeps counting the retired child, so
/// `maxside` bounds the re-binds too. Deterministic: the batch, the anchor
/// index and the exit states, never the armed links.
/// Cost: O(D) when no doomed trace serves exits, else
/// O(T + Σ IR(parents) + (A + W)·k), k the traces at an anchor.
fn reviveExitsServedByDoomed(self: *TraceState, doomed: []const *Trace) void {
    const work = self.registry.retire_work.getPtr(.exit_side);
    work.* += doomed.len;
    for (doomed) |d| {
        if (servesExits(d)) break;
    } else return;
    for (self.registry.cache.items) |parent| {
        work.* += 1;
        if (parent.doomed or parent.side_children == 0) continue;
        for (parent.exit_side, 0..) |s, i| {
            work.* += 1;
            if (s != .attached) continue;
            const e: u32 = @intCast(i);
            if (parent.code.isGlueSeed(e) or !doomedServesExit(self, parent, e)) continue;
            reviveRetiredServer(self, parent, e);
        }
    }
    var i: usize = 0;
    while (i < self.exit_side_waiting.items.len) {
        work.* += 1;
        const w = self.exit_side_waiting.items[i];
        const parent = self.traceById(w.exit.trace_id) orelse {
            i += 1;
            continue;
        };
        const e = w.exit.exit_instr;
        if (parent.doomed or parent.exitSideAt(e) != .gave_up or parent.code.isGlueSeed(e) or
            !doomedServesExit(self, parent, e))
        {
            i += 1;
            continue;
        }
        _ = self.exit_side_waiting.swapRemove(i);
        reviveRetiredServer(self, parent, e);
    }
}

/// Whether a doomed trace at exit `e`'s resume pc `P`, or at the header
/// behind the `.loop` marker at `P`, can serve it (`exitSideTarget`). The
/// doomed traces are still in the anchor index during the logical step.
fn doomedServesExit(self: *TraceState, parent: *const Trace, e: u32) bool {
    const proto = parent.code.anchor.proto;
    const p = parent.code.exitServePc(e) orelse return false;
    if (doomedServerAt(self, parent, e, p)) return true;
    const h = markerHeaderAt(proto, p) orelse return false;
    return h != p and doomedServerAt(self, parent, e, h);
}

fn doomedServerAt(self: *TraceState, parent: *const Trace, e: u32, pc: u32) bool {
    const proto = parent.code.anchor.proto;
    const work = self.registry.retire_work.getPtr(.exit_side);
    var it = self.registry.tracesAt(.{ .proto = proto, .pc = pc, .proto_id = proto.id });
    while (it.next()) |t| {
        work.* += 1;
        if (t.doomed and exitSideTarget(parent, e, t) != null) return true;
    }
    return false;
}

fn reviveRetiredServer(self: *TraceState, parent: *Trace, e: u32) void {
    unpublishExitAdapter(parent, e);
    if (e < parent.exit_side_entry.len) parent.exit_side_entry[e] = Trace.NO_EXIT_SIDE_ENTRY;
    resetExitSide(parent, e);
    self.exit_side_retire_revivals +|= 1;
    self.dbg("exit-side: trace={d} exit={d} revived: a trace serving its resume pc retired", .{ parent.id, e });
}

/// Doc 89 §6.15 item 4: clear exit `e`'s attempt and request counts,
/// wherever its `exit_counts` and `exit_side_misses` restart.
fn resetExitSideAttempts(t: *Trace, e: u32) void {
    if (e < t.exit_side_budget.len) t.exit_side_budget[e] = .{};
}

/// Whether a just-committed `t` can serve exits at all: a `.link`
/// continuation or a `.loop` root. Which exits it serves is
/// `exitSideTarget`'s to say, per exit: a continuation at its anchor, a
/// root behind the `.loop` marker in front of its header (doc 64 step 3),
/// or (doc 89 §6.15) a root anchored AT the exit's resume pc.
fn servesExits(t: *const Trace) bool {
    const n = t.code.instrs.len;
    if (n == 0) return false;
    return switch (t.code.instrs[n - 1].op) {
        .link, .loop => true,
        else => false,
    };
}

/// Doc 64 §10 steps 2–3 (2d, Codex's form): `t` just committed and can
/// serve exits (`servesExits`); each exit's resume pc `P` is matched by
/// `exitSideTarget`.
///  - Every given-up exit waiting at `P` that `t` fits (`exitSideTarget`)
///    returns to `.none` — new evidence that a child can now serve it — and
///    re-heats through `hotexit` like a fresh exit. Each such entry is
///    consumed, so a revived exit that gives up again waits for the NEXT
///    commit at its `P`: revivals are bounded by commits, never periodic.
///    Entries whose trace is gone are dropped on the way.
///  - When `t` is a loop root (step 3), every attached exit at `P` still
///    armed to a continuation there (a composite recorded before the root
///    existed, doc 64 §3 P3) is disarmed, so its next firing routes, finds
///    the root first (`exitSideRootServes`) and arms to it. The exit stays
///    attached; only its target changes.
/// Deterministic: commit order and receipt contents only.
/// Doc 87 Phase 5a: wake any `.gave_up` exit-side entries waiting at `anchor`
/// when a downstream target loop that a glue recording was waiting on commits.
pub fn reviveExitSideForAnchor(self: *TraceState, anchor: AnchorKey) void {
    var i: usize = 0;
    while (i < self.exit_side_waiting.items.len) {
        const w = self.exit_side_waiting.items[i];
        const parent = self.traceById(w.exit.trace_id) orelse {
            _ = self.exit_side_waiting.swapRemove(i);
            continue;
        };
        const e = w.exit.exit_instr;
        if (w.proto_id != anchor.proto_id or w.pc != anchor.pc) {
            i += 1;
            continue;
        }
        const gave_up = parent.exitSideAt(e) == .gave_up;
        // An ordinary arm serves this exit for now. Keep its waiter so a
        // later commit can revive it if that arm has since been disarmed.
        if (gave_up and ordinaryArmLive(self, parent, e)) {
            i += 1;
            continue;
        }
        _ = self.exit_side_waiting.swapRemove(i);
        if (!gave_up) continue;
        reviveExitSide(self, parent, e);
        self.dbg("exit-side: trace={d} exit={d} revived by glue target commit at pc={d}", .{ parent.id, e, anchor.pc });
    }
}

pub fn reviveExitSideAt(self: *TraceState, t: *const Trace) void {
    if (!servesExits(t)) return;
    const proto_id = t.code.anchor.proto.id;
    var i: usize = 0;
    while (i < self.exit_side_waiting.items.len) {
        const w = self.exit_side_waiting.items[i];
        const parent = self.traceById(w.exit.trace_id) orelse {
            _ = self.exit_side_waiting.swapRemove(i);
            continue;
        };
        const e = w.exit.exit_instr;
        // `exitSideTarget` checks the exit's resume pc itself, so a root
        // serves exits waiting at its marker and at its raw header alike.
        if (w.proto_id != proto_id or exitSideTarget(parent, e, t) == null) {
            i += 1;
            continue;
        }
        const gave_up = parent.exitSideAt(e) == .gave_up;
        // An ordinary arm serves this exit for now. Keep its waiter so a
        // later commit can revive it if that arm has since been disarmed.
        if (gave_up and ordinaryArmLive(self, parent, e)) {
            i += 1;
            continue;
        }
        _ = self.exit_side_waiting.swapRemove(i);
        if (!gave_up) continue;
        reviveExitSide(self, parent, e);
        self.dbg("exit-side: trace={d} exit={d} revived by t={d} at pc={d}", .{ parent.id, e, t.id, w.pc });
    }
    // Only a root retargets: a continuation does not displace another. The
    // anchor alone cannot tell them apart (a root anchored AT `P`, §6.15).
    if (t.code.instrs[t.code.instrs.len - 1].op != .loop) return;
    var k: usize = 0;
    while (k < self.registry.native_physical.armedLinks().len) {
        const l = self.registry.native_physical.armedLinks()[k];
        // Retarget only an exit armed to a `.link` continuation at its own
        // resume pc, never one armed to another root.
        if (l.kind != .exit_side or l.child == t or !isLinkContinuation(l.child) or
            l.parent.code.exitServePc(l.slot_index) != l.child.code.anchor.pc or
            exitSideTarget(l.parent, l.slot_index, t) == null)
        {
            k += 1;
            continue;
        }
        self.dbg("exit-side: trace={d} exit={d} disarm (child={d}) for root t={d}", .{ l.parent.id, l.slot_index, l.child.id, t.id });
        self.disarmLinkAt(k); // swapRemove: re-test index k
        self.exit_side_root_retargets +|= 1;
    }
}

fn isLinkContinuation(t: *const Trace) bool {
    const n = t.code.instrs.len;
    return n != 0 and t.code.instrs[n - 1].op == .link;
}

/// Doc 56 Phase 5: apply the disarm a replayed child prologue failure
/// requested (`pending_exit_side_disarm`), after the walk. Called from the
/// common settlement funnel of every ledger driver.
pub fn drainPendingExitSideDisarm(self: *TraceState) void {
    const key = self.pending_exit_side_disarm orelse return;
    self.pending_exit_side_disarm = null;
    for (self.registry.native_physical.armedLinks(), 0..) |l, i| {
        if (l.kind != .exit_side or l.parent.id != key.trace_id or l.slot_index != key.exit_instr) continue;
        self.dbg("exit-side: trace={d} exit={d} disarm (child={d} refused its entry)", .{ key.trace_id, key.exit_instr, l.child.id });
        self.disarmLinkAt(i);
        self.exit_side_disarms +|= 1;
        return;
    }
}

/// Doc 44 D8 (P1a): a head trace at `anchor` completed terminally. If a
/// head-sibling want is standing for this anchor, retire it: clear the want
/// and DONE-latch the raising `(trace, exit)` counter — without the latch a
/// saturated incumbent exit re-raises the want on its next zero exit and the
/// anchor records duplicate shapes until the population cap (review round 2
/// blocker 3). Deterministic: pure function of the want state.
///
/// Doc 84 §4.3: the test for a standing want is inline; a completion with
/// none (the usual one) makes no call.
/// Count a native prologue refusal on a one-shot trace (`exit_instr == maxInt`,
/// which `noteTakenExit` bounds-refuses). When a polymorphic function's second
/// branch differs by a prologue-hoisted type/shape guard, crossing `hotexit`
/// raises `wants_head_sibling` so the alternate specialization still records.
pub fn noteOneShotPrologueFail(self: *TraceState, t: *Trace) void {
    if (!trace_mod.isOneShotAnchor(t.code.anchor.pc)) return;
    if (t.prologue_fail_count == trace_mod.Trace.EXIT_COUNT_DONE) return;
    if (t.prologue_fail_count < trace_mod.Trace.EXIT_COUNT_DONE - 1) t.prologue_fail_count += 1;
    if (t.prologue_fail_count < self.config.hotexit) return;
    if (self.recordingBarred(t.code.anchor)) return;
    if (self.wants_head_sibling) |standing| {
        if (standing.proto == t.code.anchor.proto and standing.pc == t.code.anchor.pc) return;
    }
    if (self.countTracesAt(t.code.anchor) >= self.config.max_traces_per_anchor) return;
    if (self.wants_head_sibling) |stale|
        self.dbg("head want displaced: anchor pc={d} (src t={?})", .{ stale.pc, if (self.head_want_src) |s| s.trace_id else null });
    self.dbg("hot-prologue-fail: trace id={d} count={d} -> want HEAD sibling", .{ t.id, t.prologue_fail_count });
    self.wants_head_sibling = t.code.anchor;
    self.head_want_src = .{ .trace_id = t.id, .exit_instr = std.math.maxInt(u32) };
}

/// Progress check for non-branch one-shot `.sibling_handoff` arms (`guard_lane`
/// and `guard_absent`): refuse to link a failing specialization guard to a
/// sibling that asserts the EXACT same failing condition on the same entry slot
/// (which could never succeed where `parent` just failed).
pub fn siblingHandoffCompatible(parent: *const Trace, exit_instr: u32, child: *const Trace) bool {
    if (exit_instr >= parent.code.instrs.len) return false;
    const ins = parent.code.instrs[exit_instr];
    switch (ins.op) {
        .guard_lane => {
            if (ins.a >= parent.code.instrs.len) return true;
            const load = parent.code.instrs[ins.a];
            if (load.op != .slot_load) return true;
            const slot = load.aux;
            for (child.code.instrs) |ci| {
                if (ci.op == .guard_lane and ci.aux == ins.aux and ci.a < child.code.instrs.len) {
                    const cload = child.code.instrs[ci.a];
                    if (cload.op == .slot_load and cload.aux == slot) return false;
                }
            }
            return true;
        },
        .guard_absent => {
            if (ins.a >= parent.code.instrs.len or ins.b >= parent.code.instrs.len) return true;
            const load = parent.code.instrs[ins.a];
            const k = parent.code.instrs[ins.b];
            if (load.op != .slot_load or k.op != .konst) return true;
            const slot = load.aux;
            const kval = parent.code.consts[@intCast(k.aux)];
            for (child.code.instrs) |ci| {
                if (ci.op == .guard_absent and ci.a < child.code.instrs.len and ci.b < child.code.instrs.len) {
                    const cload = child.code.instrs[ci.a];
                    const ck = child.code.instrs[ci.b];
                    if (cload.op == .slot_load and cload.aux == slot and
                        ck.op == .konst and child.code.consts[@intCast(ck.aux)].eql(kval))
                        return false;
                }
            }
            return true;
        },
        .guard_true, .guard_false => {
            const src_pc = parent.code.anchorSourcePc(exit_instr) orelse return true;
            for (child.code.instrs, 0..) |ci, ci_idx| {
                if (ci.op == ins.op) {
                    if (child.code.anchorSourcePc(@intCast(ci_idx))) |cspc| {
                        if (cspc == src_pc) return false;
                    }
                }
            }
            return true;
        },
        else => return true,
    }
}

pub inline fn noteHeadSiblingCompletion(self: *TraceState, anchor: AnchorKey, completed_id: u32) void {
    if (self.wants_head_sibling == null) return;
    retireHeadSiblingWant(self, anchor, completed_id);
}

noinline fn retireHeadSiblingWant(self: *TraceState, anchor: AnchorKey, completed_id: u32) void {
    const wanted = self.wants_head_sibling orelse return;
    if (wanted.proto != anchor.proto or wanted.pc != anchor.pc) return;
    if (self.head_want_src) |src| {
        // The want's SOURCE completing proves only its own path still runs —
        // the failing path stays uncovered, so the want stands. Any OTHER
        // sibling completing on this anchor was reached because the walk fell
        // past the source's zero exit: that path is now covered.
        if (src.trace_id == completed_id) return;
        if (self.traceById(src.trace_id)) |parent| {
            if (src.exit_instr == std.math.maxInt(u32)) {
                parent.prologue_fail_count = trace_mod.Trace.EXIT_COUNT_DONE;
            } else if (src.exit_instr < parent.exit_counts.len) {
                parent.exit_counts[src.exit_instr] = trace_mod.Trace.EXIT_COUNT_DONE;
            }
        }
    }
    self.wants_head_sibling = null;
    self.head_want_src = null;
}

/// Count a guard failure at `exit_pc` within a trace anchored at `anchor`.
/// When the counter crosses `config.hotguard`, sets `wants_side_trace` so
/// the next back-edge records a side trace for the alternate path.
/// Called from the dispatch loop after a zero-iteration guard failure.
pub fn countGuardFailure(self: *TraceState, anchor: AnchorKey, exit_pc: u32) void {
    // Don't bother counting if we already have several traces here —
    // additional side traces beyond the first few have diminishing returns
    // and cause unbounded cache growth on alternating-type loops.
    if (self.countTracesAt(anchor) >= self.config.max_traces_per_anchor) return;

    const key = GuardKey{ .anchor = anchor, .exit_pc = exit_pc };
    const gop = self.guard_failures.getOrPut(self.gpa, key) catch return;
    if (!gop.found_existing) gop.value_ptr.* = 0;
    gop.value_ptr.* +|= 1;
    if (gop.value_ptr.* >= self.config.hotguard and self.wants_side_trace == null and
        !self.recordingBarred(anchor)) // doc 31 D1: gated want production
    {
        self.wants_side_trace = anchor;
        self.markEntryPatchesAt(anchor); // doc 20: side-arm needs virgin onBackEdge
    }
}

/// Count a fingerprint miss: no cached trace at `anchor` matched the
/// current register types.  Uses the same side-trace threshold
/// (`config.hotguard`) as `countGuardFailure`, but the key has
/// `exit_pc == 0` to distinguish it from real guard failures.
/// Called from the dispatch loop when all traces are skipped by
/// fingerprint mismatch.
pub fn countFingerprintMiss(self: *TraceState, anchor: AnchorKey) void {
    if (self.countTracesAt(anchor) >= self.config.max_traces_per_anchor) return;
    // exit_pc == 0 marks this as a fingerprint miss, not a specific
    // guard failure.  Shares the same counter namespace for the
    // hotguard threshold.
    const key = GuardKey{ .anchor = anchor, .exit_pc = 0 };
    const gop = self.guard_failures.getOrPut(self.gpa, key) catch return;
    if (!gop.found_existing) gop.value_ptr.* = 0;
    gop.value_ptr.* +|= 1;
    if (gop.value_ptr.* >= self.config.hotguard and self.wants_side_trace == null and
        !self.recordingBarred(anchor)) // doc 31 D1: gated want production
    {
        self.wants_side_trace = anchor;
        self.markEntryPatchesAt(anchor); // doc 20: side-arm needs virgin onBackEdge
    }
}

/// **Coherent-state chaining (doc 16, Phase 2) discriminator.** True iff
/// `failed.code.instrs[exit_instr]` is a *source-level branch guard* exit — a
/// `guard_true`/`guard_false` whose exit PC is a real bytecode pc NOT immediately
/// preceded by a `for_loop`. The `for_loop` predecessor marks a numeric-`for`
/// *loop-done* guard (a continuation candidate, doc 15); everything else that is
/// a branch guard is a prime-side-trace candidate. Shared by the counter, the
/// arm gate, and the chain gate so all three agree on "what is a prime-side exit".
///
/// Only numeric `for_loop` needs excluding: generic-for (`tfor_loop`) IS
/// recordable (doc 30 c4, `recTForLoop`), but its loop-done pin is a *type*
/// guard on the first loop variable (`guard_num`/`guard_string`/`guard_table`
/// — nil ends the loop, so the non-nil type pin doubles as the loop-done
/// check), never a `guard_true`/`guard_false`. The op check above therefore
/// already excludes it — there is no false-negative where a real branch
/// guard is mistaken for a generic-for loop-done one.
///
/// Doc 58 §4.3 (review r2 finding 5): the loop's OWN test is a loop exit, not
/// a branch alternation — for every loop shape, and for every unrolled copy
/// of the test. Treating it as one would raise `wants_prime_side`, unpatch
/// the entry, and chain same-anchor siblings on each completion. Both
/// consumers (the prime-side want and the sibling handoff) funnel through
/// here. This subsumes doc 57 P3's `.loop_test_copy` check for `while`, and
/// `repeat`'s own test — never excluded before — with it.
///
/// The verdict is a fact of the committed code (`TraceCode.isSourceBranchGuard`,
/// one load from the commit-time memo): the dispatcher asks it on every
/// productive exit of a loop trace.
pub inline fn isSourceBranchGuardExit(self: *const TraceState, failed: *const Trace, exit_instr: u32) bool {
    _ = self;
    return failed.code.isSourceBranchGuard(exit_instr);
}

/// Fused-M1 validation keyed on the EXACT exit (doc 38 unroll-first): is
/// there an armed link `parent[slot] → child` where `slot` is a
/// source-branch guard? An unrolled parent carries several source-branch
/// guards (one per unrolled while-condition pass), each of which may hold
/// its own armed link to the same sibling, so validating by "the first
/// armed slot for the pair" is ambiguous — the ledger's own exit index is
/// the key.
pub fn hasArmedSourceBranchLinkAt(self: *const TraceState, parent: *Trace, slot: u32, child: *Trace) bool {
    if (parent == child) return false;
    if (child.code.anchor.proto != parent.code.anchor.proto or child.code.anchor.pc != parent.code.anchor.pc) return false;
    if (!self.isSourceBranchGuardExit(parent, slot)) return false;
    for (self.registry.native_physical.armedLinks()) |l| {
        // Doc 56 Phase 5: an exit-side arm of the same exit is a different
        // relation (its own cell, resume-coherent), never the M1 source link.
        if (l.parent == parent and l.child == child and l.slot_index == slot and l.kind != .exit_side) return true;
    }
    return false;
}

/// How many cached traces are at this anchor? `pub` so the dispatcher's M1 fused
/// consumer (interp.zig) can assert the skip+prime-side pair coexist (≥ 2).
/// O(1): the registry's anchor index keeps the count.
pub fn countTracesAt(self: *const TraceState, anchor: AnchorKey) usize {
    return self.registry.countAt(anchor);
}

/// True iff some cached trace at `(proto, pc)` has inner-loop-root shape. Used by
/// `.link_terminal` successor resolution (A-ii.2) to confirm the named inner root
/// is bound — the `isInnerLoopRoot` shape (`inputs.len == 0` + `.loop` terminal)
/// that `findLoopTrace` omits. O(1) through the registry's anchor index.
pub fn hasInnerRootAt(self: *const TraceState, proto: *const Proto, pc: u32) bool {
    return self.registry.innerRootAt(.{ .proto = proto, .pc = pc, .proto_id = proto.id });
}

pub const SuccAnchor = struct { proto_id: u32, pc: u32 };

/// Resolve the guest-logical successor **anchor** `{proto_id, pc}` of one keyed
/// exit `e` of trace `t` (doc 17 §A8-ii, A-ii.2), following `driveChain`'s
/// resolution faithfully but keyed by anchor, not the concrete successor trace:
///   • `.link_terminal` → the named inner root at `(t.proto, link.aux)`, iff a
///     trace of inner-root shape is bound there.
///   • a numeric-for loop-done guard → `(t.proto, wp)` where `wp =
///     guardExitPc(...)` (the post-loop pc `driveChain` chains on), iff
///     `wp != 0`, `wp != t.code.anchor.pc`, and a trace is bound there.
///   • a doc 56 exit-side exit (config on, exit attachable) → its resume pc
///     `P`, under the same two conditions.
///   • a composite bridge candidate → the static-CFG overlay
///     (`resolveCompositeBridgeSuccessor`). Every other guard deopts to its
///     own anchor and contributes no edge.
/// The successor proto is `t.code.anchor.proto` — the same-proto assumption
/// `driveChain` makes (it threads one `proto` into `nextTraceExcluding`); a
/// cross-proto inlined-callee resume is a known deferred refinement (§A8-ii).
/// Returns `null` (no structural edge) for any exit whose successor is not a
/// compatibly-bound trace, or a non-PC-carrying guard.
pub fn resolveSuccessorAnchor(self: *const TraceState, t: *const Trace, e: ExitProvEntry) ?SuccAnchor {
    // Doc 44 D1/D12b: a one-shot trace (head or cont) contributes no edges to
    // the structural successor graph — it is never armed, promoted, or
    // region-owned, and the guard arm below would otherwise compare real exit
    // pcs against the sentinel/tagged pc (`wp != anchor.pc` is vacuously
    // true). Explicit kind check, fail-closed.
    if (trace_mod.isOneShotAnchor(t.code.anchor.pc)) return null;
    const proto = t.code.anchor.proto;
    // Doc 87 Phase 4 (R-b): glue traces contribute their `.link_terminal` edge
    // to the target loop root (cross-proto for 1R1C, caller-proto for 1R0C).
    // Glue guards deopt to the glue's own anchor and produce no structural edge.
    if (t.code.glue) |gm| {
        switch (e.prov) {
            .link_terminal => {
                const li = t.code.instrs[e.index];
                if (li.op != .link or li.aux < 0) return null;
                const target_proto = gm.target_proto;
                const succ_pc: u32 = @intCast(li.aux);
                if (!self.hasInnerRootAt(target_proto, succ_pc)) return null;
                return .{ .proto_id = target_proto.id, .pc = succ_pc };
            },
            .guard => return null,
        }
    }
    switch (e.prov) {
        .link_terminal => {
            const li = t.code.instrs[e.index];
            if (li.op != .link) return null; // defensive: a .link_terminal must sit on a .link
            if (li.aux < 0) return null;
            const succ_pc: u32 = @intCast(li.aux);
            if (!self.hasInnerRootAt(proto, succ_pc)) return null;
            return .{ .proto_id = proto.id, .pc = succ_pc };
        },
        .guard => {
            // Only two kinds of guard exit move execution to another pc:
            //  • a numeric-for loop-done: `driveChain` chains at the guard's
            //    exit pc, the post-loop pc;
            //  • a doc 56 exit-side exit: it materializes at its resume pc
            //    `P`, which the exit snapshot takes from the branch polarity.
            // Any other guard deopts to its own anchor. `guardExitPc` of a
            // BRANCH guard is the branch's fall-through pc whichever way the
            // recording went, so it is NOT a successor: taking it as one once
            // a trace anchored there (doc 56 children anchor mid-body) wired
            // nsieve's composite exit to the prime path, and its bridge
            // counted composites as primes.
            if (t.code.isNumericForLoopDoneGuard(e.index)) {
                if (guardExitPc(t.code.instrs[e.index])) |wp| {
                    if (wp != 0 and wp != t.code.anchor.pc and
                        self.countTracesAt(.{ .proto = proto, .pc = wp, .proto_id = proto.id }) != 0)
                        return .{ .proto_id = proto.id, .pc = wp };
                }
            } else if (self.config.exit_side and t.code.exitAttachable(e.index)) {
                // Doc 64 step 3: an attached exit's successor is the child
                // it is bound to — a continuation at `P` or the loop root
                // behind the marker there; which one depends on the slab's
                // types, so only the binding knows (`exit_side_entry`). An
                // entry at the parent's own anchor is no edge, as below.
                if (t.exitSideAt(e.index) == .attached and e.index < t.exit_side_entry.len) {
                    const entry = t.exit_side_entry[e.index];
                    if (entry != Trace.NO_EXIT_SIDE_ENTRY and entry != t.code.anchor.pc and
                        self.countTracesAt(.{ .proto = proto, .pc = entry, .proto_id = proto.id }) != 0)
                        return .{ .proto_id = proto.id, .pc = entry };
                }
                if (t.code.exitServePc(e.index)) |p| {
                    if (p != t.code.anchor.pc and self.countTracesAt(.{ .proto = proto, .pc = p, .proto_id = proto.id }) != 0)
                        return .{ .proto_id = proto.id, .pc = p };
                }
            }
            // A-vii-d.1 overlay: composite bridge candidates get the
            // opposite-polarity static-CFG successor (with the crossed
            // for_loop continue proof gating publication). Every other
            // guard keeps the ordinary rule above — their deopt semantics
            // use the H-1b re-execute convention and their exits stay out
            // of the structural graph unless a trace anchors at the exit pc.
            return self.resolveCompositeBridgeSuccessor(t, e);
        },
    }
}

/// A-vii-d.1 (doc 17): overlay structural-successor resolution for a composite
/// bridge candidate exit. A branch guard's committed exit pc is the H-1b
/// re-execute pc (`source_pc + 1`), never the opposite path's landing anchor,
/// so the ordinary `resolveSuccessorAnchor` rule can never discover the
/// cont→skip edge-4 transition. This overlay derives the successor from the
/// static CFG instead: take the OPPOSITE-polarity target of the source
/// `jmp_if_*` (the deopt re-executes the branch and, by construction of the
/// guard, takes the edge the recording did not), then walk across ONLY
/// unconditional `jmp` ops and at most ONE numeric `for_loop` continue edge
/// (bounded, no revisits — any other op declines: the handoff would not be a
/// clean anchor-to-anchor transition) until a pc with a bound trace.
///
/// **The continue proof gates discovery** (d.1 review blocker 1): a crossed
/// `for_loop` has TWO successors, and publishing the continue edge without
/// proof would corrupt SCC construction / owner election / gate keying, not
/// merely the arm. `compositeContinueProof` demands the exact `recForLoop`
/// dataflow shape in the parent IR, dominating the composite guard — which
/// simultaneously proves the loop-exit edge is excluded (the continue guard
/// PASSED on every native execution that reaches the composite guard) and
/// that the crossed op's written slots `{a, a+3}` are re-materialized by the
/// bridge snapshot with the exact stepped value.
pub fn resolveCompositeBridgeSuccessor(self: *const TraceState, t: *const Trace, e: ExitProvEntry) ?SuccAnchor {
    const g = switch (e.prov) {
        .guard => |gp| gp,
        .link_terminal => return null,
    };
    // Non-inlined, same-proto, polarity-carrying branch provenance only
    // (d.1 review blocker: never widen an inlined exit using the parent
    // proto's bytecode).
    if (g.inline_depth != 0) return null;
    if (g.role != .branch_cond or g.polarity == .neutral) return null;
    const proto = t.code.anchor.proto;
    if (g.source_proto_id != proto.id) return null;
    if (!t.code.isBridgeCandidate(e.index)) return null;
    // The guard fails ⇒ the deopt takes the CFG edge the recording did NOT.
    var walk = CompositeWalk.init(proto.code, g.source_pc, g.polarity) orelse return null;
    while (walk.current()) |pc| {
        // Landing back on the source's own anchor is a self-edge, not a
        // cross-anchor handoff — decline (same rule as the ordinary arm).
        if (pc == t.code.anchor.pc) return null;
        if (self.countTracesAt(.{ .proto = proto, .pc = pc, .proto_id = proto.id }) != 0) {
            if (walk.crossed_for_loop) |flp| {
                if (!compositeContinueProof(t, e.index, flp)) return null;
            }
            return .{ .proto_id = proto.id, .pc = pc };
        }
        if (!walk.step()) return null;
    }
    return null;
}

/// The exact-dataflow continue proof for one crossed numeric `for_loop` at
/// bytecode pc `flp` (d.1 review blocker 2: provenance-tag matching is
/// many-to-one and insufficient — the proof is relational, tied by IR refs).
/// Requires, all with committed indices `< composite_ei`:
///   - the dominance-scoped emitted set E holds slot-bound phis for BOTH
///     slots the crossed `for_loop` writes — `a` (idx) and `a+3` (var) —
///     with the SAME update ref `R`, and `t.code.instrs[R]` is the `add` that
///     steps the index (`recForLoop` publishes the one `rnext` to both);
///   - a committed `.loop_done` guard (non-inlined, same proto, source pc
///     == `flp`) whose guarded `le` compare CONSUMES `R` — i.e. the loop
///     continue condition over exactly the value the bridge will commit
///     passed before the composite guard could fire.
/// Limit/step are not written by `for_loop`, so they may legitimately remain
/// edge-invariant; this proof is what gives `invariant = S \ E` its
/// soundness for the crossed-op slots (doc 17 A-vii-d.1 item 2).
pub fn compositeContinueProof(t: *const Trace, composite_ei: u32, flp: u32) bool {
    const proto = t.code.anchor.proto;
    if (flp >= proto.code.len or proto.code[flp].op != .for_loop) return false;
    const base: u16 = proto.code[flp].a;

    // Fetch the dominance-scoped phi update refs for idx and var.
    var idx_ref: ?u16 = null;
    var var_ref: ?u16 = null;
    var emitted = t.code.bridgeEmissions(composite_ei);
    while (emitted.next()) |p| {
        if (p.aux == @as(i32, @intCast(base))) idx_ref = p.b;
        if (p.aux == @as(i32, @intCast(base)) + 3) var_ref = p.b;
    }
    const r = idx_ref orelse return false;
    if (var_ref != r) return false;
    if (r >= t.code.instrs.len or t.code.instrs[r].op != .add) return false;

    // Find a dominating loop-continue guard for THIS for_loop whose compare
    // consumes exactly `r`.
    for (t.code.exit_prov) |ep| {
        if (ep.index >= composite_ei) break; // sorted ascending
        const gp = switch (ep.prov) {
            .guard => |gg| gg,
            .link_terminal => continue,
        };
        if (gp.role != .loop_done or gp.inline_depth != 0) continue;
        if (gp.source_proto_id != proto.id or gp.source_pc != flp) continue;
        const gi = t.code.instrs[ep.index];
        if (gi.op != .guard_true) continue;
        const cmp_ref = gi.a;
        if (cmp_ref >= t.code.instrs.len) continue;
        const cmp = t.code.instrs[cmp_ref];
        if (cmp.op != .le) continue;
        if (cmp.a == r or cmp.b == r) return true;
    }
    return false;
}

pub const PROMOTED_SET_CAP: usize = 32;

pub const silentSiteAt = native_physical.silentSiteAt;

pub fn silentKindForArm(kind: ArmKind) ?nativegen.SilentSiteKind {
    return switch (kind) {
        .ordinary_guard, .sibling_handoff => .deopt,
        .link_terminal => .link_terminal,
        .loop_done_linked => .loop_done_linked,
        .region_bridge => .region_bridge,
        .ret_cont, .call_head, .glue_caller_next => null,
        // Doc 56 Phase 6: the exit adapter's own silent site.
        .exit_side => .exit_side,
    };
}

pub const BridgeValidationError = error{
    NotComposite,
    NoArmedProvenance,
    WrongArmKind,
    NoRegionProvenance,
    NoExitProvenance,
    RegionMissing,
    RegionTombstoned,
    DuplicateEdge,
    EdgeMissing,
    SuccessorMismatch,
};

/// What a bridge proof is for: a row a native burst already ran
/// (`replayLedger`), or an edge about to be published silently.
pub const BridgeProofUse = enum { replayed_row, promotion };

/// One authoritative proof for both reporting replay and silent promotion.
/// Its result is static until either the slot relation or region_defs changes.
pub fn validateRegionBridgeReceipt(self: *TraceState, owner: *Trace, exit: u32, succ: *Trace, use: BridgeProofUse) BridgeValidationError!StructuralEdgeId {
    if (!owner.code.isBridgeCandidate(exit)) return error.NotComposite;
    var armed_link: ?*const NativeLink = null;
    for (self.registry.native_physical.armedLinks()) |*link| {
        if (link.parent != owner or link.slot_index != exit or link.child != succ) continue;
        // Doc 56 Phase 5: the exit's exit-side arm (own cell) is not the
        // ordinary cell's relation this proof is about.
        if (link.kind == .exit_side) continue;
        if (link.kind != .region_bridge) return error.WrongArmKind;
        if (armed_link != null) return error.NoArmedProvenance;
        armed_link = link;
    }
    const link = armed_link orelse return error.NoArmedProvenance;
    const edge = memo: {
        if (link.bridge_edge) |cached| {
            if (link.bridge_edge_gen == self.region_policy.region_defs_gen) break :memo cached;
        }
        const region_id = link.region_id orelse return error.NoRegionProvenance;
        const prov = owner.code.provAt(exit) orelse return error.NoExitProvenance;
        const def = self.region_policy.region_defs.getPtr(region_id) orelse return error.RegionMissing;
        // A region this ledger walk tombstoned (a window strike on an earlier
        // row, or on this one's own credit) still proves the rows the burst
        // already ran: its links stay armed, marked `condemned`, until the
        // walk ends (`disarmCondemned`), and the def keeps its members. It
        // proves nothing to publish.
        if (!def.armable and !(use == .replayed_row and link.condemned)) return error.RegionTombstoned;
        var registered: ?StructuralEdgeId = null;
        for (def.members) |member| {
            if (member.anchor_proto_id != owner.code.anchor.proto.id or
                member.anchor_pc != owner.code.anchor.pc or exitOrder(member.exit, prov) != .eq) continue;
            if (registered != null) return error.DuplicateEdge;
            registered = member;
        }
        const resolved = registered orelse return error.EdgeMissing;
        // A tombstoned def's proof is not memoized: the memo would answer
        // a later `.promotion` without this def check.
        if (!def.armable) break :memo resolved;
        if (!self.registry.native_physical.memoizeBridgeEdge(owner, exit, succ, .{
            .id = region_id,
            .generation = link.armed_gen,
        }, resolved, self.region_policy.region_defs_gen)) return error.NoArmedProvenance;
        break :memo resolved;
    };
    if (edge.succ_anchor_proto_id != succ.code.anchor.proto.id or edge.succ_anchor_pc != succ.code.anchor.pc)
        return error.SuccessorMismatch;
    return edge;
}

/// Re-check the activation-local static shapes in release mode. The arm path
/// proved these once; promotion deliberately does not trust historical proof.
pub fn promotedEdgeFromLink(self: *TraceState, link: NativeLink) ?PromotedEdge {
    return promotedEdgeFromLinkHeld(self, link, 0, false);
}

/// `promotedEdgeFromLink` for an edge a live set already publishes: the
/// exit's silent data cell must hold `held` (that set's metadata address for
/// the edge) rather than 0. Doc 88 §3.4 revalidation.
/// `allow_cross_proto_seed` (doc 87 Phase 4 (R-b)): inside a `caller_keyed`
/// cross-proto glue ring, `emitInlineGlueMove` refreshes `ctx.{proto,closure,base,call_seq}`
/// before entering each callee frame, so seeded edges whose child lives in
/// another proto of the ring are enterable whenever a live episode exists.
fn promotedEdgeFromLinkHeld(self: *TraceState, link: NativeLink, held: usize, allow_cross_proto_seed: bool) ?PromotedEdge {
    const kind = silentKindForArm(link.kind) orelse return null;
    const compiled = switch (link.parent.native) {
        .compiled => |*c| c,
        else => return null,
    };
    if (link.slot_index >= link.parent.code.instrs.len or link.slot_index >= compiled.slots.len)
        return null;
    // Doc 56 Phase 6: the physical cell (`PromotedEdge.cell`) and the site
    // that tests it — the exit adapter's for `.exit_side`.
    const cell = native_physical.promotedCell(compiled, link.kind, link.slot_index) orelse return null;
    const resolved = native_physical.resolveSilentSite(compiled, kind, link.slot_index) orelse return null;
    if (resolved.site.metadata_cell.* != held) return null;
    // An exit-side edge exists only while its adapter is published: an
    // unpublished exit never reaches the adapter's silent check.
    if (link.kind == .exit_side and !compiled.exitSidePublished(link.slot_index)) return null;

    if (link.parent.code.glue) |gm| {
        if (!gm.is1R1C()) return null;
    }
    if (link.child.code.glue) |gm| {
        if (!gm.is1R1C()) return null;
    }
    const child_compiled = switch (link.child.native) {
        .compiled => |*c| c,
        else => return null,
    };
    // B-iv.3 (doc 22 §B.5): promotion re-proves enterability through the
    // shared predicate — a seeded child promotes only while its episode ctx
    // is fresh (the frozen cycle re-seeds on every entry via the §B.4
    // prologue, and the ctx is re-stamped at each frame's
    // `prepareNativeEpisode`). Entry kind mirrors the target switch below.
    //
    // Doc 88 §3.4: re-proving a set that is already published (`held != 0`)
    // accepts `.no_episode`. That answer is about the episode live at the
    // drain, not the page, and a published resident set already runs across
    // frames (its prologue re-seeds on entry); only the structural answers
    // demote it.
    const enterability = self.stubEnterability(link.child, switch (link.kind) {
        .link_terminal => .linked,
        .ordinary_guard, .loop_done_linked, .sibling_handoff, .region_bridge, .ret_cont, .call_head, .exit_side, .glue_caller_next => .ordinary,
    }, link.child.code.anchor.proto);
    if (enterability != .ok and !((held != 0 or (allow_cross_proto_seed and self.liveEpisodeProto() != null)) and enterability == .no_episode)) return null;
    // Doc 89 §6.15 part 1b: the target the arm wrote, proven or checked.
    const target = native_physical.linkTarget(link.kind, child_compiled, link.proven) orelse return null;
    if (resolved.slot.* != target) return null;

    const resume_pc: u32 = switch (link.kind) {
        .ret_cont, .call_head, .glue_caller_next => return null, // frame-motion / glue-dispatch links never promote
        .exit_side => blk: {
            // Doc 56 §4.8.2 item 6: the adapter left the slab coherent at
            // the exit's resume pc `P`; the child is entered at its own
            // anchor (`exitSideTarget`: `P` for a continuation, the header
            // for a root behind the marker at `P`, doc 64 step 3), which is
            // where the replay cursor resumes.
            const served = exitSideTarget(link.parent, link.slot_index, link.child) orelse return null;
            break :blk served.entry_pc;
        },
        .sibling_handoff => blk: {
            if (!trace_mod.isOneShotAnchor(link.parent.code.anchor.pc) and
                (link.parent.code.endsInTerminal() or link.child.code.endsInTerminal())) return null;
            if (link.parent.code.anchor.proto != link.child.code.anchor.proto or
                link.parent.code.anchor.pc != link.child.code.anchor.pc or
                !exitIsPreEffect(link.parent, link.slot_index)) return null;
            break :blk link.child.code.anchor.pc;
        },
        .ordinary_guard => blk: {
            if (link.parent.code.anchor.proto != link.child.code.anchor.proto or
                isLoopDoneGuardIndex(link.parent, link.slot_index) or
                link.parent.code.isBridgeCandidate(link.slot_index)) return null;
            // M1's child is an ordinary-entry ramp, but any terminal child
            // deopt/prologue-fail is coherent at the SOURCE header.
            break :blk link.parent.code.anchor.pc;
        },
        .link_terminal => blk: {
            const ins = link.parent.code.instrs[link.slot_index];
            if (ins.op != .link or ins.aux < 0) return null;
            const target_proto = if (link.parent.code.glue) |gm|
                gm.target_proto
            else
                link.parent.code.anchor.proto;
            if (target_proto != link.child.code.anchor.proto or
                @as(u32, @intCast(ins.aux)) != link.child.code.anchor.pc) return null;
            break :blk link.child.code.anchor.pc;
        },
        .loop_done_linked => blk: {
            if (link.parent.code.anchor.proto != link.child.code.anchor.proto or
                !isLoopDoneGuardIndex(link.parent, link.slot_index)) return null;
            const post_pc = guardExitPc(link.parent.code.instrs[link.slot_index]) orelse return null;
            if (post_pc != link.child.code.anchor.pc) return null;
            break :blk post_pc;
        },
        .region_bridge => (self.validateRegionBridgeReceipt(link.parent, link.slot_index, link.child, .promotion) catch return null).succ_anchor_pc,
    };
    return .{
        .parent = link.parent,
        .exit = link.slot_index,
        .kind = kind,
        .child = link.child,
        .arm_kind = link.kind,
        .resume_pc = resume_pc,
        .cell = cell,
        .proven = link.proven,
    };
}

pub const PromotionRejectReason = enum {
    bridge_member,
    region_mismatch,
    open_chain,
    child_mismatch,
    no_silent_site,
    cap,
    region_owned,
};

pub fn rejectPromotion(self: *TraceState, reason: PromotionRejectReason) ?[]PromotedEdge {
    switch (reason) {
        .bridge_member => self.silent_rejects.bridge_member +|= 1,
        .region_mismatch => self.silent_rejects.region_mismatch +|= 1,
        .open_chain => self.silent_rejects.open_chain +|= 1,
        .child_mismatch => self.silent_rejects.child_mismatch +|= 1,
        .no_silent_site => self.silent_rejects.no_silent_site +|= 1,
        .cap => self.silent_rejects.cap +|= 1,
        .region_owned => self.silent_rejects.region_owned +|= 1,
    }
    return null;
}

pub fn rowSilentKind(kind: trace_exec.LedgerKind) ?nativegen.SilentSiteKind {
    return switch (kind) {
        .deopt => .deopt,
        .link_terminal => .link_terminal,
        .loop_done_linked => .loop_done_linked,
        .region_bridge => .region_bridge,
        .prologue_fail => null,
        // Doc 22 §B.2: seed declines are entry-condition mismatches, not
        // guard failures — there is no exit branch to patch.
        .seed_hash_decline, .seed_capacity_decline, .seed_mismatch_decline => null,
        // Doc 44 P0: a head trace's terminal is a completion through
        // shared_exit (slot_addr = null) — there is no exit branch to patch.
        .head_terminal => null,
        // Frame-motion transitions use dedicated trailing slot cells.
        .ret_pop, .call_push => null,
        // Doc 45 D6: a raise ends the episode; its tail jumps to the
        // restore trampoline through no slot.
        .raise => null,
        // Doc 77: the interrupt stub returns to `shared_exit` through no
        // slot, so there is no exit branch to patch.
        .interrupt => null,
        // Doc 89 §6.2: a committed exit's tail jumps to the restore
        // trampoline through no slot — there is no exit branch to patch.
        .committed => null,
        // Doc 56 Phase 6: an exit adapter's row (its site is on the
        // adapter's page).
        .exit_side => .exit_side,
    };
}

/// Candidacy's evidence match: may ledger row `row` (the ledger's last row
/// when `final`) stand for a candidate edge whose silent site is `edge_kind`?
/// Kind-exact, with one exception: the cap-yielded row of an armed region
/// bridge is a `.deopt`. With no room for the bridge row plus its successor's,
/// the stub takes the ordinary coarse deopt with the arm staged and the
/// forced-yield cap stamps it (nativegen's `bridge_full`), so a FINAL
/// `.yielded` `.deopt` names the suppressed bridge arm. Unambiguous: a bridge
/// and a sibling handoff (the other `.deopt` arm) share the exit's ordinary
/// cell, which holds one record; the exit-side adapter's cell reports its own
/// `.exit_side` rows and never matches it.
pub fn rowMatchesSilentKind(row: trace_exec.LedgerEntry, final: bool, edge_kind: nativegen.SilentSiteKind) bool {
    const observed = rowSilentKind(row.kind) orelse return false;
    if (edge_kind == observed) return true;
    return edge_kind == .region_bridge and final and row.kind == .deopt and row.outcome == .yielded;
}

/// B-3d (doc 17 §B3.16 D1, §B3.18 R7): the ONE per-edge membership predicate
/// shared by candidacy (`detectPromotableSet`), promotion re-validation
/// (`promotionBelongsToRegion`), and the membership-growth trigger at the
/// `armNativeLink` funnel (`noteMembershipGrowth`). A narrower trigger
/// predicate would re-create trigger-invisible residue (rows only ever seen in
/// suffix ledgers, which candidacy deliberately never reads) and reopen the
/// mixed-suffix scenario R1 closed.
///
/// `require_bridge_stamp`: candidacy and re-validation pass `true` — a
/// `.region_bridge` edge must have its unique armed link stamped with this
/// exact region (`tryArmRegionBridge`'s restamp). The growth trigger passes
/// `false` because it evaluates INSIDE the arm funnel, before the caller's
/// restamp runs — for a fresh bridge arm the stamp is still null there.
/// Skipping the stamp check widens the trigger, and wider is the safe
/// direction: the worst case is one extra demote-and-regrow round, whereas
/// requiring the stamp would make every fresh bridge arm invisible to growth.
/// Whether `(proto_id, pc)` is an SCC anchor node of `def.members`.
/// `def.member_points` also includes `rec_path` body PCs (needed by the tier-0
/// survival observer, e.g. a `1R1C` glue trace's caller loop body or an inlined
/// callee body). An unrelated trace anchored at a `rec_path`-only PC is NOT a
/// member of the SCC and must not be swept into this region's promoted set or
/// dormant-admission probes. Hand-built unit tests that leave `members` empty
/// fall back to `member_points` alone.
fn regionMemberAnchor(def: *const RegionDef, proto_id: u32, pc: u32) bool {
    if (def.members.len == 0) return true;
    for (def.members) |m| {
        if ((m.anchor_proto_id == proto_id and m.anchor_pc == pc) or
            (m.succ_anchor_proto_id == proto_id and m.succ_anchor_pc == pc))
            return true;
    }
    return false;
}

pub fn edgeMemberOfRegion(self: *TraceState, edge: PromotedEdge, region_id: RegionId, require_bridge_stamp: bool) bool {
    const def = self.region_policy.region_defs.getPtr(region_id) orelse return false;
    const p = edge.parent.code.anchor;
    const c = edge.child.code.anchor;
    if (!self.regionMemberPoint(region_id, p.proto.id, p.pc) or
        !self.regionMemberPoint(region_id, c.proto.id, c.pc))
        return false;
    if (!regionMemberAnchor(def, p.proto.id, p.pc) or
        !regionMemberAnchor(def, c.proto.id, c.pc))
        return false;
    if (edge.arm_kind == .region_bridge and require_bridge_stamp) {
        var matching: ?*const NativeLink = null;
        for (self.registry.native_physical.armedLinks()) |*link| {
            if (link.parent != edge.parent or link.slot_index != edge.exit or
                link.child != edge.child or link.kind != .region_bridge) continue;
            if (matching != null) return false;
            matching = link;
        }
        const link = matching orelse return false;
        if (link.region_id == null or link.region_id.? != region_id) return false;
    }
    return true;
}

pub fn promotionBelongsToRegion(self: *TraceState, edges: []const PromotedEdge, key: RegionKey) bool {
    const def = self.region_policy.region_defs.getPtr(key.region_id) orelse return false;
    if (!def.armable) return false;
    const accum = self.region_policy.region_profit.get(key) orelse return false;
    if (!accum.frozen) return false;
    for (edges) |edge| {
        if (!self.edgeMemberOfRegion(edge, key.region_id, true)) return false;
    }
    return true;
}

/// B-3d (doc 17 §B3.16 D1): the candidate is the REGION-TOTAL armed-edge set —
/// every armed, silent-site-bearing, un-owned region-member edge at the
/// observation instant, in canonical (parent id, exit) order. The forced-yield
/// ledger is evidence when every row is one of the candidate's edges, each row's
/// silent-site kind matches its edge, and each non-final row's armed child owns the next
/// row (per-adjacent-pair child-match — the successor-evidence strength of the
/// old ring grammar without requiring periodicity; the final `.yielded` row's
/// jump is suppressed by `emitForcedYieldCheck` and is exempt). Repetition
/// structure is NOT required: sets subsume rings (a ring is a set whose
/// automaton happens to be periodic), which is what lets a data-dependent
/// sibling automaton (the nsieve:14 triangle) promote at all.
///
/// A candidate edge that appears in no evidence ledger still promotes — an
/// explicit accepted trade (§B3.18 R5(c)): registry proof
/// (`promotedEdgeFromLink` slot/silent-site/entry identity) is what makes the
/// jump target correct; firing evidence then arrives via summary cells. A trace
/// may have any number of other armed exits: only member edges' cells are
/// published, and
/// taking any other exit naturally terminates silence into a reporting suffix.
/// The candidate is a pure function of deterministic state (armed-link
/// registry + region membership + ledger), so the promotion instant stays
/// reproducible across the replay modes.
pub fn detectPromotableSet(self: *TraceState, entries: []const trace_exec.LedgerEntry, key: RegionKey) ?[]PromotedEdge {
    return detectPromotableSetMembers(self, entries, key, entries.len);
}

/// Doc 52: the detector core with an explicit membership bound. The full-cap
/// grammar checks EVERY row for candidate membership (`member_rows ==
/// entries.len`); the recurrence grammar exempts the final natural-terminal
/// row (`member_rows == entries.len - 1`) — it is a NON-member, unpublished
/// exit, the burst's future reporting suffix. Child adjacency is always
/// checked over the FULL ledger: for every member row `i` with a successor
/// row, the matched edge's armed child must own `entries[i + 1]` — so the
/// last member row's successor proof is the terminal row's owner, never
/// dropped by slicing the ledger before detection.
pub fn detectPromotableSetMembers(
    self: *TraceState,
    entries: []const trace_exec.LedgerEntry,
    key: RegionKey,
    member_rows: usize,
) ?[]PromotedEdge {
    std.debug.assert(member_rows <= entries.len);
    const def = self.region_policy.region_defs.getPtr(key.region_id) orelse return self.rejectPromotion(.region_mismatch);
    if (!def.armable) return self.rejectPromotion(.region_mismatch);
    if (entries.len == 0 or member_rows == 0) return self.rejectPromotion(.open_chain);

    // Region-total candidate from the armed-link registry.
    var scratch: [PROMOTED_SET_CAP]PromotedEdge = undefined;
    var n: usize = 0;
    for (self.registry.native_physical.armedLinks()) |link| {
        const edge = promotedEdgeFromLinkHeld(self, link, 0, def.caller_keyed) orelse continue;
        if (!self.edgeMemberOfRegion(edge, key.region_id, true)) continue;
        if (self.registry.native_physical.cellIsPromoted(edge.parent.id, edge.cell))
            continue;
        if (n == PROMOTED_SET_CAP) return self.rejectPromotion(.cap);
        scratch[n] = edge;
        n += 1;
    }
    if (n == 0) return self.rejectPromotion(.open_chain);

    // Canonical order: (parent id, cell) — doc 56 Phase 6 keys by the
    // physical cell, so one exit's ordinary and exit-side edges are two
    // members. Insertion sort; n <= 16.
    for (1..n) |i| {
        const e = scratch[i];
        var j = i;
        while (j > 0 and (scratch[j - 1].parent.id > e.parent.id or
            (scratch[j - 1].parent.id == e.parent.id and scratch[j - 1].cell > e.cell))) : (j -= 1)
        {
            scratch[j] = scratch[j - 1];
        }
        scratch[j] = e;
    }
    // One record per (parent, cell) is an `armNativeLink` invariant; a
    // duplicate here means the registry broke it. Fail closed.
    for (1..n) |i| {
        if (scratch[i].parent.id == scratch[i - 1].parent.id and
            scratch[i].cell == scratch[i - 1].cell)
            return self.rejectPromotion(.child_mismatch);
    }

    // Evidence: every MEMBER row ∈ candidate, kind-exact, per-adjacent-pair
    // child-match against the full ledger. Non-final rows are always
    // `.normal`-outcome materialized transitions, and a `.prologue_fail` row
    // can never match a candidate edge (`rowSilentKind` has no silent-site kind
    // for it), so the grammar is total. A row names its logical exit and its
    // kind; the kind picks the cell (a `.deopt` row is the ordinary cell's,
    // an `.exit_side` row the adapter's), so `(parent, exit, kind)` matches
    // at most one member.
    for (entries[0..member_rows], 0..) |row, i| {
        if (rowSilentKind(row.kind) == null) return self.rejectPromotion(.no_silent_site);
        const final = i + 1 == entries.len;
        var found: ?PromotedEdge = null;
        var same_exit = false;
        for (scratch[0..n]) |edge| {
            if (edge.parent.id != row.id or edge.exit != row.exit) continue;
            same_exit = true;
            if (rowMatchesSilentKind(row, final, edge.kind)) {
                found = edge;
                break;
            }
        }
        const edge = found orelse
            return self.rejectPromotion(if (same_exit) .no_silent_site else .open_chain);
        if (i + 1 < entries.len and edge.child.id != entries[i + 1].id and
            !(edge.child.code.isGlue() and glueCallerChainContains(self, edge.child, entries[i + 1].id)))
            return self.rejectPromotion(.child_mismatch);
    }

    const result = self.gpa.alloc(PromotedEdge, n) catch return self.rejectPromotion(.cap);
    @memcpy(result, scratch[0..n]);
    return result;
}

pub fn promoteSet(self: *TraceState, edges: []const PromotedEdge, region_key: RegionKey) !void {
    // Physical precedence (bounds, id space, region/exit ownership) is the
    // owner's `checkPromotable` — run it first so its errors keep priority
    // over policy validation, exactly as before the checks were shared.
    try self.registry.native_physical.checkPromotable(edges, region_key);
    if (!self.promotionBelongsToRegion(edges, region_key)) return error.InvalidPromotionRegion;
    const allow_xproto = if (self.region_policy.region_defs.getPtr(region_key.region_id)) |d| d.caller_keyed else false;
    for (edges) |edge| {
        const validated = promotedEdgeFromLinkHeld(self, .{
            .parent = edge.parent,
            .slot_index = edge.exit,
            .child = edge.child,
            .kind = edge.arm_kind,
            .proven = edge.proven,
        }, 0, allow_xproto) orelse return error.InvalidPromotionSet;
        if (validated.kind != edge.kind or validated.resume_pc != edge.resume_pc or
            validated.cell != edge.cell)
            return error.InvalidPromotionSet;
    }

    try self.ensureProvenanceCapacity(edges.len);
    try self.registry.native_physical.promoteSet(edges, region_key, self.config.min_useful);
    if (comptime jitdbg.enabled) {
        if (self.config.debug_log) {
            jitdbg.log("silent-promote: set={d} region={d} len={d}", .{
                self.registry.native_physical.next_promoted_set_id - 1, region_key.region_id, edges.len,
            });
            for (edges, 0..) |edge, i| {
                jitdbg.log("  edge[{d}]: {s}:{d} t={d} ei={d} kind={s} arm={s} -> {s}:{d} t={d} resume={d}", .{
                    i,
                    edge.parent.code.anchor.proto.name,
                    edge.parent.code.anchor.pc,
                    edge.parent.id,
                    edge.exit,
                    @tagName(edge.kind),
                    @tagName(edge.arm_kind),
                    edge.child.code.anchor.proto.name,
                    edge.child.code.anchor.pc,
                    edge.child.id,
                    edge.resume_pc,
                });
            }
        }
    }
}

/// Doc 52 P1: resident promotion — the shared physical validation of
/// `promoteSet` with the RESIDENT authorization branch in place of the
/// activation one. `promotionBelongsToRegion` requires a `region_profit`
/// accumulator and `accum.frozen`; a quiet region has neither, by design.
/// Residency instead requires an armable, live region that is out of the
/// receipt maps (`residentAuthorized`), re-checked at the promotion instant
/// (the streak gate already ran at the caller), plus per-edge region
/// membership. The region stays out of the maps while the set lives, and the
/// registry publisher needs no activation.
pub fn promoteResidentSet(self: *TraceState, edges: []const PromotedEdge, rid: RegionId) !void {
    const key: RegionKey = .{ .region_id = rid, .activation = native_physical.RESIDENT_ACTIVATION };
    // Physical precedence first, exactly as the activation path orders it.
    try self.registry.native_physical.checkPromotable(edges, key);
    try residentProof(self, edges, rid, null);
    try self.ensureProvenanceCapacity(edges.len);
    try self.registry.native_physical.promoteSet(edges, key, self.config.min_useful);
    if (comptime jitdbg.enabled) {
        if (self.config.debug_log) {
            jitdbg.log("silent-promote: RESIDENT set={d} region={d} len={d}", .{
                self.registry.native_physical.next_promoted_set_id - 1, @backingInt(rid), edges.len,
            });
        }
    }
}

/// The resident authorization and per-edge proof shared by publication and
/// revalidation: an authorized region (`residentAuthorized`), every edge a
/// member of it, and link/slot/silent-site identity as the activation path
/// checks it. `held` is the live set's metadata when re-proving a published
/// set (each edge's data cell then holds its metadata address, not 0).
fn residentProof(self: *TraceState, edges: []const PromotedEdge, rid: RegionId, held: ?[]const nativegen.SilentExitMetadata) !void {
    const def = self.region_policy.region_defs.getPtr(rid) orelse return error.InvalidPromotionRegion;
    if (!residentAuthorized(def)) {
        self.dbg("silent-resident: rid={d} unauthorized armable={} tombstoned={} topology={t} resident={} eligible={}", .{
            @backingInt(rid), def.armable, def.tombstoned, def.topology, def.resident, recurrenceEligible(def),
        });
        return error.InvalidPromotionRegion;
    }
    for (edges) |edge| {
        if (!self.edgeMemberOfRegion(edge, rid, true)) {
            self.dbg("silent-resident: rid={d} edge t={d} ei={d} is not a member", .{ @backingInt(rid), edge.parent.id, edge.exit });
            return error.InvalidPromotionRegion;
        }
    }
    for (edges, 0..) |edge, phase| {
        const validated = promotedEdgeFromLinkHeld(self, .{
            .parent = edge.parent,
            .slot_index = edge.exit,
            .child = edge.child,
            .kind = edge.arm_kind,
            .proven = edge.proven,
        }, if (held) |m| @intFromPtr(&m[phase]) else 0, def.caller_keyed) orelse return error.InvalidPromotionSet;
        if (validated.kind != edge.kind or validated.resume_pc != edge.resume_pc or
            validated.cell != edge.cell)
            return error.InvalidPromotionSet;
    }
}

/// Doc 88 §3.4: a region-defs mutation (topology rebuild, region
/// invalidation) demotes every activation set but keeps resident sets
/// published; this re-proves each one against the definitions as they now
/// stand and demotes the ones that no longer hold. Must run after the
/// mutation and before native code runs again.
pub fn revalidateResidentSets(self: *TraceState) void {
    defer self.syncNativeInvalidation();
    const phys = &self.registry.native_physical;
    if (phys.resident_set_count == 0) return;
    var i = phys.promoted_sets.items.len;
    while (i > 0) {
        i -= 1;
        const set = phys.promoted_sets.items[i];
        if (!set.isResident()) continue;
        if (residentProof(self, set.edges, set.region_key.region_id, set.metadata)) |_| {} else |err| {
            self.dbg("silent-resident: revalidation demotes rid={d} ({s})", .{ @backingInt(set.region_key.region_id), @errorName(err) });
            phys.demoteSetReason(i, .trace_invalidation);
        }
    }
}

/// The region-defs mutation funnel that keeps resident sets for
/// `revalidateResidentSets` (doc 88 §3.4).
pub fn demoteActivationSetsForRegionDefsMutation(self: *TraceState) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.demoteActivationSetsForRegionDefsMutation();
}

comptime {
    std.debug.assert(trace_region.PROMOTION_SIG_CAP == PROMOTED_SET_CAP);
}

/// Doc 88 §3.1: the pointer-free signature of a detected set, in the same
/// canonical order.
fn promotionSignature(edges: []const PromotedEdge, out: *[PROMOTED_SET_CAP]trace_region.PromotionSigEdge) []const trace_region.PromotionSigEdge {
    std.debug.assert(edges.len <= PROMOTED_SET_CAP);
    for (edges, out[0..edges.len]) |e, *s| s.* = .{
        .parent_id = e.parent.id,
        .exit = e.exit,
        .child_id = e.child.id,
        .resume_pc = e.resume_pc,
        .cell = e.cell,
        .kind = @backingInt(e.kind),
        .arm_kind = @intCast(@backingInt(e.arm_kind)),
    };
    return out[0..edges.len];
}

fn clearRegionPromotionCandidate(self: *TraceState, rid: RegionId) void {
    if (self.region_policy.region_defs.getPtr(rid)) |d| d.clearPromotionCandidate();
}

/// Production promotion gate: only a full forced-yield ledger from a frozen
/// activation is evidence, and the region's same canonical physical edge
/// sequence must be detected on `promote_after` consecutive observations of
/// that region, with no relation change in between (doc 88 §3.1: the
/// candidate lives on the region's def, so regions that interleave keep
/// separate streaks, and a streak may continue into a later activation).
pub fn considerSilentPromotion(self: *TraceState, entries: []const trace_exec.LedgerEntry) void {
    if (!self.config.silent_promotion_enabled) return;
    if (entries.len != trace_exec.LEDGER_CAP or entries[entries.len - 1].outcome != .yielded) {
        // Doc 88 §3.1 item 3: a short ledger neither counts nor resets any
        // region's candidate. Doc 52: short natural-terminal ledgers carry the recurrence
        // evidence class; every other non-full-cap shape resets the streaks
        // inside the same funnel.
        tryRecurrencePromotion(self, entries);
        return;
    }
    // Doc 52: a full-cap ledger for any region is decisive evidence the
    // observed shape is NOT a short recurring burst — reset every def's
    // recurrence streak at the TOP of this branch, before dormant admission
    // can mutate eligibility (the simplest deterministic ordering).
    resetRecurrenceStreaks(self);
    // Demand-driven admission runs on the same evidence class as candidacy (a
    // full forced-yield ledger) but BEFORE the activation-context resolution:
    // a dormant region is out of the receipt maps, so no activation can be
    // open for it yet — the ledger itself is its only voice.
    tryDormantAdmission(self, entries);
    const ctx = self.region_policy.regionContext() orelse {
        self.dbg("silent-consider: no region context (seed t={d})", .{entries[0].id});
        return;
    };
    const key = self.region_policy.activeRegionForContext(ctx) orelse {
        self.dbg("silent-consider: no active region (seed t={d})", .{entries[0].id});
        return;
    };
    const accum = self.region_policy.region_profit.get(key) orelse {
        self.dbg("silent-consider: no accumulator rid={d}", .{@backingInt(key.region_id)});
        return;
    };
    if (!accum.frozen) {
        self.dbg("silent-consider: accumulator not frozen rid={d}", .{@backingInt(key.region_id)});
        return;
    }
    // Doc 88 §3.1: this episode already promoted its set. The detector
    // skips promoted edges, so the ledger (filled by rows outside the set)
    // says nothing about the region's candidate, which carries the set
    // across the close.
    if (self.registry.native_physical.keyOwnsSet(key)) {
        self.dbg("silent-consider: episode owns its set rid={d}", .{@backingInt(key.region_id)});
        return;
    }
    // Parked-proof reuse (codex C′): a clean `.region_close` parked this
    // region's last proven physical set. Re-promotion still goes through the
    // FULL fail-closed `promoteSet` validation (physical exit ownership, link
    // identity, membership, enterability) against this activation's frozen
    // accumulator — only the observational re-detection and the
    // `promote_after` streak are skipped: the set already proved it chains in
    // a prior activation of this same region, and the full-cap yielded
    // ledger above re-establishes present drain pressure. A proof that fails
    // validation is discarded (take semantics) and the normal detection path
    // resumes below.
    const defs_epoch = if (self.region_policy.region_defs.getPtr(key.region_id)) |d| d.defs_epoch else 0;
    if (self.registry.native_physical.takeParkedProof(key.region_id, defs_epoch)) |parked| {
        defer self.gpa.free(parked);
        // Doc 88 §3.5: the proof promoted in an earlier activation and the
        // ledger above shows pressure in this one, so the cycle outlives the
        // call: publish it resident and stop the per-activation
        // promote/demote. With every slot taken, reuse it here as before.
        switch (publishSpanningResident(self, parked, key)) {
            .published => {
                self.silent_parked_residents +|= 1;
                return;
            },
            .rejected => return,
            .held => {},
        }
        if (self.promoteSet(parked, key)) |_| {
            self.silent_parked_reuses +|= 1;
            self.dbg("silent-promote: parked reuse rid={d} len={d}", .{ @backingInt(key.region_id), parked.len });
            if (self.region_policy.region_defs.getPtr(key.region_id)) |d| {
                d.no_candidate_runs = 0;
                d.clearPromotionCandidate();
            }
            return;
        } else |_| {
            self.dbg("silent-promote: parked proof stale rid={d}", .{@backingInt(key.region_id)});
        }
    }
    const detected = self.detectPromotableSet(entries, key) orelse {
        self.dbg("silent-consider: no promotable set rid={d}", .{@backingInt(key.region_id)});
        // Failed-opportunity settlement (doc 47 Increment B follow-up): a
        // full-cap yielded ledger for an ACTIVE frozen fallback region that
        // yields no promotable candidate means the region was admitted on
        // evidence its physical topology no longer supports. Bounded count,
        // reset by a successful promotion; at the threshold, invalidate — the
        // per-receipt accounting tax has no remaining payoff path.
        if (self.region_policy.region_defs.getPtr(key.region_id)) |d| {
            if (d.fallback_owner and !d.dormant and !d.tombstoned) {
                d.no_candidate_runs +|= 1;
                if (d.no_candidate_runs >= self.config.region_no_candidate_tombstone) {
                    self.dbg("region: no-candidate tombstone rid={d}", .{@backingInt(key.region_id)});
                    self.invalidateRegion(key.region_id);
                }
            }
        }
        clearRegionPromotionCandidate(self, key.region_id);
        return;
    };
    defer self.gpa.free(detected);
    self.silent_promotion_candidates +|= 1;
    const def = self.region_policy.region_defs.getPtr(key.region_id) orelse return;
    var sig_buf: [PROMOTED_SET_CAP]trace_region.PromotionSigEdge = undefined;
    const sig = promotionSignature(detected, &sig_buf);
    const epoch = self.registry.native_physical.promotion_evidence_epoch;
    // Probe: why a streak restarts (no prior candidate, an evidence-epoch
    // bump, or a different set), so a streak that never spans activations
    // can be read off the log.
    const restart: []const u8 = if (comptime !jitdbg.enabled)
        ""
    else if (def.promotion_len == 0)
        "none"
    else if (def.promotion_epoch != epoch)
        "epoch"
    else if (!trace_region.PromotionSigEdge.sameSet(def.promotion_sig[0..def.promotion_len], sig))
        "set"
    else
        "-";
    _ = def.observePromotionCandidate(sig, def.episode, epoch);
    self.dbg("silent-observe: rid={d} episode={d} len={d} streak={d} run={d} restart={s}", .{
        @backingInt(key.region_id), def.episode, sig.len, def.promotion_streak, def.promotion_last_run, restart,
    });
    const threshold = @max(self.config.promote_after, 1);
    if (def.promotion_last_run < threshold) {
        // Doc 88 §3.2: the streak reached the threshold only by spanning
        // episodes, so the cycle outlives the region's close: publish it
        // resident.
        if (def.promotion_streak >= threshold) {
            self.dbg("silent-consider: spanning streak rid={d} streak={d} in-activation={d}", .{
                @backingInt(key.region_id), def.promotion_streak, def.promotion_last_run,
            });
            _ = publishSpanningResident(self, detected, key);
        }
        return;
    }
    self.promoteSet(detected, key) catch |err| {
        switch (err) {
            // §B3.17 R1: the region already owns a live set (e.g. a growth
            // demote is queued but not yet applied). Distinct counter so the
            // churn is visible on the board; the candidate streak resets and
            // regrows from fully-reporting windows after the demote lands.
            error.PromotionRegionOwned => self.silent_rejects.region_owned +|= 1,
            else => self.silent_rejects.no_silent_site +|= 1,
        }
        clearRegionPromotionCandidate(self, key.region_id);
        return;
    };
    // A successful promotion clears the region's failed-opportunity debt
    // (settlement counts only CONSECUTIVE dry runs). It does NOT touch the
    // net-work ledger: "a promotion occurred" is not "the promotion repaid
    // the receipt tax" — repayment is measured in suppressed transitions
    // credited at burst drain (grid_matmul promotes 200+ times while staying
    // net-negative).
    //
    // Doc 88 §3.1: the candidate stays. A lifecycle close demotes the set
    // and leaves the epoch alone, so the next episode's first matching
    // full-cap ledger spans episodes and publishes resident; a negative
    // demotion bumps the epoch and restarts the streak instead.
    if (self.region_policy.region_defs.getPtr(key.region_id)) |d| d.no_candidate_runs = 0;
}

/// Demand-driven admission of dormant regions (doc 47 Increment B
/// follow-up). A fallback-elected region mints DORMANT: excluded from the
/// source/dest receipt maps, so `receiptsInert()` keeps short-circuiting and
/// the per-receipt classify/credit tax is never paid for it. This probe runs
/// once per full-cap forced-yield ledger — the exact evidence that LEDGER_CAP
/// drain pressure exists AND (via the same set proof as candidacy) that the
/// region owns a promotable armed set which could absorb it. One qualifying
/// ledger admits (the existing `promote_after` streak then supplies
/// confirmation before anything is published); repeated failures saturate
/// `admission_failures` and end probing — terminal dormancy, bounding the
/// probe cost on shapes that never qualify (spectral-norm: 2 minted regions,
/// zero promotable ledgers, +16% wall pre-admission-gating).
fn tryDormantAdmission(self: *TraceState, entries: []const trace_exec.LedgerEntry) void {
    if (self.region_policy.region_defs.count() == 0) return;
    // Order-independence (codex): probe EVERY eligible dormant region before
    // publishing anything — hashmap iteration order must never decide which
    // region admits or which regions get charged a failure. Every
    // non-matching eligible region gains a failure; the winner is the
    // MINIMUM matching RegionId (deterministic; two disjoint regions cannot
    // both cover every row of one ledger unless memberships overlap).
    var winner: ?RegionId = null;
    var it = self.region_policy.region_defs.iterator();
    while (it.next()) |e| {
        const d = e.value_ptr;
        if (!recurrenceEligible(d)) continue;
        if (d.admission_failures >= self.config.region_admission_probe_cap) continue;
        // Probe with the candidacy proof. Reject diagnostics are production
        // candidacy telemetry — probes must not pollute them (success or
        // failure), so save/restore around every probe.
        const saved_rejects = self.silent_rejects;
        const probe_key: RegionKey = .{ .region_id = e.key_ptr.*, .activation = 0 };
        if (self.detectPromotableSet(entries, probe_key)) |edges| {
            self.gpa.free(edges);
            self.silent_rejects = saved_rejects;
            if (winner == null or @backingInt(e.key_ptr.*) < @backingInt(winner.?))
                winner = e.key_ptr.*;
        } else {
            self.silent_rejects = saved_rejects;
            d.admission_failures +|= 1;
        }
    }
    const rid = winner orelse return;
    const d = self.region_policy.region_defs.getPtr(rid).?;
    d.dormant = false;
    self.dbg("region: dormant admission rid={d} failures={d}", .{ @backingInt(rid), d.admission_failures });
    // The receipt maps are wholesale-built; rebuild so the admitted region
    // enters them. Safe here: the replay walk has returned (this runs from
    // the post-walk drain tail) and admission only ADDS armability — the
    // stale-bridge sweep sees an unchanged live-armable set.
    self.rebuildRegions();
}

// ---------------------------------------------------------------------------
// Doc 52: recurrence evidence for short natural-terminal bursts.
// ---------------------------------------------------------------------------

comptime {
    // The RegionDef signature arrays deliberately avoid a trace_exec import;
    // this is the pinned equivalence.
    std.debug.assert(trace_mod.RECURRENCE_SIG_CAP == trace_exec.LEDGER_CAP);
}

/// Doc 52: reset every def's recurrence streak. Called for every observed
/// non-qualifying dispatcher ledger — including the full-cap branch — and
/// deliberately unfiltered: resetting a non-eligible def's streak is a no-op
/// semantically and keeps the funnel one loop with no eligibility drift.
pub fn resetRecurrenceStreaks(self: *TraceState) void {
    var it = self.region_policy.region_defs.iterator();
    while (it.next()) |e| e.value_ptr.recurrence_streak = 0;
}

/// A sound region asleep outside the receipt maps: a fallback region born
/// there, or a primary one its accounting put there (`sleepRegion`).
fn recurrenceEligible(d: *const RegionDef) bool {
    return d.dormant and d.armable and !d.tombstoned;
}

/// Who may own a resident set: an armable, live region outside the receipt
/// maps. Doc 52's dormant fallback regions are born there; doc 88's primary
/// regions get there through `resident`, set by `publishSpanningResident`.
/// Either way no activation can credit the set's firings, which is what
/// makes a set without an activation sound.
fn residentAuthorized(d: *const RegionDef) bool {
    return d.armable and !d.tombstoned and d.topology != .vanished and (recurrenceEligible(d) or d.resident);
}

const SpanningOutcome = enum {
    /// Nothing changed: the region cannot own a resident set. The activation
    /// is still open.
    held,
    published,
    /// The activation closed and the region was set to wake at the next
    /// drain; the edges did not publish.
    rejected,
};

/// Doc 88 §3.2–§3.3: publish `edges`, whose streak spanned activations of
/// `key`'s region, as a resident set, and quiet the region. The region's
/// open activation closes (`.resident`, no verdict) and the receipt maps are
/// rebuilt without it before publication, since the rebuild demotes every
/// activation set (resident sets are re-proved, §3.4). Runs from the
/// post-walk drain tail, where dormant admission rebuilds too. A rejected
/// publication puts the region back in the maps at the next drain.
fn publishSpanningResident(self: *TraceState, edges: []const PromotedEdge, key: RegionKey) SpanningOutcome {
    const rid = key.region_id;
    const def = self.region_policy.region_defs.getPtr(rid) orelse return .held;
    if (!def.armable or def.tombstoned or def.dormant) return .held;
    def.resident = true;
    self.closeRegionBecause(key, .resident);
    if (self.pending_region_rebuild) {
        self.rebuildRegions();
    } else {
        // Doc 88 §7.3 follow-up: the graph did not change, only `rid` became
        // quiet. Remove `rid` from the receipt maps in O(|keys(rid)|) instead
        // of rebuilding the whole O(R) topology and re-proving every resident.
        self.region_policy.quietRegionInReceiptMaps(self.gpa, rid) catch {
            self.rebuildRegions();
        };
    }
    promoteResidentSet(self, edges, rid) catch |err| {
        switch (err) {
            error.PromotionRegionIdOwned => self.silent_rejects.region_id_owned +|= 1,
            error.PromotionRegionOwned => self.silent_rejects.region_owned +|= 1,
            else => self.silent_rejects.no_silent_site +|= 1,
        }
        if (self.region_policy.region_defs.getPtr(rid)) |d| {
            d.resident = false;
            d.clearPromotionCandidate();
        }
        self.pending_region_rebuild = true;
        self.dbg("silent-consider: resident publication rejected rid={d} ({s})", .{ @backingInt(rid), @errorName(err) });
        return .rejected;
    };
    self.silent_spanning_residents +|= 1;
    if (self.region_policy.region_defs.getPtr(rid)) |d| {
        d.no_candidate_runs = 0;
        d.clearPromotionCandidate();
    }
    return .published;
}

fn recurrenceSigMatches(d: *const RegionDef, entries: []const trace_exec.LedgerEntry) bool {
    if (d.recurrence_len == 0 or d.recurrence_len != entries.len) return false;
    for (entries, 0..) |row, i| {
        if (d.recurrence_ids[i] != row.id or d.recurrence_exits[i] != row.exit or
            d.recurrence_kinds[i] != @backingInt(row.kind)) return false;
    }
    return true;
}

fn recurrenceSigStore(d: *RegionDef, entries: []const trace_exec.LedgerEntry) void {
    std.debug.assert(entries.len < trace_mod.RECURRENCE_SIG_CAP);
    d.recurrence_len = @intCast(entries.len);
    for (entries, 0..) |row, i| {
        d.recurrence_ids[i] = row.id;
        d.recurrence_exits[i] = row.exit;
        d.recurrence_kinds[i] = @backingInt(row.kind);
    }
}

/// Doc 52: the recurrence funnel — runs once per observed dispatcher ledger
/// that failed the full-cap gate. The steady state is signature-only
/// (fieldwise compares against a handful of defs, allocation-free); the
/// expensive region-total detector runs only at owner resolution of a new
/// signature, budget-bounded by `recurrence_probe_charges` per def.
///
/// A ledger qualifies as a recurrent pure burst iff `len ∈ [2, LEDGER_CAP)`
/// and its final row is a natural terminal in the STRICT class
/// `kind == .deopt ∧ reason == .normal ∧ outcome == .normal` (the same
/// predicate `noteDispatcherLedgerTerminal` keys on — `.normal` outcome
/// alone is overloaded: prologue fails and seed declines are also
/// `.normal`-outcome terminals), or its committed counterpart: a
/// `.committed` row, the guard exit of a doc 89 committed trace, which is
/// always final (the exit restored its record and left the page). Without
/// it a committed nest's cycle never left the ledger: every burst out of it
/// ends in the enclosing loop's committed exit (doc 89 review round 18,
/// +29.5% instructions against entry replay on a three-loop nest).
/// Membership then covers the NON-final rows
/// (`detectPromotableSetMembers` with `member_rows = len - 1`); the terminal
/// row additionally must not itself resolve to a candidate armed edge (an
/// armed chain source with ledger room dispatches onward — a terminal that
/// IS a live candidate means registry and execution disagree; never promote
/// on it).
///
/// P0 scope: evidence only. At the threshold the streak saturates and holds
/// ("held at threshold"); the resident promotion itself is doc 52 P1.
fn tryRecurrencePromotion(self: *TraceState, entries: []const trace_exec.LedgerEntry) void {
    if (self.region_policy.region_defs.count() == 0) return;
    const qualifies = entries.len >= 2 and entries.len < trace_exec.LEDGER_CAP and blk: {
        const term = entries[entries.len - 1];
        const natural = (term.kind == .deopt and term.reason == .normal) or term.kind == .committed;
        break :blk natural and term.outcome == .normal;
    };
    if (!qualifies) {
        resetRecurrenceStreaks(self);
        return;
    }
    // Cheap match: scan ALL eligible defs and take the MINIMUM RegionId whose
    // stored signature equals this ledger — never first-hit, which would make
    // the owner depend on hashmap iteration order (two defs can hold the same
    // signature: overlapping memberships, stale losers).
    var matched: ?RegionId = null;
    var it = self.region_policy.region_defs.iterator();
    while (it.next()) |e| {
        if (!recurrenceEligible(e.value_ptr)) continue;
        if (!recurrenceSigMatches(e.value_ptr, entries)) continue;
        if (matched == null or @backingInt(e.key_ptr.*) < @backingInt(matched.?))
            matched = e.key_ptr.*;
    }
    if (matched) |rid| {
        var it2 = self.region_policy.region_defs.iterator();
        while (it2.next()) |e| {
            if (e.key_ptr.* == rid) {
                e.value_ptr.recurrence_streak +|= 1; // saturating: held at threshold
            } else e.value_ptr.recurrence_streak = 0;
        }
        const d = self.region_policy.region_defs.getPtr(rid).?;
        self.dbg("recurrence: qualify rid={d} len={d} streak={d}/{d}", .{
            @backingInt(rid), entries.len, d.recurrence_streak, self.config.recurrence_promote_after,
        });
        if (d.recurrence_streak < @max(self.config.recurrence_promote_after, 1)) return;
        // Gates BEFORE any expensive work (doc 52, codex round 2 blocker 3).
        if (d.recurrence_probe_charges >= self.config.recurrence_probe_cap) {
            self.dbg("recurrence: probe-cap rid={d}", .{@backingInt(rid)});
            return;
        }
        // A region that already owns its resident set does NOTHING
        // expensive: the saturating streak holds, and the first qualifying
        // drain after the set demotes runs exactly one detector pass. (A
        // live ACTIVATION set does not block — mixed support.) Doc 88 §7.3:
        // there is no cap on resident sets, so no other region holds this.
        if (self.registry.native_physical.regionHasResidentSet(rid)) {
            self.silent_rejects.region_owned +|= 1;
            self.dbg("recurrence: threshold rid={d} held (resident set owned)", .{@backingInt(rid)});
            return;
        }
        // Threshold probe: charged win-or-lose, same rule as owner resolution
        // — this is what bounds repeated threshold attempts on a shape whose
        // registry can no longer produce the candidate.
        d.recurrence_probe_charges +|= 1;
        const saved_rejects = self.silent_rejects;
        const probe_key: RegionKey = .{ .region_id = rid, .activation = 0 };
        const edges = detectPromotableSetMembers(self, entries, probe_key, entries.len - 1) orelse {
            self.silent_rejects = saved_rejects;
            // Evidence proved a repeated execution shape, but the CURRENT
            // registry cannot produce the candidate (timing-note asymmetry).
            // Reset the streak — the charge above already counted.
            resetRecurrenceStreaks(self);
            self.dbg("recurrence: threshold rid={d} probe failed", .{@backingInt(rid)});
            return;
        };
        defer self.gpa.free(edges);
        self.silent_rejects = saved_rejects;
        // Grammar 3: the terminal row must not be a live candidate edge.
        const term = entries[entries.len - 1];
        for (edges) |edge| {
            if (edge.parent.id == term.id and edge.exit == term.exit) {
                resetRecurrenceStreaks(self);
                self.dbg("recurrence: threshold rid={d} terminal is a candidate", .{@backingInt(rid)});
                return;
            }
        }
        promoteResidentSet(self, edges, rid) catch |err| {
            switch (err) {
                error.PromotionRegionIdOwned => self.silent_rejects.region_id_owned +|= 1,
                error.PromotionRegionOwned => self.silent_rejects.region_owned +|= 1,
                else => self.silent_rejects.no_silent_site +|= 1,
            }
            resetRecurrenceStreaks(self);
            self.dbg("recurrence: threshold rid={d} promotion rejected ({s})", .{ @backingInt(rid), @errorName(err) });
            return;
        };
        // Success: the probe budget is a per-promotion-lifetime allowance —
        // reset ONLY here.
        d.recurrence_probe_charges = 0;
        return;
    }
    // Owner resolution — the only other expensive path, budget-bounded.
    // Every probed def is charged, win or lose (alternating valid shapes
    // must saturate, not scan the armed registry forever). The winner is the
    // minimum matching RegionId; non-winning successful probes free their
    // candidate allocation. Reject diagnostics are production candidacy
    // telemetry — save/restore around every probe, as dormant admission does.
    var winner: ?RegionId = null;
    var it3 = self.region_policy.region_defs.iterator();
    while (it3.next()) |e| {
        const d = e.value_ptr;
        if (!recurrenceEligible(d)) continue;
        if (d.recurrence_probe_charges >= self.config.recurrence_probe_cap) continue;
        d.recurrence_probe_charges +|= 1;
        const saved_rejects = self.silent_rejects;
        const probe_key: RegionKey = .{ .region_id = e.key_ptr.*, .activation = 0 };
        if (detectPromotableSetMembers(self, entries, probe_key, entries.len - 1)) |edges| {
            defer self.gpa.free(edges);
            self.silent_rejects = saved_rejects;
            // Grammar 3: the terminal row must not be a live candidate edge.
            const term = entries[entries.len - 1];
            var terminal_is_candidate = false;
            for (edges) |edge| {
                if (edge.parent.id == term.id and edge.exit == term.exit) {
                    terminal_is_candidate = true;
                    break;
                }
            }
            if (terminal_is_candidate) continue;
            if (winner == null or @backingInt(e.key_ptr.*) < @backingInt(winner.?))
                winner = e.key_ptr.*;
        } else {
            self.silent_rejects = saved_rejects;
        }
    }
    const rid = winner orelse {
        // A qualifying ledger that NO def owns still breaks every
        // in-progress streak: the streak is defined over CONSECUTIVE
        // identical observed ledgers, and this observation wasn't identical
        // to any streak-holder's shape.
        resetRecurrenceStreaks(self);
        return;
    };
    var it4 = self.region_policy.region_defs.iterator();
    while (it4.next()) |e| e.value_ptr.recurrence_streak = 0;
    const d = self.region_policy.region_defs.getPtr(rid).?;
    recurrenceSigStore(d, entries);
    d.recurrence_streak = 1;
    self.dbg("recurrence: owner-resolve rid={d} len={d} charges={d}", .{
        @backingInt(rid), entries.len, d.recurrence_probe_charges,
    });
}

pub const DemotionReason = native_physical.DemotionReason;
pub const PendingDemotion = native_physical.PendingDemotion;

pub fn queueDemote(self: *TraceState, id: u32, reason: DemotionReason) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.queueDemote(id, reason);
}

pub fn demoteSet(self: *TraceState, idx: usize) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.demoteSet(idx);
}

pub fn demoteSetReason(self: *TraceState, idx: usize, reason: DemotionReason) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.demoteSetReason(idx, reason);
}

/// `cell` is the physical slot (`PromotedEdge.cell`).
pub fn demoteSetsTouching(self: *TraceState, parent: *Trace, cell: u32) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.demoteSetsTouching(parent, cell);
}

pub fn demoteSetsTouchingTrace(self: *TraceState, trace: *Trace) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.demoteSetsTouchingTrace(trace);
}

pub fn demoteAllSets(self: *TraceState) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.demoteAllSets();
}

pub fn demoteSetsForRegionDefsMutation(self: *TraceState) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.demoteSetsForRegionDefsMutation();
}

pub const SlotMutationReason = native_physical.SlotMutationReason;
pub const PreparedSlotMutation = native_physical.PreparedSlotMutation;

/// Phase 1 of the sole physical slot-write funnel: validates ownership and
/// bounds, and demotes a promotion owning this physical exit.
pub fn prepareSlotMutation(self: *TraceState, parent: *Trace, exit: u32, reason: SlotMutationReason) !PreparedSlotMutation {
    defer self.syncNativeInvalidation();
    return self.registry.native_physical.prepareSlotMutation(parent, exit, reason);
}

/// Phase 2 is infallible and occurs only after the caller's registry mutation.
/// `rowless_ok` is the P2-amendment per-slot gate value for this publication
/// (one-shot→one-shot `.sibling_handoff` only); every disarm/retire passes
/// `false`. See `NativePhysicalRegistry.commitSlotMutation` for the paired
/// ordering contract.
pub fn commitSlotMutation(self: *TraceState, prepared: PreparedSlotMutation, target: usize, rowless_ok: bool) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.commitSlotMutation(prepared, target, rowless_ok);
}

/// Arm a native link (P-E, doc 17 Increment 2.3): point `parent`'s frameless exit
/// slot at `slot_index` to the entry selected from `child` by `kind`, and record
/// the dependency so the link can be reset if either end retires. Re-arming the
/// same slot supersedes the prior record. The registry append happens *before*
/// the slot write so an OOM can never leave an armed-but-untracked slot (which
/// would dangle on the child's retire).
/// Returns `true` iff the link was actually armed (slot written + record kept).
/// Returns `false` (a clean no-op — no slot write, no record) for EVERY reject
/// case, so the caller (2.3b `driveChain`) keeps its accounting identical across
/// modes (P-F): `parent` is not a compiled frameless trace; `slot_index` is out
/// of range; the arm `kind` does not match the slot's guard shape (loop-done vs.
/// non-loop-done, the P-C option-(b) invariant); `child` is not a compiled trace;
/// or `child` lacks the entry `kind` selects (`.link_terminal`→`linked_entry`,
/// `.ordinary_guard`/`.loop_done_linked`→`ordinary_entry`). Deriving the target
/// from `child`+`kind` here (never trusting a caller-supplied address) is what
/// makes the S2 provenance argument hold by construction.
/// INVARIANT: every post-compilation `CompiledTrace.slots[i]` write goes through
/// `prepareSlotMutation` + `commitSlotMutation`.
pub const RegionArmProof = native_physical.RegionArmProof;

pub const ArmRequest = native_physical.ArmRequest;

pub fn armNativeLink(self: *TraceState, parent: *Trace, slot_index: u32, child: *Trace, kind: ArmKind) !bool {
    return arm(self, .{ .parent = parent, .slot_index = slot_index, .child = child, .kind = kind });
}

/// Publish the complete relation before its executable slot. Region policy must
/// supply its proof here, never amend an already-published registry row.
pub fn arm(self: *TraceState, request: ArmRequest) !bool {
    // Doc 63 §5.9: every arming path runs inside a trace-entry receipt, and
    // no entry happens while suspended.
    std.debug.assert(!self.suspended());
    const parent = request.parent;
    const slot_index = request.slot_index;
    const child = request.child;
    const kind = request.kind;
    if (request.region != null and kind != .region_bridge) return false;
    const c = switch (parent.native) {
        .compiled => |*cc| cc,
        else => return false,
    };
    // Logical keys and physical cells differ for frame links. Ordinary kinds
    // name an IR instruction; ret_cont names a bytecode resume PC; call_head
    // names the continuation's terminal IR instruction. Physical translation
    // and bounds are registry-owned.
    switch (kind) {
        .ret_cont => if (slot_index >= parent.code.anchor.proto.code.len) return false,
        .call_head => if (slot_index >= parent.code.instrs.len or parent.code.instrs[slot_index].op != .terminal) return false,
        .glue_caller_next => if (slot_index != 0 or c.glue_caller_next_slot == null) return false,
        // Legacy fixtures may omit synthetic IR while still providing physical
        // slots. Production traces have one physical slot per IR instruction.
        else => if (slot_index >= parent.code.instrs.len and slot_index >= c.slots.len) return false,
    }
    // Doc 39 (v1): no fusion into or out of a PEELED trace. The run wrapper's
    // +1 local-completion adjustment (a peeled first back-edge closes two
    // tier-0 iterations) is applied at the unfused seam only — a fused span's
    // per-hop counts come from the raw rbx ledger, which cannot express the
    // split. Refusing the arm keeps every peeled run unfused and the
    // accounting exact on both sides.
    if (parent.code.peeled or child.code.peeled) return false;
    // Doc 45 D6 (P2): no native link INTO or OUT OF an `inline_effects`
    // page — its guard exit must reach the dispatcher's arm for it, never
    // jump to another trace, and nothing may fuse into a page whose exits
    // the burst machinery has no consumer for (such a page restores its
    // own records like any committed one, doc 89 §6.17, and still takes no
    // link; P2 renames the exclusion, it does not lift it). The one arm out
    // of it is a one-shot's merged exit (`isMergedInlineExit`: no record,
    // with an ordinal), which a sibling handoff may take as from an
    // ordinary one-shot parent. Doc 89 Phase 1: a committed
    // loop parent is refused the same way until Phase 4 gives its exits link
    // consumers. Doc 89 §6.13 (Phase 2): an exit adapter is a P-entry
    // target, so a committed parent may arm one. Doc 89 §6.16: a committed
    // one-shot parent keeps doc 44's kinds, as a precise one does; its
    // handoff exits all replay the entry (asserted below).
    // Doc 89 §6.13 (Phase 4b): a committed CHILD is entered at its anchor
    // with the anchor's entry state, exactly like an entry-replay one; only
    // its exits differ, and every row they end a burst with now has a
    // consumer (`replayLedger`'s `.committed` arm; merged exits are
    // ordinary `.deopt` rows). A linked entry still needs every loop-done
    // guard to restore its own record (`linked_loop_done_ok`, below).
    const child_ok = !child.code.inline_effects;
    const parent_committed = parent.code.deopt_mode == .committed and !parent.code.inline_effects;
    // Doc 89 §6.15 item 8: every caller leaves a committed loop-done to the
    // exit side, so a committed parent never asks for `.loop_done_linked`;
    // the switch below refuses it in release all the same.
    if (std.debug.runtime_safety) std.debug.assert(!(kind == .loop_done_linked and parent_committed));
    if (std.debug.runtime_safety and kind == .sibling_handoff and parent_committed and
        trace_mod.isOneShotAnchor(parent.code.anchor.pc))
        std.debug.assert(parent.code.exitReplaysEntry(slot_index));
    if (parent.code.deopt_mode != .entry_replay or !child_ok) {
        const one_shot_frame_ok = switch (kind) {
            .ret_cont, .call_head => true,
            .sibling_handoff => trace_mod.isOneShotAnchor(parent.code.anchor.pc) and
                (!parent.code.inline_effects or trace_exit_attach.isMergedInlineExit(&parent.code, slot_index)),
            // Doc 89 §6.15 item 8: a committed loop-done takes the exit side
            // past the loop (`.exit_side` above), never `.loop_done_linked`,
            // which stays an entry-replay arm (the `else` below).
            .exit_side => parent_committed and child_ok,
            // Caller mismatches precede both the register shift and any
            // body work. Commitment only changes the latter’s exits.
            .glue_caller_next => parent_committed and child_ok and parent.code.isGlue() and child.code.isGlue(),
            // Doc 89 §6.13 (Phase 8): a `.link` terminal is not an exit.
            // The committed continuation finished its body, wrote back its
            // slot-bound values and enters the inner root at its entry with
            // the root's full entry state — a P-entry target whose P is the
            // root's anchor. Its guard exits stay refused below this switch
            // like every committed parent's anchor-entry kinds, and so does
            // every other slot: only the `.link` terminal itself qualifies.
            .link_terminal => parent_committed and child_ok and
                slot_index + 1 == parent.code.instrs.len and parent.code.instrs[slot_index].op == .link,
            else => false,
        };
        if (!one_shot_frame_ok) return false;
    }
    // P-C option (b) invariant (2.3c-0a): a numeric-for loop-done guard's slot is
    // exclusively its linked-materialized exit. Enforce that the arm's declared kind
    // matches the slot's guard shape — a mismatch is a wiring bug (assert in debug),
    // and fail closed (leave the slot unarmed) in release. The emission half (0f)
    // already routes a loop-done ordinary deopt around `slot[ei]`; this closes the
    // arming half so no ordinary/link arm can ever write a loop-done slot (and no
    // loop-done arm can land on a non-loop-done slot).
    const is_loopdone = isLoopDoneGuardIndex(parent, slot_index);
    // Doc 44 D10 (round 4, durable invariant) / D12b: one-shot-anchored slots
    // (head + cont) carry ONLY `.sibling_handoff` arms. Enforced here at the
    // single arm funnel — not just at the request sites — so the guarantee
    // survives future arm paths. (D12c's `.ret_cont`/`.call_head` kinds will
    // widen this switch as first-class branches.)
    // A glue body cannot transfer until its slot writes and physical motion
    // agree. Caller-chain misses precede the body; links finish the motion.
    if (parent.code.isGlue() and kind != .link_terminal and kind != .glue_caller_next) return false;
    const head_parent = trace_mod.isOneShotAnchor(parent.code.anchor.pc);
    // Loop-grammar links replay through `replayLedgerFrom`, which models only
    // `.loop`/`.link` owners and panics on a stitched loop root's `.terminal`
    // shape (`.head_terminal` or non-body `.deopt`/`.seed_*_decline`).
    const is_loop_grammar_arm = switch (kind) {
        .loop_done_linked, .link_terminal, .ordinary_guard, .region_bridge, .sibling_handoff => !head_parent,
        .ret_cont, .call_head, .exit_side, .glue_caller_next => false,
    };
    if (is_loop_grammar_arm and (parent.code.endsInTerminal() or child.code.endsInTerminal()))
        return false;
    switch (kind) {
        .loop_done_linked => {
            std.debug.assert(is_loopdone);
            if (!is_loopdone) return false;
            if (head_parent) return false;
            // A page with a loop-done guard that declined the linked flush
            // never runs in link mode (the dispatcher and the `.link_terminal`
            // case below), so no loop-done exit of it ever fires linked: an
            // arm would be dead.
            if (!c.linked_loop_done_ok) return false;
        },
        .link_terminal => {
            std.debug.assert(!is_loopdone);
            if (is_loopdone) return false;
            if (head_parent) return false;
            // The child runs in linked mode from `linked_entry`; a loop-done
            // guard of it that declines the flush would end the loop in an
            // ordinary deopt mid-fusion, which `replayLedger` does not model.
            switch (child.native) {
                .compiled => |*cc| if (!cc.linked_loop_done_ok) return false,
                else => {},
            }
        },
        .ordinary_guard => {
            std.debug.assert(!is_loopdone);
            if (is_loopdone) return false;
            if (head_parent) return false;
            // A-v bridge candidates must remain at shared_exit. In particular,
            // the older M1 ordinary-source arm must not accidentally publish a
            // composite back-edge into the new armed body.
            if (parent.code.isBridgeCandidate(slot_index)) return false;
        },
        .region_bridge => {
            std.debug.assert(!is_loopdone);
            if (is_loopdone) return false;
            if (head_parent) return false;
        },
        // Part S: same slot shape as `.ordinary_guard` (the stub is literally
        // the same code path) — never a loop-done slot (that one is reserved
        // for `.loop_done_linked`), never a bridge candidate (whose stub takes
        // the A-v bridge body instead of the plain resolve-through-slot path).
        .ret_cont => {
            if (!head_parent or trace_mod.anchorKind(child.code.anchor.pc) != .cont) return false;
            if (parent.code.anchor.proto != child.code.anchor.proto) return false;
            if (trace_mod.contAnchorPc(slot_index) != child.code.anchor.pc) return false;
            if (!self.stubEnterable(child, .ordinary, child.code.anchor.proto)) return false;
        },
        .call_head => {
            if (trace_mod.anchorKind(parent.code.anchor.pc) != .cont or
                trace_mod.anchorKind(child.code.anchor.pc) != .head) return false;
            if (parent.code.anchor.proto != child.code.anchor.proto) return false;
            if (!self.stubEnterable(child, .ordinary, child.code.anchor.proto)) return false;
        },
        .sibling_handoff => {
            std.debug.assert(!is_loopdone);
            if (is_loopdone) return false;
            if (parent.code.isBridgeCandidate(slot_index)) return false;
            // Doc 44 D10: a head arm's fused ledger grammar has no
            // `seed_hash_decline` terminal — the burst consumer cannot replay
            // a hash-seeded child's tier-1a rerun mid-episode. Exclude the
            // case at ARM time instead of teaching the consumer about it.
            if (head_parent) {
                const child_cc = switch (child.native) {
                    .compiled => |*cc| cc,
                    else => return false,
                };
                if (child_cc.has_hash_seed) return false;
            }
            // Re-proved at arm time, not merely trusted from the watch: this is
            // the predicate that makes the handoff sound (`exitIsPreEffect`), and
            // the validator is the last gate before a physical slot is patched.
            if (!exitIsPreEffect(parent, slot_index)) return false;
            // The defining property: parent and child share an anchor.
            if (child.code.anchor.proto != parent.code.anchor.proto or
                child.code.anchor.pc != parent.code.anchor.pc) return false;
            if (head_parent and !siblingHandoffCompatible(parent, slot_index, child))
                return false;
            // B-iv.3 (doc 22 §B.5): the page prologue owns the seeding
            // (§B.4), so a seeded child IS stub-enterable when its episode
            // ctx is fresh — consult the shared predicate instead of the
            // pre-B-iv "ordinary_entry cannot seed" blanket rule.
            if (!self.stubEnterable(child, .ordinary, child.code.anchor.proto)) return false;
        },
        // Doc 56 Phase 5: an attached exit's published adapter jumps into a
        // `.link` continuation anchored at the exit's resume pc `P` (the
        // adapter left the slab coherent there), or (doc 64 step 3) into the
        // loop root behind a `.loop` marker at `P` — `exitSideTarget`. The
        // physical cell is the exit-side cell, resolved by the registry.
        .exit_side => {
            if (head_parent) return false;
            if (!parent.code.exitAttachable(slot_index)) return false;
            if (parent.exitSideAt(slot_index) != .attached) return false;
            if (!c.exitSidePublished(slot_index)) return false;
            if (exitSideTarget(parent, slot_index, child) == null) return false;
            if (!self.stubEnterable(child, .ordinary, child.code.anchor.proto)) return false;
        },
        .glue_caller_next => {
            if (!parent.code.isGlue() or !child.code.isGlue()) return false;
            if (parent == child) return false;
            if (parent.code.anchor.proto != child.code.anchor.proto or
                parent.code.anchor.pc != child.code.anchor.pc) return false;
            if (c.glue_caller_next_slot == null) return false;
            if (!self.stubEnterable(child, .ordinary, parent.code.anchor.proto)) return false;
            // A full caller miss follows these slots without returning to
            // the VM. Enforce acyclicity even for direct arm requests.
            if (glueCallerReaches(self, child, parent)) return false;
        },
    }
    defer self.syncNativeInvalidation();
    self.registry.native_physical.debug_log = self.config.debug_log;
    const outcome = try self.registry.native_physical.publishValidatedLink(request);
    if (outcome == .changed) self.noteMembershipGrowth(parent, slot_index, child, kind);
    return outcome != .declined;
}

/// B-3d (doc 17 §B3.17 R1, §B3.18 R7): the membership-growth trigger. A
/// successful fresh arm (or changed-relation re-arm) of an edge that would be
/// a candidate member of a region owning a live promoted set means that set no
/// longer covers the region's armed-edge population — its rows would surface
/// only in suffix ledgers, which candidacy deliberately never reads, so the
/// residue would be permanent. Demote the set; candidacy then regrows from
/// fully-reporting windows with the region-total candidate (`promote_after`
/// consecutive identical sets re-promotes). Evaluated at the single
/// `armNativeLink` funnel — every production arm path routes through it — and
/// only AFTER a successful arm. Growth is needed only for UN-owned edges: an
/// owned slot cannot take the fresh-arm branch, an identical owned re-arm
/// short-circuits above, and a changed-relation owned re-arm already demoted
/// via `prepareSlotMutation`. Arming is deterministic, so the demotion instant
/// is reproducible across the replay modes. Demotion follows `demoteSetReason`
/// semantics — queued mid-walk, immediate at depth 0 — and the backwards
/// iteration keeps the depth-0 `swapRemove` sound.
pub fn noteMembershipGrowth(self: *TraceState, parent: *Trace, slot_index: u32, child: *Trace, kind: ArmKind) void {
    if (self.registry.native_physical.promotedSets().len == 0 and
        self.registry.native_physical.parked_proofs.items.len == 0) return;
    // Doc 56 Phase 6: ownership is by physical cell (an exit-side arm's is
    // its `exitSideSlot`).
    const cell = switch (parent.native) {
        .compiled => |*c| native_physical.promotedCell(c, kind, slot_index) orelse return,
        else => return,
    };
    if (self.registry.native_physical.cellIsPromoted(parent.id, cell))
        return;
    // No silent site (or otherwise failing arm-shape validation) means the
    // edge can never be a candidate member, so it cannot outgrow a set. Same
    // per-edge core as candidacy below (§B3.18 R7: one membership predicate);
    // the bridge stamp is not required here because the trigger runs before
    // `tryArmRegionBridge`'s restamp — see `edgeMemberOfRegion`. The edge is
    // the record the arm just wrote, so its target (proven or checked, doc
    // 89 §6.15 part 1b) is the one in the cell.
    const link = self.registry.native_physical.linkAtCell(parent, cell) orelse return;
    std.debug.assert(link.child == child and link.kind == kind and link.slot_index == slot_index);
    const edge = self.promotedEdgeFromLink(link) orelse return;
    var i = self.registry.native_physical.promotedSets().len;
    while (i > 0) {
        i -= 1;
        const s = self.registry.native_physical.promotedSets()[i];
        if (!self.edgeMemberOfRegion(edge, s.region_key.region_id, false)) continue;
        self.dbg("membership growth: parent id={d} slot={d} kind={s} demotes set={d} region={d}", .{
            parent.id, slot_index, @tagName(kind), s.id, s.region_key.region_id,
        });
        self.demoteSetReason(i, .membership_growth);
    }
    // Parked proofs hold to the SAME region-total invariant (§B3.17 R1,
    // codex round-4 blocker): a proof is a claim that its set covered the
    // region's whole armed-edge population, and a new armable member edge of
    // that region falsifies the claim — reuse would promote a set whose
    // uncovered rows surface only in suffix ledgers, permanently. An edge
    // already IN the proof changes nothing physically and may stay (identical
    // convergence re-arms short-circuit before this trigger anyway; the
    // covered check is belt-and-braces).
    var j = self.registry.native_physical.parked_proofs.items.len;
    while (j > 0) {
        j -= 1;
        const p = self.registry.native_physical.parked_proofs.items[j];
        if (!self.edgeMemberOfRegion(edge, p.region_id, false)) continue;
        var covered = false;
        for (p.edges) |pe| {
            if (pe.parent.id == edge.parent.id and pe.exit == edge.exit and
                pe.child.id == edge.child.id and pe.kind == edge.kind and
                pe.arm_kind == edge.arm_kind and pe.resume_pc == edge.resume_pc and
                pe.cell == edge.cell and pe.proven == edge.proven)
            {
                covered = true;
                break;
            }
        }
        if (covered) continue;
        self.dbg("membership growth: drops parked proof region={d}", .{@backingInt(p.region_id)});
        self.registry.native_physical.dropParkedProof(p.region_id);
    }
}

/// 2.3c-2e (2c-E): the single shared arm point for the loop-done half of the
/// native cycle — point inner root `inner`'s numeric-`for` loop-done guard slot
/// at continuation `cont`'s `ordinary_entry`, so the next time that loop-done
/// fires natively it commits the linked snapshot and jumps STRAIGHT into the
/// continuation under the shared frame (no Zig re-entry). Fail-closed and
/// opportunistic: every gate below `return`s silently (an unarmed slot keeps the
/// dispatcher path, which is always correct); it never panics.
///
/// Target contract: `ordinary_entry`, NOT `linked_entry` — the continuation is a
/// `.link` trace with no numeric-for loop-done of its own, and `ordinary_entry`
/// clears any inherited linked mode (entry-stub contract, 2.3c-0c).
/// 2c-E site 4 (arming convergence, `.link` edition — 2026-08-12): fail-closed
/// arm of a continuation/ramp's `.link` terminal slot → the inner root its
/// `aux` names. The `.loop_done_linked` twin of this convergence has existed
/// since 2c-E (site 3, `armLoopDoneLink` above); without the `.link` side, a
/// `.link` trace reached ONLY through ledger replay never armed — the scalar
/// call-A arm site reads `current_link` AFTER the driver swap, so it only
/// ever arms post-loop continuations, never entry ramps. Measured on nsieve
/// N=7 before this site landed: 6931 of ~7000 native spans per run ended at
/// the prime ramp's unarmed `.link` (one runtime seam per prime), capping the
/// fused region complex at ~5% of primes. Every gate mirrors the scalar site
/// + `replayLedger`'s own fused-successor validation, so an armed slot can
/// only dispatch a successor the replay grammar would accept.
pub fn armLinkTerminal(self: *TraceState, cont: *Trace, inner: *Trace, safe_to_arm: bool) void {
    // Observation blackout (2.3c-0e): never widen an armed cycle while suspend /
    // replay-line recording is active.
    if (!safe_to_arm) return;
    // The parent must end in a `.link` terminal whose aux names the inner root.
    if (cont.code.instrs.len == 0) return;
    const term = cont.code.instrs[cont.code.instrs.len - 1];
    if (term.op != .link) return;
    // The child must be the shape `replayLedger`'s fused `.link_terminal`
    // successor validation release-panics on anything but: an inner loop
    // root in the same proto at exactly the `.link`-named PC (B-iv.3:
    // seeded roots included — enterability checked below).
    if (!isInnerLoopRoot(inner, cont.code.anchor.proto, @intCast(term.aux))) return;
    // Both ends need native code: the parent for its slot table, the child for
    // the `linked_entry` the arm derives (`armNativeLink` re-checks; missing
    // native on either side must no-op silently, not assert).
    if (self.nativeFor(cont) == null or self.nativeFor(inner) == null) return;
    // B-iv.3 (doc 22 §B.5): mirror the scalar call-A arm site's widened
    // gate — a seeded inner arms only while stub-enterable (fresh ctx).
    if (!self.stubEnterable(inner, .linked, cont.code.anchor.proto)) return;
    const slot: u32 = @intCast(cont.code.instrs.len - 1);
    const armed = self.armNativeLink(cont, slot, inner, .link_terminal) catch false;
    if (armed) self.native_link_arms +|= 1;
}

pub fn armLoopDoneLink(self: *TraceState, inner: *Trace, guard_idx: u32, safe_to_arm: bool) void {
    // Observation blackout (2.3c-0e): never widen an armed cycle while suspend /
    // replay-line recording is active.
    if (!safe_to_arm) return;
    // The exit must be a real in-bounds loop-done guard on `inner`. Checked
    // explicitly HERE, not delegated to `armNativeLink`'s kind invariant: that
    // invariant's debug half is an assert (a wiring-bug tripwire), whereas a
    // mid-loop or prologue-fail exit index is a legitimately reachable input at
    // the call sites and must no-op silently.
    if (guard_idx == std.math.maxInt(u32) or guard_idx >= inner.code.instrs.len) return;
    if (!isLoopDoneGuardIndex(inner, guard_idx)) return;
    // Doc 89 §6.15 item 8: a committed loop-done is the exit side's.
    if (inner.code.deopt_mode == .committed) return;
    const post_pc = guardExitPc(inner.code.instrs[guard_idx]) orelse return;
    // B-4 (§B4.3 D3'): the arm target is CANONICAL — resolved positionally
    // at `post_pc` through the shared selector, never taken from whatever
    // continuation the caller happened to be holding. A caller-supplied
    // candidate could alternate between eligible siblings across paths,
    // and every changed relation is a slot mutation that resets promotion
    // candidacy (§B4.7 MAJOR-2); the selector is a pure function of the
    // cache, so the relation is stable and identical re-arms short-circuit
    // at the `armNativeLink` funnel (B-3d.1 R6).
    const target = self.resolveLoopDoneCont(inner.code.anchor.proto, post_pc, null).arm orelse return;
    self.armLoopDoneLinkTo(inner, guard_idx, post_pc, target);
}

/// The targeted arm worker: `cont` is the canonical selector's choice (or
/// the terminal drain's already-resolved `sel.arm` — one selection per
/// event, D4'). P-G eligibility is re-validated fail-closed — cheap, and it
/// keeps the invariant local rather than trusting the caller.
/// Doc 87 Phase 2: arm a loop root's numeric-`for` loop-done slot to a
/// compiled Shape A glue trace's `ordinary_entry`.
pub fn armGlueLoopDoneLink(self: *TraceState, inner: *Trace, guard_idx: u32, post_pc: u32, glue: *Trace, safe_to_arm: bool) void {
    if (!safe_to_arm) return;
    if (!glue.code.isGlue()) return;
    if (guard_idx == std.math.maxInt(u32) or guard_idx >= inner.code.instrs.len) return;
    if (!isLoopDoneGuardIndex(inner, guard_idx)) return;
    // Doc 89 §6.15 item 8: a committed loop-done is the exit side's (its
    // glue target binds through `maybeArmGlueWithSrc`).
    if (inner.code.deopt_mode == .committed) return;
    if (glue.code.anchor.proto != inner.code.anchor.proto or glue.code.anchor.pc != post_pc) return;
    if (glue.code.instrs.len == 0 or glue.code.instrs[glue.code.instrs.len - 1].op != .link) return;
    _ = self.nativeFor(glue) orelse return;
    if (!self.stubEnterable(glue, .ordinary, inner.code.anchor.proto)) return;
    for (self.registry.native_physical.armedLinks()) |l| {
        if (l.parent == inner and l.slot_index == guard_idx and l.kind == .loop_done_linked) {
            if (l.child == glue) return;
            if (l.child.code.isGlue()) {
                if (glueCallerReaches(self, glue, l.child)) break;
                _ = armGlueCallerChain(self, l.child, glue);
                return;
            }
        }
    }
    const armed = self.armNativeLink(inner, guard_idx, glue, .loop_done_linked) catch false;
    if (armed) {
        self.glue_stats.arms +|= 1;
        self.native_loopdone_link_arms +|= 1;
    }
}

/// Doc 87 Phase 5c: maximum sibling glues linked along one `glue_caller_next`
/// polymorphic caller-dispatch chain (bounds linear walks).
const MAX_GLUE_CALLER_CHAIN: usize = 8;

/// The glue `glue`'s caller miss dispatches to, if one is armed.
fn glueCallerNext(self: *const TraceState, glue: *const Trace) ?*Trace {
    for (self.registry.native_physical.armedLinks()) |l| {
        if (l.parent == glue and l.kind == .glue_caller_next) return l.child;
    }
    return null;
}

/// Whether `from`'s caller misses lead to `target`. Each exit appends to the
/// chain of its own head, and a glue has one next, so chains of several exits
/// merge: `from` may already continue into the chain it is to be appended to.
/// Appending it would close a circle, which native code follows forever once
/// a caller fits none of its glues. An exit whose head `from` reaches is
/// pointed at `from` instead, and still finds every glue it found before.
/// The walk is not cut at `MAX_GLUE_CALLER_CHAIN`, which merged chains exceed;
/// it ends because no circle is ever armed.
fn glueCallerReaches(self: *const TraceState, from: *const Trace, target: *const Trace) bool {
    var cur = from;
    while (cur != target) cur = glueCallerNext(self, cur) orelse return false;
    return true;
}

/// Doc 87 Phase 5c: true iff `target_id` is reachable from `head` via armed
/// `.glue_caller_next` links. Used by silent-set evidence validation when a
/// parent's armed head glue tail-dispatched to a chained sibling without
/// writing an intermediate ledger row.
pub fn glueCallerChainContains(self: *const TraceState, head: *const Trace, target_id: u32) bool {
    // Same unbounded walk as `glueCallerReaches`: chains of distinct exits can
    // merge past `MAX_GLUE_CALLER_CHAIN`, and `arm` forbids cycles.
    var cur: *const Trace = head;
    while (cur.id != target_id) cur = glueCallerNext(self, cur) orelse return false;
    return true;
}

/// Doc 87 Phase 5c: append `glue` to the tail of `head`'s `glue_caller_next`
/// chain if not already present, within `MAX_GLUE_CALLER_CHAIN`, and not
/// itself leading into that chain (`glueCallerReaches`). Never
/// overwrites the parent's head slot, preventing ping-pong when one helper loop
/// is called from multiple return sites.
fn armGlueCallerChain(self: *TraceState, head: *Trace, glue: *Trace) bool {
    if (!head.code.isGlue() or !glue.code.isGlue()) return false;
    if (head.code.anchor.proto != glue.code.anchor.proto or
        head.code.anchor.pc != glue.code.anchor.pc) return false;
    var cur: *Trace = head;
    var steps: usize = 0;
    while (steps < MAX_GLUE_CALLER_CHAIN) : (steps += 1) {
        if (cur == glue) return false;
        cur = glueCallerNext(self, cur) orelse break;
    }
    if (cur == glue or steps + 1 >= MAX_GLUE_CALLER_CHAIN) return false;
    // Reject before demoting a live set; the publication funnel checks
    // the same invariant for direct requests.
    if (glueCallerReaches(self, glue, cur)) return false;
    if (!self.stubEnterable(glue, .ordinary, head.code.anchor.proto)) return false;
    // Demote any active silent set touching `cur` once so the newly chained
    // sibling's `.link_terminal` edge joins the next silent promotion.
    self.registry.native_physical.demoteSetsTouchingTrace(cur);
    const armed = self.armNativeLink(cur, 0, glue, .glue_caller_next) catch false;
    if (armed) {
        self.glue_stats.arms +|= 1;
        self.dbg("glue-caller-chain: head={d} tail={d} -> child={d} at pc={d}", .{
            head.id, cur.id, glue.id, glue.code.anchor.pc,
        });
    }
    return armed;
}

/// Doc 87 Phase 2: arm a compiled Shape A glue trace's `.link` terminal slot
/// to the target proto's compiled loop root (`linked_entry`).
pub fn armGlueTerminalLink(self: *TraceState, glue: *Trace, safe_to_arm: bool) void {
    if (!safe_to_arm) return;
    const gm = if (glue.code.glue) |*g| g else return;
    if (glue.code.instrs.len == 0) return;
    const slot: u32 = @intCast(glue.code.instrs.len - 1);
    const link_ins = glue.code.instrs[slot];
    if (link_ins.op != .link) return;
    const target_pc: u32 = @intCast(link_ins.aux);
    const target_proto = gm.target_proto;
    // Doc 89 §6.15 item 8 (round 14): the root the glue's close validated
    // (`TraceCode.link_root`) when it is eligible, else the most-hit
    // eligible one. Arming stays a pure function of the code and the cache.
    var recorded: ?*Trace = null;
    var best: ?*Trace = null;
    var best_hits: u64 = 0;
    var it = self.registry.tracesAt(.{ .proto = target_proto, .pc = target_pc, .proto_id = target_proto.id });
    while (it.next()) |t| {
        // Doc 89 §6.13 (Phase 4): a committed root is entered linked at its
        // anchor exactly like an entry-replay one (`arm` admits a committed
        // `.link_terminal` child); `linked_loop_done_ok` below still demands
        // every loop-done guard restore its own record. Precise pages are
        // only entered through the dispatcher.
        if (t.code.isGlue() or t.code.peeled or t.code.inline_effects) continue;
        if (t.code.instrs.len == 0 or t.code.instrs[t.code.instrs.len - 1].op != .loop) continue;
        const nt = self.nativeFor(t) orelse continue;
        if (!nt.linked_loop_done_ok or nt.linked_entry == null) continue;
        const ent = self.stubEnterability(t, .linked, target_proto);
        if (ent != .ok and ent != .no_episode) continue;
        if (glue.code.link_root == t.id) recorded = t;
        if (best == null or t.hit_count > best_hits) {
            best = t;
            best_hits = t.hit_count;
        }
    }
    const target = recorded orelse best orelse return;
    for (self.registry.native_physical.armedLinks()) |l| {
        if (l.parent == glue and l.slot_index == slot and l.child == target and l.kind == .link_terminal) return;
    }
    const armed = self.armNativeLink(glue, slot, target, .link_terminal) catch false;
    if (armed) {
        self.glue_stats.arms +|= 1;
        self.native_link_arms +|= 1;
    }
}

pub fn armLoopDoneLinkTo(self: *TraceState, inner: *Trace, guard_idx: u32, post_pc: u32, cont: *Trace) void {
    if (cont.code.isGlue()) return;
    // Doc 89 §6.15 item 8: a committed loop-done is the exit side's.
    if (inner.code.deopt_mode == .committed) return;
    // Continuation eligibility (P-G): a `.link` trace anchored exactly at
    // the guard's post-loop PC in the same proto — the shape `replayLedger`'s
    // `.loop_done_linked` successor validation release-panics on, so anything
    // else must stay unarmed. B-iv.3 (doc 22 §B.5): seeded continuations
    // qualify when stub-enterable — checked AFTER `nativeFor` (the predicate
    // never compiles), mirroring the widened replay assert.
    if (!(cont.code.instrs.len != 0 and cont.code.instrs[cont.code.instrs.len - 1].op == .link)) return;
    if (!(cont.code.anchor.proto == inner.code.anchor.proto and cont.code.anchor.pc == post_pc)) return;
    // `ordinary_entry` is optional — a missing entry (e.g. a test stub or an
    // unsupported compile) leaves the slot unarmed, never `.?`-traps.
    _ = self.nativeFor(cont) orelse return;
    if (!self.stubEnterable(cont, .ordinary, inner.code.anchor.proto)) return;
    const armed = self.armNativeLink(inner, guard_idx, cont, .loop_done_linked) catch false;
    if (armed) self.native_loopdone_link_arms +|= 1;
}

/// Lifetime-safe teardown of every armed link touching `t` (P-E, doc 17). Called
/// *before* `t.destroy` in `removeTrace`. Two directions, both keyed by trace
/// identity so the result is independent of which end retires first:
///   - `t` is a link *target* (child): reset each surviving parent's slot back to
///     `shared_exit`, so once `t`'s arena slot returns to the reuse free-list no
///     parent still jumps into what may become foreign code.
///   - `t` is a link *source* (parent): its slot array is about to be freed, so
///     just drop the record (no slot to preserve) — a later child-retire must not
///     write through the freed slot.
/// The slot address is re-derived from the live `parent` here, never cached, so it
/// is always valid at the moment of the write.
pub fn resetLinksTouching(self: *TraceState, t: *Trace) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.debug_log = self.config.debug_log;
    self.registry.native_physical.resetLinksTouching(&self.registry.mcode_arena, t);
}

/// Disarm-on-unsafe (2.3c-0e, doc 17; Bart's chosen cycle bound). Reset EVERY
/// armed native link's parent slot back to `shared_exit` and clear the registry.
/// Called from the dispatcher when it is about to run native while an
/// observation/suspend/replay window is active (`safe_to_arm == false`), so no
/// native→native handoff fires through a patched slot and skips the dispatcher's
/// safepoint/GC boundary. The next handoff attempt then returns to the dispatcher,
/// which re-establishes the boundary and — once safe again — may re-arm.
///
/// Inert while nothing is armed (the guard makes it a single length check).
/// Idempotent: after a call the registry is empty, so a second call is a no-op —
/// which edge-triggers it in practice (disarm once on entering the unsafe window,
/// then nothing until arming resumes). The slot address is re-derived from the
/// live `parent`, never cached, exactly as `resetLinksTouching` does.
pub fn disarmAllLinks(self: *TraceState) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.debug_log = self.config.debug_log;
    self.registry.native_physical.disarmAllLinks(&self.registry.mcode_arena);
}

/// Doc 64 §15 (1d): does `link` depend on region `id`, whose def has
/// `member_points`? A `.region_bridge` armed on `id`'s proof; a link whose
/// parent and child anchors are both member points (one of the edges the
/// region's window judged — `edgeMemberOfRegion`'s test, read raw so a
/// tombstoned def still answers); and, for a gate, a link into the gated
/// owner, which would otherwise jump past the dispatch gate. Everything else
/// was armed on per-trace evidence the region never authorized.
pub fn linkDependsOnRegion(link: NativeLink, id: RegionId, member_points: []const ProgramPoint, gated: ?AnchorKey) bool {
    if (link.kind == .region_bridge and link.region_id != null and link.region_id.? == id) return true;
    if (gated) |g| {
        const c = link.child.code.anchor;
        if (c.proto == g.proto and c.pc == g.pc) return true;
    }
    return hasMemberPoint(member_points, link.parent.code.anchor) and
        hasMemberPoint(member_points, link.child.code.anchor);
}

fn hasMemberPoint(member_points: []const ProgramPoint, a: AnchorKey) bool {
    for (member_points) |p| {
        if (p.proto_id == a.proto_id and p.source_pc == a.pc) return true;
    }
    return false;
}

/// Doc 64 §15 (1d): tear down region `id`'s own links instead of the whole
/// registry — the links `linkDependsOnRegion` names, with `gated` the owner a
/// window gate just struck (null for `invalidateRegion`). Sets and parked
/// proofs that share a removed cell go with it through `prepareSlotMutation`;
/// the region's own parked proof is dropped here. Marks first and sweeps
/// through `disarmCondemned`, so a request mid-replay-walk defers to
/// `applyPendingDisarms` with its answer already fixed. A def that is gone
/// fails closed to `disarmAllLinks`.
pub fn disarmRegionLinks(self: *TraceState, id: RegionId, gated: ?AnchorKey) void {
    defer self.syncNativeInvalidation();
    const phys = &self.registry.native_physical;
    phys.debug_log = self.config.debug_log;
    const def = self.region_policy.region_defs.getPtr(id) orelse {
        phys.disarmAllLinks(&self.registry.mcode_arena);
        return;
    };
    phys.dropParkedProof(id);
    var marked: usize = 0;
    for (phys.armed_links.items) |*link| {
        if (!linkDependsOnRegion(link.*, id, def.member_points, gated)) continue;
        link.condemned = true;
        marked += 1;
    }
    self.dbg("disarmRegionLinks: rid={d} resetting {d} of {d} armed links", .{ @backingInt(id), marked, phys.armed_links.items.len });
    if (marked != 0) phys.disarmCondemned(&self.registry.mcode_arena);
}

/// Part S: drop a `.sibling_handoff` link's parent-side latch. EVERY path that
/// removes an armed link must call this, or `hasArmedSiblingHandoff`'s fast reject
/// stops being an exact necessary condition (it would keep saying "maybe" for a
/// parent with no link, costing a registry scan) and the watch could never
/// re-qualify. Cheap enough to call unconditionally on any link kind.
pub const clearSiblingLatch = native_physical.clearSiblingLatch;

/// A-vii-d.1 (review blocker 3): disarm ONE armed link by registry index —
/// reset its parent's physical slot to the shared trampoline exit, count the
/// disarm, and drop the record. Infallible (publish-phase safe). Uses
/// `swapRemove`, so callers iterating the registry must walk BACKWARDS.
pub fn disarmLinkAt(self: *TraceState, idx: usize) void {
    defer self.syncNativeInvalidation();
    self.registry.native_physical.disarmLinkAt(&self.registry.mcode_arena, idx);
}

/// A-vii-d.1 (review blocker 3) — the stale-region lifecycle rule: a
/// `.region_bridge` link is only valid while the exact region it was armed
/// under stays live AND armable. Disarm every bridge link whose armed
/// `region_id` is not in `live_armable` (the region ids the pass that just
/// published considers live and armable; pass `&.{}` to fail closed and
/// disarm ALL bridge links). Fail-closed is mandatory, not tidy-up:
/// `replayLedger`'s `.region_bridge` arm `@panic`s on a row whose armed
/// region no longer validates, so the physical slot must be reset the
/// moment the region dies. Infallible (publish-phase safe).
pub fn disarmStaleRegionBridgeLinks(self: *TraceState, live_armable: []const RegionId) void {
    var i = self.registry.native_physical.armedLinks().len;
    while (i > 0) {
        i -= 1;
        const link = self.registry.native_physical.armedLinks()[i];
        if (link.kind != .region_bridge) continue;
        const keep = blk: {
            const rid = link.region_id orelse {
                // An un-stamped bridge link is a broken arm-path
                // invariant; fail closed rather than leaving an
                // unvalidatable slot armed.
                self.dbg("bridge-disarm: un-stamped region_bridge link parent={d} ei={d}", .{ link.parent.id, link.slot_index });
                break :blk false;
            };
            for (live_armable) |lid| {
                if (lid == rid) break :blk true;
            }
            self.dbg("bridge-disarm: stale region id={d} parent={d} ei={d}", .{ @backingInt(rid), link.parent.id, link.slot_index });
            break :blk false;
        };
        if (!keep) self.disarmLinkAt(i);
    }
}

/// Remove a trace from the cache and free it. Used by widen-eviction to
/// retire a permanently-dead trace so its per-anchor slot frees up for the
/// stabilised wider-lane trace. Cache entries are `*Trace`, so removing one
/// never invalidates pointers to the others — but the caller must NOT be
/// mid-iteration over the cache through this trace (see the dispatch loop,
/// which defers eviction until after its same-anchor walk completes).
pub fn removeTrace(self: *TraceState, t: *Trace) void {
    if (self.traceById(t.id) != t) return;
    const one = [_]*Trace{t};
    self.removeTraces(&one);
}

/// Retire a batch of published traces at once (doc 61 §7.1 item 5): the
/// collector's dead-constant invalidation and widen-eviction both land here,
/// and `removeTrace` is the one-element case. `doomed` holds distinct cached
/// traces. No guest or trace code runs inside, so nothing observes a
/// half-torn graph. Allocation-free apart from the graph rebuilds, which keep
/// their fail-closed OOM rule.
///
/// Cost: O(T + L + P + E + D) for the teardown, where T is the cache,
/// L armed links, P parked proofs and promoted-set edges, E provenance edges,
/// D doomed traces; plus ONE `rebuildEdgeCache` + `rebuildRegions`, the same
/// R(T) every commit already pays, whatever D is.
pub fn removeTraces(self: *TraceState, doomed: []const *Trace) void {
    if (doomed.len == 0) return;
    const work = &self.registry.retire_work;
    // Step 2: mark the batch. Records stay allocated until step 6, so the
    // anchors stay readable after the cache is compacted.
    work.getPtr(.mark).* += doomed.len;
    for (doomed) |t| {
        // Every member must be a live, published trace: a batch submitted
        // twice would hand us destroyed records (see `Vm.WalkDead`).
        if (std.debug.runtime_safety) std.debug.assert(self.traceById(t.id) == t);
        std.debug.assert(!t.doomed);
        t.doomed = true;
        if (comptime jitdbg.enabled) if (self.config.debug_log) {
            // Same lane summary as the commit probe: correlating WHICH
            // sibling was removed is the point of this line (doc 48
            // alternating-lane churn diagnosis; codex round-2).
            var lanes: [4]i32 = .{ -1, -1, -1, -1 };
            var nl: usize = 0;
            for (t.code.instrs) |ins| {
                if (ins.op == .guard_lane and nl < lanes.len) {
                    lanes[nl] = ins.aux;
                    nl += 1;
                }
            }
            self.dbg("trace-retire: t={d} anchor pc={d} proto={s} lanes={any}", .{ t.id, t.code.anchor.pc, t.code.anchor.proto.name, lanes[0..nl] });
        };
    }
    // Step 3, logical: B-2a / §B.6 relation deletion is immediate at the
    // retirement source, and wants/requests sourced from a doomed exit are
    // dropped (they are carried into recordings without resolving).
    retireProvenanceEdgesTouchingDoomed(self);
    dropWantsFromDoomed(self);
    dropExecLogsOfDoomed(self);
    reviveExitsServedByDoomed(self, doomed);
    // Steps 3 (physical) and 4. Doc 63 §5.10: under a suspension (a host
    // call a trace made is running guest code) the physical half is queued
    // wholesale: the suspended trace's episode state is live and the link
    // teardown would mutate it. Under a lease alone only the destruction
    // waits, because a wrapper still reads its trace record and patch.
    self.registry.native_physical.debug_log = self.config.debug_log;
    const suspended = self.suspend_depth != 0;
    const leased = suspended or self.entry_leases != 0;
    if (suspended) {
        self.registry.unpublishLogical(doomed);
        self.registry.deferred_teardown = true;
    } else {
        self.registry.unpublishDoomed(doomed);
    }
    self.retired_traces +|= doomed.len;
    self.retire_batches +|= 1;
    // Step 5: reopen anchors left with no trace. `onBackEdge` only arms when
    // its hot-counter *crosses* `hotloop` (a one-shot `==`), so an anchor
    // whose counter is already past that point would never re-record after
    // losing its trace — the loop would run the rest fully tier-0. Resetting
    // the counter lets the next `hotloop` back-edges re-arm a recording
    // (which, for widen-eviction, observes the stabilised wider lane). Only
    // once the anchor has no traces left (a still-populated anchor
    // re-records via its own side-trace path and `hasTrace` would block
    // re-arming anyway). The registry's anchor index already counts the
    // survivors, so each doomed anchor is one O(1) lookup; repeating the
    // reset for a second doomed trace at the same anchor is idempotent.
    work.getPtr(.reopen).* += doomed.len;
    for (doomed) |t| {
        const anchor = t.code.anchor;
        if (self.registry.countAt(anchor) != 0) continue;
        if (self.counters.getPtr(anchor)) |cnt| cnt.* = 0;
        // Coverage (gated): the anchor no longer has a trace, so tier-0
        // back-edges taken during the re-recording window must classify as
        // *uncovered* again, not "fallback despite a trace". Clear the flag;
        // `markAnchorTraced`/`noteTraceIters` re-set it if a fresh trace
        // commits here.
        if (self.config.coverage) {
            if (self.coverage.getPtr(anchor)) |cov| cov.has_trace = false;
        }
    }
    if (leased) {
        // Reserved by `attach`: queueing never allocates.
        self.registry.deferred_retire.appendSliceAssumeCapacity(doomed);
    } else {
        // Step 6.
        self.registry.destroyDoomed(doomed);
    }
    // While suspended the edge cache and region indices stay as they were
    // until the release point. Both are read only by entries, chains and
    // recording, which the suspension gates (§5.9), so the stale rows name
    // no entry that can run.
    if (suspended) return;
    // Step 7. A-ii.2: a retired trace changes which edges remain resolvable
    // for SURVIVING traces, so rebuild the whole edge cache from the
    // surviving cache — never a surgical key delete. A-ii.4: then the
    // physical region indices. Either fails closed to EMPTY on OOM.
    self.syncNativeInvalidation();
    self.rebuildEdgeCache();
    self.rebuildRegions();
}

/// Doc 63 §5.10, the release point: when no suspension and no entry lease
/// remain, the queued retirements finish. Link teardown and graph rebuilds
/// run only for traces retired under a suspension; then every queued record
/// is destroyed. A no-op while either counter is non-zero, so every lowering
/// can call it.
pub fn releaseDeferredRetire(self: *TraceState) void {
    if (self.suspend_depth != 0 or self.entry_leases != 0) return;
    const queue = &self.registry.deferred_retire;
    if (queue.items.len == 0) return;
    const teardown = self.registry.deferred_teardown;
    self.registry.deferred_teardown = false;
    self.registry.native_physical.debug_log = self.config.debug_log;
    if (teardown) self.registry.tearDownDoomedLinks();
    self.registry.destroyDoomed(queue.items);
    queue.clearRetainingCapacity();
    if (teardown) {
        self.syncNativeInvalidation();
        self.rebuildEdgeCache();
        self.rebuildRegions();
    }
}

/// Doc 61 §7.1 item 4: a want or recording request whose source exit is on
/// a doomed trace is dropped with its source, so no recording starts from a
/// retired exit. The anchor half goes too: a null source means something
/// else for these requests (a loop-done continuation, a fingerprint-miss
/// side want), so keeping the anchor would change what gets recorded.
fn dropWantsFromDoomed(self: *TraceState) void {
    if (srcDoomed(self, self.side_want_src)) {
        self.wants_side_trace = null;
        self.side_want_src = null;
    }
    if (srcDoomed(self, self.head_want_src)) {
        self.wants_head_sibling = null;
        self.head_want_src = null;
    }
    if (srcDoomed(self, self.prime_want_src)) {
        self.wants_prime_side = null;
        self.prime_want_src = null;
    }
    if (srcDoomed(self, self.pending_exit_src)) {
        self.setPendingExitAnchor(null);
        self.pending_exit_src = null;
    }
    if (srcDoomed(self, self.pending_replay_src)) {
        self.setPendingReplayAnchor(null);
        self.pending_replay_src = null;
    }
}

fn srcDoomed(self: *const TraceState, src: ?ExitKey) bool {
    const k = src orelse return false;
    const t = self.traceById(k.trace_id) orelse return false;
    return t.doomed;
}

/// Retire the entire trace cache mid-VM-life, freeing every trace and resetting
/// all derived tiering + diagnostic state — WITHOUT tearing down `mcode_arena`
/// (the VM keeps running; each `destroy` returns its mcode slots to the arena's
/// free-list for reuse). Called from `Vm.beginTopLevelEpoch` at a fresh
/// `run`/`start` entry (docs/design/17 H-2 part 3), *after* `disarmAllLinks`, so a
/// trace's proto-literal string konsts stop rooting interned strings across the
/// epoch boundary — otherwise a record mode carries a static literal alive into
/// the next epoch while `.off` sweeps it, diverging the re-interned id.
///
/// Physical epoch safety is owned by `TraceRegistry.clear`: it demotes and
/// disarms before freeing records even when the caller has not pre-disarmed.
// ---- doc 20: copy-on-patch code images + entry-patch registry ----------

/// The code array the dispatch fetch must execute for `proto`: its
/// VM-local patched image when one exists, else canonical. The empty-map
/// early-out makes an unpatched program's cost one counter load per call.
pub inline fn codeFor(self: *const TraceState, proto: *const Proto) []const Instr {
    return self.registry.entry_registry.codeFor(proto);
}

/// Get-or-clone the VM-local image for `proto` (§R1 copy-on-patch). The
/// clone bumps `image_gen` so live frames re-resolve at their next
/// back-edge (§R2-1). Install path only — never called per entry.
pub fn ensureImage(self: *TraceState, proto: *const Proto) ![]Instr {
    return self.registry.entry_registry.ensureImage(proto);
}

/// The image opcode corresponding to a canonical loop-closing instruction.
/// Numeric `for` uses `.jfor_loop`; compiler-emitted `while` and `repeat`
/// close with `.jmp` and `.jmp_if_false` respectively, and generic-for
/// closes with `.tfor_loop` (recordable since doc 30 c4) — all three share
/// `.jloop`, whose arm re-executes the ORIGINAL opcode's semantics from
/// `patch.orig` and enters only on a taken back-edge. Other jump variants
/// are not loop closers emitted by the compiler.
pub fn patchedEntryOp(op: OpCode) ?OpCode {
    return trace_mod.trace_entry_registry.EntryRegistry.patchedEntryOp(op);
}

/// §R3-1 patch-pc resolution, fail closed: the unique loop back-edge whose
/// header is `anchor_pc` (`bytecode.loopHeaderOf`). This covers every compiler
/// shape: numeric `for` (`.for_loop`), generic `for` (`.tfor_loop`), and — doc
/// 58 — `while`/`repeat` (the `.loop` marker, whose header is `pc + 1`). Zero
/// or multiple matches → null (ambiguity is a property of immutable bytecode;
/// the caller routes `.suppressed_permanent`).
pub fn resolvePatchPc(proto: *const Proto, anchor_pc: u32) ?u32 {
    return trace_mod.trace_entry_registry.EntryRegistry.resolvePatchPc(proto, anchor_pc);
}

/// Why `installEntryPatch` declined — routes the §R4-2 state machine at
/// the drain (`.no_patch_pc` → `.suppressed_permanent`; `.incumbent` →
/// `.suppressed_incumbent` recording the blocking slot; `.capacity` →
/// `.suppressed_capacity`; `.oom` → `.eligible`, transient §R5-2).
pub const InstallResult = trace_mod.trace_entry_registry.InstallResult;

/// Install a `.jfor_loop` / `.jloop` patch binding `t` at its anchor (§R2-6
/// publication order: initialize the slot COMPLETELY, then write the
/// image opcode — that write is the publication). Declines (installing
/// nothing) when the patch pc is unresolvable/ambiguous, the pc already
/// holds a live patch (§R3-1 rule 2 — incumbent wins), the slot index
/// space is exhausted (§R6-2), or allocation fails — a missed
/// optimization, never an error. Production caller: the Phase-1 install
/// pass of `drainEntryPatchWork`, which owns the state routing.
pub fn installEntryPatch(self: *TraceState, t: *Trace) InstallResult {
    const result = self.registry.entry_registry.installEntryPatch(t);
    if (result == .installed) {
        const idx = t.entry_slot.?;
        const p = self.registry.entry_registry.entry_patches.items[idx];
        self.dbg("entry-patch install: pc={d} patch_pc={d} slot={d} trace={d}", .{ t.code.anchor.pc, p.patch_pc, idx, t.id });
    }
    return result;
}

/// Mark a slot for unpatch (§R2-4): clears `live` so no arm dereferences
/// the (possibly dying) trace pointer, defers the restore/tombstone to
/// the safe-point drain. Allocation-free — legal mid-grammar, including
/// from `removeTrace` immediately before `t.destroy` (§R7-2).
pub fn markEntryPatchPending(self: *TraceState, idx: u16) void {
    self.registry.entry_registry.markEntryPatchPending(idx);
}

/// Mark every live slot whose bound trace anchors at `anchor` (doc 20
/// unpatch-trigger table: anchor gated / `wants_side_trace` at a patched
/// anchor). Identity goes through `traceById` — a dropped trace's slot was
/// already marked by the `removeTrace` hook. Linear over the registry,
/// which stays tiny (one live slot per patched loop); allocation-free.
pub fn markEntryPatchesAt(self: *TraceState, anchor: AnchorKey) void {
    if (self.registry.entry_registry.entry_patches.items.len == 0) return;
    for (self.registry.entry_registry.entry_patches.items, 0..) |p, i| {
        if (p.tombstone or p.pending_unpatch) continue;
        const t = self.traceById(p.trace_id) orelse continue;
        if (t.code.anchor.proto == anchor.proto and t.code.anchor.pc == anchor.pc)
            self.markEntryPatchPending(@intCast(i));
    }
}

/// The safe-point drain (doc 20 §Safe-point-drain), called by the
/// caller-owned epilogue after every `enterSelectedTrace` return, before
/// acting on the directive. §R3-1 order: ALL pending unpatches first
/// (a T1-unpatch + T2-install at one pc is then a clean
/// unpatch-then-repatch; install-first would let T1's restore overwrite
/// T2), then the revalidate-then-install pass for `.pending` marks in
/// ascending trace-id order (§R3-1 rule 3 deterministic sibling ties).
/// Early-outs on the dirty counter, so a quiet turn costs one load.
pub fn drainEntryPatchWork(self: *TraceState) void {
    // Doc 63 §5.9: every drain site is behind a suspension gate (the
    // back-edge entry predicate, the patched handlers, the call and return
    // hooks, the recording close). Checked before `takeDirty` consumes work.
    std.debug.assert(!self.suspended());
    if (!self.registry.entry_registry.takeDirty()) return;
    const er = &self.registry.entry_registry;
    // Unpatch pass: restore every pending slot, then unbind owners by id and
    // wake waiters in ONE cache pass (doc 61 §7.1 item 5 step 8 — per-slot
    // waiter scans made a mass retirement O(D·T)). `wakeWaiter` reads the
    // tombstones, so waking after the batch equals waking after each.
    var restored = false;
    for (er.entry_patches.items, 0..) |p, i| {
        if (p.tombstone or !p.pending_unpatch) continue;
        const owner_retired = p.owner_retired;
        const owner_id = er.restoreSlot(@intCast(i));
        self.dbg("entry-patch unpatch: patch_pc={d} slot={d} trace={d}", .{ p.patch_pc, i, owner_id });
        // A retired owner has nothing to unbind (and no by-id entry to find).
        if (!owner_retired) if (self.traceById(owner_id)) |owner| EntryRegistryT.unbindOwner(owner);
        restored = true;
    }
    // Install pass: pending marks live on traces. Collect them in one cache
    // pass and install in ascending id order (§R3-1 rule 3 deterministic
    // sibling ties). `batch_scratch` has capacity ≥ the cache, reserved at
    // publish. `installPending` touches only its own trace, so a sorted
    // batch equals repeated min-selection.
    const pending = &self.registry.batch_scratch;
    pending.clearRetainingCapacity();
    for (self.registry.cache.items) |t| {
        if (restored) er.wakeWaiter(t);
        if (t.entry_patch == .pending) pending.appendAssumeCapacity(t);
    }
    std.sort.pdq(*Trace, pending.items, {}, traceIdLess);
    for (pending.items) |t| self.installPending(t);
    pending.clearRetainingCapacity();
}

fn traceIdLess(_: void, a: *Trace, b: *Trace) bool {
    return a.id < b.id;
}

/// §R4-1 revalidate-then-install for one `.pending` trace. `.pending` is
/// a claim made mid-receipt; the rest of that same receipt can invalidate
/// it (region accounting can gate the very anchor just marked, retirement
/// can drop the trace — a dropped trace never reaches here, the scan is
/// over the live cache). The drain has already applied this turn's
/// unpatches and gates, so the checks here are authoritative: still
/// `.compiled` by tag, anchor not gated, then the install's own
/// fail-closed checks. Failure routes per the §R4-2 state machine.
pub fn installPending(self: *TraceState, t: *Trace) void {
    std.debug.assert(t.entry_patch == .pending);
    if (trace_mod.isFramedAnchor(t.code.anchor.pc)) {
        // Doc 89 §6.19 E1: its pc is no bytecode pc; its exit enters it.
        t.entry_patch = .suppressed_permanent;
        return;
    }
    // Doc 44 P0/D12b: one-shot traces (head + cont) install without a native
    // page — the patched pc is their ONLY entry (there is no back-edge walk
    // to fall back on), so gating installs on `.compiled` would make them
    // unreachable on every tier-1a leg. The loop-patch rationale (a patch
    // merely SHORTCUTS the walk, so only pay for it when native is ready)
    // does not transfer.
    // A loop root that ends in a terminal (stitching) is one-shot too: its
    // patch is how it is reached cheaply, and it qualifies at commit.
    const loop_anchor = trace_mod.anchorKind(t.code.anchor.pc) == .loop;
    if (t.native != .compiled and loop_anchor and !t.code.endsInTerminal()) {
        t.entry_patch = .suppressed_permanent;
        return;
    }
    // Under native the anchor walk skips a stitched root whose page does
    // not compile and gates its anchor (interp.zig, "native safety net");
    // a patch would enter it on tier 1a at every back-edge instead. A
    // precise root keeps its patch, as it keeps its walk entry. The page
    // is compiled here, at commit, since the patch decides on it.
    if (loop_anchor and self.config.native_codegen and !t.code.inline_effects and nativeFor(self, t) == null) {
        t.entry_patch = .suppressed_permanent;
        return;
    }
    // A `.link`-closed continuation is never trial-entered through the
    // anchor walk (interp.zig's walk skips them); a patched entry must
    // not become the back door. Permanent — the close op never changes.
    if (t.code.instrs.len != 0 and t.code.instrs[t.code.instrs.len - 1].op == .link) {
        t.entry_patch = .suppressed_permanent;
        return;
    }
    if (self.isGated(t.code.anchor)) {
        // Transient (§R5-2): cooldown may lift; a condemned trace is
        // never repatched past `isGated` (§T14). Re-qualifies at the next
        // productive receipt after the gate clears.
        t.entry_patch = .eligible;
        return;
    }
    switch (self.installEntryPatch(t)) {
        .installed => t.entry_patch = .bound,
        .no_patch_pc => t.entry_patch = .suppressed_permanent,
        .incumbent => |slot| {
            t.entry_patch = .suppressed_incumbent;
            t.entry_patch_incumbent = slot;
        },
        .capacity => t.entry_patch = .suppressed_capacity,
        .oom => t.entry_patch = .eligible, // transient (§R5-2)
    }
}

/// Restore-then-tombstone (§R2-6 unpatch order). In-place restore is
/// immediately visible to any frame still holding the image slice, and
/// the restored content is canonical-identical — no generation bump
/// needed. Resolves the trace through `traceById`, never `p.trace`
/// (§R7-2: the trace may already be destroyed).
/// Public for exactly one external caller besides the drain: the
/// patched dispatch arms' §R6-1 defensive step-1 recovery, which runs OUTSIDE
/// any receipt grammar and is the sole slot-pointer holder — synchronous
/// unpatch is safe there.
pub fn unpatchSlot(self: *TraceState, idx: u16) void {
    self.registry.entry_registry.unpatchSlot(idx, self.registry.cache.items);
    const p = self.registry.entry_registry.entry_patches.items[idx];
    self.dbg("entry-patch unpatch: patch_pc={d} slot={d} trace={d}", .{ p.patch_pc, idx, p.trace_id });
}

/// Epoch/deinit teardown (§R2-2: the ONLY points images are freed).
/// Restores nothing — the images are dropped whole, and canonical
/// `Proto.code` was never touched.
pub fn dropEntryPatchState(self: *TraceState) void {
    self.registry.entry_registry.dropEntryPatchState();
}

pub fn clearCache(self: *TraceState) void {
    self.clearProvenanceEdges();
    self.exit_side_waiting.clearRetainingCapacity();
    self.registry.native_physical.debug_log = self.config.debug_log;
    self.registry.clear();
    self.syncNativeInvalidation();

    // Anchor-keyed tiering state: reset so the next epoch re-warms cleanly and no
    // stale entry references a freed trace or blocks re-recording. (Mirrors the
    // per-anchor reset `removeTrace` does, applied wholesale.)
    self.counters.clearRetainingCapacity();
    @memset(&self.hotcount, 0);
    self.gate.clearRetainingCapacity();
    self.record_gate.clearRetainingCapacity();
    self.noteGatesChanged();
    self.lleave_count.clearRetainingCapacity();
    self.unroll_fail.clearRetainingCapacity();
    self.penalty.clearRetainingCapacity();
    self.guard_failures.clearRetainingCapacity();
    self.wants_side_trace = null;
    self.side_want_src = null;
    self.wants_head_sibling = null;
    self.head_want_src = null;
    self.wants_prime_side = null;
    self.prime_want_src = null;
    // Through the setters: the trace-owned `fast_block` bits follow their
    // fields, and the VM bits (`FastBit.vm_*`) are left as they are.
    self.setPendingExitAnchor(null);
    self.pending_exit_src = null;
    self.setPendingReplayAnchor(null);
    self.pending_replay_src = null;
    // B1' (task 27): frame-link arm requests are trace-id-keyed; ids are
    // monotonic across epochs (so a stale key can only resolve to null), but
    // a cleared cache must not carry cross-epoch arm policy either way.
    self.setPendingRetContArm(null);
    self.setPendingCallHeadArm(null);

    // Trace-index-keyed and `*Proto`-borrowing diagnostic state — unsafe to retain
    // across the boundary (docs/design/17 H-2 part 3):
    //  * `exec_logs` describe traces this clear destroys (keyed by `Trace.id`,
    //    and WASM emits only surviving trace records). Free them and drop the
    //    recorder's current log target.
    for (self.exec_logs.items) |*l| l.deinit(self.gpa);
    self.exec_logs.clearRetainingCapacity();
    if (self.exec_recorder) |*r| r.log = null;
    //  * `coverage` keys borrow a `*Proto` that reporters dereference, and
    //    `has_trace` classifies later iterations — both wrong once the owning
    //    chunk may be freed / the trace retired. Scalar lifetime aggregates
    //    (`iters_traced`, `cycles_traced`, `run_cycles`, …) are pure `u64`s and
    //    stay.
    self.coverage.clearRetainingCapacity();
    //  * `abort_log` rows borrow a `*Proto` (rendered as `r.proto.name`) — a
    //    diagnostic UAF across independently-owned chunks. Drop them.
    self.abort_log.clearRetainingCapacity();

    // A-ii.2: the structural-edge cache is keyed by `Trace.id` and references a
    // now-freed cache — drop it wholesale (rebuilt as fresh traces commit).
    self.region_policy.clearEdges();

    // Physical demotion precedes the policy-owned epoch mutation.
    self.demoteSetsForRegionDefsMutation();
    self.region_policy.clearEpochTopology(self.gpa);
    self.resetRegionProfit();
    self.region_policy.resetDiagnostics();
}

/// Part B-2a / §B.6: fresh-epoch teardown drops every logical provenance
/// relation along with the trace cache. Edges are created by the B-2b
/// silent-provenance staging (`stageSilentSiblingProvenance` /
/// `stageSilentSuffixProvenance`) and by side-trace commits.
pub fn clearProvenanceEdges(self: *TraceState) void {
    self.provenance_edges.clearRetainingCapacity();
}

/// Part B-2a / §B.6: retirement of either endpoint immediately deletes
/// its logical relations. Physical links are handled by `resetLinksTouching`.
pub fn retireProvenanceEdgesTouching(self: *TraceState, trace_id: u32) void {
    var i = self.provenance_edges.items.len;
    while (i > 0) {
        i -= 1;
        const edge = self.provenance_edges.items[i];
        if (edge.parent_id == trace_id or edge.child_id == trace_id)
            _ = self.provenance_edges.swapRemove(i);
    }
}

/// Batch form of `retireProvenanceEdgesTouching` (doc 61 §7.1 item 5 step
/// 3): one order-preserving pass, endpoints resolved by id. Runs before the
/// cache is compacted, so a doomed endpoint still resolves.
fn retireProvenanceEdgesTouchingDoomed(self: *TraceState) void {
    self.registry.retire_work.getPtr(.provenance_edges).* += self.provenance_edges.items.len;
    var w: usize = 0;
    for (self.provenance_edges.items) |edge| {
        if (idDoomed(self, edge.parent_id) or idDoomed(self, edge.child_id)) continue;
        self.provenance_edges.items[w] = edge;
        w += 1;
    }
    self.provenance_edges.shrinkRetainingCapacity(w);
}

fn idDoomed(self: *const TraceState, id: u32) bool {
    const t = self.traceById(id) orelse return false;
    return t.doomed;
}

/// Doc 61 §7.1 item 7: a retired trace's execution log is dropped with it.
/// WASM emits only surviving trace records, so an orphaned log could never
/// be shown. Runs before the cache is compacted (ids still resolve).
fn dropExecLogsOfDoomed(self: *TraceState) void {
    if (self.exec_logs.items.len == 0) return;
    self.registry.retire_work.getPtr(.exec_logs).* += self.exec_logs.items.len;
    var w: usize = 0;
    for (self.exec_logs.items) |log| {
        if (idDoomed(self, log.trace_id)) {
            var dead = log;
            dead.deinit(self.gpa);
            continue;
        }
        self.exec_logs.items[w] = log;
        w += 1;
    }
    self.exec_logs.shrinkRetainingCapacity(w);
    // Compaction moved the survivors, so the recorder's target pointer is
    // stale. No entry is in flight here (retirement never runs inside a
    // trace execution), and `execRecorderFor` retargets before the next one.
    if (self.exec_recorder) |*r| r.log = null;
}

/// Part B-2a / §B.6: delete relations owned by parent traces at `anchor`.
/// B-2b wires this event-level wrapper to region low-yield condemnation; it
/// must not be inferred from ordinary temporary gate state.
pub fn condemnProvenanceEdgesAt(self: *TraceState, anchor: AnchorKey) void {
    var i = self.provenance_edges.items.len;
    while (i > 0) {
        i -= 1;
        const edge = self.provenance_edges.items[i];
        const parent = self.traceById(edge.parent_id) orelse continue;
        if (parent.code.anchor.proto == anchor.proto and parent.code.anchor.pc == anchor.pc)
            _ = self.provenance_edges.swapRemove(i);
    }
}

/// Remove all guard-failure entries for `anchor`. Called after a side
/// trace is armed so the counter resets and doesn't re-trigger infinitely.
pub fn clearGuardFailures(self: *TraceState, anchor: AnchorKey) void {
    var to_remove: std.ArrayListUnmanaged(GuardKey) = .empty;
    var iter = self.guard_failures.keyIterator();
    while (iter.next()) |k| {
        if (k.anchor.proto == anchor.proto and k.anchor.pc == anchor.pc) {
            to_remove.append(self.gpa, k.*) catch continue;
        }
    }
    for (to_remove.items) |k| {
        _ = self.guard_failures.remove(k);
    }
    to_remove.deinit(self.gpa);
}

/// Resolve (and memoize) the tier-1b native compilation of `t`. Returns a
/// runnable `CompiledTrace` to take the native path, or `null` to fall back to
/// the tier-1a IR-interpreter. The first call compiles lazily; the verdict
/// (`.compiled` page / `.unsupported`) is cached on the trace and never
/// recomputed. Off-target builds (e.g. wasm) always memoize `.unsupported`.
pub fn nativeFor(self: *TraceState, t: *Trace) ?*const nativegen.CompiledTrace {
    switch (t.native) {
        .compiled => return &t.native.compiled,
        .unsupported => return null,
        .unattempted => {
            const opts: nativegen.CompileOpts = .{ .exit_side = self.exitSideNative(), .max_instrs = self.config.native_max_instrs };
            // Doc 89 Phase 1: the compile-time counter (`--jit-stats`
            // "native compiles"). Diagnostic only; nothing reads it back.
            const compile_start = trace_mod.readCycles();
            const compiled = nativegen.compileIntoWith(self.gpa, &self.registry.mcode_arena, &t.code, t.id, self.registry.native_seed_ctx, self.exec_heap, opts);
            self.native_compiles +%= 1;
            self.native_compile_cycles +|= trace_mod.cycleDelta(trace_mod.readCycles(), compile_start);
            if (compiled == null) self.native_compile_bails +%= 1;
            if (compiled) |ct| {
                t.native = .{ .compiled = ct };
                // Doc 56 Phase 4: exits that became wanted or attached before
                // this page existed (on tier-1a) get their adapters now. A
                // refusal leaves the exit's state alone: tier-1a still serves
                // it, and the page keeps the ordinary exit there.
                if (opts.exit_side) {
                    for (t.exit_side, 0..) |st, ei| {
                        if (st.materializes()) _ = publishExitAdapter(self, t, @intCast(ei));
                    }
                }
                // Doc 56 Phase 1 probe: the exit location map, and per
                // exit how many restored slots the body still holds.
                if (comptime jitdbg.enabled) if (self.config.debug_log) {
                    const m = &t.native.compiled.exit_locs;
                    self.dbg("exit-loc: trace={d} values={d} carried={d} bytes={d}", .{ t.id, m.values.len, m.carried.len, m.bytes() });
                    for (0..t.code.instrs.len) |ei| {
                        const si = t.code.exitSideSnapIdx(ei) orelse continue;
                        const s = t.code.exit_snapshots[si - 1];
                        var held: usize = 0;
                        for (t.code.exit_snapshot_slots[s.slots_begin..][0..s.slots_len]) |ss| {
                            if (m.at(ss.ref, ei) != null) held += 1;
                        }
                        // Doc 56 §4.3: the exit's attachability verdict and
                        // resume pc (-1 when its provenance does not resolve).
                        const exit_attach = @import("trace_exit_attach.zig");
                        const verdict = exit_attach.classify(&t.code, ei);
                        const rpc: i64 = if (t.code.exitResumePc(ei)) |p| p else -1;
                        self.dbg("exit-loc:   exit={d} ord={d} snap={d} held={d}/{d} attach={s} resume={d}", .{ ei, t.code.instrs[ei].ord, si, held, s.slots_len, @tagName(verdict), rpc });
                    }
                };
                return &t.native.compiled;
            }
            if (comptime jitdbg.enabled) if (self.config.debug_log) {
                diag: {
                    const kinds = self.gpa.alloc(nativegen.Kind, t.code.instrs.len) catch break :diag;
                    defer self.gpa.free(kinds);
                    const slots = self.gpa.alloc(i32, t.code.instrs.len) catch break :diag;
                    defer self.gpa.free(slots);
                    const proved = nativegen.proveKinds(self.gpa, &t.code, kinds, slots);
                    if (proved) {
                        if (nativegen.analyzeInner(self.gpa, &t.code, kinds, slots, .{ .exit_side = self.exitSideNative() })) |alloc_value| {
                            var alloc = alloc_value;
                            defer alloc.deinit(self.gpa);
                            self.dbg("native unsupported after analyze: trace={d} anchor={d} spill_count={d} lower={?}", .{ t.id, t.code.anchor.pc, alloc.spill_count, nativegen.dbg_lower_error });
                            nativegen.dbg_lower_error = null;
                        } else |e| {
                            self.dbg("native unsupported in analyze: trace={d} anchor={d} ({s}; bail site below)", .{ t.id, t.code.anchor.pc, @errorName(e) });
                            // The error-return trace's innermost frame is the
                            // `return error.Bail` that refused the trace.
                            if (@errorReturnTrace()) |et| std.debug.dumpErrorReturnTrace(et);
                        }
                    } else {
                        self.dbg("native unsupported in proveKinds: trace={d} anchor={d}", .{ t.id, t.code.anchor.pc });
                        // `dbg_last_idx` is the instruction the failing pass was
                        // examining when it bailed — written per iteration by the
                        // synchronous call above, so it is this trace's offender.
                        const fi = @import("nativegen_prove.zig").dbg_last_idx;
                        if (fi < t.code.instrs.len) {
                            const ins = t.code.instrs[fi];
                            self.dbg("proveKinds fail-at: trace={d} %{d} op={s} aux={d} ty={s}", .{ t.id, fi, @tagName(ins.op), ins.aux, @tagName(ins.ty) });
                        }
                    }
                }
            };
            t.native = .unsupported;
            if (t.code.isGlue()) self.registry.cache_gen +%= 1;
            return null;
        },
    }
}
