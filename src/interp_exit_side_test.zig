//! Doc 56 (exit-started side traces): end-to-end shape tests.
//!
//! Phase 0 pins TODAY's behaviour on the fft bit-reverse reduction, so each
//! later phase has a measured before/after. The residency assertion below
//! states the current (bad) reading on purpose; the phase that makes the
//! loop run as traces flips it to the doc 56 §9 target (≥ 90% traced).
//! Shared harness lives in `interp_testutil.zig`.

const std = @import("std");
const interp = @import("interp.zig");
const testing = std.testing;

const Vm = interp.Vm;
const trace_ir = @import("trace_ir.zig");
const compiler = @import("compiler.zig");
const bytecode = @import("bytecode.zig");
const io = @import("io.zig");
const exit_attach = @import("trace_exit_attach.zig");
const nativegen = @import("nativegen.zig");
const trace_exec = @import("trace_exec.zig");
const value = @import("value.zig");
const table = @import("table.zig");
const RegWindow = @import("regwindow.zig").RegWindow;
const CompositeWalk = @import("trace_code.zig").CompositeWalk;

const util = @import("interp_testutil.zig");
const expectProgramTuned = util.expectProgramTuned;
const TraceMode = util.TraceMode;

/// The CLI's loop-recording threshold. The harness default (4) arms traces
/// in another order, so a ledger or recording shape found by a CLI run is
/// reproduced with this.
const cli_hotloop = (@import("trace.zig").TraceConfig{}).hotloop;

/// The fft_bitreverse kernel (`bench/luajit/scimark_lib.lua:178`) at the
/// bench's size, n = 1024. Smaller n does NOT reproduce the fft shape: at
/// n <= 128 the outer loop still reaches ~40–50% traced, because there are
/// fewer inner trip counts, and so fewer whole-iteration sibling shapes (doc
/// 55 §3 "Finding"). The data are floats, as in fft. 30 bit-reversals is an
/// even count, so the vector ends where it started.
const bitreverse_src =
    \\local function bitreverse(v, n)
    \\  local j = 0
    \\  for i = 0, 2 * n - 4, 2 do
    \\    if i < j then
    \\      v[i+1], v[i+2], v[j+1], v[j+2] = v[j+1], v[j+2], v[i+1], v[i+2]
    \\    end
    \\    local k = n
    \\    while k <= j do j = j - k; k = k / 2 end
    \\    j = j + k
    \\  end
    \\end
    \\local n = 1024
    \\local v = {}
    \\for i = 1, 2 * n do v[i] = i * 0.5 end
    \\for rep = 1, 30 do bitreverse(v, n) end
    \\print(v[1], v[2 * n])
;

test "doc 58: fft bit-reverse runs mostly traced at both hot anchors (doc 56 §9 target)" {
    // The arc's headline coverage claim, and the reason doc 58 exists. Doc 55
    // §3 measured both hot anchors of this kernel under 10% traced, and doc 56
    // Phase 0 pinned that as a baseline. What was in the way: the inner
    // `while`'s exit could not be served by a side trace, because its condition
    // guard sat at the TOP of the trace and was owned by the doc 38 while-done
    // chain instead of being an ordinary, attachable exit.
    //
    // Doc 58 moves the condition to the END of the trace (LuaJIT's `BC_LOOP`
    // shape), so exit-side serves it like any other exit. Measured here: the
    // outer `for` goes 0.2% → 83.4% traced, the inner `while` 36.8% → 75.7%.
    // Iteration counts are deterministic, so these are real thresholds, not
    // timing.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            // The two loop headers, named from the bytecode: the outer `for`'s
            // (its `for_loop`'s backward target) and the inner `while`'s (the
            // instruction after its `loop` marker). The exit-side continuation
            // the `while`'s exit records at the post-loop pc is also a hot
            // anchor, so counting "hot anchors" could let it stand in for
            // one of these.
            var proto: ?*const @import("bytecode.zig").Proto = null;
            var it = vm.trace.coverage.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.proto.name, "bitreverse")) proto = entry.key_ptr.proto;
            }
            const p = proto orelse return error.TestUnexpectedResult;
            var for_header: ?u32 = null;
            var while_header: ?u32 = null;
            for (p.code, 0..) |ins, pc| switch (ins.op) {
                .for_loop => {
                    try testing.expect(for_header == null);
                    for_header = @intCast(@as(i64, @intCast(pc)) + 1 + ins.aux);
                },
                .loop => {
                    try testing.expect(while_header == null);
                    while_header = @intCast(pc + 1);
                },
                else => {},
            };
            for ([_]?u32{ for_header, while_header }) |h| {
                const cov = vm.trace.coverage.get(.{ .proto = p, .pc = h.?, .proto_id = p.id }) orelse
                    return error.TestUnexpectedResult;
                const total = cov.traced + cov.interp;
                try testing.expect(total >= 1000); // genuinely hot
                try testing.expect(cov.traced * 2 > total); // majority traced
            }
        }
    };
    try expectProgramTuned(bitreverse_src, "0.5\t1024\n", .{
        .coverage = true,
        .exit_side_native = true,
        .inspect = Inspect.run,
    });
}

/// A recorded-only (no execute, optimizer on) run: the VM plus the compiled
/// chunk, which must outlive every inspection (trace anchors point into it).
const Recorded = struct {
    gpa: std.mem.Allocator,
    vm: *Vm,
    chunk: compiler.Chunk,

    fn init(gpa: std.mem.Allocator, source: [:0]const u8, expected: []const u8) !Recorded {
        return initExits(gpa, source, expected, true);
    }

    /// `committed_exits`: doc 89's switch (`Config.committed_exits`).
    fn initExits(gpa: std.mem.Allocator, source: [:0]const u8, expected: []const u8, committed_exits: bool) !Recorded {
        const parser = @import("parser.zig");
        const diag = @import("diag.zig");
        const vm = try gpa.create(Vm);
        errdefer gpa.destroy(vm);
        vm.* = try Vm.init(gpa);
        errdefer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = false;
        vm.trace.config.optimize = true;
        vm.trace.config.hotloop = 4;
        vm.trace.config.committed_exits = committed_exits;
        var buf: [256]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        errdefer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        vm.out = null;
        try testing.expectEqualStrings(expected, sink.buffered());
        return .{ .gpa = gpa, .vm = vm, .chunk = chunk };
    }

    fn deinit(self: *Recorded) void {
        self.vm.deinit();
        self.gpa.destroy(self.vm);
        self.chunk.deinit();
    }
};

test "doc 56 Phase 1: ordinary traces carry sparse exit snapshots of bytecode-LIVE slots only" {
    const gpa = testing.allocator;
    // `dead` is written every iteration and never read: bytecode liveness
    // must keep it out of every snapshot, so `tropt` still deletes its `mul`.
    // `acc` is loop-carried and read later: it must be captured once written.
    // The table read guards give the trace side exits with snapshots.
    const source =
        \\local t = {}
        \\for i = 1, 64 do t[i] = i end
        \\local acc = 0
        \\for i = 1, 64 do
        \\  local dead = i * 3
        \\  acc = acc + t[i]
        \\end
        \\print(acc)
    ;
    var rec = try Recorded.init(gpa, source, "2080\n");
    defer rec.deinit();
    const vm = rec.vm;

    var saw_snap_trace = false;
    for (vm.trace.registry.cache.items) |t| {
        const c = &t.code;
        const proto = c.anchor.proto;
        for (c.instrs) |ins| try testing.expect(ins.op != .mul); // `dead` DCE'd
        if (c.exit_snap_by_ord.len == 0) continue;
        saw_snap_trace = true;
        try testing.expect(proto.reg_live.available());
        try testing.expectEqual(@as(trace_ir.SnapIdx, 0), c.exit_snap_by_ord[0]);
        // Every captured slot is live in the bytecode at its resume pc, and
        // names a committed instruction.
        for (c.exit_snapshots) |s| {
            for (c.exit_snapshot_slots[s.slots_begin..][0..s.slots_len]) |ss| {
                try testing.expect(proto.reg_live.liveIn(s.resume_pc, ss.slot));
                try testing.expect(ss.ref < c.instrs.len);
            }
        }
        // Every side-exit guard carries an in-range ordinal, and at least one
        // guard resolves to a snapshot.
        var guards_with_snap: usize = 0;
        for (c.instrs) |ins| {
            try testing.expect(ins.ord < c.exit_snap_by_ord.len);
            if (trace_ir.isSideExitGuardOp(ins.op) and ins.ord != 0 and c.exit_snap_by_ord[ins.ord] != 0) guards_with_snap += 1;
        }
        try testing.expect(guards_with_snap > 0);
    }
    try testing.expect(saw_snap_trace);
}

test "doc 56 Phase 1: a compiled trace maps every exit-snapshot value, carried home and sunk-store read" {
    if (comptime !nativegen.is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    // The inner loop has side exits (the `t[i] > 32` branch, the table
    // reads) with snapshots, a carried accumulator, and a store to `u`.
    const source =
        \\local t, u = {}, {}
        \\for i = 1, 64 do t[i] = i; u[i] = 0 end
        \\local acc = 0
        \\for i = 1, 64 do
        \\  local x = t[i]
        \\  if x > 32 then acc = acc + x else acc = acc - 1 end
        \\  u[i] = acc
        \\end
        \\print(acc)
    ;
    // Both exit models: entry replay pins every carried home for the whole
    // body; a committed trace may update one in place (doc 89 §6.5, win 2).
    for ([_]bool{ false, true }) |committed| {
        var rec = try Recorded.initExits(gpa, source, "1520\n", committed);
        defer rec.deinit();
        try checkExitLocMap(rec.vm);
    }
}

fn checkExitLocMap(vm: *Vm) !void {
    var saw_map = false;
    for (vm.trace.registry.cache.items) |t| {
        const c = &t.code;
        if (c.exit_snapshots.len == 0) continue;
        const ct = vm.trace.nativeFor(t) orelse continue;
        const m = &ct.exit_locs;
        saw_map = true;
        // One row per value, strictly sorted by ref.
        for (1..m.values.len) |vi| try testing.expect(m.values[vi - 1].ref < m.values[vi].ref);
        // Every value a snapshot restores has a row; a constant is always
        // recoverable.
        for (c.exit_snapshot_slots) |ss| {
            const row = m.find(ss.ref) orelse return error.SnapshotRefUnmapped;
            if (c.instrs[ss.ref].op == .konst) try testing.expectEqual(nativegen.ExitLoc.Tag.konst, row.tag);
        }
        // Every carried home names a real place for its entry load.
        for (m.carried) |h| {
            const row = m.find(h.ref) orelse return error.CarriedHomeUnmapped;
            try testing.expectEqual(trace_ir.IrOp.slot_load, c.instrs[h.ref].op);
            try testing.expect(row.tag != .none and row.tag != .konst);
            // An entry-replay exit re-runs the iteration from the entry
            // values, so the home holds its entry value all body long. A
            // committed trace's in-place update ends that at the update
            // (`valueRow`: `store_ref - 1`), which lies inside the body.
            if (c.deopt_mode == .committed and row.live_until != nativegen.ExitLoc.LIVE_WHOLE_BODY) {
                try testing.expect(row.live_until + 1 < c.instrs.len);
            } else {
                try testing.expectEqual(nativegen.ExitLoc.LIVE_WHOLE_BODY, row.live_until);
            }
        }
        // Every sunk store below an exit has its operands mapped.
        var first_exit: ?usize = null;
        for (0..c.instrs.len) |i| if (c.exitSnapIdx(i) != null) {
            first_exit = i;
            break;
        };
        if (first_exit) |fe| for (c.instrs[fe + 1 ..], fe + 1..) |ins, i| switch (ins.op) {
            .astore, .hstore, .ustore, .gstore, .sgm_setpos => {
                try testing.expect(m.find(ins.a) != null);
                try testing.expect(m.find(ins.b) != null);
                // The value is still held at every exit above the store.
                for (fe..i) |e| {
                    if (c.exitSnapIdx(e) != null and ins.b < e) try testing.expect(m.at(ins.b, e) != null);
                }
            },
            else => {},
        };
    }
    try testing.expect(saw_map);
}

test "doc 56 Phase 2: bit-reverse's while-exit is attachable and resumes after the while" {
    const gpa = testing.allocator;
    // The fft kernel, small: only the recorded root at the `for` matters.
    const source =
        \\local function bitreverse(v, n)
        \\  local j = 0
        \\  for i = 0, 2 * n - 4, 2 do
        \\    if i < j then
        \\      v[i+1], v[i+2], v[j+1], v[j+2] = v[j+1], v[j+2], v[i+1], v[i+2]
        \\    end
        \\    local k = n
        \\    while k <= j do j = j - k; k = k / 2 end
        \\    j = j + k
        \\  end
        \\end
        \\local n = 64
        \\local v = {}
        \\for i = 1, 2 * n do v[i] = i * 0.5 end
        \\for rep = 1, 2 do bitreverse(v, n) end
        \\print(v[1], v[2 * n])
    ;
    var rec = try Recorded.init(gpa, source, "0.5\t64\n");
    defer rec.deinit();
    const vm = rec.vm;

    var attachable: usize = 0;
    var after_while: usize = 0;
    var loop_done: usize = 0;
    var own_test: usize = 0;
    var branch: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        const c = &t.code;
        const proto = c.anchor.proto;
        // The same code with the commit-time memo unbuilt asks the oracles.
        var oracle = t.code;
        oracle.exit_facts = &.{};
        oracle.exit_facts_built = false;
        oracle.off_frame = &.{};
        oracle.off_frame_built = false;
        try testing.expect(c.exit_facts_built);
        try testing.expect(c.off_frame_built);
        for (0..c.instrs.len) |e| {
            // The commit-time memo is the oracle's answer, fact by fact.
            try testing.expectEqual(exit_attach.classify(c, e) == .attachable, c.exitAttachable(e));
            try testing.expectEqual(oracle.exitResumePc(e), c.exitResumePc(e));
            try testing.expectEqual(oracle.isNumericForLoopDoneGuard(e), c.isNumericForLoopDoneGuard(e));
            try testing.expectEqual(oracle.isOwnLoopTest(e), c.isOwnLoopTest(e));
            try testing.expectEqual(oracle.isSourceBranchGuard(e), c.isSourceBranchGuard(e));
            try testing.expectEqual(oracle.isContinuationSeed(e), c.isContinuationSeed(e));
            try testing.expectEqual(oracle.isAnchorFrameGuard(e), c.isAnchorFrameGuard(e));
            try testing.expectEqual(oracle.anchorSourcePc(e), c.anchorSourcePc(e));
            loop_done += @intFromBool(c.isNumericForLoopDoneGuard(e));
            own_test += @intFromBool(c.isOwnLoopTest(e));
            branch += @intFromBool(c.isSourceBranchGuard(e));
            // A branch alternation is never a loop's way out.
            if (c.isSourceBranchGuard(e)) try testing.expect(!c.isOwnLoopTest(e) and !c.isNumericForLoopDoneGuard(e));
            const p = c.exitResumePc(e) orelse continue;
            attachable += 1;
            try testing.expect(p < proto.code.len);
            // `P` is not a loop header (doc 58: a back-edge's header, as
            // `loopHeaderOf` defines it). A `while`'s condition can be: its
            // backward `jmp` is only the loop's closer.
            for (proto.code, 0..) |ins, pc|
                try testing.expect(bytecode.loopHeaderOf(ins, pc) != p);
            const snap = c.exit_snapshots[c.exitSnapIdx(e).? - 1];
            const b = snap.resume_pc;
            // A branch's own guard, not an operand guard of a
            // compare-and-branch (doc 66 P4), which shares its pc.
            const branch_guard = c.instrs[e].op == .guard_true or c.instrs[e].op == .guard_false;
            const cb = if (branch_guard) bytecode.condBranchOf(proto.code[b], b) else null;
            if (cb) |br| {
                // A branch resumes at one of its successors, and every
                // slot live there was live at the branch, so the
                // branch's snapshot covers it.
                try testing.expect(p == b + 1 or p == br.target);
                for (0..proto.num_registers) |r| {
                    if (proto.reg_live.liveIn(p, @intCast(r)))
                        try testing.expect(proto.reg_live.liveIn(b, @intCast(r)));
                }
                // The while's exit edge: its target follows the
                // while's backward `jmp`. That is `j = j + k`.
                if (p == br.target and p >= 1 and proto.code[p - 1].op == .jmp and
                    @as(i64, p) + proto.code[p - 1].aux < p)
                    after_while += 1;
            } else if (c.deopt_mode == .committed and c.isNumericForLoopDoneGuard(e)) {
                // Doc 89 §6.15 item 8: a committed numeric `for`'s loop-done
                // resumes at its own post-loop record, past the `for_loop`.
                try testing.expectEqual(b + 1, p);
            } else {
                // Every other exit re-executes its own bytecode.
                try testing.expectEqual(b, p);
            }
        }
    }
    try testing.expect(attachable > 0);
    try testing.expect(after_while > 0);
    // The memo comparison above saw every shape fact set somewhere (the
    // continuation seed has its own test below: this kernel has none).
    try testing.expect(loop_done > 0);
    try testing.expect(own_test > 0);
    try testing.expect(branch > 0);
}

test "exit facts: a nested for's loop-done exit seeds a continuation, a helper loop's does not" {
    const gpa = testing.allocator;
    // The inner `for i` of the nest leaves onto its enclosing `for r`: a
    // continuation recorded there can close. `sum`'s loop leaves onto a
    // `ret`: nothing encloses it in its own proto, whoever calls it.
    const source =
        \\local function sum(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local t = {}
        \\for i = 1, 16 do t[i] = i end
        \\local acc = 0
        \\for r = 1, 8 do
        \\  for i = 1, 16 do
        \\    if t[i] > 8 then acc = acc + t[i] end
        \\  end
        \\end
        \\for r = 1, 8 do acc = acc + sum(t) end
        \\print(acc)
    ;
    var rec = try Recorded.init(gpa, source, "1888\n");
    defer rec.deinit();
    const vm = rec.vm;
    const main = rec.chunk.proto;

    var nest_seeds: usize = 0;
    var helper_done: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        const c = &t.code;
        var oracle = t.code;
        oracle.exit_facts = &.{};
        oracle.exit_facts_built = false;
        oracle.off_frame = &.{};
        oracle.off_frame_built = false;
        try testing.expect(c.exit_facts_built);
        for (0..c.instrs.len) |e| {
            try testing.expectEqual(oracle.isContinuationSeed(e), c.isContinuationSeed(e));
            try testing.expectEqual(oracle.isSourceBranchGuard(e), c.isSourceBranchGuard(e));
            // Only a numeric `for`'s loop-done guard seeds a continuation.
            if (c.isContinuationSeed(e)) try testing.expect(c.isNumericForLoopDoneGuard(e));
            if (c.anchor.proto == main) {
                nest_seeds += @intFromBool(c.isContinuationSeed(e));
            } else {
                helper_done += @intFromBool(c.isNumericForLoopDoneGuard(e));
                try testing.expect(!c.isContinuationSeed(e));
            }
        }
    }
    try testing.expect(nest_seeds > 0);
    try testing.expect(helper_done > 0);
}

fn isExecuteMode(mode: TraceMode) bool {
    return mode == .record_execute or mode == .record_execute_noopt or mode == .record_execute_native;
}

/// The oracle for a `.link` terminal's `LinkKind`: `.enclosing_iteration`
/// exactly when the loop headed at the link target CONTAINS the anchor — so
/// one run to the `.link` finishes one iteration of it.
///
/// Deliberately NOT `bytecode.loopExtentFor` (B2 review should-fix: the
/// implementation asks that, so a wrong extent would make implementation and
/// oracle agree). Containment here is the textbook natural loop of the
/// proto's CFG (`naturalLoopContains`), which knows nothing of loop shapes.
/// Returns how many links are `.enclosing_iteration`.
fn expectLinkKindsMatchLoops(vm: *Vm) !usize {
    var enclosing: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        const c = &t.code;
        const n = c.instrs.len;
        if (n == 0 or c.instrs[n - 1].op != .link) continue;
        const target: u32 = @intCast(c.instrs[n - 1].aux);
        const contains = try naturalLoopContains(testing.allocator, c.anchor.proto, target, c.anchor.pc);
        try testing.expectEqual(contains, c.linkClosesIteration());
        enclosing += @intFromBool(contains);
    }
    return enclosing;
}

/// Does the loop headed at `h` contain pc `a`? "The loop headed at `h`" is
/// the SMALLEST natural loop whose body contains `h`: every back edge
/// `t → hd` (`hd` dominates `t`) has the body `{hd}` plus every pc that
/// reaches `t` without passing `hd`. False when no loop contains `h`. Quadratic
/// in the proto's size — test protos only.
fn naturalLoopContains(gpa: std.mem.Allocator, proto: *const @import("bytecode.zig").Proto, h: u32, a: u32) !bool {
    const succOf = @import("bc_liveness.zig").successors;
    const code = proto.code;
    try testing.expect(proto.dom.available());
    var body = try std.DynamicBitSetUnmanaged.initEmpty(gpa, code.len);
    defer body.deinit(gpa);
    var work: std.ArrayListUnmanaged(u32) = .empty;
    defer work.deinit(gpa);
    var best: usize = std.math.maxInt(usize);
    var contains = false;
    for (code, 0..) |tail_ins, tail| for (succOf(tail_ins, @intCast(tail), code.len)) |s| {
        const hd = s orelse continue;
        if (!proto.dom.dominates(hd, @intCast(tail))) continue; // not a back edge
        body.unsetAll();
        body.set(hd);
        work.clearRetainingCapacity();
        if (!body.isSet(tail)) {
            body.set(tail);
            try work.append(gpa, @intCast(tail));
        }
        while (work.pop()) |x| {
            // Predecessors of `x`, by scanning every edge.
            for (code, 0..) |p_ins, p| for (succOf(p_ins, @intCast(p), code.len)) |ps| {
                if (ps != x or body.isSet(p)) continue;
                body.set(p);
                try work.append(gpa, @intCast(p));
            };
        }
        if (h >= code.len or !body.isSet(h)) continue;
        const size = body.count();
        if (size < best) {
            best = size;
            contains = a < code.len and body.isSet(a);
        }
    };
    return contains;
}

test "doc 56 Phase 3: a continuation that closes at its enclosing loop tags its link as an iteration" {
    // The post-`while` continuation (`j = j + k`, then the `for` back-edge)
    // links to the `for` root that CONTAINS it (LuaJIT `LJ_TRLINK_ROOT`):
    // one run to its `.link` finishes an iteration of that `for`. A ramp
    // into the inner `while` root keeps the doc 15 `.inner_root` kind.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            const enclosing = try expectLinkKindsMatchLoops(vm);
            // Continuations only arm off EXECUTED exits. Doc 58: the inner
            // `while`'s exit is an ordinary exit now, so the continuation is
            // recorded by the exit-side route — which on the native leg needs
            // the adapters, hence `exit_side_native` below.
            if (isExecuteMode(mode)) try testing.expect(enclosing > 0);
        }
    };
    try expectProgramTuned(
        \\local n = 32
        \\local cnt = 0
        \\local function f()
        \\  local j = 0
        \\  for i = 0, 2 * n - 4, 2 do
        \\    if i < j then cnt = cnt + 1 end
        \\    local k = n
        \\    while k <= j do j = j - k; k = k / 2 end
        \\    j = j + k
        \\  end
        \\end
        \\for rep = 1, 20 do f() end
        \\print(cnt)
    , "240\n", .{ .exit_side_native = true, .inspect = Inspect.run });
}

test "doc 56 Phase 3: an exit materialized past a sunk store applies that store first" {
    // `t[1] = t[1] + i` is a read-modify-write, so the root sinks its
    // `astore` below every guard. The `i % 3 == 0` exit sits AFTER that
    // store's bytecode: materializing it must apply the store before the
    // resume at the then-branch, which reads `t[1]` (and the next iteration
    // adds to it). Missing it shows in both printed values. The array holds
    // floats so its lane never widens: a widened lane would evict the root
    // before the inspection sees it.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute and mode != .record_execute_noopt) return;
            // The exercised shape: an attached exit with a store it applies.
            var applied: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                for (0..t.code.instrs.len) |e| {
                    if (t.exitSideAt(e) != .attached) continue;
                    for (e + 1..t.code.instrs.len) |s| applied += @intFromBool(exit_attach.appliesAtExit(&t.code, e, t.code.exitSideSnapIdx(e).?, s));
                }
            }
            try testing.expect(applied > 0);
        }
    };
    try expectProgramTuned(
        \\local t = {0.5}
        \\local s = 0
        \\for i = 1, 300 do
        \\  t[1] = t[1] + i
        \\  if i % 3 == 0 then s = s + t[1] else s = s - 1 end
        \\end
        \\print(s, t[1])
    , "1530000\t45150.5\n", .{ .inspect = Inspect.run });
}

test "doc 56 Phase 3: an exit-side continuation reads an open upvalue without aliased_input" {
    // The exit-side recording starts at the exit's resume pc inside `work`,
    // whose `floor` upvalue is still OPEN on the caller's frame. The
    // recorder's aliasing check needs the anchor frame's absolute base (the
    // `trace_link_peel_test` regression: with a zero base every open
    // upvalue looks aliased and the recording aborts). NB: this pins the
    // end-to-end path, not the exit site's own `pending_anchor_base`
    // assignment — that one is defensive, since the back-edge that entered
    // the parent already stashed the same frame's base (mutation-checked:
    // dropping it changes nothing observable today).
    const source =
        \\local floor = math.floor
        \\local function work(n)
        \\  local count = 0
        \\  for i = 1, n do
        \\    if i % 3 == 0 then count = count + floor(i * 0.5) else count = count - 1 end
        \\  end
        \\  return count
        \\end
        \\print(work(600))
    ;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.record_aborts = true;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try util.runExecForTrace(&vm, gpa, source, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("29700\n", sink.buffered());
    for (vm.trace.abort_log.items) |rec| try testing.expect(rec.reason != .aliased_input);
    try testing.expect(vm.trace.exit_side_binds >= 1);
}

test "doc 56 Phase 3: bit-reverse's post-while continuation also serves the root's wrong-trip exits" {
    // Doc 56 §7: the `for` root unrolls the `while` for the trips it saw,
    // so its wrong-trip-count exits resume at the post-`while` pc — where
    // the `while` root's loop-done continuation already lives. Such an exit
    // binds by CHAINING into that continuation: one trace at `P` serves
    // both arrivals, and no recording is spent. Tier-1a only (Phase 3).
    // The ten-leg output parity is the Phase 0 test's.
    //
    // Doc 58: at the CLI's own recording threshold. The `while` root's
    // continuation at `P` is now recorded by the exit-side route rather than by
    // the deleted loop-done arm, so which of the two arrivals reaches `P` first
    // depends on the threshold; at `hotloop = 4` the root's wrong-trip exit gets
    // there first and records it, and no chain bind is left to observe.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            std.debug.assert(mode == .record_execute);
            try testing.expect(vm.trace.exit_side_chain_binds >= 1);
            var post_while: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                const proto = t.code.anchor.proto;
                for (0..t.code.instrs.len) |e| {
                    if (t.exitSideAt(e) != .attached) continue;
                    const p = t.code.exitResumePc(e) orelse continue;
                    if (p >= 1 and proto.code[p - 1].op == .jmp and proto.code[p - 1].aux < 0)
                        post_while += 1;
                }
            }
            try testing.expect(post_while > 0);
        }
    };
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    try util.runCapturedTuned(testing.allocator, bitreverse_src, &sink, false, .record_execute, .{
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
    try testing.expectEqualStrings("0.5\t1024\n", sink.buffered());
}

// ---- Doc 56 Phase 4: native exit adapters ----------------------------------

/// All ten legs with `Config.exit_side_native` on print `expected`, and the
/// native leg really took the adapter path: an adapter was built, the
/// dispatcher consumed native exit-side hops, a continuation bound, and no
/// build was refused. Output parity against tier-0 is the oracle for what
/// each adapter wrote back (a missed store, home or snapshot slot shows in
/// the printed values).
fn expectNativeAdapters(source: [:0]const u8, expected: []const u8) !void {
    return expectNativeAdaptersAnd(source, expected, null);
}

/// `expectNativeAdapters` plus `extra`, run on the native leg's VM.
fn expectNativeAdaptersAnd(source: [:0]const u8, expected: []const u8, comptime extra: ?fn (*Vm) anyerror!void) !void {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            if (extra) |f| try f(vm);
            try testing.expect(vm.trace.exit_adapter_builds > 0);
            try testing.expect(vm.trace.exit_side_native_hops > 0);
            try testing.expect(vm.trace.exit_side_binds > 0);
            // Phase 5: the bound exit is armed and its adapter then jumps
            // straight into the child, which the ledger replay validates.
            try testing.expect(vm.trace.exit_side_arms > 0);
            try testing.expect(vm.trace.exit_side_fused > 0);
            try testing.expectEqual(@as(u64, 0), vm.trace.exit_side_disarms);
            for (vm.trace.exit_adapter_refusals) |n| try testing.expectEqual(@as(u64, 0), n);
            // Every built adapter hangs off a native page that carries the
            // exit-side cells.
            var adapters: usize = 0;
            for (vm.trace.registry.cache.items) |t| switch (t.native) {
                .compiled => |*ct| {
                    adapters += ct.exit_adapters.items.len;
                    if (ct.exit_adapters.items.len != 0)
                        try testing.expectEqual(t.code.instrs.len, ct.exit_side_cells.len);
                },
                .unattempted, .unsupported => {},
            };
            try testing.expect(adapters > 0);
        }
    };
    try expectProgramTuned(source, expected, .{ .exit_side_native = true, .inspect = Inspect.run });
}

test "doc 56 Phase 4: a native adapter applies an earlier bytecode's sunk array store" {
    // The Phase 3 sunk-store shape, natively: the adapter writes `t[1]`
    // (float lane, konst index staged above the frame) before the resume.
    try expectNativeAdapters(
        \\local t = {0.5}
        \\local s = 0
        \\for i = 1, 300 do
        \\  t[1] = t[1] + i
        \\  if i % 3 == 0 then s = s + t[1] else s = s - 1 end
        \\end
        \\print(s, t[1])
    , "1530000\t45150.5\n");
}

test "doc 56 Phase 4: a native adapter applies sunk stores on every array lane" {
    // Each lane has its own store encoding (`emitAStore`): `i64`, the `u8`
    // byte lane, `boolean` (presence in-band) and the tagged `value` lane
    // (a mixed array). Each value stays inside its lane, so no store widens
    // it and evicts the root. `t[1]` is read after the exit, so a store the
    // adapter misses shows in the output.
    try expectNativeAdapters(
        \\local t = {1000000000000}
        \\local s = 0
        \\for i = 1, 300 do
        \\  t[1] = t[1] + i
        \\  if i % 3 == 0 then s = s + t[1] else s = s - 1 end
        \\end
        \\print(s, t[1])
    , "100000001529950\t1000000045150\n");
    try expectNativeAdapters(
        \\local t = {1, 2}
        \\local s = 0
        \\for i = 1, 300 do
        \\  t[1] = i % 7
        \\  if i % 3 == 0 then s = s + t[1] else s = s - 1 end
        \\end
        \\print(s, t[1])
    , "103\t6\n");
    try expectNativeAdapters(
        \\local t = {true, false}
        \\local s = 0
        \\for i = 1, 300 do
        \\  t[1] = i % 2 == 0
        \\  if i % 3 == 0 then if t[1] then s = s + 2 else s = s + 1 end else s = s - 1 end
        \\end
        \\print(s, t[1])
    , "-50\ttrue\n");
    try expectNativeAdapters(
        \\local t = {0.5, "x"}
        \\local s = 0
        \\for i = 1, 300 do
        \\  t[1] = t[1] + i
        \\  if i % 3 == 0 then s = s + t[1] else s = s - 1 end
        \\end
        \\print(s, t[1], t[2])
    , "1530000\t45150.5\tx\n");
}

test "doc 56 Phase 4: a native adapter applies sunk hash stores, one of a constant" {
    try expectNativeAdapters(
        \\local t = {x = 0.5, y = 0}
        \\local s = 0
        \\for i = 1, 300 do
        \\  t.x = t.x + i
        \\  t.y = 7
        \\  if i % 3 == 0 then s = s + t.x + t.y else s = s - 1 end
        \\end
        \\print(s, t.x, t.y)
    , "1530700\t45150.5\t7\n");
}

test "doc 56 Phase 4: a native adapter applies a sunk closed-upvalue store" {
    // `u` is a CLOSED upvalue (its maker returned), so `u = u + i` records
    // as a sunk `ustore` through a `uref` the adapter stages from the
    // closure's upvalue array.
    try expectNativeAdapters(
        \\local function mk()
        \\  local u = 0.25
        \\  return function(n)
        \\    local s = 0
        \\    for i = 1, n do
        \\      u = u + i
        \\      if i % 3 == 0 then s = s + u else s = s - 1 end
        \\    end
        \\    return s
        \\  end, function() return u end
        \\end
        \\local f, get = mk()
        \\print(f(300), get())
    , "1529975\t45150.25\n");
}

test "doc 56 Phase 4: an exit snapshot slot overrides its carried home in the adapter" {
    // `c` and `s` are carried AND updated before the exit: the carried-home
    // flush writes their iteration-entry values, then the snapshot's slots
    // must overwrite them with the updated ones (int and float homes).
    try expectNativeAdapters(
        \\local s, c = 0, 0
        \\for i = 1, 300 do
        \\  c = c + 2
        \\  s = s + 0.5
        \\  if i % 3 == 0 then s = s + c else s = s - 1 end
        \\end
        \\print(s, c)
    , "30250\t600\n");
}

test "doc 56 Phase 4: an adapter restores slots that permute values the trace left in the slab" {
    // The outer-loop pass ends by linking into the inner loop, so `t`, `u`
    // and `w` are entry values it never reads: its records restore each
    // from another's slab cell. The element guard fails on half the passes
    // and takes an adapter, which must read all of them before it writes
    // any (it once copied in order: `left left`). With committed exits off
    // the same adapter restores the boundary record.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            for (vm.trace.exit_adapter_refusals) |n| try testing.expectEqual(@as(u64, 0), n);
            var staged: usize = 0;
            for (vm.trace.registry.cache.items) |t| switch (t.native) {
                .compiled => |*ct| for (ct.exit_adapters.items) |ad| {
                    if (ad.staged_moves != 0) staged += 1;
                },
                .unattempted, .unsupported => {},
            };
            try testing.expect(staged != 0);
        }
    };
    for ([_]bool{ true, false }) |committed| {
        try expectProgramTuned(
            \\local v = {}
            \\for i = 1, 800 do v[i] = (i % 4 < 2) and i or i + 0.5 end
            \\local function swap(t, u, k)
            \\  local acc = 0
            \\  for o = 1, k do
            \\    t, u = u, t
            \\    acc = acc + v[o]
            \\    for j = 1, 3 do acc = acc + j end
            \\  end
            \\  return acc, t, u
            \\end
            \\local function rotate(t, u, w, k)
            \\  local acc = 0
            \\  for o = 1, k do
            \\    t, u, w = u, w, t
            \\    acc = acc + v[o]
            \\    for j = 1, 3 do acc = acc + j end
            \\  end
            \\  return acc, t, u, w
            \\end
            \\print(swap("left", "right", 781))
            \\print(swap(1, 2.5, 799))
            \\print(swap(true, nil, 798))
            \\print(rotate("left", "right", "mid", 781))
            \\print(rotate(1, 2.5, true, 799))
        , "310252\tright\tleft\n324594\t2.5\t1\n323788.5\ttrue\tnil\n310252\tright\tmid\tleft\n324594\t2.5\ttrue\t1\n", .{ .exit_side_native = true, .committed_exits = committed, .inspect = Inspect.run });
    }
}

test "doc 47 A: a link peel the recording reaches its anchor inside is closed as a plain link" {
    // The outer-loop pass ends at the inner loop's header and peels one
    // iteration of it (`pending_link_close`). The recording then reaches
    // its own anchor while that peel is open, where a close used to finish
    // the trace with the peel's partial body (`40 20` for `20 40`). The
    // arrival now ends the recording `.link_peel`, and the retry closes the
    // plain `.link` with no peel. Recorded at the CLI's loop threshold,
    // which is the tiering order that gets there.
    for ([_]bool{ true, false }) |committed| {
        try expectProgramTuned(
            \\local v = {}
            \\for i = 1, 800 do v[i] = (i % 4 < 2) and i or i + 0.5 end
            \\local function run(p2, p3, p4, p5, k, lim)
            \\  local acc = 0
            \\  for o = 1, k do
            \\    p2, p3, p4, p5 = p3, p4, p5, p2
            \\    for j = 1, 3 do
            \\      if j > lim then acc = acc + 1 end
            \\      p2, p4, p3 = p2, p3, p4
            \\      if v[o] % 1 == 0 then acc = acc + 1 else acc = acc - 2 end
            \\    end
            \\  end
            \\  return acc, p2, p3, p4, p5
            \\end
            \\print(run(20, 0.25, 40, 50, 497, 1))
        , "253\t50\t20\t40\t0.25\n", .{ .exit_side_native = true, .committed_exits = committed, .hotloop = cli_hotloop });
    }
}

test "doc 47 A: a link peel left open at the recording's anchor does not reach finalize" {
    // As above, with a body whose close used to trip finalize's
    // `pending_link_close == null` assert.
    for ([_]bool{ true, false }) |committed| {
        try expectProgramTuned(
            \\local v = {}
            \\for i = 1, 800 do v[i] = (i % 50 < 25) and i or i + 0.5 end
            \\local function run(p1, p2, p3, p4, p5, k, lim)
            \\  local acc = 0
            \\  for o = 1, k do
            \\    p1, p2, p3 = nil, p1, p4
            \\    for j = 1, 3 do
            \\      if j > lim then acc = acc + 1 end
            \\      p5, p2, p1 = p2, 2.5, p1
            \\      acc = acc + v[o]
            \\    end
            \\  end
            \\  return acc, p1, p2, p3, p4, p5
            \\end
            \\print(run(nil, nil, nil, 1, "right", 400, 1))
            \\print(run(true, "mid", nil, true, "right", 701, 150))
        , "241700\tnil\t2.5\t1\t1\t2.5\n738678\tnil\t2.5\ttrue\ttrue\t2.5\n", .{ .exit_side_native = true, .committed_exits = committed, .hotloop = cli_hotloop });
    }
}

/// The peeled inner body holds a deferred hash store, so the peel aborts.
const peel_abort_store_src =
    \\local audit = { n = 0 }
    \\local v = {}
    \\for i = 1, 800 do v[i] = (i % 50 < 25) and i or i + 0.5 end
    \\local function run(p1, p2, p3, p4, p5, k, lim)
    \\  local acc = 0
    \\  for o = 1, k do
    \\    p1, p2, p3 = nil, p1, p4
    \\    for j = 1, 3 do
    \\      audit.n = audit.n + 1
    \\      if j > lim then acc = acc + 1 end
    \\      p5, p2, p1 = p2, 2.5, p1
    \\      acc = acc + v[o]
    \\    end
    \\  end
    \\  return acc, p1, p2, p3, p4, p5
    \\end
    \\print(run(nil, nil, nil, 1, "right", 400, 1))
    \\print(run(true, "mid", nil, true, "right", 701, 150))
    \\print(audit.n)
;
const peel_abort_store_out = "241700\tnil\t2.5\t1\t1\t2.5\n738678\tnil\t2.5\ttrue\ttrue\t2.5\n3303\n";

test "doc 47 A: a link peel that aborts on its exit's last recording request is still retried" {
    // With `tryside` 2 the exit that requests the peeling recording has one
    // attempt left when the peel aborts. The abort is not the exit's
    // failure: the exit is owed the retry (`oweExitSideRetry`), so the next
    // firing asks again instead of giving up, and the plain `.link`
    // continuation commits at the anchor. (At 1 this program's exits give
    // up before any peel opens; the limits themselves are pinned on a
    // hand-driven exit in interp_committed_test.zig.)
    //
    // The tier 1a leg is the one inspected: the trace whose exit asks for
    // the peel fails `proveKinds`, so under native it is skipped at
    // dispatch and no peel opens there (TODO.md, "native bails that keep
    // a committed trace off its anchor").
    const Inspect = struct {
        var peel_aborts: u64 = 0;
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute) return;
            peel_aborts += vm.trace.rec.link_peel_ends.get(.aborted);
            var it = vm.trace.link_peel_memo.keyIterator();
            while (it.next()) |key| if (!vm.trace.hasTrace(key.*)) return error.TestPeelRetryNeverCommitted;
            try testing.expectEqual(@as(u64, 0), vm.trace.exit_side_giveups);
        }
    };
    Inspect.peel_aborts = 0;
    try expectProgramTuned(peel_abort_store_src, peel_abort_store_out, .{ .exit_side_native = true, .hotloop = cli_hotloop, .tryside = 2, .inspect = Inspect.run });
    try testing.expect(Inspect.peel_aborts != 0);
}

test "doc 47 A: an abort inside a link peel cancels the recording, and the retry records no peel" {
    // The peeled inner body holds a deferred hash store (first program) or
    // an allocation behind a `guard_gc` (second). The peel was once unwound
    // in place, which kept the discarded body's sunk store and allocation
    // guard in the session: finalize then read past the truncated IR (a
    // Debug panic, a ReleaseFast crash). The abort now ends the recording
    // `.link_peel`; its anchor is memoized and re-recorded from a clean
    // session, so each anchor's peel aborts once. (Here the retry opens no
    // peel whatever the memo says; the phase Q spectral test is the one
    // that fails when the memo does not reach the recorder.)
    const Inspect = struct {
        /// Aborted peels of the tier 1a leg of the program in flight (under
        /// native the asking trace fails `proveKinds` and is skipped at
        /// dispatch, so no peel opens there). With committed exits off
        /// these programs open no peel.
        var peel_aborts: u64 = 0;
        fn run(vm: *Vm, mode: TraceMode) !void {
            const aborted = vm.trace.rec.link_peel_ends.get(.aborted);
            try testing.expectEqual(aborted, vm.trace.link_peel_memo.count());
            if (mode == .record_execute) peel_aborts += aborted;
        }
    };
    for ([_]bool{ true, false }) |committed| {
        Inspect.peel_aborts = 0;
        try expectProgramTuned(peel_abort_store_src, peel_abort_store_out, .{ .exit_side_native = true, .committed_exits = committed, .hotloop = cli_hotloop, .inspect = Inspect.run });
        try testing.expect(!committed or Inspect.peel_aborts != 0);
        Inspect.peel_aborts = 0;
        try expectProgramTuned(
            \\local v = {}
            \\for i = 1, 800 do v[i] = (i % 50 < 25) and i or i + 0.5 end
            \\local function run(p1, p2, p3, p4, p5, k, lim)
            \\  local acc = 0
            \\  local last
            \\  for o = 1, k do
            \\    p1, p2, p3 = nil, p1, p4
            \\    for j = 1, 3 do
            \\      last = "w" .. j
            \\      if j > lim then acc = acc + 1 end
            \\      p5, p2, p1 = p2, 2.5, p1
            \\      acc = acc + v[o]
            \\    end
            \\  end
            \\  return acc, p1, p2, p3, p4, p5, last
            \\end
            \\print(run(nil, nil, nil, 1, "right", 400, 1))
            \\print(run(true, "mid", nil, true, "right", 701, 150))
        , "241700\tnil\t2.5\t1\t1\t2.5\tw3\n738678\tnil\t2.5\ttrue\ttrue\t2.5\tw3\n", .{ .exit_side_native = true, .committed_exits = committed, .hotloop = cli_hotloop, .inspect = Inspect.run });
        try testing.expect(!committed or Inspect.peel_aborts != 0);
    }
}

test "doc 64 §15: a region tombstoned inside a ledger walk still proves that walk's bridge rows" {
    // The fallback-owned region around the `while` strikes out on a burst
    // whose own row crossed its `.region_bridge` link. The strike tombstones
    // the def at once and defers the link's disarm to the end of the walk;
    // the replay validated the row against the def and panicked ("edge is
    // tombstoned"). With committed exits off, at the CLI's loop threshold.
    for ([_]bool{ true, false }) |committed| {
        try expectProgramTuned(
            \\local T2 = { Y = 0 }
            \\local w = {}
            \\local function run(p1, p2, p3, p4, p5, k)
            \\  local acc = 0
            \\  for i = 1, k do
            \\    p1 = p3
            \\    p5, p2, p4, p3, p1 = p3, p5, p4, p2, p1
            \\    if i % 3 == 0 then
            \\      T2.Y = T2.Y + 1
            \\    else
            \\      local q = 0
            \\      while q < i % 3 do q = q + 1; acc = acc + q end
            \\      w[i] = acc
            \\    end
            \\  end
            \\  return acc, type(p1), type(p2), type(p3), type(p4), type(p5)
            \\end
            \\print(run(T2, 1, 7, "mid", 0.25, 3001))
            \\print(T2.Y, w[1], w[3001])
            \\print(run(nil, "left", 2.5, true, T2, 497))
            \\print(T2.Y, w[1], w[3001])
        , "4001\tnumber\tnumber\tnumber\tstring\tnumber\n1000\t1\t4001\n664\tstring\tnumber\ttable\tboolean\tstring\n1165\t1\t4001\n", .{ .exit_side_native = true, .committed_exits = committed, .hotloop = cli_hotloop });
    }
}

test "doc 56 §4.2: guards added when a trace closes at its anchor follow the body's last store" {
    // The continuation anchored at the loop's `for_loop` records the body
    // and closes on arriving back at it. The body's last bytecode stores
    // `v[5000]` inline, and the close adds type guards for the rotated
    // slots: without a boundary at the anchor they sat in the store's
    // ordinal, behind its effect (`assertGuardsFirst`).
    for ([_]bool{ true, false }) |committed| {
        try expectProgramTuned(
            \\local v = {}
            \\for i = 1, 5000 do v[i] = (i % 50 < 25) and i or i + 0.5 end
            \\local function run(p1, p2, p4, p5, k)
            \\  for i = 1, k do
            \\    p2, p5, p4, p1 = p1, p2, p5, p4
            \\    v[5000] = i
            \\  end
            \\  return p1, p2, p4, p5
            \\end
            \\local a, b, c, d = run(2, 1, 7, nil, 1500)
            \\print(a, b, c, d, v[5000])
        , "2\t1\t7\tnil\t1500\n", .{ .exit_side_native = true, .committed_exits = committed });
    }
}

test "doc 56 Phase 5: a ramp that leaves through an exit adapter is replayed from its exit-side row" {
    // The outer-loop pass links into the inner loop's trace, whose
    // source-branch exit is armed into it. With committed exits off, the
    // pass can then leave through an adapter that has no bound child yet,
    // so the burst ends `.deopt` (the armed link), `.exit_side`: a
    // successor the ledger replay once had no case for and panicked on.
    // Recorded at the CLI's loop threshold, whose arming order produces it.
    for ([_]bool{ true, false }) |committed| {
        try expectProgramTuned(
            \\local v = {}
            \\for i = 1, 800 do v[i] = (i % 50 < 25) and i or i + 0.5 end
            \\local function run(k, lim)
            \\  local acc = 0
            \\  for o = 1, k do
            \\    for j = 1, 3 do
            \\      if j > lim then acc = acc + 1 end
            \\      if o % 3 == 0 then acc = acc + 2 end
            \\    end
            \\    acc = acc + v[o]
            \\  end
            \\  return acc
            \\end
            \\print(run(401, 10))
            \\print(run(750, 2))
        , "81499\n284062.5\n", .{ .exit_side_native = true, .committed_exits = committed, .hotloop = cli_hotloop });
    }
}

test "doc 56 Phase 4: an adapter restores many carried values at once" {
    // Twelve carried ints plus the table and a float accumulator: more
    // homes than registers, so the adapter reads spilled homes as well as
    // GP and XMM ones.
    const Places = struct {
        fn check(vm: *Vm) !void {
            var seen: [@typeInfo(nativegen.ExitLoc.Tag).@"enum".field_names.len]bool = @splat(false);
            for (vm.trace.registry.cache.items) |t| switch (t.native) {
                .compiled => |*ct| {
                    if (ct.exit_adapters.items.len == 0) continue;
                    for (ct.exit_locs.carried) |c| seen[@intFromEnum(ct.exit_locs.find(c.ref).?.tag)] = true;
                },
                .unattempted, .unsupported => {},
            };
            try testing.expect(seen[@intFromEnum(nativegen.ExitLoc.Tag.reg)]);
            try testing.expect(seen[@intFromEnum(nativegen.ExitLoc.Tag.spill)]);
            try testing.expect(seen[@intFromEnum(nativegen.ExitLoc.Tag.xmm)]);
        }
    };
    try expectNativeAdaptersAnd(
        \\local a, b, c, d, e, f, g, h, k, l, m, n2 = 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12
        \\local t = {0.5}
        \\local s = 0
        \\for i = 1, 300 do
        \\  a = a + i; b = b + a; c = c + b; d = d + c; e = e + d; f = f + e
        \\  g = g + f; h = h + g; k = k + h; l = l + k; m = m + l; n2 = n2 + m
        \\  t[1] = t[1] + a + b + c + d + e + f + g + h + k + l + m + n2
        \\  if i % 3 == 0 then s = s + t[1] + a + n2 else s = s - 1 end
        \\end
        \\print(s, t[1], a, n2)
    , "1.266112143352019e+22\t352480413526858700000\t45151\t-3210781427597235360\n", Places.check);
}

test "doc 56 Phase 4: an open-upvalue continuation runs behind a native adapter" {
    try expectNativeAdapters(
        \\local floor = math.floor
        \\local function work(n)
        \\  local count = 0
        \\  for i = 1, n do
        \\    if i % 3 == 0 then count = count + floor(i * 0.5) else count = count - 1 end
        \\  end
        \\  return count
        \\end
        \\print(work(600))
    , "29700\n");
}

test "doc 56 Phase 4: fft bit-reverse's exits run through native adapters" {
    try expectNativeAdapters(bitreverse_src, "0.5\t1024\n");
}

/// The `exit_side_replay_src` loop's registers at its exit's resume pc `P`
/// for i = 3, with `t[1] = 10.5` (the value once iteration 3 updated it):
/// r0 = t, r1 = s, r2..r4 = the numeric-for index/limit/step, r5 = i. The
/// traces write scratch slots up to r10.
const LoopAtP = struct {
    const t_at_p: f64 = 10.5;
    tbl: *table.Table,
    tags: [16]u8,
    pays: [16]u64,

    fn init(gpa: std.mem.Allocator) !LoopAtP {
        const tbl = try table.Table.create(gpa);
        errdefer tbl.destroy(gpa);
        try tbl.set(gpa, value.Value.int(1), value.Value.float(t_at_p));
        try testing.expectEqual(@import("array.zig").Lane.f64, tbl.array.lane);
        const Tag = value.Tag;
        var s: LoopAtP = .{ .tbl = tbl, .tags = @splat(@intFromEnum(Tag.nil)), .pays = @splat(0) };
        const tv = value.Value.heap(&tbl.header);
        s.tags[0] = @intFromEnum(tv.tag);
        s.pays[0] = tv.payload.bits;
        s.tags[1] = @intFromEnum(Tag.float);
        s.pays[1] = @bitCast(@as(f64, 0.0));
        for ([_]usize{ 2, 5 }) |r| {
            s.tags[r] = @intFromEnum(Tag.int);
            s.pays[r] = 3;
        }
        s.tags[3] = @intFromEnum(Tag.int);
        s.pays[3] = 1000;
        s.tags[4] = @intFromEnum(Tag.int);
        s.pays[4] = 1;
        return s;
    }

    fn deinit(self: *LoopAtP, gpa: std.mem.Allocator) void {
        self.tbl.destroy(gpa);
    }

    fn regs(self: *LoopAtP) RegWindow {
        return RegWindow.of(&self.tags, &self.pays);
    }

    /// The slab must be coherent at `P` of iteration `k` (a multiple of
    /// 3, reached by the child closing i = 3 and the loop running on):
    /// `t[1]` updated through `k`, `s` through `k - 1`. The same walk in
    /// plain f64 arithmetic gives the exact bits. Coherent means every
    /// slot bytecode-live at `P`: the visible index copy r5 is dead there
    /// (`for_loop` rewrites it before anything reads it), so a committed
    /// exit's record need not hold it, and it is checked only when live.
    fn expectAtP(self: *LoopAtP, k: i64, proto: *const bytecode.Proto, p: u32) !void {
        var t1 = t_at_p;
        var s: f64 = 0.0;
        s += t1; // the child closes i = 3
        var i: i64 = 4;
        while (i < k) : (i += 1) {
            t1 += @floatFromInt(i);
            if (@mod(i, 3) == 0) s += t1 else s -= 1;
        }
        t1 += @floatFromInt(k);
        try testing.expectEqual(@as(u64, @intCast(k)), self.pays[2]);
        if (proto.reg_live.liveIn(p, 5)) try testing.expectEqual(@as(u64, @intCast(k)), self.pays[5]);
        try testing.expectEqual(@as(u64, @bitCast(s)), self.pays[1]);
        try testing.expectEqual(@as(u64, @bitCast(t1)), self.tbl.get(value.Value.int(1)).payload.bits);
    }
};

/// Doc 56 Phase 5: the `.exit_side` replay grammar, pinned on hand-made
/// ledgers over REAL armed traces (a program that arms its exit, then the
/// ledgers each rare branch writes). The end-to-end tests above cover the
/// common fused hop; these cover the yield, the unarmed terminal, and the
/// child's own terminals after an adapter jump.
fn checkExitSideReplay(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native) return;
    const ts = &vm.trace;
    const Entry = trace_exec.LedgerEntry;
    const l = for (ts.registry.native_physical.armedLinks()) |x| {
        if (x.kind == .exit_side) break x;
    } else return error.TestNoExitSideArm;
    const parent = l.parent;
    const child = l.child;
    const ei = l.slot_index;
    const proto = parent.code.anchor.proto;
    const p = parent.code.exitResumePc(ei).?;
    // The fixture's shape: the child is the `.link` continuation at `P`,
    // closing an iteration of the parent's loop; neither takes inputs.
    try testing.expectEqual(p, child.code.anchor.pc);
    try testing.expect(child.code.linkClosesIteration());
    const link_exit: u32 = @intCast(child.code.instrs.len - 1);
    const aux: u32 = @intCast(child.code.instrs[link_exit].aux);
    try testing.expectEqual(parent.code.anchor.pc, aux);
    try testing.expectEqual(@as(usize, 0), parent.code.inputs.len);
    try testing.expectEqual(@as(usize, 0), child.code.inputs.len);
    try testing.expect(ts.hasArmedExitSide(parent, ei, child));
    const es_row = Entry{ .cum = 4, .id = parent.id, .exit = ei, .reason = .exit_side, .kind = .exit_side, .outcome = .normal };

    // (a) A fused hop, then the child's own `.link` (unarmed): 4 laps plus
    // the iteration the child closed; resume at the loop the `.link` names.
    {
        const rows = [_]Entry{ es_row, .{ .cum = 4, .id = child.id, .exit = link_exit, .reason = .normal, .kind = .link_terminal, .outcome = .normal } };
        const fused0 = ts.exit_side_fused;
        const hops0 = ts.exit_side_hops;
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        switch (ts.replayLedger(&rows, parent, parent.code.anchor.pc, proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
            .run_inner_from => |d| try testing.expectEqual(child, d),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(usize, 5), lc);
        try testing.expectEqual(aux, rpc);
        try testing.expectEqual(fused0 + 1, ts.exit_side_fused);
        try testing.expectEqual(hops0 + 1, ts.exit_side_hops);
    }
    // (b) The adapter is the last row and was unarmed: the replay hands the
    // exit to the dispatcher's routing at `P`, with the row's work.
    {
        const rows = [_]Entry{es_row};
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        const r = switch (ts.replayLedger(&rows, parent, parent.code.anchor.pc, proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
            .return_result => |r| r,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(p, r.resume_pc.?);
        try testing.expectEqual(@as(usize, 4), r.completed);
        const es = r.exitSide() orelse return error.TestNoExitSideTerminal;
        try testing.expectEqual(parent, es.trace);
        try testing.expectEqual(ei, es.exit);
        try testing.expectEqual(@as(usize, 5), es.done);
    }
    // (c) A full ledger whose last row is the adapter's forced yield: the
    // dispatcher entered the child at `P`, and the cycle `child.link →
    // parent.exit_side → child` runs 16 times, the last adapter yielding.
    // The walk resumes at `P` with nothing left to route.
    {
        var rows: [trace_exec.LEDGER_CAP]Entry = undefined;
        var cum: usize = 0;
        for (&rows, 0..) |*row, k| {
            if (k % 2 == 0) {
                row.* = .{ .cum = cum, .id = child.id, .exit = link_exit, .reason = .normal, .kind = .link_terminal, .outcome = .normal };
            } else {
                cum += 3;
                row.* = .{ .cum = cum, .id = parent.id, .exit = ei, .reason = .exit_side, .kind = .exit_side, .outcome = if (k + 1 == rows.len) .yielded else .normal };
            }
        }
        const fused0 = ts.exit_side_fused;
        const hops0 = ts.exit_side_hops;
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        const r = switch (ts.replayLedger(&rows, child, child.code.anchor.pc, proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
            .return_result => |r| r,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(p, r.resume_pc.?);
        try testing.expect(r.exitSide() == null);
        // 16 closed iterations, plus 16 adapter rows of 3 laps each; the
        // yielded row's own iteration is left to the dispatcher.
        try testing.expectEqual(@as(usize, 16 + 16 * 3), r.completed);
        try testing.expectEqual(fused0 + 15, ts.exit_side_fused);
        try testing.expectEqual(hops0 + 16, ts.exit_side_hops);
    }
    // (c') The same full ledger, but written by the real machine code: a
    // native run entered at the child with both arms live. The rows go
    // `child.link, parent.exit_side, …`, so row 32 is the adapter's own, and
    // its forced-yield check must stamp it `.yielded`, keep
    // `exit_reason = .exit_side`, and leave the slab coherent at `P`.
    {
        var link_armed = false;
        for (ts.registry.native_physical.armedLinks()) |x| {
            if (x.kind == .link_terminal and x.parent == child and x.child == parent) link_armed = true;
        }
        if (!link_armed) try testing.expect(try ts.armNativeLink(child, link_exit, parent, .link_terminal));

        var st = try LoopAtP.init(testing.allocator);
        defer st.deinit(testing.allocator);

        var ledger: [trace_exec.LEDGER_CAP]Entry = undefined;
        const r = child.native.compiled.runCapturingLedgerEntry(st.regs(), &ledger, ts.silentStaging(), true);
        try testing.expectEqual(trace_exec.ExitReason.exit_side, r.exit_reason);
        try testing.expectEqual(@as(u32, trace_exec.LEDGER_CAP), r.ledger_len);
        for (ledger, 0..) |row, k| {
            if (k % 2 == 0) {
                try testing.expectEqual(child.id, row.id);
                try testing.expectEqual(trace_exec.LedgerKind.link_terminal, row.kind);
                // The adapter reset `exit_reason` before jumping in.
                try testing.expectEqual(trace_exec.ExitReason.normal, row.reason);
                try testing.expectEqual(trace_exec.LedgerOutcome.normal, row.outcome);
            } else {
                try testing.expectEqual(parent.id, row.id);
                try testing.expectEqual(trace_exec.LedgerKind.exit_side, row.kind);
                try testing.expectEqual(ei, row.exit);
                // Every jump into the child reset `exit_reason`, so only
                // the last row reads `.exit_side` from the adapter itself.
                try testing.expectEqual(trace_exec.ExitReason.exit_side, row.reason);
                const want: trace_exec.LedgerOutcome = if (k + 1 == ledger.len) .yielded else .normal;
                try testing.expectEqual(want, row.outcome);
            }
        }

        // The slab is coherent at `P` of i = 51 (the 16th exit: i = 6, 9,
        // …, 51), with that iteration's sunk `t[1]` store applied.
        try st.expectAtP(51, proto, p);

        // Its replay: 16 closed iterations (i = 3 … 48 by the child's
        // links) plus 16 × 2 parent laps; i = 51 is left to tier-0 at `P`.
        const yields0 = ts.exit_side_yields;
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        const rr = switch (ts.replayLedger(&ledger, child, child.code.anchor.pc, proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
            .return_result => |x| x,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(p, rr.resume_pc.?);
        try testing.expect(rr.exitSide() == null);
        try testing.expectEqual(@as(usize, 16 + 16 * 2), rr.completed);
        try testing.expectEqual(yields0 + 1, ts.exit_side_yields);
    }
    // (d) The child's own guard fails after the jump: it rolls back to its
    // anchor `P` (the bridged-successor contract, never `break_burst`).
    {
        const gi: u32 = for (child.code.instrs, 0..) |ins, i| {
            if (trace_ir.isSideExitGuardOp(ins.op)) break @intCast(i);
        } else return error.TestChildHasNoGuard;
        const rows = [_]Entry{ es_row, .{ .cum = 4, .id = child.id, .exit = gi, .reason = .normal, .kind = .deopt, .outcome = .normal } };
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        const r = switch (ts.replayLedger(&rows, parent, parent.code.anchor.pc, proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
            .return_result => |r| r,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(p, r.resume_pc.?);
        try testing.expectEqual(@as(usize, 4), r.completed);
        try testing.expect(r.exitSide() == null);
        try testing.expect(ts.pending_exit_side_disarm == null);
    }
    // (e) The child refuses its entry: same resume, and the arm is disarmed
    // after the walk (the exit stays attached; only a new link re-arms it).
    {
        const rows = [_]Entry{ es_row, .{ .cum = 4, .id = child.id, .exit = std.math.maxInt(u32), .reason = .prologue_fail, .kind = .prologue_fail, .outcome = .normal } };
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        const r = switch (ts.replayLedger(&rows, parent, parent.code.anchor.pc, proto, &lc, &rpc, &hops, 8, .dispatcher_root, false, null)) {
            .return_result => |r| r,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(p, r.resume_pc.?);
        try testing.expectEqual(@as(usize, 4), r.completed);
        const disarms0 = ts.exit_side_disarms;
        try testing.expect(ts.pending_exit_side_disarm != null);
        ts.drainPendingExitSideDisarm();
        try testing.expectEqual(disarms0 + 1, ts.exit_side_disarms);
        try testing.expect(!ts.hasArmedExitSide(parent, ei, child));
        const pc = &parent.native.compiled;
        try testing.expectEqual(ts.registry.mcode_arena.trampoline_exit.?, pc.slots[pc.exitSideSlot(ei).?]);
        try testing.expectEqual(exit_attach.ExitSide.attached, parent.exitSideAt(ei));
    }
}

// Doc 56 Phase 5 regression: fft bit-reverse at the CLI's own recording
// threshold. There the continuation serving an exit has its `.link` armed
// back to the parent before the exit is armed, so the exit's chain runs as
// a multi-row native ledger (continuation `.link`, then the parent, then a
// sibling handoff) and ends away from `P`. `driveChain` used to report that
// span as "not linked", so the exit never bound, and the router asserted
// the chain had stopped at `P`. It crashed the CLI; the harness's short
// threshold arms things in another order and never reached it.
test "doc 56 Phase 5: fft bit-reverse at the CLI's hot threshold binds and arms its exits" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const ts = &vm.trace;
            try testing.expect(ts.exit_side_binds > 0);
            try testing.expect(ts.exit_side_arms > 0);
            try testing.expect(ts.exit_side_fused > 0);
            try testing.expectEqual(@as(u64, 0), ts.exit_side_disarms);
            for (ts.exit_adapter_refusals) |n| try testing.expectEqual(@as(u64, 0), n);
        }
    };
    try expectProgramTuned(bitreverse_src, "0.5\t1024\n", .{
        .exit_side_native = true,
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

// Doc 56 §4.8.3 R2 (G1): bit-reverse's zero-trip `while` exit arrives at
// the post-`while` pc with `k` still an int, but the canonical pick there
// (`resolveLoopDoneCont`: hit count, then id) is the float-`k` twin, which
// refuses the entry. The chain now tries the next continuation, and the
// exit arms the one that linked. At the CLI threshold (the order the board
// sees) at least one exit-side arm must target a non-canonical child.
test "doc 56 §4.8.3 R2: an exit-side exit arms the continuation that fits, not the canonical one" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const ts = &vm.trace;
            try testing.expect(ts.exit_side_retries > 0);
            var off_canonical: u32 = 0;
            for (ts.registry.native_physical.armedLinks()) |l| {
                if (l.kind != .exit_side) continue;
                const p = l.parent.code.exitResumePc(l.slot_index).?;
                // Doc 64 step 3: a continuation at `P` or the loop root
                // behind the marker there; only continuations have a
                // canonical pick at `P`.
                const target = @import("trace.zig").TraceState.exitSideTarget(l.parent, l.slot_index, l.child) orelse
                    return error.TestUnexpectedResult;
                if (target.entry_pc != p) continue;
                const pick = ts.resolveLoopDoneCont(l.parent.code.anchor.proto, p, null).arm orelse continue;
                if (pick != l.child) off_canonical += 1;
            }
            try testing.expect(off_canonical > 0);
        }
    };
    try expectProgramTuned(bitreverse_src, "0.5\t1024\n", .{
        .exit_side_native = true,
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

test "doc 64 step 3: bit-reverse binds one marker exit to the while root, and one whose types differ to its continuation" {
    // Both exits resume at the inner `while`'s `.loop` marker. The `for`
    // root's exit carries a float `j`, which the `while` root (float entry
    // guards) accepts: it is bound to the root, which existed before the
    // exit went wanted, ahead of any continuation at the marker. The
    // `if i < j` side trace's exit carries an int `j`: the root refuses it,
    // so it stays bound to a continuation at the marker. Every armed
    // exit-side link agrees with its exit's bound entry, and the region
    // topology's successor for the exit is that entry. An entry at the
    // parent's own anchor is never an edge (spectral-norm's `Atv` bound one
    // and minted a self-loop region the binding never meant).
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const ts = &vm.trace;
            const TraceState = @import("trace.zig").TraceState;
            try testing.expect(ts.exit_side_root_routes >= 1);
            var to_root: usize = 0;
            var to_cont: usize = 0;
            for (ts.registry.native_physical.armedLinks()) |l| {
                if (l.kind != .exit_side) continue;
                const target = TraceState.exitSideTarget(l.parent, l.slot_index, l.child) orelse
                    return error.TestUnexpectedResult;
                const bound = &l.parent.exit_side_entry[l.slot_index];
                try testing.expectEqual(target.entry_pc, bound.*);
                const ep = for (l.parent.code.exit_prov) |ep| {
                    if (ep.index == l.slot_index) break ep;
                } else return error.TestUnexpectedResult;
                const succ = ts.resolveSuccessorAnchor(l.parent, ep) orelse return error.TestUnexpectedResult;
                try testing.expectEqual(target.entry_pc, succ.pc);
                const saved = bound.*;
                bound.* = l.parent.code.anchor.pc;
                const self_succ = ts.resolveSuccessorAnchor(l.parent, ep);
                bound.* = saved;
                if (self_succ) |s| try testing.expect(s.pc != l.parent.code.anchor.pc);
                const proto = l.parent.code.anchor.proto;
                if (proto.code[target.resume_pc].op != .loop) continue;
                if (target.entry_pc == target.resume_pc) to_cont += 1 else to_root += 1;
            }
            try testing.expect(to_root >= 1);
            try testing.expect(to_cont >= 1);
        }
    };
    try expectProgramTuned(bitreverse_src, "0.5\t1024\n", .{
        .exit_side_native = true,
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

// Doc 56 Phase 5 regression: nsieve called several times. Its prime-path
// exit gets an exit-side child anchored at `P` (the `for k` setup, which is
// also the `if p[i]` branch's fall-through pc). Region discovery used to take
// a branch guard's `guardExitPc` — that fall-through pc, whichever way the
// recording went — as the exit's successor once a trace anchored there, so
// the continuation's COMPOSITE exit got a region bridge onto the prime path:
// every later call counted composites as primes (the table stayed right,
// only `count` was wrong). Both recording thresholds, since the arm order
// differs.
const nsieve_calls_src =
    \\local function nsieve(p, m)
    \\  for i=2,m do p[i] = true end
    \\  local count = 0
    \\  for i=2,m do
    \\    if p[i] then
    \\      for k=i+i,m,i do p[k] = false end
    \\      count = count + 1
    \\    end
    \\  end
    \\  return count
    \\end
    \\local primes = {}
    \\for _, m in ipairs({400, 200, 100, 50}) do
    \\  print(m, nsieve(primes, m))
    \\end
;
test "doc 56 Phase 5: repeated nsieve calls keep their prime count with exit-side arms" {
    const out = "400\t78\n200\t46\n100\t25\n50\t15\n";
    try expectProgramTuned(nsieve_calls_src, out, .{ .exit_side_native = true });
    try expectProgramTuned(nsieve_calls_src, out, .{
        .exit_side_native = true,
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
    });
}

const exit_side_replay_src =
    \\local t = {0.5}
    \\local s = 0
    \\for i = 1, 300 do
    \\  t[1] = t[1] + i
    \\  if i % 3 == 0 then s = s + t[1] else s = s - 1 end
    \\end
    \\print(s, t[1])
;

test "doc 56 Phase 5: the .exit_side replay grammar on real armed traces" {
    try expectProgramTuned(exit_side_replay_src, "1530000\t45150.5\n", .{ .exit_side_native = true, .inspect = checkExitSideReplay });
}

/// Doc 56 §4.8.3 R1, in machine code: an exit whose ORDINARY cell is armed
/// takes that arm even though its adapter is published and armed too. The
/// fixture's exit gets an `.ordinary_guard` arm back into its own parent
/// (same anchor; the coarse deopt re-runs the failing iteration), so every
/// firing after the first is the parent re-entering itself until the ledger
/// cap yields. Before R1 the stub branched to the adapter first.
fn checkOrdinaryArmFirst(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native) return;
    const ts = &vm.trace;
    const Entry = trace_exec.LedgerEntry;
    const l = for (ts.registry.native_physical.armedLinks()) |x| {
        if (x.kind == .exit_side) break x;
    } else return error.TestNoExitSideArm;
    const parent = l.parent;
    const child = l.child;
    const ei = l.slot_index;
    const link_exit: u32 = @intCast(child.code.instrs.len - 1);
    var link_armed = false;
    for (ts.registry.native_physical.armedLinks()) |x| {
        if (x.kind == .link_terminal and x.parent == child and x.child == parent) link_armed = true;
    }
    if (!link_armed) try testing.expect(try ts.armNativeLink(child, link_exit, parent, .link_terminal));

    // No ordinary arm yet: the exit's router may want it. With one, it may not.
    try testing.expect(!ts.ordinaryArmLive(parent, ei));
    try testing.expect(try ts.armNativeLink(parent, ei, parent, .ordinary_guard));
    try testing.expect(ts.ordinaryArmLive(parent, ei));
    try testing.expect(ts.hasArmedExitSide(parent, ei, child));

    var st = try LoopAtP.init(testing.allocator);
    defer st.deinit(testing.allocator);

    var ledger: [trace_exec.LEDGER_CAP]Entry = undefined;
    const r = child.native.compiled.runCapturingLedgerEntry(st.regs(), &ledger, ts.silentStaging(), true);
    try testing.expectEqual(@as(u32, trace_exec.LEDGER_CAP), r.ledger_len);
    try testing.expect(r.exit_reason != .exit_side);
    // The child closes i = 3; the parent runs i = 4, 5 and fails at i = 6,
    // then re-enters itself through the ordinary arm on every later row.
    try testing.expectEqual(child.id, ledger[0].id);
    try testing.expectEqual(trace_exec.LedgerKind.link_terminal, ledger[0].kind);
    for (ledger[1..], 1..) |row, k| {
        try testing.expectEqual(parent.id, row.id);
        try testing.expectEqual(ei, row.exit);
        try testing.expectEqual(trace_exec.LedgerKind.deopt, row.kind);
        const want: trace_exec.LedgerOutcome = if (k + 1 == ledger.len) .yielded else .normal;
        try testing.expectEqual(want, row.outcome);
    }
    // Every row re-ran i = 6 from the anchor: the slab still holds it, and
    // the iteration's sunk `t[1]` store was never applied twice.
    try testing.expectEqual(@as(f64, 10.5 + 4 + 5), @as(f64, @bitCast(st.tbl.get(value.Value.int(1)).payload.bits)));

    // Disarming the ordinary cell hands the exit back to its adapter.
    for (ts.registry.native_physical.armedLinks(), 0..) |x, i| {
        if (x.kind == .ordinary_guard and x.parent == parent and x.slot_index == ei) {
            ts.disarmLinkAt(i);
            break;
        }
    }
    try testing.expect(!ts.ordinaryArmLive(parent, ei));
}

/// Doc 56 Phase 6 (§4.8.2), in machine code on the replay fixture's real
/// traces: the exit-side cycle `child.link → parent … adapter → child` as a
/// promoted set. Promotion is physical and resident (no activation), so the
/// drain runs without a region; the region half is pinned by the bit-reverse
/// test below.
fn checkSilentExitSide(vm: *Vm, mode: TraceMode) !void {
    if (mode != .record_execute_native) return;
    const ts = &vm.trace;
    const gpa = testing.allocator;
    const Entry = trace_exec.LedgerEntry;
    const trace_mod = @import("trace.zig");
    const l = for (ts.registry.native_physical.armedLinks()) |x| {
        if (x.kind == .exit_side) break x;
    } else return error.TestNoExitSideArm;
    const parent = l.parent;
    const child = l.child;
    const ei = l.slot_index;
    const proto = parent.code.anchor.proto;
    const p = parent.code.exitResumePc(ei).?;
    const pc = &parent.native.compiled;
    const es_cell = pc.exitSideSlot(ei).?;
    const link_exit: u32 = @intCast(child.code.instrs.len - 1);
    var link_armed = false;
    for (ts.registry.native_physical.armedLinks()) |x| {
        if (x.kind == .link_terminal and x.parent == child and x.child == parent) link_armed = true;
    }
    if (!link_armed) try testing.expect(try ts.armNativeLink(child, link_exit, parent, .link_terminal));
    ts.demoteAllSets();
    const key: trace_mod.RegionKey = .{ .region_id = @enumFromInt(0xfeed_0000), .activation = trace_mod.RESIDENT_ACTIVATION };

    // The adapter carries its own silent site, on its own page, testing
    // its own data cell (not the ordinary deopt site's).
    const ad = pc.exitAdapter(ei).?;
    const site = ad.site.?;
    try testing.expectEqual(nativegen.SilentSiteKind.exit_side, site.kind);
    try testing.expectEqual(&pc.exit_side_metadata_cells[ei], site.metadata_cell);
    try testing.expect(site.metadata_cell != &pc.metadata_cells[ei]);

    const es_edge = ts.promotedEdgeFromLink(.{ .parent = parent, .slot_index = ei, .child = child, .kind = .exit_side }) orelse
        return error.TestExitSideEdgeRefused;
    try testing.expectEqual(nativegen.SilentSiteKind.exit_side, es_edge.kind);
    try testing.expectEqual(es_cell, es_edge.cell);
    try testing.expectEqual(ei, es_edge.exit);
    try testing.expectEqual(p, es_edge.resume_pc);
    // The live record, which says whether the arm took the parent's proven
    // entry (doc 89 §6.15 part 1b).
    const link_rec = ts.registry.native_physical.linkAtCell(child, link_exit) orelse return error.TestLinkEdgeRefused;
    const link_edge = ts.promotedEdgeFromLink(link_rec) orelse
        return error.TestLinkEdgeRefused;
    try testing.expectEqual(link_exit, link_edge.cell);
    const min_useful = ts.config.min_useful;

    // (a) Both edges promoted: the cycle runs rowless until the budget. The
    // eighth transition is the fourth adapter firing (exits at i = 6, 9,
    // 12, 15), so the run stops at `P` of i = 15 with no row written.
    {
        try ts.registry.native_physical.promoteSet(&.{ link_edge, es_edge }, key, min_useful);
        try testing.expect(pc.exit_side_metadata_cells[ei] != 0);
        try testing.expectEqual(@as(usize, 0), pc.metadata_cells[ei]);
        try testing.expect(ts.registry.native_physical.cellIsPromoted(parent.id, es_cell));
        try testing.expect(!ts.registry.native_physical.cellIsPromoted(parent.id, ei));
        // The metadata jumps through the exit-side cell, and falls back to
        // the adapter's reporting tail, not the parent page.
        const md: *const nativegen.SilentExitMetadata = @ptrFromInt(pc.exit_side_metadata_cells[ei]);
        try testing.expectEqual(&pc.slots[es_cell], md.slot);
        try testing.expectEqual(@intFromPtr(ad.page.code.ptr) + site.resume_off, md.reporting_target);

        var st = try LoopAtP.init(gpa);
        defer st.deinit(gpa);
        var ledger: [trace_exec.LEDGER_CAP]Entry = undefined;
        const staging: nativegen.SilentStaging = .{ .silent_budget = 8, .barren_budget = ts.config.max_barren_run, .cur_zero_run = 0 };
        const r = child.native.compiled.runCapturingLedgerEntry(st.regs(), &ledger, staging, true);
        try testing.expectEqual(@as(u32, 0), r.ledger_len);
        try testing.expect(r.silent_active != 0);
        try testing.expectEqual(@as(u64, 8), r.silent_transitions);
        try testing.expectEqual(trace_exec.ExitReason.normal, r.exit_reason);
        try st.expectAtP(15, proto, p);

        // The summary image, as the epilogues wrote it: four firings each;
        // the adapter's carries the replay row's `local + 1` = 3 per firing.
        const set = ts.registry.native_physical.promotedSets()[0];
        try testing.expectEqual(@as(u64, 4), set.summary[0].firings);
        try testing.expectEqual(@as(u64, 0), set.summary[0].region_work);
        try testing.expectEqual(@as(u64, 4), set.summary[1].firings);
        try testing.expectEqual(@as(u64, 12), set.summary[1].region_work);
        try testing.expectEqual(@as(u64, 12), set.summary[1].selection_work);
        try testing.expectEqual(@as(u64, 2), set.summary[1].last_local);
        try testing.expectEqual(@as(u64, 4), set.summary[1].productive_firings);

        // The drain: rowless at `P`, and the count a rowed ledger of the
        // same eight rows reports (`checkExitSideReplay` (c)): four closed
        // iterations plus four adapter rows of two laps each.
        const hops0 = ts.exit_side_hops;
        const fused0 = ts.exit_side_fused;
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        const d = ts.drainSilentResult(r, .dispatcher_root, proto, &lc, &rpc, &hops, 8, false, st.regs()) orelse
            return error.TestNotDrained;
        const rr = switch (d) {
            .return_result => |x| x,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(p, rr.resume_pc.?);
        try testing.expect(rr.exitSide() == null);
        try testing.expectEqual(@as(usize, 4 + 4 * 2), rr.completed);
        try testing.expectEqual(hops0 + 4, ts.exit_side_hops);
        try testing.expectEqual(fused0 + 3, ts.exit_side_fused);
        ts.demoteAllSets();
        try testing.expectEqual(@as(usize, 0), pc.exit_side_metadata_cells[ei]);
        try testing.expect(!ts.registry.native_physical.cellIsPromoted(parent.id, es_cell));
    }

    // (b) Only the `.link` promoted: silence starts at the child's `.link`,
    // and the unpromoted adapter takes its reporting path — the suffix
    // starts with its `.exit_side` row and runs to the ledger cap.
    {
        try ts.registry.native_physical.promoteSet(&.{link_edge}, key, min_useful);
        var st = try LoopAtP.init(gpa);
        defer st.deinit(gpa);
        var ledger: [trace_exec.LEDGER_CAP]Entry = undefined;
        const r = child.native.compiled.runCapturingLedgerEntry(st.regs(), &ledger, ts.silentStaging(), true);
        try testing.expect(r.silent_active != 0);
        try testing.expectEqual(@as(u64, 1), r.silent_transitions);
        try testing.expectEqual(@as(u32, trace_exec.LEDGER_CAP), r.ledger_len);
        try testing.expectEqual(parent.id, ledger[0].id);
        try testing.expectEqual(trace_exec.LedgerKind.exit_side, ledger[0].kind);
        try testing.expectEqual(ei, ledger[0].exit);
        try testing.expectEqual(trace_exec.LedgerKind.link_terminal, ledger[1].kind);
        @memcpy(ts.ledger_scratch[0..r.ledger_len], ledger[0..r.ledger_len]);
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        const d = ts.drainSilentResult(r, .dispatcher_root, proto, &lc, &rpc, &hops, 8, false, st.regs()) orelse
            return error.TestNotDrained;
        switch (d) {
            .return_result => |x| try testing.expect(x.exitSide() == null),
            .run_inner_from, .run_continuation => {},
            .break_burst => return error.TestUnexpectedResult,
        }
        ts.demoteAllSets();
    }

    // (c) The same, with the exit-side arm gone: the suffix is the unarmed
    // adapter's one row, and the drain hands the exit to the dispatcher's
    // routing (`ChainResult.exit_side`) at `P`.
    {
        for (ts.registry.native_physical.armedLinks(), 0..) |x, i| {
            if (x.kind == .exit_side and x.parent == parent and x.slot_index == ei) {
                ts.disarmLinkAt(i);
                break;
            }
        }
        try testing.expect(!ts.hasArmedExitSide(parent, ei, child));
        try ts.registry.native_physical.promoteSet(&.{link_edge}, key, min_useful);
        var st = try LoopAtP.init(gpa);
        defer st.deinit(gpa);
        var ledger: [trace_exec.LEDGER_CAP]Entry = undefined;
        const r = child.native.compiled.runCapturingLedgerEntry(st.regs(), &ledger, ts.silentStaging(), true);
        try testing.expect(r.silent_active != 0);
        try testing.expectEqual(@as(u32, 1), r.ledger_len);
        try testing.expectEqual(trace_exec.ExitReason.exit_side, r.exit_reason);
        try st.expectAtP(6, proto, p);
        @memcpy(ts.ledger_scratch[0..r.ledger_len], ledger[0..r.ledger_len]);
        var lc: usize = 0;
        var rpc: u32 = 999;
        var hops: usize = 0;
        const d = ts.drainSilentResult(r, .dispatcher_root, proto, &lc, &rpc, &hops, 8, false, st.regs()) orelse
            return error.TestNotDrained;
        const rr = switch (d) {
            .return_result => |x| x,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(p, rr.resume_pc.?);
        const es = rr.exitSide() orelse return error.TestNoExitSideTerminal;
        try testing.expectEqual(parent, es.trace);
        try testing.expectEqual(ei, es.exit);
        try testing.expectEqual(@as(usize, 3), es.done);
        ts.demoteAllSets();
        try testing.expect(try ts.armNativeLink(parent, ei, child, .exit_side));
    }

    // (d) Keying by cell: one exit with an ordinary arm AND an exit-side
    // arm is two cells, two data cells, one set. The ordinary arm re-enters
    // the parent's anchor, which a committed exit never takes (doc 89
    // §6.13), so (d) runs on the entry-replay leg.
    if (parent.code.deopt_mode != .committed) {
        try testing.expect(try ts.armNativeLink(parent, ei, parent, .ordinary_guard));
        const og_rec = ts.registry.native_physical.linkAtCell(parent, ei) orelse return error.TestOrdinaryEdgeRefused;
        const og_edge = ts.promotedEdgeFromLink(og_rec) orelse
            return error.TestOrdinaryEdgeRefused;
        try testing.expectEqual(ei, og_edge.cell);
        const es2 = ts.promotedEdgeFromLink(.{ .parent = parent, .slot_index = ei, .child = child, .kind = .exit_side }).?;
        try ts.registry.native_physical.promoteSet(&.{ og_edge, es2 }, key, min_useful);
        try testing.expect(ts.registry.native_physical.cellIsPromoted(parent.id, ei));
        try testing.expect(ts.registry.native_physical.cellIsPromoted(parent.id, es_cell));
        try testing.expect(pc.metadata_cells[ei] != 0);
        try testing.expect(pc.exit_side_metadata_cells[ei] != 0);
        try testing.expect(pc.metadata_cells[ei] != pc.exit_side_metadata_cells[ei]);
        // A set naming one cell twice is refused.
        ts.demoteAllSets();
        try testing.expectError(error.InvalidPromotionSet, ts.registry.native_physical.promoteSet(&.{ es2, es2 }, key, min_useful));
        try testing.expectEqual(@as(usize, 0), pc.metadata_cells[ei]);
        try testing.expectEqual(@as(usize, 0), pc.exit_side_metadata_cells[ei]);
        for (ts.registry.native_physical.armedLinks(), 0..) |x, i| {
            if (x.kind == .ordinary_guard and x.parent == parent and x.slot_index == ei) {
                ts.disarmLinkAt(i);
                break;
            }
        }
    }

    // (d') Disarming a PROMOTED exit-side link demotes its set through
    // `prepareSlotMutation` on the exit-side cell (not the ordinary one)
    // and zeroes the adapter's data cell.
    {
        const es4 = ts.promotedEdgeFromLink(.{ .parent = parent, .slot_index = ei, .child = child, .kind = .exit_side }).?;
        try ts.registry.native_physical.promoteSet(&.{ link_edge, es4 }, key, min_useful);
        try testing.expect(pc.exit_side_metadata_cells[ei] != 0);
        const demotions0 = ts.registry.native_physical.silent_demotions;
        const disarmed = for (ts.registry.native_physical.armedLinks(), 0..) |x, i| {
            if (x.kind == .exit_side and x.parent == parent and x.slot_index == ei) {
                ts.disarmLinkAt(i);
                break true;
            }
        } else false;
        try testing.expect(disarmed);
        try testing.expectEqual(demotions0 + 1, ts.registry.native_physical.silent_demotions);
        try testing.expectEqual(@as(usize, 0), ts.registry.native_physical.promotedSets().len);
        try testing.expectEqual(@as(usize, 0), pc.exit_side_metadata_cells[ei]);
        try testing.expect(!ts.registry.native_physical.cellIsPromoted(parent.id, es_cell));
        try testing.expect(try ts.armNativeLink(parent, ei, child, .exit_side));
    }

    // (e) Retiring the child demotes the set through `resetLinksTouching`
    // and zeroes the adapter's data cell.
    {
        const es3 = ts.promotedEdgeFromLink(.{ .parent = parent, .slot_index = ei, .child = child, .kind = .exit_side }).?;
        try ts.registry.native_physical.promoteSet(&.{ link_edge, es3 }, key, min_useful);
        const demotions0 = ts.registry.native_physical.silent_demotions;
        ts.resetLinksTouching(child);
        try testing.expectEqual(demotions0 + 1, ts.registry.native_physical.silent_demotions);
        try testing.expectEqual(@as(usize, 0), ts.registry.native_physical.promotedSets().len);
        try testing.expectEqual(@as(usize, 0), pc.exit_side_metadata_cells[ei]);
        try testing.expect(!ts.registry.native_physical.cellIsPromoted(parent.id, es_cell));
    }
}

test "doc 56 Phase 6: an exit-side cycle runs silent, keyed by cell" {
    try expectProgramTuned(exit_side_replay_src, "1530000\t45150.5\n", .{ .exit_side_native = true, .inspect = checkSilentExitSide });
    try expectProgramTuned(exit_side_replay_src, "1530000\t45150.5\n", .{ .exit_side_native = true, .committed_exits = false, .inspect = checkSilentExitSide });
}

// Doc 56 Phase 6: a branch that flips for good (`boolC`, TODO.md). After
// i = 500 every iteration leaves the loop trace through its exit adapter
// into the continuation at `P`, whose `.link` closes the iteration: the
// one exit-side cycle that needed silence (70% seam before). Rowed and
// silent must account the same work: traced iterations and adapter hops.
const flip_src =
    \\local N = 20000
    \\local c = 0
    \\for i = 1, N do local lt = i < 500; if lt then c = c + 1 end end
    \\print(c)
;
test "doc 56 Phase 6: a flipped branch's exit-side cycle promotes, and accounts like the rowed one" {
    const Seen = struct {
        var traced: [2]u64 = .{ 0, 0 };
        var total: [2]u64 = .{ 0, 0 };
        var hops: [2]u64 = .{ 0, 0 };
        var promotions: [2]u64 = .{ 0, 0 };
        var transitions: [2]u64 = .{ 0, 0 };
        fn record(vm: *Vm, mode: TraceMode, leg: usize) void {
            if (mode != .record_execute_native) return;
            const ts = &vm.trace;
            traced[leg] = ts.iters_traced;
            total[leg] = ts.iters_traced + ts.iters_tier0_covered + ts.iters_tier0_uncovered;
            hops[leg] = ts.exit_side_hops;
            promotions[leg] = ts.registry.native_physical.silent_promotions;
            transitions[leg] = ts.silent_transitions_total;
        }
        fn rowed(vm: *Vm, mode: TraceMode) !void {
            record(vm, mode, 0);
        }
        fn silent(vm: *Vm, mode: TraceMode) !void {
            record(vm, mode, 1);
        }
    };
    const base: @import("interp_testutil.zig").CapturedOpts = .{ .exit_side_native = true, .coverage = true };
    var opts = base;
    opts.silent_promotion = false;
    opts.inspect = Seen.rowed;
    try expectProgramTuned(flip_src, "499\n", opts);
    opts = base;
    opts.inspect = Seen.silent;
    try expectProgramTuned(flip_src, "499\n", opts);

    try testing.expectEqual(@as(u64, 0), Seen.promotions[0]);
    try testing.expect(Seen.promotions[1] > 0);
    // Most of the cycle's hops ran silent.
    try testing.expect(Seen.transitions[1] > Seen.hops[1] / 2);
    try testing.expect(Seen.hops[0] > 0);
    // The two runs take different paths — a rowed ledger yields every 16
    // hops and tier-0 finishes the interrupted iteration; silence yields
    // only at its budget — so their per-path totals differ, but every
    // iteration is counted exactly once either way, and silence runs more
    // of them as a trace.
    try testing.expectEqual(Seen.total[0], Seen.total[1]);
    try testing.expect(Seen.traced[1] > Seen.traced[0]);
    try testing.expect(Seen.hops[1] > Seen.hops[0]);
}

// Doc 56 Phase 6 / Rule Z-8 layer 2: an armed exit-side cycle only stops
// paying per-row ledger costs once its region is ARMABLE and the set is
// promoted. Bit-reverse at the CLI threshold must mint an armable
// cross-trace cycle. It does not promote yet: every burst ends at the
// inner `while` root's loop-done `.deopt` (G5, §4.8.2 — `while` loops
// have no native loop-done link), so no ledger ever fills to the forced
// yield that promotion needs. When G5 lands, add the promotion checks.
test "doc 56 Phase 6: fft bit-reverse's exit-side cycle mints armable" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const ts = &vm.trace;
            var armable_cycle = false;
            var it = ts.region_policy.region_defs.valueIterator();
            while (it.next()) |def| {
                if (def.classifier.kind == .cross_trace_cycle and def.armable) armable_cycle = true;
            }
            try testing.expect(armable_cycle);
            try testing.expect(ts.exit_side_hops > 0);
        }
    };
    try expectProgramTuned(bitreverse_src, "0.5\t1024\n", .{
        .exit_side_native = true,
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

test "doc 56 §4.8.3 R1: a live ordinary arm wins over a published exit adapter" {
    // Entry replay: the fixture's `.ordinary_guard` arm re-enters the
    // parent's own anchor, which a committed exit (resuming at its record's
    // pc) never takes (doc 89 §6.13).
    try expectProgramTuned(exit_side_replay_src, "1530000\t45150.5\n", .{ .exit_side_native = true, .committed_exits = false, .inspect = checkOrdinaryArmFirst });
}

/// Doc 58 B2 review, blocker 1 (`bench/while_shortcircuit_probe.lua`). The
/// `and` makes the `while` test a two-branch chain whose second test reads a
/// condition temp the first one wrote, and `b = not b` unrolls the body
/// twice, so the second copy's guard sits BEFORE the copy's `loadk true`
/// into that temp — whose φ update is the interned `konst true` defined at
/// the top of the trace. A composite bridge that flushed that φ committed
/// `cr = true` where the guest had `cr = false`, and the `while` ran one
/// trip past its bound (215 instead of 76).
///
/// Since doc 66's short-circuit tests a bare `and` is a chain of branches
/// that writes no condition temp, so `== true` keeps the `and` a value:
/// the temp, and the hazard, are back.
const while_shortcircuit_src =
    \\local s = 0
    \\for r = 1, 120 do
    \\  local b = false
    \\  local i = 0
    \\  while (i < (r % 9 + 3) and true) == true do
    \\    b = not b
    \\    i = i + 1
    \\    if b then s = s + i else s = s - i end
    \\  end
    \\end
    \\print(s)
;

/// Every branch guard whose emitted φ set disagrees with its exit snapshot on
/// a slot live where the bridge would land (the branch edge the recording did
/// not take) must be refused bridge candidacy; returns how many such guards
/// the registry holds, so the caller can demand the hazard occurred.
fn countRefusedSnapshotDisagreements(vm: *Vm) !usize {
    var hazards: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        const c = &t.code;
        const proto = c.anchor.proto;
        if (!proto.reg_live.available()) continue;
        for (c.instrs, 0..) |g, gi| {
            if (g.op != .guard_true and g.op != .guard_false) continue;
            const si = c.exitSnapIdx(gi) orelse continue;
            const gp = switch (c.provAt(@intCast(gi)) orelse continue) {
                .guard => |x| x,
                .link_terminal => continue,
            };
            if (gp.role != .branch_cond or gp.polarity == .neutral) continue;
            const src = proto.code[gp.source_pc];
            if (src.op != .jmp_if_true and src.op != .jmp_if_false) continue;
            const landing: usize = if (gp.polarity == .fallthrough)
                @intCast(@as(i64, gp.source_pc) + 1 + src.aux)
            else
                gp.source_pc + 1;
            const s = c.exit_snapshots[si - 1];
            const snap = c.exit_snapshot_slots[s.slots_begin..][0..s.slots_len];
            const live_row = proto.reg_live.row(@intCast(landing));
            var disagrees = false;
            var emitted = c.bridgeEmissions(gi);
            while (emitted.next()) |p| {
                const slot: usize = @intCast(p.aux);
                if ((live_row[slot / 64] >> @intCast(slot % 64)) & 1 == 0) continue;
                var ref: ?u16 = null;
                for (snap) |ss| if (ss.slot == slot) {
                    ref = ss.ref;
                };
                if (ref == null or ref.? != p.b) disagrees = true;
            }
            if (!disagrees) continue;
            hazards += 1;
            try testing.expect(!c.isBridgeCandidate(gi));
        }
    }
    return hazards;
}

test "doc 58 B2: a composite bridge never commits a φ the exit snapshot contradicts" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            const hazards = try countRefusedSnapshotDisagreements(vm);
            if (isExecuteMode(mode)) try testing.expect(hazards > 0);
        }
    };
    // The CLI's tiering order is the one that arms the bad bridge.
    try expectProgramTuned(while_shortcircuit_src, "76\n", .{
        .exit_side_native = true,
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

/// Doc 58 §4.8 (B2 blocker 3): fft_transform's shape (`bench/luajit/
/// scimark_lib.lua:190`, n = 256, normalised round trips so the data stay
/// bounded). B2 makes the `repeat` back-path traceable, so the whole
/// `repeat` body becomes ONE closed cycle — first `for i` root → its
/// continuation → the inner `for i` root → the `for a` continuation → back
/// to the first root — with two link-fed loop roots. Increment B refused
/// that tie, the cycle minted `armable=false`, and every burst drained at
/// the ledger cap (fft +50% with the switch on). Gate dominance elects the
/// first loop's root, and the region is admitted and promotes. The fifth
/// member is the side trace off the first continuation's `for a` entry test
/// (`.for_entry`), anchored at that `for_prep`, which runs `for a`'s first
/// trip into the inner root: without it the two halves never joined, and
/// every repeat pass closed the region `destination_outside`.
const fft_transform_src =
    \\local sin, pi = math.sin, math.pi
    \\local function transform(v, n, dir)
    \\  local dual = 1
    \\  repeat
    \\    local dual2 = 2 * dual
    \\    for i = 1, 2 * n - 1, 2 * dual2 do
    \\      local j = i + dual2
    \\      local ir, ii = v[i], v[i + 1]
    \\      local jr, ji = v[j], v[j + 1]
    \\      v[j], v[j + 1] = ir - jr, ii - ji
    \\      v[i], v[i + 1] = ir + jr, ii + ji
    \\    end
    \\    local theta = dir * pi / dual
    \\    local s, s2 = sin(theta), 2.0 * sin(theta * 0.5) ^ 2
    \\    local wr, wi = 1.0, 0.0
    \\    for a = 3, dual2 - 1, 2 do
    \\      wr, wi = wr - s * wi - s2 * wr, wi + s * wr - s2 * wi
    \\      for i = a, a + 2 * (n - dual2), 2 * dual2 do
    \\        local j = i + dual2
    \\        local jr, ji = v[j], v[j + 1]
    \\        local dr, di = wr * jr - wi * ji, wr * ji + wi * jr
    \\        local ir, ii = v[i], v[i + 1]
    \\        v[j], v[j + 1] = ir - dr, ii - di
    \\        v[i], v[i + 1] = ir + dr, ii + di
    \\      end
    \\    end
    \\    dual = dual2
    \\  until dual >= n
    \\end
    \\local n = 256
    \\local v = {}
    \\for i = 1, 2 * n do v[i] = (i % 7) * 0.25 end
    \\for rep = 1, 20 do
    \\  transform(v, n, -1)
    \\  transform(v, n, 1)
    \\  for i = 1, 2 * n do v[i] = v[i] / n end
    \\end
    \\print(v[1], v[2 * n])
;

test "doc 58 §4.8: fft_transform's multi-root repeat cycle elects its first loop, admits and promotes" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const bc = @import("bytecode.zig");
            const ts = &vm.trace;
            var found = false;
            var it = ts.region_policy.region_defs.valueIterator();
            while (it.next()) |def| {
                // The repeat body's whole cycle: five members, six since
                // `.link` continuations commit (doc 89 §6.15 item 8: the
                // `for a` loop-done's continuation is its own member).
                if (def.classifier.kind != .cross_trace_cycle or def.classifier.member_count < 5) continue;
                found = true;
                try testing.expect(def.armable);
                try testing.expect(def.fallback_owner);
                try testing.expect(!def.dormant); // admitted
                // The owner is the root of the repeat body's FIRST loop.
                const first = for (def.owner.proto.code, 0..) |ins, pc| {
                    if (ins.op == .for_loop) break bc.loopHeaderOf(ins, pc).?;
                } else unreachable;
                try testing.expectEqual(first, def.owner.pc);
            }
            try testing.expect(found);
            try testing.expect(ts.registry.native_physical.silent_promotions > 0);
            // The parked proof comes back resident (doc 88 §3.5), not as an
            // activation-scoped reuse.
            try testing.expect(ts.silent_parked_residents > 0);
            try testing.expect(ts.registry.native_physical.resident_set_count > 0);
        }
    };
    try expectProgramTuned(fft_transform_src, "0.2500000000000003\t0.5998951286759093\n", .{
        .exit_side_native = true,
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

/// scimark's `lu_factor` (`bench/luajit/scimark_lib.lua:329`) at n = 16. The
/// scaling `for k` loop's exit resumes at its continuation, which runs into
/// the elimination `for i`'s `for_prep`. That loop's header has no root of its
/// own (the nest's root is the inner `for k`), so a continuation that recorded
/// through the `for_prep` would enter the inner `for k` ↔ `for i` cycle from
/// outside it, and the cycle's silent promotion would collapse (scimark-lu
/// +13%). Only a recording that starts at the `for_prep` may record through
/// it; this one ends there instead.
const lu_factor_src =
    \\local abs, floor = math.abs, math.floor
    \\local function lu_factor(a, pivot, m, n)
    \\  local min_m_n = m < n and m or n
    \\  for j = 1, min_m_n do
    \\    local jp, t = j, abs(a[j][j])
    \\    for i = j + 1, m do
    \\      local ab = abs(a[i][j])
    \\      if ab > t then jp, t = i, ab end
    \\    end
    \\    pivot[j] = jp
    \\    if jp ~= j then a[j], a[jp] = a[jp], a[j] end
    \\    if j < m then
    \\      local recp = 1.0 / a[j][j]
    \\      for k = j + 1, m do
    \\        local v = a[k]
    \\        v[j] = v[j] * recp
    \\      end
    \\    end
    \\    if j < min_m_n then
    \\      for i = j + 1, m do
    \\        local vi, vj = a[i], a[j]
    \\        local eij = vi[j]
    \\        for k = j + 1, n do vi[k] = vi[k] - eij * vj[k] end
    \\      end
    \\    end
    \\  end
    \\end
    \\local n = 16
    \\local mat, tmp, pivot = {}, {}, {}
    \\for y = 1, n do
    \\  mat[y], tmp[y] = {}, {}
    \\  for x = 1, n do mat[y][x] = ((y * 31 + x * 17) % 101) / 101 + (x == y and 1 or 0) end
    \\end
    \\for c = 1, 30 do
    \\  for y = 1, n do
    \\    local vd, vs = tmp[y], mat[y]
    \\    for x = 1, n do vd[x] = vs[x] end
    \\  end
    \\  lu_factor(tmp, pivot, n, n)
    \\end
    \\local s = 0
    \\for y = 1, n do for x = 1, n do s = s + tmp[y][x] end end
    \\print(floor(s * 1e6), pivot[1], pivot[n])
;

test "for_prep: a continuation that reaches a rootless loop's for_prep ends there instead of recording into it" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const bc = @import("bytecode.zig");
            var proto: ?*const bc.Proto = null;
            var it = vm.trace.coverage.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.proto.name, "lu_factor")) proto = entry.key_ptr.proto;
            }
            const p = proto orelse return error.TestUnexpectedResult;
            // The `for_loop`s in pc order: pivot search, scaling, inner `for
            // k`, elimination `for i`, outer `for j`.
            var loops: [5]u32 = undefined;
            var count: usize = 0;
            for (p.code, 0..) |ins, pc| if (ins.op == .for_loop) {
                try testing.expect(count < loops.len);
                loops[count] = @intCast(pc);
                count += 1;
            };
            try testing.expectEqual(loops.len, count);
            const scaling = loops[1];
            // The scaling loop traces, so its exit reaches the continuation...
            try testing.expect(vm.trace.findTrace(p, bc.loopHeaderOf(p.code[scaling], scaling).?) != null);
            // ...and nothing is recorded there.
            try testing.expect(vm.trace.findTrace(p, scaling + 1) == null);
        }
    };
    try expectProgramTuned(lu_factor_src, "63388806\t1\t16\n", .{
        .coverage = true,
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

/// The nsieve kernel (LuaJIT `bench/nsieve.lua`) at test size. With exit-side
/// on, its steady cycle is four rows — the outer root's prime exit (exit-side)
/// → the `for_prep` child (link) → the inner `for k` root (loop-done linked) →
/// the post-loop continuation, whose "next i is composite" exit bridges back to
/// the outer root (region bridge). Every 32-row ledger therefore fills on the
/// bridge.
const nsieve_src =
    \\local function nsieve(p, m)
    \\  for i=2,m do p[i] = true end
    \\  local count = 0
    \\  for i=2,m do
    \\    if p[i] then
    \\      for k=i+i,m,i do p[k] = false end
    \\      count = count + 1
    \\    end
    \\  end
    \\  return count
    \\end
    \\local primes = {}
    \\local s = 0
    \\for i=0,2 do s = s + nsieve(primes, 20000 >> i) end
    \\print(s)
;

test "doc 56 G6 follow-up: a cycle whose ledger cap lands on its region bridge yields there and goes silent" {
    // The bridge stub's ledger-full case used to take a plain `.normal` deopt,
    // which is not silent-promotion evidence: the sieves sat in rows mode with
    // a coarse deopt + tier-0 replay + ledger walk every 32 rows (3× slower
    // than with exit-side off). Now the cap is a `.yielded` deopt that names
    // the suppressed bridge, and detection accepts it as that bridge's row.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const ts = &vm.trace;
            try testing.expect(ts.native_region_bridge_fused > 0);
            // Native half: the cap at the bridge is reported as a yield.
            try testing.expect(ts.native_region_bridge_cap_yields > 0);
            // Detection half: no such yield is rejected as a kind mismatch.
            try testing.expectEqual(@as(u64, 0), ts.silent_rejects.no_silent_site);
            try testing.expect(ts.registry.native_physical.silent_promotions > 0);
        }
    };
    // The region bridge is an entry-replay arm: committed traces close
    // this cycle on their exit sides (doc 89 §6.15 item 8).
    try expectProgramTuned(nsieve_src, "4160\n", .{
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .committed_exits = false,
        .inspect = Inspect.run,
    });
}

/// The nsieve-bit-fp kernel (`bench/luajit/nsieve-bit-fp.lua`) at m = 5000.
/// The `while` inside the `for k` loop makes the sieve's clear-a-bit branch
/// exit twice: from the `for k` root and from the side trace that ran the
/// `while` once. Both resume at the `for_loop` continuation, whose `.link`
/// is silent-promoted by the time the second exit goes wanted.
const nsieve_bit_fp_src =
    \\local floor, ceil = math.floor, math.ceil
    \\local onebits = (2^50)-1
    \\local function nsieve(p, m)
    \\  local cm = ceil(m/50)
    \\  do local onebits = onebits; for i=0,cm do p[i] = onebits end end
    \\  local count, idx, bit = 0, 2, 2
    \\  for i=2,m do
    \\    local r = p[idx] / bit
    \\    if r - floor(r) >= 0.5 then
    \\      local kidx, kbit = idx, bit
    \\      for k=i+i,m,i do
    \\        kidx = kidx + i
    \\        while kidx >= cm do kidx = kidx - cm; kbit = kbit + kbit end
    \\        local x = p[kidx]
    \\        local r = x / kbit
    \\        if r - floor(r) >= 0.5 then p[kidx] = x - kbit*0.5 end
    \\      end
    \\      count = count + 1
    \\    end
    \\    idx = idx + 1
    \\    if idx >= cm then idx = 0; bit = bit + bit end
    \\  end
    \\  return count
    \\end
    \\print(nsieve({}, 5000))
;

test "doc 56 Phase 3: a wanted exit binds to a continuation whose .link runs silent" {
    // A wanted exit binds to the continuation at its resume pc once a chain
    // into it runs to the `.link`. When that `.link` is a promoted silent
    // edge the chain returns through `driveSeedSilentResult`, which used to
    // drop the fact: every firing counted as a miss, and the exit gave up
    // after `hotexit + tryside` firings, deopting coarsely for the rest of the
    // run (98k burst ends on nsieve-bit-fp at the bench size). An attached
    // exit that keeps missing gives up through its own counter
    // (`exit_side_miss_giveups`), so every give-up here must be one of those.
    // Dropping the fact fails the give-up equality before the bind count
    // (checked by mutation); how many exits are wanted at all moves with
    // residency (doc 88: one fewer once the inner loop goes resident across
    // its episodes), so the count only asks for a chain bind.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native or vm.heap.gc_stress) return;
            const ts = &vm.trace;
            try testing.expect(ts.registry.native_physical.silent_promotions > 0);
            try testing.expectEqual(ts.exit_side_miss_giveups, ts.exit_side_giveups);
            try testing.expect(ts.exit_side_chain_binds >= 1);
        }
    };
    try expectProgramTuned(nsieve_bit_fp_src, "669\n", .{
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

test "doc 61 §5 site 2: the dead-φ filter keeps the φs a composite bridge's continue proof needs" {
    // The sieve's `if p[i]` exit, recorded on the prime path, bridges across
    // the outer `for_loop` to the outer loop's body. The bridge stands in for
    // that `for_loop`, so the continue proof demands φs for the index AND
    // the loop variable `i`, which is dead where the trace closes (the inner
    // loop reads its own copy of the step). A filter that dropped `i` failed
    // the proof closed: no edge, and the exit grew an exit-side child instead.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const link = @import("trace_link.zig");
            var crossing: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                for (t.code.exit_prov) |e| {
                    if (!t.code.isBridgeCandidate(e.index)) continue;
                    const gp = switch (e.prov) {
                        .guard => |g| g,
                        .link_terminal => continue,
                    };
                    var walk = CompositeWalk.init(t.code.anchor.proto.code, gp.source_pc, gp.polarity) orelse continue;
                    while (walk.current()) |pc| {
                        if (pc == t.code.anchor.pc or !walk.step()) break;
                    }
                    const flp = walk.crossed_for_loop orelse continue;
                    crossing += 1;
                    try testing.expect(link.compositeContinueProof(t, e.index, flp));
                }
            }
            try testing.expect(crossing > 0);
        }
    };
    try expectProgramTuned(nsieve_src, "4160\n", .{
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

test "doc 66 P4: a compare-and-branch is still a composite bridge candidate" {
    // The sieve with its test written `p[i] == true`: one `jeq_p`, so the
    // branch guard's source is a compare-and-branch, and it is the same
    // bridge candidate the `jmp_if_false` of `if p[i]` is, with the same
    // continue proof across the outer `for_loop` (§6.2).
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const link = @import("trace_link.zig");
            var crossing: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                for (t.code.exit_prov) |e| {
                    if (!t.code.isBridgeCandidate(e.index)) continue;
                    const gp = switch (e.prov) {
                        .guard => |g| g,
                        .link_terminal => continue,
                    };
                    const code = t.code.anchor.proto.code;
                    try testing.expect(bytecode.cmpBranchOf(code[gp.source_pc].op) != null);
                    var walk = CompositeWalk.init(code, gp.source_pc, gp.polarity) orelse continue;
                    while (walk.current()) |pc| {
                        if (pc == t.code.anchor.pc or !walk.step()) break;
                    }
                    const flp = walk.crossed_for_loop orelse continue;
                    crossing += 1;
                    try testing.expect(link.compositeContinueProof(t, e.index, flp));
                }
            }
            try testing.expect(crossing > 0);
        }
    };
    try expectProgramTuned(
        \\local function nsieve(p, m)
        \\  for i=2,m do p[i] = true end
        \\  local count = 0
        \\  for i=2,m do
        \\    if p[i] == true then
        \\      for k=i+i,m,i do p[k] = false end
        \\      count = count + 1
        \\    end
        \\  end
        \\  return count
        \\end
        \\local primes = {}
        \\local s = 0
        \\for i=0,2 do s = s + nsieve(primes, 20000 >> i) end
        \\print(s)
    , "4160\n", .{
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

// ---- doc 85 §5.2: a typed load is a side exit in its own right -------------
//
// A `.value`-lane `aload`, an `hload` and a `uload` check their recorded
// type at the load, in both executors, and exit THERE: the type guard the
// recorder emits behind the load never fires. Before these loads had exit
// facts, a slot whose type alternated left the trace at an exit nothing
// could attach to, once per alternation, and the loop ran slower than
// tier-0. Each program below alternates the type on every trip, so the
// native leg must build an adapter at the load, bind a continuation and arm
// it (`expectNativeAdapters`); all ten legs must agree on the output.

test "doc 85: a .value-lane element alternating int and float binds a continuation at the load" {
    try expectNativeAdapters(
        \\local mixed = { 1, 2.5, 3, 4.5 }
        \\local acc = 0
        \\for i = 1, 300 do
        \\  acc = acc + mixed[i % 4 + 1]
        \\end
        \\print(acc)
    , "825\n");
}

test "doc 85: a hash field alternating int and float binds a continuation at the load" {
    try expectNativeAdapters(
        \\local objs = { { v = 1 }, { v = 2.5 } }
        \\local acc = 0
        \\for i = 1, 300 do
        \\  acc = acc + objs[i % 2 + 1].v
        \\end
        \\print(acc)
    , "525\n");
}

test "doc 85: a .value-lane element alternating bool and int binds a continuation at the load" {
    // A bool load has no guard behind it at all: the load's own exit is the
    // only place a non-bool can leave the trace.
    try expectNativeAdapters(
        \\local flags = { true, 1, false, 2 }
        \\local acc = 0
        \\for i = 1, 300 do
        \\  local f = flags[i % 4 + 1]
        \\  if f then acc = acc + 1 end
        \\end
        \\print(acc)
    , "225\n");
}

test "doc 85: a .value-lane element alternating number and table binds a continuation at the load" {
    try expectNativeAdapters(
        \\local mixed = { 1, {}, 3, {} }
        \\local acc = 0
        \\for i = 1, 300 do
        \\  local v = mixed[i % 4 + 1]
        \\  if type(v) == "number" then acc = acc + v else acc = acc + 10 end
        \\end
        \\print(acc)
    , "1800\n");
}

test "doc 85: a .value-lane element alternating string and table binds a continuation at guard_string" {
    // Both are heap values, so the load passes and the subtype pin behind
    // it fails: `guard_string` is a side exit like `guard_table`.
    try expectNativeAdapters(
        \\local mixed = { "ab", { 1 }, "c", { 1, 2 } }
        \\local acc = 0
        \\for i = 1, 300 do
        \\  acc = acc + #mixed[i % 4 + 1]
        \\end
        \\print(acc)
    , "450\n");
}

test "doc 89: a field read over two table layouts binds a continuation at the href" {
    // The field has one type but sits in another hash slot of each layout,
    // so native leaves at the cell resolution, ahead of `guard_hash`. The
    // `href` was no side exit: nothing could attach there, and every trip of
    // the other layout walked the anchor's siblings and struck it (ray's
    // spheres and groups, whose class tables differ in size).
    const Inspect = struct {
        fn run(vm: *Vm) !void {
            var bound: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                for (t.exit_side, 0..) |s, i| {
                    if (s == .attached and t.code.instrs[i].op == .href) bound += 1;
                }
            }
            try testing.expect(bound > 0);
        }
    };
    try expectNativeAdaptersAnd(
        \\local objs = { { v = 1 }, { a = 1, b = 2, c = 3, d = 4, e = 5, v = 2 } }
        \\local acc = 0
        \\for i = 1, 300 do
        \\  acc = acc + objs[i % 2 + 1].v
        \\end
        \\print(acc)
    , "450\n", Inspect.run);
}

test "doc 85: a closed upvalue alternating int and float exits attachably at the load" {
    // `x` is a CLOSED upvalue (its maker returned). The read sits behind
    // another bytecode so its resume pc is not the loop header (rule 8).
    // The load's exit is attachable and the native leg builds its adapter
    // and hops through it. No continuation binds: the one recorded at the
    // load reads the cell and then stores to it, which aborts
    // `.upvalue_mutable` for a retry the exit does not wait for (TODO.md).
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            var loads: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                for (t.code.instrs, 0..) |ins, i| {
                    if (ins.op != .uload) continue;
                    loads += 1;
                    try testing.expect(t.code.exitSnapIdx(i) != null);
                    try testing.expect(t.code.exitAttachable(i));
                }
            }
            try testing.expect(loads > 0);
            try testing.expect(vm.trace.exit_adapter_builds > 0);
            try testing.expect(vm.trace.exit_side_native_hops > 0);
            for (vm.trace.exit_adapter_refusals) |n| try testing.expectEqual(@as(u64, 0), n);
        }
    };
    try expectProgramTuned(
        \\local function mk()
        \\  local x = 1
        \\  return function(n, vals)
        \\    local acc = 0
        \\    for i = 1, n do
        \\      local k = i % 2 + 1
        \\      acc = acc + x
        \\      x = vals[k]
        \\    end
        \\    return acc
        \\  end
        \\end
        \\print(mk()(300, { 1, 2.5 }))
    , "525\n", .{ .exit_side_native = true, .inspect = Inspect.run });
}

/// `records_script`'s shape, cut down: a root (`carried`'s loop) and two
/// loops entered once a round (`configured`'s sixteen trips — past
/// `loopunroll` so doc 87 glue links into `configured` rather than unrolling
/// it — and `refine`'s three) whose exit-side continuations link back to
/// their roots, so a round runs root, child, root, child and leaves through
/// a child's exit.
const exit_side_strike_src =
    \\local settings = { 3, "verbose", true, 0.75, { 1, 2, 3 }, "fast", false, 12, 3, "verbose", true, 0.75, { 1, 2, 3 }, "fast", false, 12 }
    \\local steps = {
    \\  function(v) return v + 3 end,
    \\  function(v) return v * 2 end,
    \\  function(v) return v % 1009 end,
    \\}
    \\local function weigh(v)
    \\  local t = type(v)
    \\  if t == "number" then return math.floor(v * 4)
    \\  elseif t == "string" then return #v
    \\  elseif t == "boolean" then return v and 1 or 0
    \\  elseif t == "table" then return #v
    \\  end
    \\  return 0
    \\end
    \\local function configured(list)
    \\  local n = 0
    \\  for i = 1, #list do n = n + weigh(list[i]) end
    \\  return n
    \\end
    \\local function refine(v)
    \\  for s = 1, #steps do v = steps[s](v) end
    \\  return v
    \\end
    \\local inventory = {}
    \\for i = 1, 64 do inventory[i] = { weight = 1 + i % 5, qty = 1 + i % 9 } end
    \\local function carried(inv)
    \\  local w = 0
    \\  for i = 1, #inv do
    \\    local item = inv[i]
    \\    w = w + item.weight * item.qty
    \\  end
    \\  return math.floor(w * 8)
    \\end
    \\local check = 0
    \\for round = 1, 400 do
    \\  local sum = carried(inventory) + configured(settings)
    \\  check = (check * 31 + sum + refine(sum)) % 1000000007
    \\  local item = inventory[round % #inventory + 1]
    \\  item.qty = item.qty % 9 + 1
    \\end
    \\print(check)
;

test "an exit-side continuation reached through its arm is not struck on its own anchor" {
    // The continuation is `.link`-closed, so the anchor walk never enters it
    // and a dispatch gate on its anchor stops nothing. Every burst used to
    // end through its exit with a zero completion and strike it anyway: 321
    // legacy-thrash strikes in these 400 rounds, 716 in `records_script`'s.
    // The parent exit's `noteExitSideChain` owns a continuation that does
    // not fit; a strike on the child's anchor is no part of that.
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            const ts = &vm.trace;
            // The shape under test is present: an exit-side arm exists or
            // did (an armed link, or a bound exit on some trace).
            var bound: usize = 0;
            for (ts.registry.cache.items) |t| {
                for (t.exit_side) |s| {
                    if (s == .attached) bound += 1;
                }
            }
            try testing.expect(bound > 0);
            try testing.expect(ts.dispatch_gates.get(.legacy_thrash) < 20);
        }
    };
    try expectProgramTuned(exit_side_strike_src, "721493083\n", .{
        .exit_side_native = true,
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}

test "doc 88: phase-changing while loop still commits root trace after early 1-trip loop_leave aborts" {
    // Phase 1 runs the inner `while` 0 or 1 times while an unrelated outer loop
    // burns thousands of global ticks; phase 2 runs the same `while` 12 times
    // per outer iteration. With per-anchor `loop_leave` backoff (LuaJIT
    // `penalty_pc` shape) and same-anchor exit-side provenance kept off
    // `sibling_handoff` when snapshot writes exist, the `while` root commits
    // once phase 2 begins and runs natively.
    const src =
        \\local function run()
        \\  local cm = 100
        \\  local acc = 0
        \\  for phase = 1, 2 do
        \\    local step = (phase == 1) and 60 or 1200
        \\    local outer = (phase == 1) and 4000 or 1200
        \\    local kidx = 0
        \\    for i = 1, outer do
        \\      kidx = kidx + step
        \\      local kbit = 1
        \\      while kidx >= cm do
        \\        kidx = kidx - cm
        \\        kbit = kbit + 1
        \\      end
        \\      acc = acc + kidx + kbit
        \\    end
        \\  end
        \\  return acc
        \\end
        \\print(run())
    ;
    const Inspect = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (mode != .record_execute_native) return;
            // A `.loop` root for the inner `while` committed (not permanently
            // abandoned by phase 1's 1-trip `loop_leave` aborts).
            var while_roots: usize = 0;
            for (vm.trace.registry.cache.items) |t| {
                const n = t.code.instrs.len;
                if (n == 0 or t.code.instrs[n - 1].op != .loop) continue;
                const pc = t.code.anchor.pc;
                if (pc > 0 and t.code.anchor.proto.code[pc - 1].op == .loop) while_roots += 1;
            }
            try testing.expect(while_roots >= 1);
            // No same-anchor `sibling_handoff` provenance edge was created for
            // an exit that has snapshot writes (modified registers before exit).
            for (vm.trace.provenance_edges.items) |pe| {
                const parent = vm.trace.traceById(pe.parent_id) orelse continue;
                if (parent.exitSideAt(pe.exit_instr) == .attached) {
                    if (parent.code.exitSnapIdx(pe.exit_instr)) |si| {
                        try testing.expectEqual(@as(u16, 0), parent.code.exit_snapshots[si - 1].slots_len);
                    }
                }
            }
        }
    };
    try expectProgramTuned(src, "182000\n", .{
        .exit_side_native = true,
        .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
        .inspect = Inspect.run,
    });
}
// Doc 89 §6.18: put the cold branch on the last lap, after recording the
// ordinary path. Each loop has just one inlined handler that can exit.
fn inspectFrameExit(vm: *Vm, mode: TraceMode) !void {
    if (!isExecuteMode(mode)) return;
    if (!vm.trace.config.committed_exits) {
        try testing.expect(vm.trace.frame_restore_exits == 0);
        return;
    }
    try testing.expect(vm.trace.frame_restore_exits > 0);
    try testing.expect(vm.trace.frame_restore_frames >= vm.trace.frame_restore_exits);
    if (mode != .record_execute_native or !nativegen.is_x64_linux) return;
    for (vm.trace.registry.cache.items) |t| switch (t.native) {
        .compiled => |*cc| if (cc.restore) |desc| {
            for (desc.exits, desc.fired) |exit, count| {
                if (exit.closures_len > 0 and count > 0) return;
            }
        },
        else => {},
    };
    return error.NoNativeRestore;
}

fn expectFrameExit(source: [:0]const u8, expected: []const u8) !void {
    for ([_]bool{ false, true }) |on| {
        try expectProgramTuned(source, expected, .{ .committed_exits = on, .inspect = inspectFrameExit });
    }
}

test "F1 restore: pcall catches a cold error and replaces both return slots" {
    try expectFrameExit(
        \\local function f(i)
        \\  if i == 40 then error("cold", 0) end
        \\  return i
        \\end
        \\local ok, v, sum = nil, nil, 0
        \\for i = 1, 40 do
        \\  ok, v = pcall(f, i)
        \\  if ok then sum = sum + v end
        \\end
        \\print(ok, v, sum)
    , "false\tcold\t780\n");
}

test "F1 restore: pcall catches even with zero requested results" {
    // No result slot is read by this caller. Check the push image itself:
    // the recorder returns to A, but a protected VM frame lands at A+1.
    const Check = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            try inspectFrameExit(vm, mode);
            if (!isExecuteMode(mode) or !vm.trace.config.committed_exits) return;
            for (vm.trace.registry.cache.items) |t| {
                for (t.code.exit_snapshots) |rec| {
                    if (rec.frames_len != 1) continue;
                    const frame = t.code.exit_frames[rec.frames_begin];
                    if (frame.protect != .pcall) continue;
                    const call = t.code.anchor.proto.code[frame.caller_pc - 1];
                    try testing.expect(call.c == 0 and frame.ret_count == 0);
                    try testing.expectEqual(call.a + 1, frame.ret_dest);
                    return;
                }
            }
            return error.NoProtectedFrame;
        }
    };
    const src =
        \\local t = {0}
        \\local function f(i)
        \\  if i == 40 then error("cold", 0) end
        \\  t[1] = t[1] + i
        \\end
        \\for i = 1, 40 do pcall(f, i) end
        \\print(t[1])
    ;
    for ([_]bool{ false, true }) |on| {
        try expectProgramTuned(src, "780\n", .{ .committed_exits = on, .inspect = Check.run });
    }
}

test "F1 restore: xpcall keeps its message handler across a cold error" {
    try expectFrameExit(
        \\local function h(e) return "caught " .. e end
        \\local function f(i)
        \\  if i == 40 then error("cold", 0) end
        \\  return i
        \\end
        \\local ok, v
        \\for i = 1, 40 do ok, v = xpcall(f, h, i) end
        \\print(ok, v)
    , "false\tcaught cold\n");
}

test "F1 restore: __call keeps the receiver and shifted arguments" {
    try expectFrameExit(
        \\local f = setmetatable({n=3}, {__call=function(self, a, b)
        \\  if b == 40 then return self.n + a + b end
        \\  return 1
        \\end})
        \\local s = 0
        \\for i = 1, 40 do s = s + f(7, i) end
        \\print(s)
    , "89\n");
}

test "F1 restore: __index finishes the interrupted result" {
    try expectFrameExit(
        \\local t = setmetatable({}, {__index=function(_, i)
        \\  if i == 40 then return i end
        \\  return 1
        \\end})
        \\local s = 0
        \\for i = 1, 40 do s = s + t[i] end
        \\print(s)
    , "79\n");
}

test "F1 restore: __lt finishes its caller's branch" {
    try expectFrameExit(
        \\local m = {__lt=function(a,b)
        \\  if a.n == 40 then return false end
        \\  return true
        \\end}
        \\local a, b = setmetatable({n=0}, m), setmetatable({}, m)
        \\local s = 0
        \\for i = 1, 40 do
        \\  a.n = i
        \\  if a < b then s = s + 1 else s = s + 100 end
        \\end
        \\print(s)
    , "139\n");
}

test "F1 restore: template __tostring finishes interpolation" {
    try expectFrameExit(
        \\local t = setmetatable({n=0}, {__tostring=function(self)
        \\  if self.n == 40 then return "cold" end
        \\  return "hot"
        \\end})
        \\local s
        \\for i = 1, 40 do t.n = i; s = `{t}` end
        \\print(s)
    , "cold\n");
}
test "F1 restore: get_index2 resumes the second lookup after the first handler" {
    try expectFrameExit(
        \\local t = setmetatable({hot={1}, cold={40}}, {__index=function(self, i)
        \\  if i == 40 then return self.cold end
        \\  return self.hot
        \\end})
        \\local s = 0
        \\for i = 1, 40 do s = s + t[i][1] end
        \\print(s)
    , "79\n");
}

test "F1 restore: get_index2 returns the second handler's result" {
    try expectFrameExit(
        \\local t = {setmetatable({}, {__index=function(_, i)
        \\  if i == 40 then return i end
        \\  return 1
        \\end})}
        \\local s = 0
        \\for i = 1, 40 do s = s + t[1][i] end
        \\print(s)
    , "79\n");
}

test "F1 restore: set_index2 finishes the second handler's write once" {
    try expectFrameExit(
        \\local t = {setmetatable({sum=0}, {__newindex=function(self, i, v)
        \\  if i == 40 then v = v + 100 end
        \\  self.sum = self.sum + v
        \\end})}
        \\for i = 1, 40 do t[1][i] = i end
        \\print(t[1].sum)
    , "920\n");
}

test "F1 restore: __close resumes with another closer pending" {
    try expectFrameExit(
        \\local t = {n=0}
        \\local a = setmetatable({}, {__close=function() t.n = t.n + 1 end})
        \\local b = setmetatable({i=0}, {__close=function(self)
        \\  if self.i == 40 then t.n = t.n * 2 end
        \\end})
        \\for i = 1, 40 do
        \\  b.i = i
        \\  local x <close> = a
        \\  local y <close> = b
        \\end
        \\print(t.n)
    , "79\n");
}
fn inspectFramedNest(vm: *Vm, mode: TraceMode) !void {
    try inspectFrameExit(vm, mode);
    if (!isExecuteMode(mode) or !vm.trace.config.committed_exits) return;
    const ts = &vm.trace;
    if (mode == .record_execute_native and nativegen.is_x64_linux) {
        try testing.expect(ts.exit_side_fused > 0);
        try testing.expect(ts.committed_exits_fused > 0);
    } else {
        try testing.expect(ts.exit_side_chains > 0);
    }
}

test "F1 chain: a loop-done continuation exits in its inlined helper" {
    const src =
        \\local function bonus(j)
        \\  if j == 80 then return 100 end
        \\  return 1
        \\end
        \\local s = 0
        \\for j = 1, 80 do
        \\  for i = 1, 16 do s = s + i end
        \\  s = s + bonus(j)
        \\end
        \\print(s)
    ;
    for ([_]bool{ false, true }) |on| {
        try expectProgramTuned(src, "11059\n", .{ .committed_exits = on, .silent_promotion = false, .inspect = inspectFramedNest });
    }
}

test "F1 chain: a continuation links back into an inner root that exits three frames deep" {
    const src =
        \\local function leaf(j, i)
        \\  if j + i == 96 then return 100 end
        \\  return 1
        \\end
        \\local function middle(j, i) return 2 + leaf(j, i) end
        \\local function outer(j, i) return 3 + middle(j, i) end
        \\local s = 0
        \\for j = 1, 80 do
        \\  for i = 1, 16 do s = s + outer(j, i) end
        \\  s = s + j
        \\end
        \\print(s)
    ;
    const Check = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            try inspectFramedNest(vm, mode);
            if (!isExecuteMode(mode) or !vm.trace.config.committed_exits) return;
            try testing.expect(vm.trace.frame_restore_frames >= vm.trace.frame_restore_exits + 2);
        }
    };
    for ([_]bool{ false, true }) |on| {
        try expectProgramTuned(src, "11019\n", .{ .committed_exits = on, .inspect = Check.run });
    }
}

test "F1 chain: a glue burst returns to the caller and exits inside the next helper" {
    const src =
        \\local function sum(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local function score(v)
        \\  if v == 100 then return 200 end
        \\  return v
        \\end
        \\local function scan(t)
        \\  local i, s = 1, 0
        \\  while i <= #t do
        \\    s = s + score(t[i])
        \\    i = i + 1
        \\  end
        \\  return s
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local check = 0
        \\for round = 1, 80 do
        \\  if round == 80 then data[16] = 100 end
        \\  check = check + sum(data) + scan(data)
        \\end
        \\print(check)
    ;
    const Check = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            try inspectFrameExit(vm, mode);
            if (mode != .record_execute_native or !nativegen.is_x64_linux or !vm.trace.config.committed_exits) return;
            try testing.expect(vm.trace.glue_stats.hits > 0);
            try testing.expect(vm.trace.committed_exits_fused > 0);
        }
    };
    for ([_]bool{ false, true }) |on| {
        try expectProgramTuned(src, "22028\n", .{ .committed_exits = on, .inspect = Check.run });
    }
}
test "F1 witness: nested pcall and xpcall retain the protected caller prefix" {
    const body =
        \\local function h(e) return "handled " .. e end
        \\local function f(i)
        \\  if i == 40 then error("cold", 0) end
        \\  return i
        \\end
        \\local function wrap(i)
        \\
    ;
    const driver =
        \\  return ok, v
        \\end
        \\local ok, v
        \\for i = 1, 40 do ok, v = wrap(i) end
        \\print(ok, v)
    ;
    try expectFrameExit(body ++ "local ok, v = pcall(f, i)\n" ++ driver, "false\tcold\n");
    try expectFrameExit(body ++ "local ok, v = xpcall(f, h, i)\n" ++ driver, "false\thandled cold\n");
}

test "F1 witness: debug.traceback names both restored callers" {
    try expectFrameExit(
        \\local function leaf(i)
        \\  if i == 40 then print(debug.traceback("cold")) end
        \\  return i
        \\end
        \\local function outer(i) return leaf(i) + 1 end
        \\for i = 1, 40 do outer(i) end
    , "cold\nstack traceback:\n\tmain:2: in function 'leaf'\n\tmain:5: in function 'outer'\n\tmain:6: in main chunk\n");
}

test "F1 witness: a coroutine yields and resumes inside the restored frame" {
    try expectFrameExit(
        \\local co = coroutine.create(function()
        \\  local function f(i)
        \\    if i == 40 then return i + coroutine.yield(i) end
        \\    return 1
        \\  end
        \\  local s = 0
        \\  for i = 1, 40 do s = s + f(i) end
        \\  return s
        \\end)
        \\print(coroutine.resume(co))
        \\print(coroutine.resume(co, 3))
    , "true\t40\ntrue\t82\n");
}

test "F1 witness: finishIndex2Mid exits at the first handler's ret" {
    // The handler returns unconditionally. Only the second lookup sees
    // the cold row's different shape, after the first handler has popped.
    try expectFrameExit(
        \\local hot, cold, rows = {x=1}, {y=0,x=20}, {}
        \\for i = 1, 39 do rows[i] = hot end
        \\rows[40] = cold
        \\local t = setmetatable({}, {__index=function(_, i) return rows[i] end})
        \\local s, count = 0, {0}
        \\for i = 1, 40 do
        \\  count[1] = count[1] + 1
        \\  s = s + t[i]["x"]
        \\end
        \\print(s, count[1])
    , "59\t40\n");
}

test "F1 witness: finishClose exits at ret before the remaining closer" {
    try expectFrameExit(
        \\local t = {n=0}
        \\local a = setmetatable({}, {__close=function() t.n = t.n + 1 end})
        \\local b = setmetatable({}, {__close=function() t.n = t.n + 10 end})
        \\local y = setmetatable({}, {__close=function() t.n = t.n + 100 end})
        \\local rows = {}
        \\for i = 1, 39 do rows[i] = a end
        \\rows[40] = b
        \\for i = 1, 40 do
        \\  local first <close> = rows[i]
        \\  local second <close> = y
        \\end
        \\print(t.n)
    , "4049\n");
}

test "F1 witness: __call restores the shifted heap argument beyond the caller window" {
    const Check = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            try inspectFrameExit(vm, mode);
            if (!isExecuteMode(mode) or !vm.trace.config.committed_exits) return;
            for (vm.trace.registry.cache.items) |t| {
                const c = &t.code;
                for (c.exit_snapshots) |s| {
                    if (s.frames_len != 1) continue;
                    const gap = c.anchor.proto.num_registers;
                    if (c.exit_frames[s.frames_begin].base_off != gap + 1) continue;
                    for (c.exit_snapshot_slots[s.slots_begin..][0..s.slots_len]) |slot| {
                        if (slot.slot == gap) return;
                    }
                }
            }
            return error.MissingShiftedArgument;
        }
    };
    const src =
        \\local t = {n=7}
        \\local f = setmetatable({}, {__call=function(_, i, arg)
        \\  if i == 40 then return arg.n + 1 end
        \\  return arg.n
        \\end})
        \\local s = 0
        \\for i = 1, 40 do s = s + f(i, t) end
        \\print(s)
    ;
    for ([_]bool{ false, true }) |on| {
        try expectProgramTuned(src, "281\n", .{ .committed_exits = on, .inspect = Check.run });
    }
}
test "F1 witness: restored activations survive immediate collection and keyframe replay" {
    const kf = @import("keyframeser.zig");
    const src =
        \\local function leaf(i, unused)
        \\  local n = unused[1]
        \\  if i == 40 then return 100 end
        \\  return n
        \\end
        \\local function outer(i, t) return 2 + leaf(i, t) end
        \\local t, s = {1}, 0
        \\for i = 1, 40 do s = s + outer(i, t) end
        \\print(s)
    ;
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |native| {
        if (native and !nativegen.is_x64_linux) continue;
        var diags = @import("diag.zig").Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try @import("parser.zig").parse(gpa, src, &diags);
        defer tree.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        vm.heap.setGcStress(true);
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.optimize = true;
        vm.trace.config.native_codegen = native;
        vm.trace.config.hotloop = 4;
        vm.trace.config.committed_exits = true;
        try vm.trace.enableGlueCensus();
        const leaf = chunk.proto.protos[0];
        @constCast(leaf).maskable = false;
        // Visit the first leaf before recording, then stop only on the next
        // leaf activation. A traced iteration does not push physical frames.
        vm.setSuspendCtl(.{ .min_depth = 3 });
        try testing.expect((try vm.start(chunk.proto)) == .suspended);
        try testing.expect(vm.frames[2].closure.proto == leaf);
        const first_unused = vm.frameWindow(vm.frames[2].base, leaf.num_registers).get(1);
        try testing.expect(first_unused.isHeap());
        const unused_id = first_unused.asHeap().id;
        const fresh = vm.next_call_seq;
        // Arm suspension only at the first stress collection following the
        // restore. Suspending on every dispatch would also stop recording.
        const Probe = struct {
            fn stop(run: *Vm) void {
                if (run.trace.frame_restore_exits != 0) run.setSuspendCtl(.{ .min_depth = 3 });
            }
        };
        vm.setSuspendCtl(null);
        Vm.test_collect_probe = Probe.stop;
        defer Vm.test_collect_probe = null;
        try testing.expect((try vm.exec()) == .suspended);
        Vm.test_collect_probe = null;
        try inspectFrameExit(&vm, if (native) .record_execute_native else .record_execute);
        try testing.expect(vm.depth == 3 and vm.frames[2].closure.proto == leaf);
        const outer = vm.frames[1].call_seq;
        const inner = vm.frames[2].call_seq;
        try testing.expect(outer >= fresh and outer < inner and inner < vm.next_call_seq);
        const rp = &vm.trace.region_policy;
        try testing.expect(rp.region_context_valid and rp.region_context.depth == vm.depth and rp.region_context.call_seq == inner);
        try testing.expect(rp.caller_context_valid and rp.caller_context.depth == vm.depth - 1 and rp.caller_context.call_seq == outer);
        // Two ordinary calls separate the trace entry from the leaf, just
        // as they would on tier 0. No return has yet been reported.
        const g = vm.trace.glue.?;
        try testing.expect(g.state == .armed and g.seq == g.state.armed.seq + 2);
        vm.collect();
        const unused = vm.frameWindow(vm.frames[2].base, leaf.num_registers).get(1);
        try testing.expect(unused.isHeap() and unused.asHeap().id == unused_id);
        const bytes = try kf.encodeSnapshot(gpa, &vm);
        defer gpa.free(bytes);
        const replay = try kf.restore(gpa, bytes, .of(src), kf.NativeRegistry.base());
        defer {
            replay.deinit();
            gpa.destroy(replay);
        }
        for ([_]*Vm{ &vm, replay }) |run| {
            var buf: [32]u8 = undefined;
            var sink = io.Writer.fixed(&buf);
            run.out = &sink;
            run.setSuspendCtl(null);
            try testing.expect((try run.exec()) == .finished);
            try testing.expectEqualStrings("219\n", sink.buffered());
        }
    }
}
test "F1 witness: an entry-replay root chains to a framed committed continuation" {
    // The inner loop needs two nested frames. Limit snapshots to one,
    // leaving that root on entry replay while its continuation commits.
    const src =
        \\local function inner(x) return x * 2 end
        \\local function twice(x) return inner(x) + 1 end
        \\local function bonus(r)
        \\  if r == 80 then return 100 end
        \\  return 1
        \\end
        \\local s = 0
        \\for r = 1, 80 do
        \\  for i = 1, 16 do s = s + twice(i) end
        \\  s = s + bonus(r)
        \\end
        \\print(s)
    ;
    const Check = struct {
        fn setup(vm: *Vm) !void {
            vm.trace.config.snapshot_budget.max_depth = 1;
            vm.setRecordSafepointLines(true);
        }
        fn run(vm: *Vm, mode: TraceMode) !void {
            try inspectFrameExit(vm, mode);
            if (!isExecuteMode(mode) or !vm.trace.config.committed_exits) return;
            var replay = false;
            var continuation = false;
            for (vm.trace.registry.cache.items) |t| {
                const c = &t.code;
                const term = c.instrs[c.instrs.len - 1];
                if (term.op == .loop and c.deopt_mode == .entry_replay and c.commit_refusal == exit_attach.CommitRefusal.no_snapshot) replay = true;
                if (term.op == .link and c.deopt_mode == .committed and c.exit_frames.len > 0) continuation = true;
            }
            try testing.expect(replay and continuation);
            try testing.expect(vm.trace.registry.native_physical.armedLinks().len == 0);
        }
    };
    for ([_]bool{ false, true }) |on| {
        try expectProgramTuned(src, "23219\n", .{ .setup = Check.setup, .committed_exits = on, .inspect = Check.run });
    }
}
test "F1 witness: losing a frame closure's native location refuses the descriptor without changing tier 1a" {
    // Exercise the refusal on a real recorded handler, without corrupting
    // the trace or the executable page. Only the private allocation loses
    // the closure at its exit; the two executing tiers use the same IR.
    const Check = struct {
        fn run(vm: *Vm, mode: TraceMode) !void {
            try inspectFrameExit(vm, mode);
            if (mode != .record_execute or !nativegen.is_x64_linux) return;
            const restore = @import("nativegen_restore.zig");
            const gpa = testing.allocator;
            for (vm.trace.registry.cache.items) |t| {
                const c = &t.code;
                if (c.deopt_mode != .committed or c.exit_frames.len == 0) continue;
                const ref = c.exit_frames[0].closure;
                if (c.instrs[ref].op != .hload) continue;
                const kinds = try gpa.alloc(nativegen.Kind, c.instrs.len);
                defer gpa.free(kinds);
                const slots = try gpa.alloc(i32, c.instrs.len);
                defer gpa.free(slots);
                try testing.expect(nativegen.proveKinds(gpa, c, kinds, slots));
                var alloc = nativegen.analyze(gpa, c, kinds, slots) orelse return error.NoAllocation;
                defer alloc.deinit(gpa);
                const desc = (try restore.build(gpa, c, kinds, &alloc)) orelse return error.NoDescriptor;
                defer desc.destroy(gpa);
                try testing.expect(desc.closures.len > 0);
                alloc.last_use[ref] = ref;
                try testing.expectError(error.Unrestorable, restore.build(gpa, c, kinds, &alloc));
                return;
            }
            return error.NoHandlerFrame;
        }
    };
    try expectProgramTuned(
        \\local t = setmetatable({}, {__index=function(_, i)
        \\  if i == 40 then return i end
        \\  return 1
        \\end})
        \\local s = 0
        \\for i = 1, 40 do s = s + t[i] end
        \\print(s)
    , "79\n", .{ .committed_exits = true, .inspect = Check.run });
}

// F3: force an interpreted one-result lap just before the consumer's
// guard fails. The stale top would hide the last argument from math.max;
// restarting the lap instead would repeat the counter store.
const TopCase = enum { short, wide, framed, chain, lane };

fn checkTopProgram(comptime which: TopCase, source: [:0]const u8, expected: []const u8) !void {
    const Check = struct {
        fn setup(vm: *Vm) !void {
            if (which == .chain) {
                vm.trace.config.snapshot_budget.max_depth = 1;
                vm.setRecordSafepointLines(true);
            }
        }
        fn run(vm: *Vm, mode: TraceMode) !void {
            if (!isExecuteMode(mode) or !vm.trace.config.committed_exits) return;
            for (vm.trace.registry.cache.items) |t| {
                const c = &t.code;
                if (which == .chain and c.instrs[c.instrs.len - 1].op != .link) continue;
                for (c.instrs, 0..) |ins, gi| {
                    if (ins.op != .guard_builtin) continue;
                    const si = c.exitSnapIdx(gi) orelse continue;
                    const rec = c.exit_snapshots[si - 1];
                    const leaf = if (rec.frames_len == 0) c.anchor.proto else c.exit_frames[rec.frames_begin + rec.frames_len - 1].proto.?;
                    const call = leaf.code[rec.resume_pc];
                    if (!bytecode.isMultretConsumer(call)) continue;
                    try testing.expect((rec.frames_len != 0) == (which == .framed));
                    if (which == .framed) try testing.expect(exit_attach.classify(c, gi) == .multret_consumer);
                    const end = call.a + 1 + @as(u16, if (which == .wide) 8 else 2);
                    try testing.expect((end > rec.register_count) == (which == .wide));
                    const native = mode == .record_execute_native and nativegen.is_x64_linux;
                    if (which == .lane and native and std.debug.runtime_safety) try testing.expect(vm.trace.loop_lane_entries > 0);
                    if (which == .chain) {
                        var replay = false;
                        for (vm.trace.registry.cache.items) |root| {
                            if (root.code.commit_refusal == .no_snapshot and root.code.anchor.pc == c.instrs[c.instrs.len - 1].aux) replay = true;
                        }
                        try testing.expect(replay);
                    }
                    {
                        try testing.expect(c.deopt_mode == .committed and ins.snap == si);
                        try testing.expect(rec.top == end + 1);
                        try testing.expect(vm.trace.committed_exits > 0 and !vm.reg_top_pending);
                        if (which == .framed) try testing.expect(vm.trace.frame_restore_exits > 0);
                        if (which == .wide) {
                            var next = rec.register_count;
                            for (c.exit_snapshot_slots[rec.slots_begin..][0..rec.slots_len]) |slot| {
                                if (slot.slot == next) next += 1;
                            }
                            try testing.expect(next == end);
                        }
                        if (native) {
                            if (which == .lane and std.debug.runtime_safety) try testing.expect(vm.trace.loop_lane_lean_committed > 0);
                            if (t.native != .compiled) return error.NoNativeConsumer;
                            const desc = t.native.compiled.restore orelse return error.NoNativeRestore;
                            for (desc.exits, desc.fired) |exit, count| {
                                if (exit.exit_instr == gi and count != 0) return;
                            }
                            return error.ConsumerGuardNotRestored;
                        }
                        return;
                    }
                }
            }
            return error.MissingDynamicConsumer;
        }
    };
    for ([_]bool{ false, true }) |on| {
        try expectProgramTuned(source, expected, .{ .setup = Check.setup, .committed_exits = on, .inspect = Check.run });
    }
}

test "F3 top: the cold f(g()) guard restores a top without frames" {
    try checkTopProgram(.short,
        \\local function g(i) if i==99 then return i end return i,i+1 end
        \\local funcs,t,s = {},{0},0
        \\for i=1,99 do funcs[i]=math.min end
        \\funcs[100]=math.max
        \\for i=1,100 do
        \\  local fn=funcs[i]
        \\  t[1]=t[1]+1
        \\  s=s+fn(g(i))
        \\end
        \\print(s,t[1])
    , "5051\t100\n");
}

test "F3 top: dynamic results extend beyond the fixed register window" {
    try checkTopProgram(.wide,
        \\local function g(i) if i==99 then return i end return i,i+1,i+2,i+3,i+4,i+5,i+6,i+7 end
        \\local funcs,t,s = {},{0},0
        \\for i=1,99 do funcs[i]=math.min end
        \\funcs[100]=math.max
        \\for i=1,100 do
        \\  local fn=funcs[i]
        \\  t[1]=t[1]+1
        \\  s=s+fn(g(i))
        \\end
        \\print(s,t[1])
    , "5057\t100\n");
}

test "F3 top: the restored top is relative to the inlined consumer" {
    try checkTopProgram(.framed,
        \\local function g(i) if i==99 then return i end return i,i+1 end
        \\local function outer(fn, i, make)
        \\  local v=fn(make(i))
        \\  return v+1
        \\end
        \\local funcs,t,s = {},{0},0
        \\for i=1,99 do funcs[i]=math.min end
        \\funcs[100]=math.max
        \\for i=1,100 do
        \\  local fn=funcs[i]
        \\  t[1]=t[1]+1
        \\  s=s+outer(fn,i,g)
        \\end
        \\print(s,t[1])
    , "5151\t100\n");
}

test "F3 top: a chained continuation restores a top without frames" {
    try checkTopProgram(.chain,
        \\local function g(i) if i==99 then return i end return i,i+1 end
        \\local funcs,t,s = {},{0},0
        \\for i=1,99 do funcs[i]=math.min end
        \\funcs[100]=math.max
        \\local function inner(x) return x*2 end
        \\local function twice(x) return inner(x)+1 end
        \\for i=1,100 do
        \\  for j=1,16 do s=s+twice(j) end
        \\  local fn=funcs[i]
        \\  t[1]=t[1]+1
        \\  s=s+fn(g(i))
        \\end
        \\print(s,t[1])
    , "33851\t100\n");
}

test "F3 top: a repeated loop enters the patched lane and exits with a top" {
    try checkTopProgram(.lane,
        \\local function g(i) if i==99 then return i end return i,i+1 end
        \\local function run(make, funcs, t)
        \\  local s=0
        \\  for i=1,100 do
        \\    local fn=funcs[i]
        \\    t[1]=t[1]+1
        \\    s=s+fn(make(i))
        \\  end
        \\  return s
        \\end
        \\local funcs,t = {},{0}
        \\for i=1,100 do funcs[i]=math.min end
        \\run(g,funcs,t)
        \\funcs[100]=math.max
        \\print(run(g,funcs,t),t[1])
    , "5051\t200\n");
}

test "F3 top: an indexed consumer sees the last result after a short lap" {
    try checkTopProgram(.wide,
        \\local function g(i)
        \\  if i == 99 then return i end
        \\  return i, i+1, i+2, i+3, i+4, i+5, i+6, i+7
        \\end
        \\local fs, seen = {}, {0}
        \\for i = 1, 99 do fs[i] = math.min end
        \\fs[100] = math.max
        \\local s = 0
        \\for i = 1, 100 do
        \\  seen[1] = seen[1] + 1
        \\  s = s + fs[i](g(i))
        \\end
        \\print(s, seen[1])
    , "5057\t100\n");
}

test "F3 top: a committed continuation consumes the last argument after a loop" {
    const src =
        \\local function g(i) if i == 99 then return i end return i, i+1 end
        \\local fs, seen = {}, {0}
        \\for i = 1, 99 do fs[i] = math.min end
        \\fs[100] = math.max
        \\local s = 0
        \\for i = 1, 100 do
        \\  for j = 1, 16 do s = s + j end
        \\  seen[1] = seen[1] + 1
        \\  s = s + fs[i](g(i))
        \\end
        \\print(s, seen[1])
    ;
    for ([_]bool{ false, true }) |silent| {
        try expectProgramTuned(src, "18651\t100\n", .{ .silent_promotion = silent });
    }
}

test "F3 top: a glue burst resumes a consumer in the next helper" {
    try expectProgramTuned(
        \\local function sum(t)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local function g(i) if i == 99 then return i end return i, i+1 end
        \\local function scan(t, fs, seen)
        \\  local i, s = 1, 0
        \\  while i <= #t do
        \\    seen[1] = seen[1] + 1
        \\    s = s + fs[i](g(t[i]))
        \\    i = i + 1
        \\  end
        \\  return s
        \\end
        \\local data, fs, seen = {}, {}, {0}
        \\for i = 1, 16 do data[i] = i fs[i] = math.min end
        \\local check = 0
        \\for round = 1, 80 do
        \\  if round == 79 then data[16] = 99 end
        \\  if round == 80 then data[16] = 16 fs[1] = math.max end
        \\  check = check + sum(data) + scan(data, fs, seen)
        \\end
        \\print(check, seen[1])
    , "21927\t1280\n", .{});
}

test "F3 top: a hot inlined consumer commits but cannot start a child" {
    try checkTopProgram(.framed,
        \\local function g(i) return i,i+1 end
        \\local function outer(fn,i,mk) local v=fn(mk(i)) return v+1 end
        \\local F,t,s={},{0},0
        \\for i=1,400 do F[i]=(i<100 or i%2==0) and math.max or math.min end
        \\for i=1,400 do t[1]=t[1]+1 s=s+outer(F[i],i,g) end
        \\print(s,t[1])
    , "80850\t400\n");
}
