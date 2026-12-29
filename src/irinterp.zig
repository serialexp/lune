//! Tier-1a trace IR-interpreter — *executes* recorded traces (Phase 6).
//!
//! Phase 5 records hot loops into a linear SSA trace IR (`trace.zig`) but tier-0
//! still does all the work. This module runs that IR directly: given a cached
//! `Trace` and the current frame's register window, it executes the loop body
//! repeatedly, computing into a private SSA value array and writing the tier-0
//! registers back **only** at a clean loop close. On any guard failure (or an
//! arithmetic error) it *side-exits*: it returns, leaving `regs` exactly as they
//! were at the start of the current iteration, and tier-0 resumes at the loop
//! header to re-execute that one partial iteration.
//!
//! ## Why this deopt is sound (loop-header re-entry)
//!
//! The recorder writes loop-carried registers only at the atomic loop close
//! (`trace.zig`'s `commit` emits a slot-bound `phi` for every register the trace
//! *defined*). This executor mirrors that: `regs` is mutated only at the `loop`
//! marker. So at the *start* of every iteration the register file is already a
//! coherent tier-0 state for the loop header. A side-exit mid-iteration therefore
//! needs no per-guard snapshot — discard the SSA scratch, return, and tier-0
//! recomputes the partial iteration from `anchor.pc`. This is correct **because a
//! committed trace contains no side effects**: any `print`/host call aborts
//! recording (`host_barrier`), and tables/globals/calls abort (`nyi_opcode` /
//! `cross_frame`). Re-executing the partial iteration recomputes only pure
//! register values — never a doubled effect. (See docs/design/01-trace-lifecycle.md.)
//!
//! ## Byte-identical results
//!
//! Every arithmetic/comparison op calls the *same* `arith.zig` function tier-0
//! uses — that shared implementation is the guarantee that an executed trace
//! produces output indistinguishable from tier-0 (the `expectProgram` matrix in
//! `interp.zig` is the oracle). i64 arithmetic wraps (never traps, never changes
//! type), so the only mid-trace error possible is integer `//`/`%` by zero, which
//! side-exits and lets tier-0 raise the identical `DivisionByZero`.
//!
//! ## GC
//!
//! `execute` runs **no GC safepoint** — a committed trace allocates nothing, so
//! no collection is ever needed mid-trace. That is exactly what makes the
//! caller-owned `values` scratch safe without rooting it: any live heap value in
//! `values` is also reachable via `regs` (not overwritten until commit) or via
//! the GC-rooted const pool (`trace.zig` consts), and any stale ref left after a
//! side-exit is never dereferenced (linear SSA: every value is recomputed before
//! use on the next entry).

const std = @import("std");
const trace_ir = @import("trace_ir.zig");
const trace_code = @import("trace_code.zig");
const trace_snapshot = @import("trace_snapshot.zig");
const exit_attach = @import("trace_exit_attach.zig");
const Trace = trace_code.TraceCode;
const ir_eval = @import("ir_eval.zig");
const value = @import("value.zig");
const regwindow = @import("regwindow.zig");
const RegWindow = regwindow.RegWindow;
const execlog = @import("execlog.zig");
const table = @import("table.zig");
const function = @import("function.zig");
const arr = @import("array.zig");
const fmath = @import("fmath.zig");
const gc = @import("gc.zig");
const stralloc = @import("stralloc.zig");
const string_mod = @import("string.zig");
const Bytes = @import("bytes_obj.zig").Bytes;
const table_runtime = @import("table_runtime.zig");
const string_std = @import("stdlib/string.zig");
const Value = value.Value;

// Private aliases keep the executor implementation concise without re-exporting
// the shared contract from this backend module. Callers import `trace_exec.zig`.
const trace_exec = @import("trace_exec.zig");
const ExecResult = trace_exec.ExecResult;

// [doc 30 §6 named coupling] The tier-1a flush below and nativegen's
// `emitLinkedLoopDoneSnapshot` enumerate the same closed sunk-store inventory.
// The shared eligibility gate is owned by
// `TraceCode.loopDoneFlushSupported` (the store inventory plus the doc 61
// `R[a+3]` skip); both tiers must consult it.

/// Commit the final numeric-`for` iteration at a loop-done side exit so a linked
/// continuation can start at the post-loop PC without tier-0 replaying that
/// iteration. This is deliberately not part of ordinary `execute`: normal deopt
/// still resumes at the loop header with `regs` untouched.
pub fn flushNumericForLoopDone(t: *const Trace, regs: RegWindow, values: []Value, exit_instr: u32) bool {
    if (exit_instr == std.math.maxInt(u32) or exit_instr >= t.instrs.len) return false;
    const guard = t.instrs[exit_instr];
    if (guard.op != .guard_true) return false;
    // Doc 37: the anchor frame's own `for_loop` only (`anchorSourcePc`) — an
    // inlined callee's would flush the wrong stores.
    const for_ins = t.anchorSourceInstr(exit_instr) orelse return false;
    if (for_ins.op != .for_loop) return false;
    // Doc 57 P3: a non-final iteration's `for_loop` test sits mid-trip; the
    // φ values below are the END of the trip, not this iteration's.
    if (t.isLoopTestCopy(exit_instr)) return false;
    if (!t.loopDoneFlushSupported(exit_instr)) return false;

    var si: usize = @intCast(exit_instr + 1);
    const direct: DirectRefs = .{ .values = values };
    while (si < t.instrs.len) : (si += 1) {
        const p = t.instrs[si];
        switch (p.op) {
            // `gstore` is defensive only today. A linked source-level 2D-grid
            // nest (`m[i][j] = m[i][j] + k`) aborts recording at the fused
            // `get_index2`/`set_index2` opcode before any continuation link is
            // committed, so no linked loop-done flush can currently contain a
            // `gstore`. Keep the commit path functional for the future recorder
            // work that makes fused grid stores linkable.
            .astore, .hstore, .gstore, .ustore => applySunkStore(t, p, direct),
            .phi, .loop, .link => break,
            // `loopDoneSnapshotSupported` (consulted above) whitelists exactly
            // the four store arms + the φ block, so any other op here means the
            // gate and this walk drifted apart — refuse the flush BEFORE any
            // partial application could double-apply an RMW on the tier-0
            // replay path. (The sgm_setpos fail-fast precedent, generalized.)
            else => {
                std.debug.assert(false);
                return false;
            },
        }
    }

    const visible_var_slot: i32 = @as(i32, @intCast(for_ins.a)) + 3;
    for (t.instrs, 0..) |p, pi| {
        if (p.op != .phi) continue;
        if (p.aux == trace_ir.PHI_INTERNAL) {
            values[pi] = values[@intCast(p.b)];
        } else if (p.aux != visible_var_slot) {
            regs.set(@intCast(p.aux), values[@intCast(p.b)]);
        }
    }
    return true;
}

/// Operand resolver for `applySunkStore` when every operand was computed this
/// iteration (the loop-done flush runs after the whole body).
const DirectRefs = struct {
    values: []const Value,
    inline fn get(self: DirectRefs, r: trace_ir.Ref) Value {
        return self.values[r];
    }
};

/// Operand resolver at a failing guard `gi` (doc 56 §4.1): a ref computed
/// before the guard reads `values`; a constant or a `uref` is rebuilt from
/// its source (the constant pool; the seed slot the entry wrote, which
/// nothing overwrites). Rule 7 (`trace_exit_attach.operandReady`) proved every
/// operand of an applied store is one of these; address tokens are never read
/// as values here, only through their own operands.
const ExitRefs = struct {
    t: *const Trace,
    regs: RegWindow,
    values: []const Value,
    gi: usize,
    fn get(self: ExitRefs, r: trace_ir.Ref) Value {
        if (r < self.gi) return self.values[r];
        const ins = self.t.instrs[r];
        return switch (ins.op) {
            .konst => self.t.consts[@intCast(ins.aux)],
            .uref => self.regs.get(@intCast(ins.aux)),
            else => unreachable, // `operandReady` refused it at commit
        };
    }
};

/// Apply one sunk store `p` (the closed store inventory shared by the
/// loop-done flush and the exit-side materialization), reading every operand
/// through `refs`. Address tokens (`aref`/`href`/`garow`/`gcell`) are
/// resolved structurally: only their operands are read.
fn applySunkStore(t: *const Trace, p: trace_ir.IrInstr, refs: anytype) void {
    switch (p.op) {
        .astore => {
            const ar = t.instrs[p.a];
            const tbl = table.Table.fromHeader(refs.get(ar.a).asHeap());
            tbl.array.setInLane(@intCast(refs.get(ar.b).asInt()), refs.get(p.b));
        },
        .hstore => {
            const hr = t.instrs[p.a];
            const tbl = table.Table.fromHeader(refs.get(hr.a).asHeap());
            tbl.fieldPtr(refs.get(hr.b)).?.* = refs.get(p.b);
        },
        .gstore => {
            const gcell = t.instrs[p.a];
            const ga = t.instrs[gcell.a];
            const tbl = table.Table.fromHeader(refs.get(ga.a).asHeap());
            const row: usize = @intCast(refs.get(ga.b).asInt() - 1);
            const col: usize = @intCast(refs.get(gcell.b).asInt() - 1);
            tbl.array.gridSet(row, col, refs.get(p.b));
        },
        // Doc 43 P5: the sunk closed-cell store — the uref token's value IS
        // the `*Value` cell pointer (tagged int, seeded at entry).
        .ustore => {
            const cell: *Value = @ptrFromInt(@as(usize, @intCast(refs.get(p.a).payload.bits)));
            cell.* = refs.get(p.b);
        },
        else => unreachable, // callers dispatch only the four store arms
    }
}

/// Doc 56 §4.1, tier-1a: make the slab coherent at the resume pc `P` of the
/// attachable exit `gi`, which just failed mid-iteration. Tier-1a writes
/// `regs` only at `.loop`, so the registers still hold the iteration-start
/// state (the carried slots need nothing). Apply, in instruction order, the
/// sunk stores that EARLIER bytecodes deferred past the guard (and the exit's
/// own at a `post` record, `appliesAtExit`), then write the
/// exit snapshot's slots (every captured ref precedes the guard — finalize's
/// `refsDefinedAt` — so `values[ref]` is this iteration's value).
fn materializeExitSide(t: *const Trace, regs: RegWindow, values: []const Value, gi: usize, out: *ExecResult) void {
    // Attachable implies a snapshot. One in an inlined frame hands its
    // frames' closures to the child or the push (doc 89 §6.19 E2).
    const si = t.exitSideSnapIdx(gi).?;
    std.debug.assert(t.exit_snapshots[si - 1].top == 0);
    materializeExitRecord(t, regs, values, gi, si, out);
}

/// Doc 56 §4.1 / doc 89 D3, tier-1a: apply exit `gi`'s deferred stores, then
/// write the one-based `exit_snapshots` record `si`'s slots. Shared by the
/// attachable exit (`si` through the boundary ordinal), the committed and
/// the precise exit (`si` = `IrInstr.snap`) and a host call's preflush (doc
/// 63 §5.5: `gi` is its `guard_native`, on a pass); all leave the slab
/// coherent at the record's `resume_pc`. A slot the record does not name is
/// current in `regs` already: tier-1a writes the window at `.loop` and in
/// `call_host`, and reads a host result back from it. A coherent record
/// (doc 63 §5.2) has no vector and writes nothing.
///
/// A trace with no sunk store (`no_sunk_stores`, finalize's count of the
/// recording's deferred stores: every precise trace) has none to apply, and
/// the scan for them is skipped in every build, so a preflush costs its
/// record's slots, not the body's length per call.
///
/// Doc 89 §6.18 D3a: `result.exit_closures` receives the closure of each
/// inlined frame the record names, outermost first, for the consumer's frame
/// push; entries past the record's `frames_len` are left as they were. A
/// preflush never carries frames, so it passes null, which asserts the
/// record has none. The order is fixed: the stores read the slab
/// (`ExitRefs`' seed slots), so they precede every slot write, and the
/// closures precede it too, as native's restore must have it (a callee row
/// may overwrite the input slot a closure was loaded from).
///
/// A callee window lies past the end of `regs` (the anchor's registers), on
/// the slab `guard_room` proved is there, so the slots are bounded by the
/// record's `slabExtent`, not by `regs.len()`.
fn materializeExitRecord(
    t: *const Trace,
    regs: RegWindow,
    values: []const Value,
    gi: usize,
    si: trace_ir.SnapIdx,
    result: ?*ExecResult,
) void {
    if (!t.no_sunk_stores) {
        const refs: ExitRefs = .{ .t = t, .regs = regs, .values = values, .gi = gi };
        for (gi + 1..t.instrs.len) |e| {
            if (exit_attach.appliesAtExit(t, gi, si, e)) applySunkStore(t, t.instrs[e], refs);
        }
    }
    const s = t.exit_snapshots[si - 1];
    if (result) |out| {
        for (t.exit_frames[s.frames_begin..][0..s.frames_len], out.exit_closures[0..s.frames_len]) |f, *c| {
            std.debug.assert(@as(usize, f.closure) < gi);
            c.* = @intFromPtr(values[f.closure].asHeap());
        }
        if (s.frames_len != 0) out.closures_set = true;
    } else std.debug.assert(s.frames_len == 0);
    const extent: u32 = if (std.debug.runtime_safety) s.slabExtent(t) else 0;
    for (t.exit_snapshot_slots[s.slots_begin..][0..s.slots_len]) |ss| {
        std.debug.assert(@as(usize, ss.ref) < gi);
        if (std.debug.runtime_safety) std.debug.assert(ss.slot < extent);
        regs.set(ss.slot, values[ss.ref]);
    }
}

/// Doc 45 D5: the `runtime_error` a failed allocating string shim hands the
/// exit tail. An `inline_effects` trace raises the shim's OOM in place
/// (`.raise`, never retried); an ordinary trace's exits carry no error
/// — it side-exits and tier-0 replays the iteration (doc 24 D5). A decline
/// (`runtime_error` 0) is a plain side-exit in both.
inline fn strFailure(t: *const Trace, r: stralloc.StrResult) u32 {
    return if (t.inline_effects) r.runtimeError() else 0;
}

/// Execute trace `t` from the current frame's register window `regs`, using the
/// caller-owned `values` scratch (indexed by SSA `Ref`; must be at least
/// `t.instrs.len` long — the caller grows/reuses it). Returns `ExecResult` with
/// the number of loop iterations that committed cleanly and, on failure, the
/// index of the failing instruction.
///   * a guard failure / arithmetic error returns with `regs` untouched since the
///     start of the failing iteration (tier-0 re-runs that partial iteration);
///   * a yield of 0 means the very first iteration side-exited (the trace no
///     longer matches the observed types) — the caller uses this for the
///     re-entry penalty.
pub fn execute(t: *const Trace, regs: RegWindow, values: []Value) ExecResult {
    return executeImpl(false, {}, .{}, t, regs, values);
}

/// Doc 24 D5: the executor's VM-side context — what the allocating `.alloc` op
/// arms and the `guard_gc` budget guard need from the host. Injected per call
/// (Rule Z-4: no global heap); the bare default (`.{}`) means "no VM attached"
/// and every allocating arm then fails CLOSED (side-exit) — a hand-built test
/// trace without a heap can never allocate.
/// Doc 63 §5.8: the shim `call_host` runs, as a thunk over the dispatcher's
/// `Vm` (this module never names it). `run` performs host site `site` of the
/// trace `record`, writes the results into `regs`, and returns a
/// `table_runtime.Status` ordinal (0 = ok).
pub const HostCall = struct {
    ctx: *anyopaque,
    record: *anyopaque,
    run: *const fn (ctx: *anyopaque, record: *anyopaque, site: u32, regs: RegWindow) u32,
};

/// Doc 63 §5.1: `host_result`'s tag check against the type the recorder observed.
fn observedMatches(ty: trace_ir.ObsType, v: Value) bool {
    return switch (ty) {
        .int => v.isInt(),
        .float => v.isFloat(),
        .boolean => v.isBool(),
        .nil => v.isNil(),
        .heap => v.isHeap(),
        .unknown => false,
    };
}

pub const ExecCtx = struct {
    heap: ?*gc.Heap = null,
    /// Doc 63 §5.8: the host-call shim `call_host` runs, bound to the entered
    /// trace record. Null for a trace without host calls. A host-call trace
    /// run without one fails `guard_native` through S_B, before any call, so
    /// tier-0 makes it instead.
    host_call: ?HostCall = null,
    /// Doc 45 D6 activation contract for precise exits (echoed verbatim into
    /// `ExecResult.activation_base`/`.activation_depth`): the frame-window
    /// base and inlined-frame depth the trace's snapshots are relative to.
    /// P2 precise recording refuses frame inlining, so production always
    /// passes the anchor activation (0, 0) and the dispatcher asserts it.
    activation_base: u32 = 0,
    activation_depth: u32 = 0,
    /// Doc 56 Phase 3: the entered trace's per-exit exit-side state
    /// (`TraceRecord.exit_side`). An exit whose state `materializes()`
    /// takes the resume-coherent contract and returns `.exit_side`; every
    /// other exit (and every run with the default empty slice, e.g. a
    /// `driveChain` hop) keeps today's anchor-coherent deopt.
    exit_side: []const exit_attach.ExitSide = &.{},
    /// Doc 89 §6.19 E2: the staged closures of the inlined frames a framed
    /// trace is entered in. A run that ends back at its entry hands them on;
    /// null for every other trace.
    entry_closures: ?*const trace_exec.ExitClosures = null,
    /// Doc 89 §6.12: room left at the entry for `guard_room` — frames below
    /// `max_call_depth` (`max_call_depth - vm.depth`) and register slots
    /// above the entry base (`regCapacity() - base`). The default (no VM
    /// attached) has none, so an inlined push fails closed.
    room: Room = .{},

    pub const Room = struct {
        depth_left: u32 = 0,
        slots_left: usize = 0,
    };
};

/// `execute` with a VM context attached (doc 24): required for traces that
/// contain `.alloc` ops / `guard_gc` — the arms read `ctx.heap` for the
/// budget predicate and the interning bodies. The production dispatcher and
/// the chain driver pass the real heap; `execute` above is the bare twin.
pub fn executeCtx(ctx: ExecCtx, t: *const Trace, regs: RegWindow, values: []Value) ExecResult {
    var out = executeImpl(false, {}, ctx, t, regs, values);
    if (ctx.entry_closures) |c| if (!out.closures_set) {
        out.exit_closures = c.*;
        out.closures_set = true;
    };
    return out;
}

/// Instrumented twin of `executeCtx` (see `executeTraced`).
pub fn executeTracedCtx(ctx: ExecCtx, rec: *execlog.ExecLogRecorder, t: *const Trace, regs: RegWindow, values: []Value) ExecResult {
    return executeImpl(true, rec, ctx, t, regs, values);
}

/// Instrumented twin of `execute`: identical semantics, but drives `rec`
/// (an `*execlog.ExecLogRecorder`) to record this entry's per-iteration events and
/// its exit ramp for the visualizer. `rec` must already be `begin`-ready (targeted
/// at the trace's log); this calls `begin`/`end` around the run. Used only on the
/// instrumented (viz/CLI) path — `execute` above is the untouched JIT fast path.
pub fn executeTraced(rec: *execlog.ExecLogRecorder, t: *const Trace, regs: RegWindow, values: []Value) ExecResult {
    return executeImpl(true, rec, .{}, t, regs, values);
}

/// Test-only adapters: run `execute`/`executeTraced` over a flat `[]Value` register
/// file (the shape the unit tests build), splitting it into the SoA tag/payload lanes
/// the window now requires and scattering the mutated lanes back into `regs` (raw
/// payload bits, no recanonicalization) so post-run assertions see the writeback.
/// A small fixed lane buffer avoids threading an allocator through every test.
pub fn executeValues(t: *const Trace, regs: []Value, values: []Value) ExecResult {
    var tbuf: [256]u8 = undefined;
    var pbuf: [256]u64 = undefined;
    std.debug.assert(regs.len <= tbuf.len);
    for (regs, 0..) |v, i| {
        tbuf[i] = @intFromEnum(v.tag);
        pbuf[i] = v.payload.bits;
    }
    const r = execute(t, RegWindow.of(tbuf[0..regs.len], pbuf[0..regs.len]), values);
    for (regs, 0..) |*v, i| v.* = .{ .tag = @enumFromInt(tbuf[i]), .payload = .{ .bits = pbuf[i] } };
    return r;
}

/// `executeValues` with a VM context (doc 24) — for tests exercising the
/// allocating arms / `guard_gc` over a flat register file.
pub fn executeValuesCtx(ctx: ExecCtx, t: *const Trace, regs: []Value, values: []Value) ExecResult {
    var tbuf: [256]u8 = undefined;
    var pbuf: [256]u64 = undefined;
    std.debug.assert(regs.len <= tbuf.len);
    for (regs, 0..) |v, i| {
        tbuf[i] = @intFromEnum(v.tag);
        pbuf[i] = v.payload.bits;
    }
    const r = executeCtx(ctx, t, RegWindow.of(tbuf[0..regs.len], pbuf[0..regs.len]), values);
    for (regs, 0..) |*v, i| v.* = .{ .tag = @enumFromInt(tbuf[i]), .payload = .{ .bits = pbuf[i] } };
    return r;
}

pub fn executeTracedValues(rec: *execlog.ExecLogRecorder, t: *const Trace, regs: []Value, values: []Value) ExecResult {
    var tbuf: [256]u8 = undefined;
    var pbuf: [256]u64 = undefined;
    std.debug.assert(regs.len <= tbuf.len);
    for (regs, 0..) |v, i| {
        tbuf[i] = @intFromEnum(v.tag);
        pbuf[i] = v.payload.bits;
    }
    const r = executeTraced(rec, t, RegWindow.of(tbuf[0..regs.len], pbuf[0..regs.len]), values);
    for (regs, 0..) |*v, i| v.* = .{ .tag = @enumFromInt(tbuf[i]), .payload = .{ .bits = pbuf[i] } };
    return r;
}

/// The single executor body, `comptime`-specialized over `record`. With
/// `record == false` the `rec` calls are not analyzed (Zig folds the comptime `if`),
/// so `execute` compiles exactly as before — no recorder overhead on the JIT path.
/// With `record == true`, `rec` observes every value, guard outcome, commit, and the
/// terminal side-exit. Recording is observation-only: `regs`/`completed` are
/// byte-identical to the uninstrumented run (the parity canary test asserts this).
fn executeImpl(comptime record: bool, rec: anytype, ctx: ExecCtx, t: *const Trace, regs: RegWindow, values: []Value) ExecResult {
    std.debug.assert(values.len >= t.instrs.len);
    // A head/cont terminal that resumes tier-0 at a dynamic-window `ret`/call
    // (`terminal.b != 0`, doc 44 D4) needs `reg_top` published on the way out.
    // Native code does that from its emitted exit; this executor has no Vm to
    // write it to, and teaching the dispatcher's shared consumer would tax every
    // trace entry. So the trace is native-only: decline like a failed prologue
    // (zero iterations, registers untouched) and tier-0 runs the body.
    if (t.instrs.len != 0) {
        const last = t.instrs[t.instrs.len - 1];
        if (last.op == .terminal and last.b != 0) return .{ .completed = 0, .exit_instr = std.math.maxInt(u32) };
    }
    if (record) rec.begin();
    var completed: usize = 0;
    // Doc 45 D5: nonzero iff a PRECISE effect shim (`tnew` today) raised a
    // runtime error — the `table_runtime.Status` ordinal, set immediately
    // before the failing op's `break :iter`. The shared exit tail folds it
    // into the result: same snapshot restore as a guard miss, but the exit
    // becomes `.raise` (the dispatcher raises, never resumes).
    var runtime_error: u32 = 0;
    // Doc 63 §5.6: the heap's epoch before the traced call, for `guard_host_epoch`.
    var host_epoch: u64 = 0;
    var local_next_pair: [2]Value = .{ Value.nil(), Value.nil() };
    // Phase E1 (LICM): instructions before the `preheader` marker run **once**
    // (on the first pass); their `values[]` persist and are reused every later
    // iteration. `body_start` is the first per-iteration instruction (0 when there
    // is no preheader — the pre-E1 common case, byte-identical to before).
    var body_start: usize = 0;
    for (t.instrs, 0..) |ins, i| {
        if (ins.op == .preheader) {
            body_start = i + 1;
            break;
        }
    }
    const completed_out = iter: while (true) {
        for (t.instrs, 0..) |ins, i| {
            // Skip the run-once preheader region on every iteration after the
            // first: its hoisted values are loop-invariant, so the first pass's
            // `values[]` stay valid (LICM only hoists pure, invariant instrs).
            if (completed > 0 and i < body_start) continue;
            switch (ins.op) {
                // ---- inputs ----
                .slot_load => {
                    values[i] = regs.get(@intCast(ins.aux));
                    if (std.debug.runtime_safety) std.debug.assert(!values[i].isRowView());
                    if (record) rec.value(i, values[i]);
                },
                .konst => {
                    values[i] = t.consts[@intCast(ins.aux)];
                    if (record) rec.value(i, values[i]);
                },

                // ---- loop-carried value (φ) ----
                // A slot-bound φ's carry round-trips through `regs[slot]`: tier-0
                // seeds it on entry, the `.loop` flush updates it thereafter, and
                // the body's `slot_load` reads it. An *internal* φ (no backing
                // register) takes its init on the first iteration and keeps the value
                // the back-edge carried into it on every subsequent one.
                .phi => {
                    if (ins.aux == trace_ir.PHI_INTERNAL) {
                        if (completed == 0) values[i] = values[@intCast(ins.a)];
                        // else: retain the value the previous `.loop` carried in.
                        // An internal φ is a real computed scalar the body consumes
                        // (e.g. SR's `denom`); log it like any other value.
                        if (record) rec.value(i, values[i]);
                    }
                    // A slot-bound φ is loop-carry bookkeeping — exactly what the
                    // old `exit_stores` list was. The body reads the register via
                    // its `slot_load`, never this φ node, and the back-edge writes
                    // back the φ's update: the node has no value. Its register may
                    // hold none either: a slot of an inlined window is unwritten
                    // until the first lap ends. Emit NO exec-log value event (the
                    // old exit_store produced none).
                },

                // ---- arithmetic / bitwise / comparisons → the shared evaluator
                //      (`evalBinary`, the *same* code the optimizer folds with).
                //      Any error (only integer //- or %-by-zero is reachable; see
                //      arith.zig) side-exits to tier-0, which re-raises it. ----
                .add, .sub, .mul, .div, .idiv, .mod, .rem, .pow, .flogb, .fatan2, .band, .bor, .bxor, .shl, .shr, .sar, .eq, .ne, .lt, .le, .ult, .imin, .imax, .fmin, .fmax => {
                    values[i] = ir_eval.evalBinary(ins.op, values[ins.a], values[ins.b]) catch {
                        if (record) rec.exit(i, .arith, Value.nil());
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    };
                    if (record) rec.value(i, values[i]);
                },

                // ---- unary (shared evaluator too) ----
                .neg, .not, .bnot, .iabs, .fabs => {
                    values[i] = ir_eval.evalUnary(ins.op, values[ins.a]) catch {
                        if (record) rec.exit(i, .arith, Value.nil());
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    };
                    if (record) rec.value(i, values[i]);
                },

                // ---- guards: a mismatch side-exits to tier-0 ----
                .guard_int => if (values[ins.a].isInt()) {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .guard_float => if (values[ins.a].isFloat()) {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .guard_number => if (values[ins.a].isNumber()) {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .guard_true => if (values[ins.a].isTruthy()) {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .guard_false => if (!values[ins.a].isTruthy()) {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 57: strict primitive pins (the value, not its truthiness).
                .guard_is_nil, .guard_is_false, .guard_is_true => if (trace_ir.primPinPasses(ins.op, values[ins.a])) {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 63 §5.10.7: either boolean.
                .guard_bool => if (values[ins.a].isBool()) {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },

                // ---- float→int loop-limit specialization ----
                // Convert the (loop-invariant) float limit to its exact integer
                // value, or side-exit if it is not an integer representable in
                // [-2^63, 2^63). `value.floatAsExactInt` is the SAME predicate the
                // native lowering's `cvttsd2si` round-trip implements, so tier-1a and
                // native agree bit-for-bit. The operand is float (a dominating
                // guard_float already side-exited otherwise); be defensive anyway.
                .int_of_float => {
                    const v = values[ins.a];
                    if (v.isFloat()) {
                        if (value.floatAsExactInt(v.asFloat())) |iv| {
                            values[i] = Value.int(iv);
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                    }
                    if (record) rec.exit(i, .guard, v);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },

                // ---- numeric-for step direction ----
                .guard_step_up, .guard_step_down => if (trace_ir.stepGuardPasses(ins.op, values[ins.a])) {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .guard_for_nov => if (trace_ir.forNoOverflow(values[ins.a], values[ins.b])) {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },

                .guard_bytes => if (Bytes.asBytes(values[ins.a]) != null) {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @intCast(i) };
                },
                .blen => {
                    values[i] = Value.int(@intCast(Bytes.fromHeader(values[ins.a].asHeap()).len));
                    if (record) rec.value(i, values[i]);
                },
                .bload, .bstore => {
                    const buf = Bytes.fromHeader(values[ins.a].asHeap());
                    const index = values[ins.b].asInt();
                    if (index < 1 or index > buf.len) {
                        if (record) rec.exit(i, .guard, values[ins.b]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @intCast(i) };
                    }
                    const offset: usize = @intCast(index - 1);
                    if (ins.op == .bload) {
                        values[i] = Value.int(buf.bytes()[offset]);
                    } else {
                        const v = values[@intCast(ins.aux)];
                        if (v.asInt() < 0 or v.asInt() > 255) {
                            if (record) rec.exit(i, .guard, v);
                            break :iter ExecResult{ .completed = completed, .exit_instr = @intCast(i) };
                        }
                        buf.mutBytes()[offset] = @intCast(v.asInt());
                        values[i] = Value.nil();
                    }
                    if (record) rec.value(i, values[i]);
                },
                // ---- `#t` fast-case border (doc 23 D3) ----
                // Produce `max(asize−1, 0)` when the exact fast case holds (hash
                // empty ∧ the lane is in the recorded probe's class ∧ (asize ≤ 1
                // ∨ slot asize−1 present)) — `Table.lengthFast` itself, the
                // premises under which `Table.length()` returns this value with
                // no trim loop or hash search — else side-exit to tier-0, which
                // owns the general border search (holes, hash borders, grids).
                // The lane-class test is what native code branches on, so the
                // two tiers leave at the same tables.
                .tlen => {
                    const tbl = table.Table.fromHeader(values[ins.a].asHeap());
                    values[i] = Value.int(tbl.length());
                    if (record) rec.value(i, values[i]);
                },
                .alen => {
                    const tbl = table.Table.fromHeader(values[ins.a].asHeap());
                    const in_class = trace_ir.AlenProbe.ofLane(tbl.array.lane) == trace_ir.AlenProbe.of(ins);
                    const border: ?i64 = if (in_class) tbl.lengthFast() else null;
                    if (border) |n| {
                        values[i] = Value.int(n);
                        if (record) rec.value(i, values[i]);
                    } else {
                        if (record) rec.exit(i, .guard, values[ins.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },

                // ---- lane-aware packed-array read path (Phase B) ----
                //
                // `aref` carries no usable Value — it only pairs (table, index)
                // for the `aload`/guards that reference it. Store nil so the SSA
                // slot is defined; it is never read *as a value*.
                .aref => {
                    values[i] = Value.nil();
                    if (record) rec.value(i, values[i]);
                },
                // Decode the packed slot to a logical Value via the *exact* tier-0
                // reader (`Table.getInt`), so an executed trace reads byte-identical
                // to tier-0 by construction. By the time we run, `guard_bounds` (and
                // `guard_present` for narrow lanes) have already passed, so this hits
                // the array fast path.
                //
                // A `.value`-lane `aload` is a **typed** load, as `hload` is
                // (doc 85 §5): the lane holds full tagged `Value`s, so the
                // element's tag is checked against the recorded `ins.ty` and a
                // mismatch (a hole reads back nil, which matches none)
                // side-exits here, before logging. This is the native
                // lowering's fused tag exit. A subtype pin follows where the
                // recorder needs one (`guard_table`, `guard_string`,
                // `guard_func`); a bool element has this check alone, and a
                // native is pinned by its consumer.
                .aload => {
                    const ar = t.instrs[ins.a];
                    const tbl = table.Table.fromHeader(values[ar.a].asHeap());
                    if (ins.aux == @intFromEnum(arr.Lane.grid) or tbl.array.isGrid()) {
                        if (record) rec.exit(i, .guard, values[ar.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                    const ev = tbl.getInt(values[ar.b].asInt());
                    std.debug.assert(!ev.isRowView());
                    if (ev.isRowView()) {
                        if (record) rec.exit(i, .guard, values[ar.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                    if (ins.aux == @intFromEnum(arr.Lane.value)) {
                        const type_ok = switch (ins.ty) {
                            .int => ev.isInt(),
                            .float => ev.isFloat(),
                            .boolean => ev.isBool(),
                            .heap => ev.isHeap(),
                            else => false, // the recorder emits only these four
                        };
                        if (!type_ok) {
                            if (record) rec.exit(i, .guard, values[ar.a]);
                            break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                        }
                    }
                    values[i] = ev;
                    if (record) rec.value(i, values[i]);
                },
                // `astore` — the FIRST mid-iteration heap mutation in the system
                // (see docs/design/02-determinism.md). Encode `b` into the packed
                // slot addressed by the `aref` in `a`. By the time we run, the
                // store has been recorded only for an in-bounds (`guard_bounds`)
                // in-lane (`guard_lane`) value, so the in-place encode neither
                // grows nor widens nor allocates. `astore` produces no value; store
                // nil so the SSA slot is defined but it is never read as a value.
                .astore => {
                    const ar = t.instrs[ins.a];
                    const tbl = table.Table.fromHeader(values[ar.a].asHeap());
                    tbl.array.setInLane(@intCast(values[ar.b].asInt()), values[ins.b]);
                    values[i] = Value.nil();
                    if (record) rec.value(i, values[i]);
                },
                // `astore_append` — the grow analogue of `astore` (the first
                // mid-iteration *length-changing* mutation). The dominating
                // `guard_append` proved `idx==len+1`, `len<cap`, and an empty hash, so
                // the append needs no allocator, no widen, and no `migrateFromHash`:
                // `appendInCap` writes `data[len]` in-lane and bumps `len` by one,
                // byte-identical to what tier-0's `append` does *within capacity* (the
                // realloc/migrate cases were peeled off to a `guard_append` side-exit).
                .astore_append => {
                    const ar = t.instrs[ins.a];
                    const tbl = table.Table.fromHeader(values[ar.a].asHeap());
                    tbl.array.appendInCap(values[ins.b]);
                    values[i] = Value.nil();
                    if (record) rec.value(i, values[i]);
                },

                // ---- flattened-grid cell access path (doc 14, Phase 8) ----
                //
                // `garow` pairs (table, row) and `gcell` pairs (garow, col); both
                // carry no usable Value (the analogue of `aref`). The cell ops walk
                // the chain to recover (table, row, col): `gcell.a` → garow,
                // `garow.a` → table value, `garow.b` → row value, `gcell.b` → col
                // value. Rows/cols are 1-based Lua indices; the grid API is 0-based.
                .garow, .gcell => {
                    values[i] = Value.nil();
                    if (record) rec.value(i, values[i]);
                },
                // Read grid cell `(row,col)` via the exact tier-0 grid reader, so an
                // executed trace reads byte-identical to tier-0. `guard_grid`,
                // `guard_bounds` (row), `guard_gcol` (col), and `guard_gpresent` have
                // all passed, so this hits a present cell of an int- or f64-lane grid.
                // The decoded cell's type is fixed by `grid_elem` (int or float), so
                // unlike `hload` no tag recheck is needed.
                .gload => {
                    const gcell = t.instrs[ins.a];
                    const ga = t.instrs[gcell.a];
                    const tbl = table.Table.fromHeader(values[ga.a].asHeap());
                    const row: usize = @intCast(values[ga.b].asInt() - 1);
                    const col: usize = @intCast(values[gcell.b].asInt() - 1);
                    values[i] = tbl.array.gridGet(row, col);
                    if (record) rec.value(i, values[i]);
                },
                // Write grid cell `(row,col)` in place via the exact tier-0 grid
                // writer. `guard_grid`/`guard_stride`/`guard_bounds`/`guard_gcol`
                // proved the cell is inside the grid (no grow) and `guard_fits` proved
                // the value fits `grid_elem` (no widen), so this neither reshapes nor
                // allocates. `b` is the value. Produces no value (store nil).
                .gstore => {
                    const gcell = t.instrs[ins.a];
                    const ga = t.instrs[gcell.a];
                    const tbl = table.Table.fromHeader(values[ga.a].asHeap());
                    const row: usize = @intCast(values[ga.b].asInt() - 1);
                    const col: usize = @intCast(values[gcell.b].asInt() - 1);
                    tbl.array.gridSet(row, col, values[ins.b]);
                    values[i] = Value.nil();
                    if (record) rec.value(i, values[i]);
                },

                // ---- hash-part (string-keyed) field access path (doc 11) ----
                //
                // `href` carries no usable Value — it only pairs (table, key konst)
                // for the `hload`/`hstore`/`guard_hash` that reference it. Store nil
                // so the SSA slot is defined; it is never read *as a value*. (The hash
                // analogue of `aref`.)
                .href => {
                    values[i] = Value.nil();
                    if (record) rec.value(i, values[i]);
                },
                // Read the hash-part field via the *exact* tier-0 reader
                // (`Table.get`), so an executed trace reads byte-identical to tier-0.
                // `guard_hash` (run before us) proved the key present, so this hits
                // the hash part and returns the present value; the dominating
                // `guard_table` decided whether a metatable may be there (doc 77
                // §4.1), and a present key never consults it. (The hash analogue
                // of `aload`.)
                //
                // `hload` is a **typed** load: `ins.ty` is the recorded field type
                // (int/float/bool — the recorder restricts the field to those). Unlike a
                // packed array lane, a hash cell holds a full tagged `Value`, so its
                // runtime type is NOT structurally constrained — a sibling mutation
                // between entries (same `hash.count()`, so `guard_hash` still passes) or
                // the trace's own store of a value whose runtime type drifted could make
                // the cell non-scalar. We therefore tag-check **before logging** and
                // side-exit on mismatch, so a non-scalar never reaches the scalar-only
                // exec log (`UnsupportedEffectResult`) and never feeds the consumer
                // arithmetic. This mirrors the H1 native lowering (load tag, side-exit if
                // ≠ guarded tag, then load payload); the consumer `guard_int`/`guard_float`
                // the recorder still emits is then always satisfied here.
                .hload => {
                    const hr = t.instrs[ins.a];
                    const tbl = table.Table.fromHeader(values[hr.a].asHeap());
                    const fv = tbl.get(values[hr.b]);
                    std.debug.assert(!fv.isRowView());
                    const type_ok = switch (ins.ty) {
                        .int => fv.isInt(),
                        .float => fv.isFloat(),
                        // doc 43 P1: the bool field's ONLY strict type pin — the
                        // recorder emits no consumer guard for it, so this fused
                        // tag exit is what keeps a bool→heap drift off-trace.
                        .boolean => fv.isBool(),
                        // doc 43 P2: a heap-valued field (function today, table in
                        // P3). "Some heap value" only — the identity/type pin is
                        // the guard the recorder emits right after the load
                        // (`guard_func` proto-id / P3 `guard_table`).
                        .heap => fv.isHeap(),
                        else => false, // int/float/bool/heap fields are recorded
                    };
                    if (!type_ok) {
                        if (record) rec.exit(i, .guard, values[hr.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                    values[i] = fv;
                    if (record) rec.value(i, values[i]);
                },
                // Overwrite the present hash cell in place via `fieldPtr` (NOT
                // `Table.set`, which could migrate/rehash). `guard_hash` proved the key
                // present, so the cell exists and a same-key overwrite changes no
                // structure. `b` is the value (recorder-restricted to int/float).
                // `hstore` produces no value; store nil so the SSA slot is defined.
                // (The hash analogue of `astore`.)
                .hstore => {
                    const hr = t.instrs[ins.a];
                    const tbl = table.Table.fromHeader(values[hr.a].asHeap());
                    tbl.fieldPtr(values[hr.b]).?.* = values[ins.b];
                    values[i] = Value.nil();
                    if (record) rec.value(i, values[i]);
                },
                // ---- closed-cell upvalue access (doc 43 P5) ----
                // `uref`: the seeded `*Value` cell pointer, read from its slab
                // slot exactly like a `slot_load` (the entry seeder proved the
                // cell closed and every access path agreeing; a failed seed
                // DECLINED this entry before we ran). The raw pointer must
                // never enter the exec log (record vs replay runs would
                // diverge on addresses), so log nil — the `href` precedent.
                .uref => {
                    values[i] = regs.get(@intCast(ins.aux));
                    if (record) rec.value(i, Value.nil());
                },
                // `uload`: typed load of the cell's owned Value. The fused tag
                // exit per the recorded scalar `ty` is the field's strict type
                // pin (the hload discipline): tag-check BEFORE logging, so a
                // drifted cell (int→heap between entries, or a same-episode
                // store of a drifted type — impossible on-trace, ustore is
                // scalar-pinned) side-exits instead of feeding consumers.
                .uload => {
                    const cell: *const Value = @ptrFromInt(@as(usize, @intCast(values[ins.a].payload.bits)));
                    const fv = cell.*;
                    const type_ok = switch (ins.ty) {
                        .int => fv.isInt(),
                        .float => fv.isFloat(),
                        .boolean => fv.isBool(),
                        else => false, // v1 routes only scalar-observed reads
                    };
                    if (!type_ok) {
                        if (record) rec.exit(i, .guard, Value.nil());
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                    values[i] = fv;
                    if (record) rec.value(i, values[i]);
                },
                // Doc 77 §6.6 `uvload`: the closure's upvalue, read through
                // its cell's lane pointers (an open and a closed cell alike).
                // Exits when the cell is open over the anchor window, whose
                // slots this trace holds in `values` (native: registers) and
                // writes back only at exit — native checks the same range —
                // or when the value's tag is not the recorded type's.
                .uvload => {
                    const ua = trace_ir.UvloadAux.decode(ins.aux);
                    const cl = function.Closure.fromHeader(values[ins.a].asHeap());
                    const cell = cl.upvalue(ua.index);
                    const off = @intFromPtr(cell.payload) -% @intFromPtr(regs.payloads);
                    const fv = cell.get();
                    const type_ok = switch (ins.ty) {
                        .int => fv.isInt(),
                        .float => fv.isFloat(),
                        .boolean => fv.isBool(),
                        // The subtype pin is the guard the recorder emits
                        // after the load, as for `hload`.
                        .heap => fv.isHeap(),
                        else => false,
                    };
                    if (off < @as(usize, ua.window) * @sizeOf(u64) or !type_ok) {
                        if (record) rec.exit(i, .guard, values[ins.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                    values[i] = fv;
                    if (record) rec.value(i, values[i]);
                },
                // Doc 77 §6.6 `guard_uvslot`: the closure's cell is open over
                // anchor slot `slot` of this activation (native checks the
                // same pointer).
                .guard_uvslot => {
                    const ua = trace_ir.UvslotAux.decode(ins.aux);
                    const cl = function.Closure.fromHeader(values[ins.a].asHeap());
                    const cell = cl.upvalue(ua.index);
                    const want = @intFromPtr(regs.payloads) + @as(usize, ua.slot) * @sizeOf(u64);
                    if (@intFromPtr(cell.payload) != want) {
                        if (record) rec.exit(i, .guard, values[ins.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // `ustore`: overwrite the closed cell's Value in place. The
                // value ref is scalar-pinned by the recorder (guardNum /
                // static bool proof), so no write barrier is needed (it is a
                // no-op for scalars under every current and planned GC — the
                // heap-valued store is deferred until a native barrier ABI
                // exists, doc 43 §8).
                .ustore => {
                    const cell: *Value = @ptrFromInt(@as(usize, @intCast(values[ins.a].payload.bits)));
                    cell.* = values[ins.b];
                    values[i] = Value.nil();
                    if (record) rec.value(i, values[i]);
                },
                // The hash-part structural-stability guard: the recorded key is
                // still present and the hash population is unchanged
                // (`hash.count() == aux`). Whether the table may carry a
                // metatable is the dominating `guard_table`'s to decide (doc 77
                // §4.1; `trace_finalize` asserts one precedes every href). Pinning the count
                // catches insert/delete/grow since the cell was resolved; together with
                // the present check it proves the (H1-hoisted) cell pointer is still
                // valid. Any miss side-exits to tier-0 (full dispatch / migrate). `aux`
                // is the recorded population (a small count, like `guard_lane`'s lane).
                .guard_hash => {
                    const hr = t.instrs[ins.a];
                    const tbl = table.Table.fromHeader(values[hr.a].asHeap());
                    if (tbl.fieldPtr(values[hr.b]) != null and
                        tbl.hash.count() == @as(usize, @intCast(ins.aux)))
                    {
                        if (record) rec.guardPass(i, values[hr.a]);
                    } else {
                        if (record) rec.exit(i, .guard, values[hr.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // The slot holds a heap table with NO metatable, unless `aux`
                // carries `GUARD_TABLE_ANY_META` (doc 77 §4.1: the recorder
                // proved the trace's accesses do not consult it). If
                // `setmetatable` added a metatable between entries (or this is
                // a different table than the one recorded), the raw
                // `aload`/`astore` would skip `__index`/`__newindex` — so
                // side-exit to tier-0 (full dispatch). A store's guard also
                // wants the table unfrozen (doc 76 §5), and a fused store's
                // container marked `no_grid` (`GUARD_TABLE_NO_GRID`).
                .guard_table => if (values[ins.a].isHeap() and values[ins.a].heapType() == .table and
                    (ins.aux & trace_ir.GUARD_TABLE_ANY_META != 0 or table.Table.fromHeader(values[ins.a].asHeap()).metatable == null) and
                    (ins.aux & trace_ir.GUARD_TABLE_WRITABLE == 0 or !table.Table.fromHeader(values[ins.a].asHeap()).isReadonly()) and
                    (ins.aux & trace_ir.GUARD_TABLE_NO_GRID == 0 or table.Table.fromHeader(values[ins.a].asHeap()).no_grid) and
                    (ins.aux & trace_ir.GUARD_TABLE_ALLOW_GRID != 0 or !table.Table.fromHeader(values[ins.a].asHeap()).array.isGrid()))
                {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 77 §5.1: the table's metatable, or a fused exit when it
                // has none — so the result is always a table. Logged like
                // `hload`'s heap field (the log drops what it cannot render).
                .load_meta => {
                    const tbl = table.Table.fromHeader(values[ins.a].asHeap());
                    const mt = tbl.metatable orelse {
                        if (record) rec.exit(i, .guard, values[ins.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    };
                    values[i] = Value.heap(&mt.header);
                    if (record) rec.value(i, values[i]);
                },
                .tis_frozen => {
                    const tbl = table.Table.fromHeader(values[ins.a].asHeap());
                    values[i] = Value.boolean(tbl.isReadonly());
                    if (record) rec.value(i, values[i]);
                },
                .tnext => {
                    const tv = values[ins.a];
                    if (tv.isHeap() and tv.heapType() == .table) {
                        const pair_buf: *[2]Value = if (ctx.heap) |h| &h.next_pair else &local_next_pair;
                        const res = table_runtime.tnextStep(pair_buf, tv.asHeap(), values[ins.b]);
                        if (ins.aux == 0) {
                            if (res > 1) {
                                values[i] = .{ .tag = .int, .payload = .{ .bits = res } };
                                if (record) rec.value(i, Value.nil());
                                continue;
                            }
                        } else {
                            if (res == 1) {
                                values[i] = Value.nil();
                                if (record) rec.value(i, Value.nil());
                                continue;
                            }
                        }
                    }
                    if (record) rec.exit(i, .guard, tv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .kvload => {
                    const pair: *const [2]Value = @ptrFromInt(@as(usize, @intCast(values[ins.a].payload.bits)));
                    const fv = pair[ins.b];
                    const type_ok = switch (ins.ty) {
                        .int => fv.isInt(),
                        .float => fv.isFloat(),
                        .boolean => fv.isBool(),
                        .heap => fv.isHeap(),
                        else => false,
                    };
                    if (!type_ok) {
                        if (record) rec.exit(i, .guard, Value.nil());
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                    values[i] = fv;
                    if (record) rec.value(i, values[i]);
                },
                .guard_absent => {
                    const tab = values[ins.a];
                    if (tab.isHeap() and @import("table_runtime.zig").isAbsent(tab.asHeap(), values[ins.b])) {
                        if (record) rec.guardPass(i, Value.nil());
                    } else {
                        if (record) rec.exit(i, .guard, tab);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // Cross-frame tracing: the inlined callee value must still be a Lua
                // closure of the recorded `Proto.id`. `aux` is the id (a stable `u32`,
                // not a pointer — survives keyframe restore). Fails *closed*: any
                // non-closure / wrong-proto callee side-exits to tier-0, which really
                // pushes the call frame and re-runs the iteration. Proto-id identity is
                // sound because no trace bakes a closure's cells (`IrOp.guard_func`).
                .guard_func => if (values[ins.a].isHeap() and values[ins.a].heapType() == .function and
                    function.Closure.fromHeader(values[ins.a].asHeap()).proto.id == @as(u32, @bitCast(ins.aux)))
                {
                    if (record) rec.guardPass(i, values[ins.a]);
                } else {
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // ---- pure-builtin inlining (doc 12) ----
                // The seeded callee is still exactly this pure builtin. A reassigned
                // `sqrt` upvalue (now a non-native, or a native with a different/no
                // `pure` tag) side-exits to tier-0 on the SAME iteration as native —
                // `aux` is the `RecordedBuiltin` ordinal, the value must be a `.native`
                // carrying that tag. Identity is the enum, never a pointer (doc 02).
                .guard_builtin => {
                    const v = values[ins.a];
                    const ok = v.isHeap() and v.heapType() == .native and
                        function.Native.fromHeader(v.asHeap()).recorded == @as(function.RecordedBuiltin, @enumFromInt(ins.aux));
                    if (ok) {
                        if (record) rec.guardPass(i, v);
                    } else {
                        if (record) rec.exit(i, .guard, v);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // Leaf pure producer: `@sqrt` of the `guard_float`-pinned operand.
                // `@sqrt(f64)` (here) and native `sqrtsd` are IEEE correctly-rounded
                // and bit-identical under the default MXCSR (round-to-nearest-even).
                // Defensive non-float side-exit (a dominating `guard_float` already
                // side-exited otherwise). `sqrt(-0.0)=-0.0`, `sqrt(<0)=qNaN`.
                .fsqrt => {
                    const v = values[ins.a];
                    if (v.isFloat() or v.isInt()) {
                        // Int operand: the same round-to-nearest promotion the
                        // float binops use (`@floatFromInt` ≡ native `cvtsi2sd`).
                        const x = if (v.isFloat()) v.asFloat() else @as(f64, @floatFromInt(v.asInt()));
                        values[i] = Value.float(@sqrt(x));
                        if (record) rec.value(i, values[i]);
                        continue;
                    }
                    if (record) rec.exit(i, .guard, v);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Leaf pure producers: `math.sin`/`math.cos` of the
                // `guard_float`-pinned operand. Every tier evaluates through the
                // ONE noinline `fmath` kernel, so cross-tier bit-identity holds
                // by construction (doc 23 D4). Same defensive non-float
                // side-exit shape as `.fsqrt`.
                .fsin, .fcos, .fexp, .flog, .ftan, .fasin, .facos, .ftrunc, .fmodf_frac => {
                    const v = values[ins.a];
                    if (v.isFloat() or v.isInt()) {
                        const x = if (v.isFloat()) v.asFloat() else @as(f64, @floatFromInt(v.asInt()));
                        const out = switch (ins.op) {
                            .fsin => fmath.sinRuntime(x),
                            .fcos => fmath.cosRuntime(x),
                            .fexp => fmath.expRuntime(x),
                            .flog => fmath.logRuntime(x),
                            .ftan => fmath.tanRuntime(x),
                            .fasin => fmath.asinRuntime(x),
                            .facos => fmath.acosRuntime(x),
                            .ftrunc => fmath.truncRuntime(x),
                            .fmodf_frac => fmath.modfFracRuntime(x),
                            else => unreachable,
                        };
                        values[i] = Value.float(out);
                        if (record) rec.value(i, values[i]);
                        continue;
                    }
                    if (record) rec.exit(i, .guard, v);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 35: `math.floor(x)` / `math.ceil(x)` → integer result.
                // Promote int→float if needed (same as fsin/fcos), apply
                // @floor/@ceil, convert to i64 via the shared fmath kernel.
                // Side-exit on out-of-range / NaN / inf (sentinel).
                .ffloor, .fceil => {
                    const v = values[ins.a];
                    if (v.isFloat() or v.isInt()) {
                        const x = if (v.isFloat()) v.asFloat() else @as(f64, @floatFromInt(v.asInt()));
                        const r = if (ins.op == .ffloor) fmath.floorRuntime(x) else fmath.ceilRuntime(x);
                        if (r != fmath.FLOOR_CEIL_SENTINEL) {
                            values[i] = Value.int(r);
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                    }
                    if (record) rec.exit(i, .guard, v);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 24 D3: the allocation-budget entry guard. Passes ⇔
                // `!gc_stress ∧ object_count + A < next_gc` (saturating) — then
                // even the worst case (every call this iteration misses) cannot
                // make a collection due mid-burst, so the D2 id-stream argument
                // holds and loop-header re-entry stays sound. Fails CLOSED with
                // no heap attached (bare test harness): an allocating body
                // never runs detached from a VM. Logs the boolean predicate as
                // its guard value (codex #13 — it has no SSA operand).
                .guard_gc => {
                    const a_bound: usize = @intCast(ins.aux);
                    const pass = if (ctx.heap) |heap|
                        !heap.gc_stress and (heap.object_count +| a_bound) < heap.next_gc
                    else
                        false;
                    if (pass) {
                        // The string callouts' charge check reads A (doc 80 §3).
                        ctx.heap.?.trace_alloc_bound = a_bound;
                        if (record) rec.guardPass(i, Value.boolean(true));
                    } else {
                        if (record) rec.exit(i, .guard, Value.boolean(false));
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // Doc 89 §6.12: the frame-room guard before an inlined push.
                // Logs the boolean predicate as its guard value, like
                // `guard_gc` (it has no SSA operand).
                .guard_room => if (trace_ir.RoomAux.decode(ins.aux).fits(ctx.room.depth_left, ctx.room.slots_left)) {
                    if (record) rec.guardPass(i, Value.boolean(true));
                } else {
                    if (record) rec.exit(i, .guard, Value.boolean(false));
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 24 D4/D5: allocating interned-string producers. The ONE
                // shared `stralloc` body (render via `io.writeValue` + intern)
                // every tier runs — tier-0's `bToString` composes the same two
                // primitives, so the result is byte-identical by construction.
                // A failure is OOM with a clean id stream (no `link` preceded
                // the fallible step — see stralloc.zig): an ordinary trace
                // side-exits at the header and tier-0's replay re-raises the
                // OOM; a precise trace raises it here (`strFailure`). Defensive
                // type side-exit like `.fsqrt` (a dominating
                // `guard_int`/`guard_float` pinned the operand). No-heap (bare
                // harness) fails closed as a plain side-exit.
                .tostr_int, .tostr_num => {
                    const v = values[ins.a];
                    const type_ok = if (ins.op == .tostr_int) v.isInt() else v.isFloat();
                    if (type_ok) {
                        if (ctx.heap) |heap| {
                            const r = if (ins.op == .tostr_int)
                                stralloc.tostrIntRuntime(heap, v.asInt())
                            else
                                stralloc.tostrNumRuntime(heap, v.asFloat());
                            if (r.hdr()) |h| {
                                values[i] = Value.heap(h);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, v);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 24 D4: `#s` of a proven string — the cached code-point
                // count (`cp_len`, the `#s` semantic; NOT bytes). Pure leaf
                // producer; defensive non-string side-exit (the producer or a
                // dominating `guard_string` proves the operand).
                .slen => {
                    const v = values[ins.a];
                    if (v.isHeap() and v.heapType() == .string) {
                        const s = string_mod.String.fromHeader(v.asHeap());
                        values[i] = Value.int(@intCast(s.cp_len));
                        if (record) rec.value(i, values[i]);
                        continue;
                    }
                    if (record) rec.exit(i, .guard, v);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 24 c3: the snew class — allocating string transforms,
                // each through the ONE stralloc shim over the shared
                // `stdlib/string.zig` core tier-0 wraps. Operand types are
                // producer-proven or guard-pinned; any mismatch (or a
                // decline: out-of-range char) is a defensive side-exit and
                // tier-0 replays the iteration. A shim OOM (link-free) is the
                // same side-exit in an ordinary trace and a raise in a precise
                // one (`strFailure`).
                .ssub => {
                    const sv = values[ins.a];
                    const iv = values[ins.b];
                    const jv = values[@intCast(ins.aux)];
                    if (sv.isHeap() and sv.heapType() == .string and iv.isInt() and jv.isInt()) {
                        if (ctx.heap) |heap| {
                            const r = stralloc.ssubRuntime(heap, sv.asHeap(), iv.asInt(), jv.asInt());
                            if (r.hdr()) |h| {
                                values[i] = Value.heap(h);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .srev => {
                    const sv = values[ins.a];
                    if (sv.isHeap() and sv.heapType() == .string) {
                        if (ctx.heap) |heap| {
                            const r = stralloc.srevRuntime(heap, sv.asHeap());
                            if (r.hdr()) |h| {
                                values[i] = Value.heap(h);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .schar1 => {
                    const cv = values[ins.a];
                    if (cv.isInt()) {
                        if (ctx.heap) |heap| {
                            const r = stralloc.schar1Runtime(heap, cv.asInt());
                            if (r.hdr()) |h| {
                                values[i] = Value.heap(h);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, cv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .srep2 => {
                    const sv = values[ins.a];
                    const nv = values[ins.b];
                    if (sv.isHeap() and sv.heapType() == .string and nv.isInt()) {
                        if (ctx.heap) |heap| {
                            const r = stralloc.srep2Runtime(heap, sv.asHeap(), nv.asInt());
                            if (r.hdr()) |h| {
                                values[i] = Value.heap(h);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 82 §5: the template join, `srep2`'s shape: `sjpart` keeps
                // string `a` as part `b` of the join and answers it; `sjoin`
                // interns the `b` parts kept so far. The same shims native
                // calls, so every tier joins through `Heap.internJoin`.
                .sfmt_arg => {
                    if (ctx.heap) |heap| {
                        if (ins.b < gc.stage_max) {
                            heap.fmt_args[ins.b] = values[ins.a];
                            continue;
                        }
                    }
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .sjpart, .sjoin, .sfmt => {
                    const sv = values[ins.a];
                    const nv = values[ins.b];
                    if (sv.isHeap() and sv.heapType() == .string and nv.isInt()) {
                        if (ctx.heap) |heap| {
                            const r = switch (ins.op) {
                                .sjpart => stralloc.sjpartRuntime(heap, sv.asHeap(), nv.asInt()),
                                .sjoin => stralloc.sjoinRuntime(heap, sv.asHeap(), nv.asInt()),
                                .sfmt => stralloc.sfmtRuntime(heap, sv.asHeap(), nv.asInt()),
                                else => unreachable,
                            };
                            if (r.hdr()) |h| {
                                values[i] = Value.heap(h);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .sconcat => {
                    const av = values[ins.a];
                    const bv = values[ins.b];
                    if (ctx.heap) |heap| {
                        const r = stralloc.sconcatValue(heap, av, bv);
                        if (r.hdr()) |h| {
                            values[i] = Value.heap(h);
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                        runtime_error = strFailure(t, r);
                    }
                    if (record) rec.exit(i, .guard, av);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .sencode => {
                    const sv = values[ins.a];
                    if (sv.isHeap() and sv.heapType() == .string) {
                        if (ctx.heap) |heap| {
                            const r = stralloc.sencodeRuntime(heap, sv.asHeap());
                            if (r.hdr()) |h| {
                                values[i] = Value.heap(h);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .sdecode => {
                    const tv = values[ins.a];
                    if (Bytes.asBytes(tv) != null) {
                        if (ctx.heap) |heap| {
                            const r = if (ins.aux == 1) stralloc.sdecodeReplaceRuntime(heap, tv.asHeap()) else stralloc.sdecodeRuntime(heap, tv.asHeap());
                            if (r.hdr()) |h| {
                                values[i] = Value.heap(h);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, tv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 26 D2: the case-mapping pair — heap-only by the
                // committed-trace pin invariant (D1); the session's Unicode
                // version was pinned before this trace could commit, so the
                // shared caseCore needs no VM. A failure (OOM, no link
                // performed) side-exits and tier-0 replays — or, in a precise
                // trace, raises here (`strFailure`).
                .supper, .slower => {
                    const sv = values[ins.a];
                    if (sv.isHeap() and sv.heapType() == .string) {
                        if (ctx.heap) |heap| {
                            const r = if (ins.op == .supper)
                                stralloc.supperRuntime(heap, sv.asHeap())
                            else
                                stralloc.slowerRuntime(heap, sv.asHeap());
                            if (r.hdr()) |hdr| {
                                values[i] = Value.heap(hdr);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // ---- doc 30: pattern-engine + str2num callouts ----
                // Every arm calls the SAME stralloc shim the native emitter
                // will (P3: one core); a negative status / null / missing
                // heap context side-exits (tier-0 replays the iteration).
                .sfindp => {
                    const sv = values[ins.a];
                    const iv = values[ins.b];
                    const pv = values[@intCast(ins.aux)];
                    if (sv.isHeap() and sv.heapType() == .string and iv.isInt() and
                        pv.isHeap() and pv.heapType() == .string)
                    {
                        const r = stralloc.sfindpRuntime(sv.asHeap(), iv.asInt(), pv.asHeap());
                        if (r >= 1) {
                            values[i] = Value.int(r);
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .smatch => {
                    const sv = values[ins.a];
                    const iv = values[ins.b];
                    const pv = values[@intCast(ins.aux)];
                    if (sv.isHeap() and sv.heapType() == .string and iv.isInt() and
                        pv.isHeap() and pv.heapType() == .string)
                    {
                        if (ctx.heap) |heap| {
                            const st = stralloc.smatchRuntime(heap, sv.asHeap(), iv.asInt(), pv.asHeap());
                            if (st == 0) {
                                // The status is the op's SSA value; it is never
                                // guest-visible (only projections are).
                                values[i] = Value.int(st);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .sgmatch => {
                    const stv = values[ins.a];
                    const expected = t.consts[@intCast(ins.aux)];
                    if (stv.isHeap() and stv.heapType() == .table and
                        expected.isHeap() and expected.heapType() == .string)
                    {
                        if (ctx.heap) |heap| {
                            const st = stralloc.sgmatchRuntime(heap, stv.asHeap(), expected.asHeap());
                            if (st == 0) {
                                values[i] = Value.int(st);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                        }
                    }
                    if (record) rec.exit(i, .guard, stv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .scap_int => {
                    // Direct scratch read (the native lowering is a baked
                    // absolute load); no heap context → bail like any other
                    // scratch-touching op (doc 30 M05).
                    if (ctx.heap) |heap| {
                        const w = heap.match_scratch.words[2 * @as(usize, ins.b)];
                        values[i] = Value.int(@bitCast(w));
                        if (record) rec.value(i, values[i]);
                        continue;
                    }
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .scap_str => {
                    if (ctx.heap) |heap| {
                        const r = stralloc.scapStrRuntime(heap, @as(i64, ins.b));
                        if (r.hdr()) |hdr| {
                            values[i] = Value.heap(hdr);
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                        runtime_error = strFailure(t, r);
                    }
                    if (record) rec.exit(i, .guard, values[ins.a]);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .str2num_i, .str2num_f => {
                    const sv = values[ins.a];
                    if (sv.isHeap() and sv.heapType() == .string) {
                        const r = stralloc.str2numRuntime(sv.asHeap());
                        if (ins.op == .str2num_i and r.status == 0) {
                            values[i] = Value.int(@bitCast(r.value));
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                        if (ins.op == .str2num_f and r.status == 1) {
                            values[i] = Value.float(@bitCast(r.value));
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .sgm_setpos => {
                    // The deferred gmatch-cursor commit (doc 30 §6): sits below
                    // every guard, so reaching it means the iteration completed.
                    // Produces no value; nil keeps the SSA slot defined.
                    const stv = values[ins.a];
                    const npv = values[ins.b];
                    if (stv.isHeap() and stv.heapType() == .table and npv.isInt()) {
                        if (stralloc.sgmSetposRuntime(stv.asHeap(), npv.asInt()) == 0) {
                            values[i] = Value.nil();
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                    }
                    if (record) rec.exit(i, .guard, stv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .guard_sid => {
                    // Interned-identity pin (doc 30 §2a): equal bytes ⇔ same
                    // object within a heap, so identity is a pointer compare
                    // against the konst-pool string.
                    const v = values[ins.a];
                    const expected = t.consts[@intCast(ins.aux)];
                    if (v.isHeap() and expected.isHeap() and v.asHeap() == expected.asHeap()) {
                        if (record) rec.guardPass(i, v);
                    } else {
                        if (record) rec.exit(i, .guard, v);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // Doc 26 D3: single-result codepoint — pure, non-allocating;
                // the shared codepointCore owns the wrap/clamp semantics. An
                // empty range (core → null) side-exits and tier-0's replay
                // produces the nil itself.
                .scp => {
                    const sv = values[ins.a];
                    const iv = values[ins.b];
                    const jv = values[@intCast(ins.aux)];
                    if (sv.isHeap() and sv.heapType() == .string and iv.isInt() and jv.isInt()) {
                        const str = string_mod.String.fromHeader(sv.asHeap());
                        if (string_std.codepointCore(str, iv.asInt(), jv.asInt())) |cp| {
                            values[i] = Value.int(cp);
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .scodes_step => {
                    const sv = values[ins.a];
                    const pv = values[ins.b];
                    if (sv.isHeap() and sv.heapType() == .string and pv.isInt()) {
                        const packed_v = stralloc.scodesStepRuntime(sv.asHeap(), pv.asInt());
                        if (packed_v >= 0) {
                            values[i] = Value.int(packed_v);
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .tbounds => {
                    const lv = values[ins.a];
                    const hv = values[ins.b];
                    if (lv.isInt() and hv.isInt()) {
                        if (ctx.heap) |heap| {
                            heap.join_parts[0] = @bitCast(lv.asInt());
                            heap.join_parts[1] = @bitCast(hv.asInt());
                            values[i] = Value.int(ins.aux);
                            if (record) rec.value(i, values[i]);
                            continue;
                        }
                    }
                    if (record) rec.exit(i, .guard, lv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .tconcat => {
                    const tv = values[ins.a];
                    const sv = values[ins.b];
                    const mv = values[@intCast(ins.aux)];
                    const sep_ok = sv.isHeap() and (sv.heapType() == .string or (ins.b == ins.a and sv.heapType() == .table));
                    if (tv.isHeap() and tv.heapType() == .table and sep_ok and mv.isInt()) {
                        if (ctx.heap) |heap| {
                            const r = stralloc.tconcatRuntime(heap, tv.asHeap(), sv.asHeap(), mv.asInt());
                            if (r.hdr()) |h| {
                                values[i] = Value.heap(h);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, tv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .sgsub => {
                    const sv = values[ins.a];
                    const pv = values[ins.b];
                    const rv = values[@intCast(ins.aux)];
                    const repl_ok = rv.isHeap() and (rv.heapType() == .string or rv.heapType() == .table);
                    if (sv.isHeap() and sv.heapType() == .string and pv.isHeap() and pv.heapType() == .string and repl_ok) {
                        if (ctx.heap) |heap| {
                            const r = stralloc.sgsubRuntime(heap, sv.asHeap(), pv.asHeap(), rv.asHeap());
                            if (r.hdr()) |h| {
                                values[i] = Value.heap(h);
                                if (record) rec.value(i, values[i]);
                                continue;
                            }
                            runtime_error = strFailure(t, r);
                        }
                    }
                    if (record) rec.exit(i, .guard, sv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 24 D4: the observed value is a heap string (the string
                // analogue of `guard_table`'s type half).
                .guard_string => {
                    const v = values[ins.a];
                    if (v.isHeap() and v.heapType() == .string) {
                        if (record) rec.guardPass(i, v);
                    } else {
                        if (record) rec.exit(i, .guard, v);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // The table's array lane still equals the recorded lane (a
                // monotonic widen would have moved it past `aux`).
                .guard_lane => {
                    const tbl = table.Table.fromHeader(values[ins.a].asHeap());
                    if (ins.aux != @intFromEnum(arr.Lane.grid) and !tbl.array.isGrid() and @intFromEnum(tbl.array.lane) == ins.aux) {
                        if (record) rec.guardPass(i, values[ins.a]);
                    } else {
                        if (record) rec.exit(i, .guard, values[ins.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // Producer-dispatched bounds (doc 18 D3): the rule depends on what
                // produced the operand. `.aref` (scalar array key) uses THE shared
                // membership predicate `inArray`; `.garow` (grid row) keeps the
                // grid-row rule (`1 <= row <= rows` — the layout field counts rows
                // for grids, and grids stay 1-based outside; doc 18 D6).
                // `assertWellFormed` pins the producer to exactly these two ops;
                // anything else fails closed as a guard exit.
                .guard_bounds => {
                    const ar = t.instrs[ins.a];
                    const tbl = table.Table.fromHeader(values[ar.a].asHeap());
                    const idx = values[ar.b].asInt();
                    const ok = switch (ar.op) {
                        .aref => arr.ArrayPart.inArray(idx, tbl.array.asize),
                        .garow => idx >= 1 and idx <= @as(i64, @intCast(tbl.array.gridRows())),
                        else => blk: {
                            std.debug.assert(false); // assertWellFormed pins the producer
                            break :blk false; // release: fail closed -> side-exit
                        },
                    };
                    if (ok) {
                        if (record) rec.guardPass(i, values[ar.a]);
                    } else {
                        if (record) rec.exit(i, .guard, values[ar.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // The slot is present (a narrow-lane hole would read as nil, which
                // the native int/bool path cannot represent).
                .guard_present => {
                    const ar = t.instrs[ins.a];
                    const tbl = table.Table.fromHeader(values[ar.a].asHeap());
                    if (!tbl.array.isGrid() and !tbl.getInt(values[ar.b].asInt()).isNil()) {
                        if (record) rec.guardPass(i, values[ar.a]);
                    } else {
                        if (record) rec.exit(i, .guard, values[ar.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // The value still fits the recorded int lane (emitted before an
                // int-lane `astore`). An out-of-range / non-int value would force a
                // tier-0 lane widen, which neither this in-place encode nor the
                // native store can do — so side-exit and let tier-0 re-run + widen.
                .guard_fits => {
                    const lane: arr.Lane = @enumFromInt(ins.aux);
                    if (arr.ArrayPart.laneFits(lane, values[ins.a])) {
                        if (record) rec.guardPass(i, values[ins.a]);
                    } else {
                        if (record) rec.exit(i, .guard, values[ins.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // The append precondition (grow analogue of guard_bounds): the hash
                // part is empty (migrate is a no-op), the key is the exact append
                // successor (`idx == asize`, the doc-18 D2.3 identity), and there is
                // capacity to grow without a realloc (`asize < cap`). Any miss
                // side-exits so tier-0 runs the
                // iteration (reallocating / migrating as needed) and the loop re-enters.
                .guard_append => {
                    const ar = t.instrs[ins.a];
                    const tbl = table.Table.fromHeader(values[ar.a].asHeap());
                    const idx = values[ar.b].asInt();
                    const asize: i64 = @intCast(tbl.array.asize);
                    if (tbl.hash.count() == 0 and idx == asize and tbl.array.asize < tbl.array.cap) {
                        if (record) rec.guardPass(i, values[ar.a]);
                    } else {
                        if (record) rec.exit(i, .guard, values[ar.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },

                // ---- flattened-grid structural guards (doc 14, Phase 8) ----
                //
                // The container is still a grid at the recorded element lane (int or
                // f64). A bare access would have deflated it (`lane != .grid`), and a
                // monotonic widen of the cell lane (e.g. i8→i32) moves `grid_elem`
                // past `aux` — either side-exits to tier-0, where the access runs on
                // the materialised representation.
                .guard_grid => {
                    const tbl = table.Table.fromHeader(values[ins.a].asHeap());
                    if (tbl.array.lane == .grid and @intFromEnum(tbl.array.grid_elem) == ins.aux) {
                        if (record) rec.guardPass(i, values[ins.a]);
                    } else {
                        if (record) rec.exit(i, .guard, values[ins.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // The grid's column count still equals the recorded stride. A fused
                // store whose column outran `stride` grows it (doc 14 reshape); the
                // recorded address arithmetic (`row*stride + col`) is only valid for
                // the pinned stride, so any change side-exits.
                .guard_stride => {
                    const tbl = table.Table.fromHeader(values[ins.a].asHeap());
                    if (tbl.array.stride == @as(usize, @intCast(ins.aux))) {
                        if (record) rec.guardPass(i, values[ins.a]);
                    } else {
                        if (record) rec.exit(i, .guard, values[ins.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // The column lands inside the row: `1 <= col <= stride`. Walk
                // `gcell.a` → garow → table for the stride, `gcell.b` for the column.
                .guard_gcol => {
                    const gcell = t.instrs[ins.a];
                    const ga = t.instrs[gcell.a];
                    const tbl = table.Table.fromHeader(values[ga.a].asHeap());
                    const col = values[gcell.b].asInt();
                    if (col >= 1 and col <= @as(i64, @intCast(tbl.array.stride))) {
                        if (record) rec.guardPass(i, values[ga.a]);
                    } else {
                        if (record) rec.exit(i, .guard, values[ga.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // The addressed cell is present (a hole would read as nil, which the
                // native int path cannot represent — the grid analogue of
                // `guard_present`).
                .guard_gpresent => {
                    const gcell = t.instrs[ins.a];
                    const ga = t.instrs[gcell.a];
                    const tbl = table.Table.fromHeader(values[ga.a].asHeap());
                    const row: usize = @intCast(values[ga.b].asInt() - 1);
                    const col: usize = @intCast(values[gcell.b].asInt() - 1);
                    if (!tbl.array.gridGet(row, col).isNil()) {
                        if (record) rec.guardPass(i, values[ga.a]);
                    } else {
                        if (record) rec.exit(i, .guard, values[ga.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },

                // ---- doc 45 D3: identity-bearing table allocation ----
                // Runs EXACTLY once per iteration via the D5 shim (one
                // `Heap.newTable`, one GC id, no collect — `guard_gc` already
                // proved the budget at the loop head). On OOM: nothing was
                // linked, no id advanced; record the shim status and break —
                // the exit tail restores this op's snapshot and reports
                // `.raise`, which tier-0 turns into the identical
                // parked error at the identical pc WITHOUT re-executing the
                // bytecode (execute-once, never a retry). No-heap (bare
                // harness) fails closed as a plain break: the tail makes it a
                // `.committed`, so tier-0 re-executes the still-
                // unperformed `new_table` itself — allocation still happens
                // exactly once.
                .tnew => {
                    if (ctx.heap) |heap| {
                        var out_tbl: *table.Table = undefined;
                        const result = if (ins.aux == 0)
                            table_runtime.tnew(heap, &out_tbl)
                        else
                            table_runtime.tnewSized(heap, &out_tbl, @intCast(ins.aux));
                        switch (result) {
                            .ok => {
                                values[i] = Value.heap(&out_tbl.header);
                                if (record) rec.value(i, values[i]);
                                continue;
                            },
                            else => |status| {
                                runtime_error = @intFromEnum(status);
                            },
                        }
                    }
                    if (record) rec.exit(i, .guard, Value.nil());
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                // Doc 45 D3/D5: general table store `t[k] = v` via `table_runtime.tset`.
                .tset => {
                    if (ctx.heap) |heap| {
                        const tv = values[ins.a];
                        if (tv.isHeap() and tv.heapType() == .table) {
                            const kv = values[ins.b];
                            const vv = values[@intCast(ins.aux)];
                            switch (table_runtime.tset(heap, tv.asHeap(), @intFromEnum(kv.tag), kv.payload.bits, @intFromEnum(vv.tag), vv.payload.bits)) {
                                .ok => {
                                    values[i] = Value.nil();
                                    if (record) rec.value(i, Value.nil());
                                    continue;
                                },
                                else => |status| {
                                    runtime_error = @intFromEnum(status);
                                },
                            }
                        }
                    }
                    if (record) rec.exit(i, .guard, Value.nil());
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .tset_run => {
                    if (ctx.heap) |heap| {
                        const tv = values[ins.a];
                        if (tv.isHeap() and tv.heapType() == .table and ins.b >= 1 and ins.b <= gc.stage_max and ins.aux >= 1) {
                            switch (table_runtime.tsetRun(heap, tv.asHeap(), @as(i64, ins.aux), ins.b)) {
                                .ok => {
                                    values[i] = Value.nil();
                                    if (record) rec.value(i, Value.nil());
                                    continue;
                                },
                                else => |status| {
                                    runtime_error = @intFromEnum(status);
                                },
                            }
                        }
                    }
                    if (record) rec.exit(i, .guard, Value.nil());
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .tclone => {
                    if (ctx.heap) |heap| {
                        const sv = values[ins.a];
                        if (sv.isHeap() and sv.heapType() == .table) {
                            var out_tbl: *table.Table = undefined;
                            switch (table_runtime.tclone(heap, sv.asHeap(), &out_tbl)) {
                                .ok => {
                                    values[i] = Value.heap(&out_tbl.header);
                                    if (record) rec.value(i, values[i]);
                                    continue;
                                },
                                else => |status| {
                                    runtime_error = @intFromEnum(status);
                                },
                            }
                        }
                    }
                    if (record) rec.exit(i, .guard, Value.nil());
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .tfreeze => {
                    const tv = values[ins.a];
                    if (tv.isHeap() and tv.heapType() == .table) {
                        tv.asHeap().flags.readonly = true;
                        values[i] = Value.nil();
                        if (record) rec.value(i, Value.nil());
                        continue;
                    }
                    if (record) rec.exit(i, .guard, tv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .tsetmt => {
                    const tv = values[ins.a];
                    const mv = values[ins.b];
                    if (tv.isHeap() and tv.heapType() == .table and (mv.isNil() or (mv.isHeap() and mv.heapType() == .table))) {
                        const tbl = table.Table.fromHeader(tv.asHeap());
                        const new_mt: ?*table.Table = if (mv.isNil()) null else table.Table.fromHeader(mv.asHeap());
                        tbl.metatable = new_mt;
                        if (ctx.heap) |heap| {
                            if (new_mt) |m| heap.writeBarrier(&tbl.header, Value.heap(&m.header));
                        }
                        values[i] = Value.nil();
                        if (record) rec.value(i, Value.nil());
                        continue;
                    }
                    if (record) rec.exit(i, .guard, tv);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .tinsert => {
                    if (ctx.heap) |heap| {
                        const tv = values[ins.a];
                        if (tv.isHeap() and tv.heapType() == .table) {
                            const vv = values[@intCast(ins.aux)];
                            const st: table_runtime.MutStatus = if (ins.b == ins.a)
                                table_runtime.tinsertAppend(heap, tv.asHeap(), @intFromEnum(vv.tag), vv.payload.bits)
                            else if (values[ins.b].isInt())
                                table_runtime.tinsertAt(heap, tv.asHeap(), values[ins.b].asInt(), @intFromEnum(vv.tag), vv.payload.bits)
                            else
                                .decline;
                            switch (st) {
                                .ok => {
                                    values[i] = Value.nil();
                                    if (record) rec.value(i, Value.nil());
                                    continue;
                                },
                                .out_of_memory => runtime_error = @intFromEnum(table_runtime.Status.out_of_memory),
                                .decline => {},
                            }
                        }
                    }
                    if (record) rec.exit(i, .guard, Value.nil());
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .tremove => {
                    if (ctx.heap) |heap| {
                        const tv = values[ins.a];
                        if (tv.isHeap() and tv.heapType() == .table) {
                            const has_pos: u64 = if (ins.b != ins.a) 1 else 0;
                            const ok_pos = ins.b == ins.a or values[ins.b].isInt();
                            if (ok_pos) {
                                const pos_in: i64 = if (ins.b != ins.a) values[ins.b].asInt() else 0;
                                const spec: u64 = @as(u32, @bitCast(ins.aux));
                                switch (table_runtime.tremove(heap, tv.asHeap(), has_pos, pos_in, spec)) {
                                    .ok => {
                                        values[i] = if (ins.ty != .unknown and ins.ty != .nil) heap.next_pair[0] else Value.nil();
                                        if (record) rec.value(i, values[i]);
                                        continue;
                                    },
                                    .out_of_memory => runtime_error = @intFromEnum(table_runtime.Status.out_of_memory),
                                    .decline => {},
                                }
                            }
                        }
                    }
                    if (record) rec.exit(i, .guard, Value.nil());
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .tmove => {
                    if (ctx.heap) |heap| {
                        const sv = values[ins.a];
                        const dv = values[ins.b];
                        const pv = values[@intCast(ins.aux)];
                        if (sv.isHeap() and sv.heapType() == .table and dv.isHeap() and dv.heapType() == .table and pv.isInt()) {
                            switch (table_runtime.tmove(heap, sv.asHeap(), dv.asHeap(), pv.asInt())) {
                                .ok => {
                                    values[i] = Value.nil();
                                    if (record) rec.value(i, Value.nil());
                                    continue;
                                },
                                .out_of_memory => runtime_error = @intFromEnum(table_runtime.Status.out_of_memory),
                                .decline => {},
                            }
                        }
                    }
                    if (record) rec.exit(i, .guard, Value.nil());
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
                .tsort => {
                    if (ctx.heap) |heap| {
                        const tv = values[ins.a];
                        if (tv.isHeap() and tv.heapType() == .table) {
                            switch (table_runtime.tsort(heap, tv.asHeap())) {
                                .ok => {
                                    values[i] = Value.nil();
                                    if (record) rec.value(i, Value.nil());
                                    continue;
                                },
                                .out_of_memory => runtime_error = @intFromEnum(table_runtime.Status.out_of_memory),
                                .decline => {},
                            }
                        }
                    }
                    if (record) rec.exit(i, .guard, Value.nil());
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },

                // ---- doc 63 §5.1: host calls (tier-1a, Phase 2c) ----
                // `guard_native` passes only for this trace's own native, below
                // the disturb threshold, with a host shim and a heap. It then
                // flushes S_B (the §5.5 preflush: the window tier-0 has at B).
                // Every other failure exits through S_B, so tier-0 makes the
                // call itself, exactly once. Finalize places `guard_native`
                // immediately before its `call_host`.
                .guard_native => {
                    const callee = values[ins.a];
                    const expected = t.consts[@intCast(ins.aux)];
                    const pass = ctx.host_call != null and ctx.heap != null and callee.isHeap() and expected.isHeap() and
                        callee.asHeap() == expected.asHeap() and
                        function.Native.fromHeader(callee.asHeap()).disturbs < function.disturb_threshold;
                    if (!pass) {
                        if (record) rec.exit(i, .guard, values[ins.a]);
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                    // A precise recording never inlines a call: no frames.
                    materializeExitRecord(t, regs, values, i, ins.snap, null);
                },
                // The shim performs the call, writes the results into the window
                // and reports its status. A failure exits `.raise` through
                // C_B, which restores nothing: the callback's changes stand and
                // nothing is retried. Finalize places this op right after the
                // `guard_native` that checked `host_call`.
                .call_host => {
                    const hc = ctx.host_call.?;
                    host_epoch = ctx.heap.?.host_epoch;
                    const status = hc.run(hc.ctx, hc.record, @intCast(ins.a), regs);
                    if (status != 0) {
                        runtime_error = status;
                        if (record) rec.exit(i, .guard, Value.nil());
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                },
                // Doc 63 §5.6: the epoch moved, or the budget for the rest of the
                // iteration is spent (`guard_gc`'s rule, counting the callback's
                // own allocations). Exits at B + 1 with nothing written back.
                .guard_host_epoch => {
                    const heap = ctx.heap.?;
                    const a_bound: usize = @intCast(ins.aux);
                    const pass = heap.host_epoch == host_epoch and !heap.gc_stress and (heap.object_count +| a_bound) < heap.next_gc;
                    if (!pass) {
                        if (record) rec.exit(i, .guard, Value.nil());
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                    heap.trace_alloc_bound = a_bound;
                },
                // Doc 63 §5.1: result `aux` of the site, read from the window the
                // shim wrote, checked against its observed type before it is used.
                .host_result => {
                    const site = t.host_sites[@intCast(ins.a)];
                    const v = regs.get(site.a + @as(usize, @intCast(ins.aux)));
                    if (!observedMatches(ins.ty, v)) {
                        if (record) rec.exit(i, .guard, Value.nil());
                        break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                    }
                    values[i] = v;
                    if (record) rec.value(i, v);
                },

                // ---- close: commit the loop-carried writes, then iterate ----
                .loop => {
                    // φ writeback: a slot-bound φ flushes its update to the register
                    // (the carry tier-0 resumes from); an internal φ refreshes its own
                    // carried scratch so the next iteration retains it.
                    flushPhiWriteback(t, regs, values);
                    // Doc 39: a PEELED trace's run-once region is a real tier-0
                    // iteration (the type-stabilizing first pass), so its first
                    // back-edge completes TWO iterations. Sound against every
                    // other use of `completed` in this fn: the run-once skip and
                    // internal-φ init only distinguish 0 vs > 0, and `completed`
                    // becomes nonzero at exactly the same event either way.
                    completed += 1 + @as(usize, @intFromBool(t.peeled and completed == 0));
                    if (record) rec.commit();
                    // Doc 77: the back-edge is the interrupt safepoint. State is
                    // committed and coherent; exit as a productive `maxInt` exit
                    // (the dispatcher resumes tier-0, whose prologue parks the
                    // interrupt). Re-asserting re-zeroes a headroom an allocation
                    // may have overwritten.
                    if (ctx.heap) |h| if (h.interruptPending()) {
                        h.requestInterrupt();
                        break :iter ExecResult{ .completed = completed, .exit_instr = std.math.maxInt(u32) };
                    };
                    continue :iter;
                },

                // Preheader region boundary (Phase E1): a pure marker. On the first
                // pass it falls through as a no-op; on later iterations it (and the
                // whole region before it) is skipped by the `body_start` guard above.
                .preheader => {},

                // ---- link: terminal hand-off to an inner root trace (doc 15) ----
                // Phase 3: reaching `.link` is a terminal hand-off, not a loop
                // commit, but the continuation's exit snapshot is the hand-off
                // contract. Flush it before reporting the link exit so the chainer
                // can enter the inner root with `R[a]` / `R[a+3]` (and any other
                // carried slots) byte-identical to the root trace's entry state.
                .link => {
                    flushPhiWriteback(t, regs, values);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },

                // ---- terminal: one-shot close of a HEAD trace (doc 44 P0) ----
                // A head trace's register writebacks ride slot-bound φ rows
                // (internal φs are forbidden by finalize for kind-.head), so
                // the shared flush materializes the full terminal register
                // state; the caller sees `instrs[exit_instr].op == .terminal`
                // and resumes tier-0 at `terminal.aux` (the unexecuted ret /
                // self-call) — NOT at the anchor, and with no strike
                // accounting (this is a successful completion, not a deopt).
                .terminal => {
                    flushPhiWriteback(t, regs, values);
                    break :iter ExecResult{ .completed = completed, .exit_instr = @as(u32, @intCast(i)) };
                },
            }
        }
        // A well-formed trace always terminates in `loop` (checked by the
        // commit-time verifier in trace.zig). If one somehow didn't, stop rather
        // than spin — `regs` is whatever the last commit left, which is coherent.
        break :iter ExecResult{ .completed = completed, .exit_instr = std.math.maxInt(u32) };
    };
    var out = completed_out;
    // Doc 56 Phase 3: a wanted or attached exit materializes at its resume pc
    // `P` instead of deopting to the anchor. Only a failing side-exit guard
    // can be in that state (the state machine sets it only on attachable
    // exits, which are never on an `inline_effects` trace, a
    // `.loop`/`.link`/`.terminal`, or an arithmetic exit).
    if (out.exit_instr < ctx.exit_side.len and ctx.exit_side[out.exit_instr].materializes()) {
        std.debug.assert(out.exit_reason == .normal and runtime_error == 0 and !t.inline_effects);
        std.debug.assert(t.exitAttachable(out.exit_instr));
        materializeExitSide(t, regs, values, out.exit_instr, &out);
        out.exit_reason = .exit_side;
        // Doc 89: a committed trace's own record for this exit resumes at
        // the same pc (the branch retarget and doc 56's fix-up agree).
        if (std.debug.runtime_safety and t.deopt_mode == .committed and t.instrs[out.exit_instr].snap != 0) {
            std.debug.assert(t.exit_snapshots[t.instrs[out.exit_instr].snap - 1].resume_pc == t.exitResumePc(out.exit_instr).?);
        }
    } else if (t.deopt_mode == .committed and out.exit_instr != std.math.maxInt(u32)) {
        // Doc 89 D3, tier-1a: a committed exit whose record has done work
        // past the iteration start resumes at the record's pc. Tier-1a's
        // registers still hold the iteration-start state (written only at
        // `.loop`), so the restore is the attachable exit's: the earlier
        // bytecodes' sunk stores, then the record's slots. An exit with no
        // such work (`exitWork == 0`: an entry-state exit, or the first
        // bytecode's own pre-state) IS the entry-replay exit and stays
        // `.normal` (`exitRestoresRecord`; a peeled body exit always
        // restores). `.terminal`/`.link`/`.loop` are completions, not exits.
        //
        // Doc 45 D6 / doc 89 §6.17 P2: an `inline_effects` trace's exit
        // restores every record it names (its effects ran; there is no
        // iteration to replay), the same way. Soundness of `values[ref]`
        // there: such a trace is finalized on the DUPE path (no LICM/CSE,
        // `body_start == 0`), so EVERY instruction, the `slot_load`s
        // included, re-executes each iteration, and finalize's
        // `refsDefinedAt` proved each captured ref sits before its
        // record's use site. Its exits with no record (one ahead of the
        // first boundary, a one-shot's merged pre-effect branch guard)
        // are entry coherent and stay `.normal`.
        const gi = out.exit_instr;
        const ins = t.instrs[gi];
        switch (ins.op) {
            .terminal, .link, .loop => std.debug.assert(runtime_error == 0),
            else => {
                std.debug.assert(out.exit_reason == .normal);
                std.debug.assert(trace_ir.isExitSiteOp(ins.op));
                if (exit_attach.exitRestoresRecord(t, gi)) {
                    std.debug.assert(ins.snap <= t.exit_snapshots.len); // finalize-validated
                    if (std.debug.runtime_safety and t.inline_effects) {
                        // Doc 89 §6.17 P3: an exit that resumes at its
                        // bytecode's boundary follows no effect of that
                        // bytecode. Finalize keeps the rule by op, exempting
                        // the raise-only ones (`raisesOnly`), so a resume
                        // from one of them (tier 1a's heapless or non-table
                        // fall-out of `tnew`, `tset`, `tclone`) is checked
                        // here instead.
                        if (runtime_error == 0 and !t.exit_snapshots[ins.snap - 1].post)
                            std.debug.assert(exit_attach.ownEffectOf(t, gi) == null);
                        // Doc 63 §5.2: a coherent record (a host op's, by
                        // finalize's placement rule) has no vector: the
                        // slab is already the truth.
                        const s = t.exit_snapshots[ins.snap - 1];
                        std.debug.assert(!s.coherent or (trace_ir.isHostCoherentOp(ins.op) and s.slots_len == 0));
                    }
                    // Doc 89 §6.18 D3b: a raise never carries frames (raises
                    // come only from precise traces, which inline no call).
                    if (std.debug.runtime_safety and runtime_error != 0)
                        std.debug.assert(t.exit_snapshots[ins.snap - 1].frames_len == 0);
                    materializeExitRecord(t, regs, values, gi, ins.snap, &out);
                    // §6.14: a peeled body exit before the first back-edge
                    // commits iteration 1 with its record.
                    if (out.completed == 0 and t.isPeelBodyExit(gi)) out.completed = 1;
                    // Doc 45 D5: a shim failure (`runtime_error != 0`)
                    // shares the restore verbatim (the guest registers ARE
                    // the pre-instruction state) but exits `.raise`: the
                    // dispatcher parks the actual error at the record's pc
                    // instead of resuming (the effect never happened;
                    // nothing to redo).
                    out.exit_reason = if (runtime_error != 0) .raise else .committed;
                    out.runtime_error = runtime_error;
                    out.snapshot_id = ins.snap;
                    out.activation_base = ctx.activation_base;
                    out.activation_depth = ctx.activation_depth;
                } else {
                    // A runtime ERROR without a record has nowhere to park:
                    // finalize's `requiresPreciseSnapshot` pass makes it
                    // unrepresentable; never degrade one to `.normal`.
                    std.debug.assert(runtime_error == 0);
                }
            },
        }
    }
    // A nonzero `runtime_error` is only ever set in an `inline_effects`
    // trace: `tnew` exists only there (finalize-asserted), and the string
    // helpers report a failure through `strFailure`, which is 0 on every
    // other. So a shim failure is always folded above — it never leaks out
    // as `.normal`.
    std.debug.assert(runtime_error == 0 or (out.exit_reason == .raise and t.inline_effects));
    if (record) rec.end(out.completed);
    return out;
}

fn flushPhiWriteback(t: *const Trace, regs: RegWindow, values: []Value) void {
    for (t.instrs, 0..) |p, pi| {
        if (p.op != .phi) continue;
        if (p.aux == trace_ir.PHI_INTERNAL) {
            values[pi] = values[@intCast(p.b)];
        } else {
            regs.set(@intCast(p.aux), values[@intCast(p.b)]);
        }
    }
}

// ---------------------------------------------------------------------------
// Tests — the lane-aware packed-array READ path (Phase B2).
//
// Native codegen auto-bails on any `aref`-bearing trace (`proveKinds` rejects
// the unknown ops), so B2 has no tier-1a-vs-tier-1b comparison yet — that is
// B2c. These hand-built traces validate the *oracle*: that `irinterp.execute`
// reads `t[k]` byte-identically to the tier-0 reader (`Table.getInt`), with the
// read guards (`guard_table`/`guard_lane`/`guard_bounds`/`guard_present`)
// side-exiting exactly when tier-0 would diverge.
// ---------------------------------------------------------------------------

const testing = std.testing;
const IrInstr = trace_ir.IrInstr;
const IrOp = trace_ir.IrOp;
const Table = table.Table;

/// Build a single-anchor trace that scans `t[r1], t[r1+1], …` accumulating into
/// registers, terminating when an index runs past the dense run. Register window:
///   r0 = table · r1 = running index · r2 = last value loaded
/// Each iteration:
///   load+guard the table, `aref` the current index, bounds/present-guard it,
///   `aload` the slot, advance the index by 1, commit (value→r2, index+1→r1).
/// A side-exit (bounds/present miss) leaves `regs` at the last clean commit — so
/// `completed` is the number of present in-bounds slots scanned, exactly what a
/// tier-0 re-run would reproduce.
fn scanTrace(lane_ord: i32) [13]IrInstr {
    return .{
        .{ .op = .slot_load, .aux = 0 }, // %0 = r0 (table)
        .{ .op = .guard_table, .a = 0 }, // %1 = guard %0 is a table
        .{ .op = .guard_lane, .a = 0, .aux = lane_ord }, // %2 = guard lane
        .{ .op = .slot_load, .aux = 1 }, // %3 = r1 (index)
        .{ .op = .aref, .a = 0, .b = 3, .aux = lane_ord }, // %4 = &t[index]
        .{ .op = .guard_bounds, .a = 4 }, // %5 = guard (index-1) <u len
        .{ .op = .guard_present, .a = 4 }, // %6 = guard slot present
        .{ .op = .aload, .a = 4, .aux = lane_ord }, // %7 = t[index]
        .{ .op = .konst, .aux = 0 }, // %8 = 1
        .{ .op = .add, .a = 3, .b = 8 }, // %9 = index + 1
        // Loop-carried writebacks as slot-bound φ: advance r1 (index+1) and stash
        // r2 (the loaded value). These subsume what `exit_stores` listed.
        .{ .op = .phi, .a = 0, .b = 9, .aux = 1 }, // %10: r1 ← %9
        .{ .op = .phi, .a = 0, .b = 7, .aux = 2 }, // %11: r2 ← %7
        .{ .op = .loop }, // %12
    };
}

const scan_consts = [_]Value{Value.int(1)};

fn runScan(t: *Table, start: i64) struct { completed: usize, regs: [3]Value } {
    var instrs = scanTrace(@intFromEnum(t.array.lane));
    const tr = Trace{
        .anchor = undefined,
        .instrs = &instrs,
        .consts = @constCast(scan_consts[0..]),
        .entry_slots = &[_]u16{},
        .entry_guards = &.{},
    };
    var regs = [3]Value{ Value.heap(&t.header), Value.int(start), Value.nil() };
    var values: [13]Value = undefined;
    const result = executeValues(&tr, &regs, &values);
    return .{ .completed = result.completed, .regs = regs };
}

test "B2 read path: scan a bool lane matches tier-0 getInt, hole/bounds side-exit" {
    const gpa = testing.allocator;
    const t = try Table.create(gpa);
    defer t.destroy(gpa);

    // nsieve's sieve: p[2..K] = true, all booleans → a narrow boolean lane.
    const K: i64 = 64;
    var i: i64 = 2;
    while (i <= K) : (i += 1) try t.set(gpa, Value.int(i), Value.boolean(true));
    try testing.expectEqual(@import("array.zig").Lane.boolean, t.array.lane);

    // Start at 2 (the first present slot): the scan runs to the end of the dense
    // run, side-exiting when the index passes `len`.
    const from2 = runScan(t, 2);
    try testing.expectEqual(@as(usize, @intCast(K - 1)), from2.completed); // indices 2..K
    try testing.expect(from2.regs[2].isBool() and from2.regs[2].asBool() == true); // last load
    // Re-entry coherence: r1 sits one past the last committed index (= K+1),
    // exactly where tier-0 resumes the partial (out-of-bounds) iteration.
    try testing.expectEqual(@as(i64, K + 1), from2.regs[1].asInt());
    // Every loaded value equals the tier-0 reader, by construction.
    i = 2;
    while (i <= K) : (i += 1) try testing.expect(t.getInt(i).asBool() == true);

    // Start at 1: key 1 is a hole (a narrow-lane absent slot) — `guard_present`
    // side-exits on the very first iteration, mirroring tier-0 reading nil there.
    const from1 = runScan(t, 1);
    try testing.expectEqual(@as(usize, 0), from1.completed);
    try testing.expect(from1.regs[1].asInt() == 1); // regs untouched (no clean commit)
    try testing.expect(from1.regs[2].isNil());

    // Start past the dense run: `guard_bounds` side-exits immediately.
    const fromHi = runScan(t, K + 5);
    try testing.expectEqual(@as(usize, 0), fromHi.completed);
}

test "E0 review: a slot-bound φ carrying a HEAP value emits no exec-log value event" {
    // Regression (E0 review, Antigravity P0): a slot-bound φ executes mid-trace and
    // reads its register. The old `exit_stores` carry emitted NO exec-log value
    // event; the φ must match that — otherwise a loop-carried *heap* slot would feed
    // the scalar-only exec-log encoder a heap Value (`UnsupportedEffectResult`).
    const gpa = testing.allocator;
    const t = try Table.create(gpa);
    defer t.destroy(gpa);

    // r0 = a heap table (write-only: overwritten with int 5 each iteration).
    // r2 = a guard counter (1 → 0) so iteration 2's `5 // r2` divides by zero and
    // side-exits, after exactly one clean commit in which the φ carried the table.
    var instrs = [_]IrInstr{
        .{ .op = .konst, .aux = 0 }, // %0 = 5      (the new r0 value)
        .{ .op = .slot_load, .aux = 2 }, // %1 = r2  (counter)
        .{ .op = .konst, .aux = 1 }, // %2 = 1
        .{ .op = .idiv, .a = 0, .b = 1 }, // %3 = 5 // r2 → DivByZero on iter 2 (exit)
        .{ .op = .sub, .a = 1, .b = 2 }, // %4 = r2 - 1
        .{ .op = .phi, .a = 0, .b = 0, .aux = 0, .ty = .heap }, // %5: r0 ← %0 (carries HEAP iter 1)
        .{ .op = .phi, .a = 0, .b = 4, .aux = 2, .ty = .int }, // %6: r2 ← %4
        .{ .op = .loop }, // %7
    };
    const consts = [_]Value{ Value.int(5), Value.int(1) };
    const tr = Trace{ .anchor = undefined, .instrs = &instrs, .consts = @constCast(consts[0..]), .entry_slots = &[_]u16{}, .entry_guards = &.{} };

    var rec = execlog.ExecLogRecorder.init(gpa, 64, 8);
    defer rec.deinit();
    var log = execlog.TraceExecLog{ .trace_id = 0 };
    defer log.deinit(gpa);
    rec.retarget(&log);

    var regs = [3]Value{ Value.heap(&t.header), Value.nil(), Value.int(1) };
    var values: [8]Value = undefined;
    const completed = executeTracedValues(&rec, &tr, &regs, &values).completed;

    // Exactly one clean commit (iter 1), then the divide-by-zero side-exit on iter 2.
    try testing.expectEqual(@as(usize, 1), completed);
    try testing.expectEqual(@as(i64, 5), regs[0].asInt()); // carry flushed r0 ← 5

    // The crux: the heap table never reaches the log — `LogValue` can only hold
    // scalars and owned string bytes, and this trace produces no strings. (The φ
    // at %5 read the heap table but logged nothing.)
    try testing.expectEqual(@as(usize, 1), log.entries.items.len);
    for (log.entries.items[0].events) |ev| try testing.expect(ev.value != .string);
}

test "B2 read path: guard_table side-exits when the slot is not a table" {
    const gpa = testing.allocator;
    const t = try Table.create(gpa);
    defer t.destroy(gpa);
    try t.set(gpa, Value.int(1), Value.boolean(true));
    try t.set(gpa, Value.int(2), Value.boolean(true));

    var instrs = scanTrace(@intFromEnum(t.array.lane));
    const tr = Trace{
        .anchor = undefined,
        .instrs = &instrs,
        .consts = @constCast(scan_consts[0..]),
        .entry_slots = &[_]u16{},
        .entry_guards = &.{},
    };
    // r0 is an int, not a table → guard_table fails on the first iteration.
    var regs = [3]Value{ Value.int(99), Value.int(1), Value.nil() };
    var values: [13]Value = undefined;
    try testing.expectEqual(@as(usize, 0), executeValues(&tr, &regs, &values).completed);
    try testing.expect(regs[0].asInt() == 99); // untouched
}

test "per-guard PC: ExecResult.exit_instr points to the failing guard" {
    // A trace with two guard_int instructions. The second one fails.
    var instrs = [_]IrInstr{
        .{ .op = .slot_load, .aux = 0 }, // %0: r0 (int)
        .{ .op = .guard_int, .a = 0 }, // %1: guard r0 is int — passes
        .{ .op = .slot_load, .aux = 1 }, // %2: r1 (float → fails guard)
        .{ .op = .guard_int, .a = 2 }, // %3: guard r1 is int — FAILS
        .{ .op = .loop }, // %4 (unreachable)
    };
    const consts = [_]Value{};
    const tr = Trace{
        .anchor = undefined,
        .instrs = &instrs,
        .consts = @constCast(consts[0..]),
        .entry_slots = &[_]u16{},
        .entry_guards = &.{},
    };
    var regs = [_]Value{ Value.int(1), Value.float(3.14) };
    var values: [5]Value = undefined;
    const result = executeValues(&tr, &regs, &values);
    try testing.expectEqual(@as(usize, 0), result.completed);
    // The failing guard is instrs[3] — guard_int on r1
    try testing.expectEqual(@as(u32, 3), result.exit_instr);
    // regs untouched
    try testing.expectEqual(@as(i64, 1), regs[0].asInt());
}

test "per-guard PC: ExecResult.exit_instr on arith error (divide by zero)" {
    // A loop that hits integer division by zero on iteration 2.
    // r2 starts at 1 and decrements → 0, so 5 // r2 becomes DivByZero.
    var instrs = [_]IrInstr{
        .{ .op = .konst, .aux = 0 }, // %0 = 5
        .{ .op = .slot_load, .aux = 2 }, // %1 = r2 (counter: 1→0)
        .{ .op = .idiv, .a = 0, .b = 1 }, // %2 = 5 // r2
        .{ .op = .konst, .aux = 1 }, // %3 = 1
        .{ .op = .sub, .a = 1, .b = 3 }, // %4 = r2 - 1
        .{ .op = .phi, .a = 0, .b = 4, .aux = 2, .ty = .int }, // %5: r2 ← r2-1
        .{ .op = .loop }, // %6
    };
    const consts = [_]Value{ Value.int(5), Value.int(1) };
    const tr = Trace{
        .anchor = undefined,
        .instrs = &instrs,
        .consts = @constCast(consts[0..]),
        .entry_slots = &[_]u16{},
        .entry_guards = &.{},
    };
    var regs = [_]Value{ Value.nil(), Value.nil(), Value.int(1) };
    var values: [7]Value = undefined;
    const result = executeValues(&tr, &regs, &values);
    // One clean iteration (r2=1 → 5//1=5), then div-by-zero on iter 2 (r2=0).
    try testing.expectEqual(@as(usize, 1), result.completed);
    // The failing instruction is the idiv at index 2.
    try testing.expectEqual(@as(u32, 2), result.exit_instr);
}

/// Doc 89 §6.18 D3a: a committed trace whose `guard_int` at %4 fails in an
/// inlined frame. The anchor window is slots 0..4. The entry inputs sit where
/// the first callee window starts: slot 4 holds a closure, slot 5 an upvalue
/// cell pointer. `slab` is longer than the window handed to the executor, as
/// the register file is, and starts as `sentinel` past the inputs.
const FrameExit = struct {
    const sentinel: i64 = -99;
    const window = 6;
    const guard = 4;

    instrs: [8]IrInstr = .{
        .{ .op = .slot_load, .aux = 0, .ord = 1 }, // %0 = r0 (closure A)
        .{ .op = .slot_load, .aux = 4, .ord = 1 }, // %1 = input slot 4 (closure B)
        .{ .op = .slot_load, .aux = 1, .ord = 1 }, // %2 = r1
        .{ .op = .konst, .aux = 0, .ord = 1 }, // %3 = 42
        .{ .op = .guard_int, .a = 2, .snap = 1, .ord = 2 }, // %4: fails, r1 is a float
        .{ .op = .uref, .aux = 5, .ord = 1 }, // %5 = the cell pointer in input slot 5
        .{ .op = .ustore, .a = 5, .b = 3, .ord = 1 }, // %6: sunk below the guard
        .{ .op = .loop, .ord = 2 }, // %7
    },
    consts: [1]Value = .{Value.int(42)},
    tags: [16]u8 = undefined,
    pays: [16]u64 = undefined,
    cell: Value = Value.nil(),

    fn regs(self: *FrameExit) RegWindow {
        return RegWindow.of(self.tags[0..window], self.pays[0..window]);
    }

    fn slab(self: *FrameExit) RegWindow {
        return RegWindow.of(&self.tags, &self.pays);
    }

    /// Seed the slab and run the trace with the one record `snap`.
    fn run(
        self: *FrameExit,
        a: *Table,
        b: *Table,
        snap: trace_snapshot.Snapshot,
        slots: []trace_snapshot.SnapshotSlot,
        frames: []trace_snapshot.FrameRecord,
    ) ExecResult {
        const all = self.slab();
        for (0..all.len()) |i| all.setInt(i, sentinel);
        all.set(0, Value.heap(&a.header));
        all.setFloat(1, 1.5);
        all.set(4, Value.heap(&b.header));
        all.set(5, Value.int(@intCast(@intFromPtr(&self.cell))));
        var snaps = [_]trace_snapshot.Snapshot{snap};
        const tr = Trace{
            .anchor = undefined,
            .instrs = &self.instrs,
            .consts = &self.consts,
            .entry_slots = &[_]u16{},
            .entry_guards = &.{},
            .deopt_mode = .committed,
            .exit_snapshots = &snaps,
            .exit_snapshot_slots = slots,
            .exit_frames = frames,
        };
        var values: [8]Value = undefined;
        return execute(&tr, self.regs(), &values);
    }

    fn frame(closure: trace_ir.Ref, base_off: u32) trace_snapshot.FrameRecord {
        return .{ .proto_id = 1, .base_off = base_off, .caller_pc = 3, .closure = closure, .ret_dest = 0, .ret_count = 1 };
    }
};

test "doc 89 D3a: a frame exit returns its closures outermost first, read before the callee rows overwrite their inputs" {
    const gpa = testing.allocator;
    const a = try Table.create(gpa);
    defer a.destroy(gpa);
    const b = try Table.create(gpa);
    defer b.destroy(gpa);

    // Closure B was loaded from input slot 4 and the sunk store reads its
    // cell pointer from input slot 5; both are slots of the first callee
    // window, which the record writes. Slot 0, closure A's, is written too.
    // Slot 9 is the last one of the innermost window (7 + 3).
    var slots = [_]trace_snapshot.SnapshotSlot{
        .{ .slot = 0, .ref = 1 },
        .{ .slot = 4, .ref = 3 },
        .{ .slot = 5, .ref = 0 },
        .{ .slot = 9, .ref = 2 },
    };
    var frames = [_]trace_snapshot.FrameRecord{ FrameExit.frame(1, 4), FrameExit.frame(0, 7) };
    var fx: FrameExit = .{};
    const r = fx.run(a, b, .{
        .resume_pc = 2,
        .slots_begin = 0,
        .slots_len = slots.len,
        .register_count = 3,
        .frames_len = 2,
    }, &slots, &frames);

    try testing.expectEqual(trace_exec.ExitReason.committed, r.exit_reason);
    try testing.expectEqual(@as(u32, FrameExit.guard), r.exit_instr);
    try testing.expectEqual(@as(u32, 1), r.snapshot_id);
    try testing.expect(r.exit_closures[0] == @intFromPtr(&b.header));
    try testing.expect(r.exit_closures[1] == @intFromPtr(&a.header));

    // The sunk store went through the cell pointer slot 5 held at entry.
    try testing.expectEqual(@as(i64, 42), fx.cell.asInt());

    const s = fx.slab();
    try testing.expect(s.get(0).asHeap() == &b.header);
    try testing.expectEqual(@as(i64, 42), s.get(4).asInt());
    try testing.expect(s.get(5).asHeap() == &a.header);
    try testing.expectEqual(@as(f64, 1.5), s.get(9).asFloat());
    // Slots the record does not name, inside the extent and past it, stand.
    for ([_]usize{ 2, 3, 6, 7, 8, 10, 11, 15 }) |i|
        try testing.expectEqual(FrameExit.sentinel, s.get(i).asInt());
}

test "doc 89 D3a: a record reads its own span of the frame list, up to the full inline depth" {
    const gpa = testing.allocator;
    const a = try Table.create(gpa);
    defer a.destroy(gpa);
    const b = try Table.create(gpa);
    defer b.destroy(gpa);

    // Another record's frame first, then a full-depth stack in which one
    // closure sits twice (a recursive call).
    var frames = [_]trace_snapshot.FrameRecord{
        FrameExit.frame(0, 4),
        FrameExit.frame(1, 4),
        FrameExit.frame(0, 7),
        FrameExit.frame(1, 10),
    };
    comptime std.debug.assert(trace_snapshot.max_frames == 3);
    var slots = [_]trace_snapshot.SnapshotSlot{.{ .slot = 12, .ref = 3 }};
    var fx: FrameExit = .{};
    const r = fx.run(a, b, .{
        .resume_pc = 2,
        .slots_begin = 0,
        .slots_len = slots.len,
        .register_count = 3,
        .frames_begin = 1,
        .frames_len = 3,
    }, &slots, &frames);

    try testing.expectEqual(trace_exec.ExitReason.committed, r.exit_reason);
    try testing.expect(r.exit_closures[0] == @intFromPtr(&b.header));
    try testing.expect(r.exit_closures[1] == @intFromPtr(&a.header));
    try testing.expect(r.exit_closures[2] == @intFromPtr(&b.header));
    try testing.expectEqual(@as(i64, 42), fx.slab().get(12).asInt());
    try testing.expectEqual(FrameExit.sentinel, fx.slab().get(13).asInt());
}

test "doc 89 D3a: a record without frames restores the anchor window alone" {
    const gpa = testing.allocator;
    const a = try Table.create(gpa);
    defer a.destroy(gpa);
    const b = try Table.create(gpa);
    defer b.destroy(gpa);

    var slots = [_]trace_snapshot.SnapshotSlot{.{ .slot = 3, .ref = 3 }};
    var fx: FrameExit = .{};
    const r = fx.run(a, b, .{
        .resume_pc = 2,
        .slots_begin = 0,
        .slots_len = slots.len,
        .register_count = 4,
    }, &slots, &.{});

    try testing.expectEqual(trace_exec.ExitReason.committed, r.exit_reason);
    try testing.expectEqual(@as(i64, 42), fx.slab().get(3).asInt());
    try testing.expect(fx.slab().get(4).asHeap() == &b.header);
}
