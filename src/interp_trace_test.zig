//! Tests for `interp.zig` — trace.
//!
//! Extracted verbatim from `interp.zig`; bodies are unchanged.
//! Shared harness lives in `interp_testutil.zig`.

const interp = @import("interp.zig");
const std = @import("std");
const bytecode = @import("bytecode.zig");
const arith = @import("arith.zig");
const value = @import("value.zig");
const regwindow = @import("regwindow.zig");
const gc = @import("gc.zig");
const object = @import("object.zig");
const string = @import("string.zig");
const table = @import("table.zig");
const array = @import("array.zig");
const function = @import("function.zig");
const trace = @import("trace.zig");
const irinterp = @import("irinterp.zig");
const execlog = @import("execlog.zig");
const compiler = @import("compiler.zig");
const io = @import("io.zig");
const stdmath = @import("stdlib/math.zig");
const stdtable = @import("stdlib/table.zig");
const stdbase = @import("stdlib/base.zig");
const stdbasic = @import("stdlib/basic.zig");
const stdstring = @import("stdlib/string.zig");
const stderrors = @import("stdlib/errors.zig");
const stddebug = @import("stdlib/debug.zig");
const stdload = @import("stdlib/load.zig");
const trace_snapshot = @import("trace_snapshot.zig");
const trace_ir = @import("trace_ir.zig");
const trace_exec = @import("trace_exec.zig");
const traceser = @import("traceser.zig");
const stdpackage = @import("stdlib/package.zig");
const unicode_case = @import("gen/unicode_case.zig");
const Value = value.Value;
const Proto = bytecode.Proto;
const Instr = bytecode.Instr;
const Closure = function.Closure;
const RegWindow = regwindow.RegWindow;
const testing = std.testing;

const Vm = interp.Vm;

const util = @import("interp_testutil.zig");
const TraceMode = util.TraceMode;
const expectProgram = util.expectProgram;

// ---------------------------------------------------------------------------
// Trace recorder wiring (Phase 5). The IR + counting unit tests live in
// `trace.zig`; these prove the interpreter actually drives the recorder — the
// `enabled` toggle gates counting, and a hot loop registers a back-edge anchor.
// ---------------------------------------------------------------------------

/// Compile+run `source` with the recorder `enabled`, leaving `vm` inspectable.
/// Returns the compiled `Chunk` — the caller **must** `deinit` it, but only after
/// inspecting any cached traces: a `Trace`'s `anchor.proto` points into the
/// chunk's arena, so freeing the chunk first would dangle it.
fn runForTrace(vm: *Vm, gpa: std.mem.Allocator, source: [:0]const u8, enabled: bool) !compiler.Chunk {
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    vm.trace.config.enabled = enabled;
    // This harness inspects *recording* in isolation (Phase 5a). Keep tier-1a
    // execution off so back-edge counts / cache shape reflect pure recording;
    // Phase-6 execution is exercised by `expectProgram` and its own tests. Keep
    // the optimizer off too, so `dumpTrace` shape assertions see the *raw*
    // recorded IR (folding/CSE/DCE are exercised by the `tropt` tests).
    vm.trace.config.execute = false;
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 4; // record short test loops
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;

    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    errdefer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    return chunk;
}

/// Configure `vm.trace` for `mode` (mirrors `runCaptured`'s mode wiring) with a small
/// `hotloop` so short test loops go hot. Shared by the two-epoch H-2 part-3 tests.
fn configTraceMode(vm: *Vm, mode: TraceMode) void {
    vm.trace.config.enabled = mode != .off;
    vm.trace.config.execute = mode == .record_execute or mode == .record_execute_noopt or mode == .record_execute_native;
    vm.trace.config.optimize = mode == .record_execute or mode == .record_execute_native;
    vm.trace.config.native_codegen = mode == .record_execute_native;
    vm.trace.config.hotloop = 4;
}

test "H-2 part 3: a trace const does not survive a top-level epoch boundary (cross-epoch id parity)" {
    // The end-to-end determinism regression for docs/design/17 H-2 part 3. On ONE VM:
    //   * epoch 1 runs a hot loop reading a *static* string key `t.foo` — recording a
    //     trace whose const pool holds the interned "foo" (id A). Epoch 1 returns, so at
    //     `depth==0` the static proto tree is unrooted; "foo" is now rooted ONLY by that
    //     cached trace's const.
    //   * epoch 2 (a second `vm.run` on the same VM) interns a marker at id B (> A),
    //     forces GC and re-interns "foo". A stale trace would keep A < B;
    //     clearing it means a fresh ID > B. Observe the ID directly: hash
    //     iteration order no longer reveals intern lifetimes.
    const gpa = testing.allocator;
    const s1: [:0]const u8 =
        \\local t = { foo = 1 }
        \\local s = 0
        \\for i = 1, 200 do s = s + t.foo end
        \\print(s)
    ;
    const s2: [:0]const u8 =
        \\local marker = "mar" .. "ker"
        \\for i = 1, 3000 do local junk = {} end
        \\local foo2 = "f" .. "oo"
        \\print(object_id(foo2) > object_id(marker))
    ;
    const H = struct {
        // Run s1 then s2 on ONE VM; return epoch-2's printed output (heap-owned).
        // NB: compile c2 *after* epoch 1 runs. String literals intern weakly (only
        // rooted via a live closure), so compiling c2 up front would let epoch 1's GC
        // (esp. under gc_stress) sweep c2's not-yet-live constants → dangling loads in
        // epoch 2. Interleaving compile+run keeps each chunk's constants live from the
        // moment they exist. (This models a real REPL: parse+compile+run per statement.)
        fn twoEpoch(a: std.mem.Allocator, src1: [:0]const u8, src2: [:0]const u8, mode: TraceMode, stress: bool) ![]u8 {
            const parser = @import("parser.zig");
            const diag = @import("diag.zig");
            var diags = diag.Diagnostics.init(a);
            defer diags.deinit();

            var vm = try Vm.init(a);
            defer vm.deinit();
            vm.heap.setGcStress(stress);
            configTraceMode(&vm, mode);

            try util.installObjectId(&vm);

            // Epoch 1 — records the t.foo trace.
            var sink1_buf: [64]u8 = undefined;
            var sink1 = io.Writer.fixed(&sink1_buf);
            vm.out = &sink1;
            var t1 = try parser.parse(a, src1, &diags);
            defer t1.deinit();
            var c1 = try compiler.compile(a, vm.heap, src1, t1.root, &diags);
            defer c1.deinit();
            try testing.expect(!diags.hasErrors());
            _ = try vm.run(c1.proto);

            // Epoch 2 — beginTopLevelEpoch clears epoch-1's cache first.
            var sink2_buf: [64]u8 = undefined;
            var sink2 = io.Writer.fixed(&sink2_buf);
            vm.out = &sink2;
            var t2 = try parser.parse(a, src2, &diags);
            defer t2.deinit();
            var c2 = try compiler.compile(a, vm.heap, src2, t2.root, &diags);
            defer c2.deinit();
            try testing.expect(!diags.hasErrors());
            _ = try vm.run(c2.proto);
            return a.dupe(u8, sink2.buffered());
        }
    };
    inline for (.{ false, true }) |stress| {
        const off = try H.twoEpoch(gpa, s1, s2, .off, stress);
        defer gpa.free(off);
        // Every record mode's epoch-2 output must match `.off` (and the fixed order).
        inline for (.{ .record_only, .record_execute_noopt, .record_execute, .record_execute_native }) |mode| {
            const rec = try H.twoEpoch(gpa, s1, s2, mode, stress);
            defer gpa.free(rec);
            try testing.expectEqualStrings(off, rec);
        }
        try testing.expectEqualStrings("true\n", off);
    }
}

test "H-2 part 3: clearCache retires every trace + resets all derived tiering/diagnostic state" {
    // The direct guard on `clearCache`'s reset set (docs/design/17 H-2 part 3): run a
    // program that populates the trace cache + exec logs + the abort log, then call
    // `clearCache` and assert EVERY field in the reset set is empty/null — so a future
    // field added to the recorder that clearCache forgets is caught here rather than as
    // a cross-epoch use-after-free or a stale-index diagnostic corruption.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    // NB: the abort-log seed loop must stay UNRECORDABLE. `#tostring(i)` served
    // until doc 24 c2 made scalar tostring record end-to-end; `tostring(t)` of a
    // table still aborts at `recBTostring` (`.bad_type` — non-scalar argument),
    // which is what populates `abort_log` below.
    const source =
        \\local t = { k = 1 }
        \\local s = 0
        \\for i = 1, 200 do s = s + t.k end
        \\local u = 0
        \\for i = 1, 200 do u = u + #tostring(t) end
        \\print(s + u)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.record_exec_log = true; // populate exec_logs
    vm.trace.config.record_aborts = true; // populate abort_log (the tostring loop is a host barrier)
    vm.trace.config.coverage = true; // populate the coverage map (so its clear is load-bearing)
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    // Sanity: the run actually populated the structures we care about (so the post-clear
    // assertions below aren't trivially satisfied by an already-empty state).
    try testing.expect(vm.trace.registry.cache.items.len >= 1);
    try testing.expect(vm.trace.exec_logs.items.len >= 1);
    try testing.expect(vm.trace.abort_log.items.len >= 1);
    try testing.expect(vm.trace.coverage.count() >= 1);

    vm.trace.clearCache();

    // Everything in the reset set is empty/null after the clear.
    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(usize, 0), vm.trace.counters.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.penalty.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.guard_failures.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.exec_logs.items.len);
    try testing.expectEqual(@as(usize, 0), vm.trace.coverage.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.abort_log.items.len);
    try testing.expect(vm.trace.wants_side_trace == null);
    try testing.expect(vm.trace.wants_prime_side == null);
    try testing.expect(vm.trace.pending_exit_anchor == null);
    try testing.expect(vm.trace.pending_replay_anchor == null);
    if (vm.trace.exec_recorder) |*r| try testing.expect(r.log == null);
    for (vm.trace.hotcount) |h| try testing.expectEqual(@as(u16, 0), h);
    // A-ii: the structural-edge cache + the whole region model (logical defs/intern
    // AND the physical classification indices) all empty after the flush.
    try testing.expectEqual(@as(usize, 0), vm.trace.region_policy.edge_cache.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.region_policy.region_defs.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.region_policy.region_intern.entries.items.len);
    try testing.expectEqual(@as(usize, 0), vm.trace.region_policy.source_exit_regions.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.region_policy.dest_entry_regions.count());
}

test "H-2 part 3: the JIT still records fresh traces in a second epoch after the cache clear" {
    // Guard against the counter/gate reset in `clearCache` accidentally wedging
    // re-recording: after the epoch-1 clear, an epoch-2 hot loop must still record.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const src: [:0]const u8 =
        \\local s = 0
        \\for i = 1, 200 do s = s + i end
        \\print(s)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());

    _ = try vm.run(chunk.proto); // epoch 1
    try testing.expect(vm.trace.registry.cache.items.len >= 1);
    _ = try vm.run(chunk.proto); // epoch 2 — beginTopLevelEpoch cleared the cache first
    // A fresh trace was recorded in epoch 2 (not left wedged by the reset).
    try testing.expect(vm.trace.registry.cache.items.len >= 1);
}

test "doc 24 c2: an allocating tostring loop records, commits guard_gc with the stamped bound, and runs end-to-end" {
    // The scalar shape (`u = u + #tostring(i)`) end-to-end at the VM level: the
    // loop must RECORD (pre-doc-24 it aborted at the builtin call), the
    // committed trace must carry `alloc_bound == 1` with a guard_gc whose aux
    // was stamped from the recorder's `.alloc` count, and the traced run's
    // output must be byte-identical to the arithmetic truth.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local u = 0
        \\for i = 1, 200 do u = u + #tostring(i) end
        \\print(u)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    // 9×1 + 90×2 + 101×3 = 492 — and the loop ran hot, so most iterations
    // committed on-trace with on-trace interning.
    try testing.expectEqualStrings("492\n", sink.buffered());

    // The committed trace: exactly one `.alloc` op per iteration → bound 1,
    // stamped into the guard_gc's aux at commit.
    var found = false;
    for (vm.trace.registry.cache.items) |t| {
        if (t.code.alloc_bound == 0) continue;
        found = true;
        try testing.expectEqual(@as(u32, 1), t.code.alloc_bound);
        var n_guard_gc: usize = 0;
        for (t.code.instrs) |ins| {
            if (ins.op == .guard_gc) {
                n_guard_gc += 1;
                try testing.expectEqual(@as(i32, 1), ins.aux);
            }
        }
        try testing.expectEqual(@as(usize, 1), n_guard_gc);
    }
    try testing.expect(found);
}

test "doc 24 c3: a snew-class string loop records, commits, and runs end-to-end with native JIT" {
    // The str_manip core shape end-to-end at the VM level: sub + reverse on an
    // observed base string, char + rep on computed scalars — the whole snew
    // class in one hot loop. Must RECORD (pre-c3 every string builtin aborted),
    // commit with the right `alloc_bound`, and produce byte-identical output
    // under the full pipeline (record -> tropt -> tier-1a/native execute).
    // Tier-1a config, deliberately: THIS trace's `i % 10` has no native
    // lowering yet (TODO.md item 3), and under `native_codegen` the safety
    // net would decline entry ENTIRELY (skip, never tier-1a) — the loop
    // would run tier-0 and the "executes end-to-end" claim would be vacuous.
    // Native snew execution end-to-end is proven by the mod-free threshold-
    // bouncing test (c4) and at the nativegen_lowering_test level.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local sub = string.sub
        \\local rev = string.reverse
        \\local char = string.char
        \\local rep = string.rep
        \\local base = "héllo wörld héllo wörld"
        \\local u = 0
        \\-- NB: `rev(sub(...))` would put the inner call in last-arg position,
        \\-- which compiles to a MULTRET call (b/c = all_results) — a recording
        \\-- frontier that aborts .cross_frame (see TODO.md). The intermediate
        \\-- local keeps every call in the pinned-arity shape; rev's argument is
        \\-- then a PROVEN ssub result (no guard_string on it).
        \\for i = 1, 200 do
        \\  local t = sub(base, i % 10 + 1, i % 10 + 4)
        \\  u = u + #rev(t)
        \\  u = u + #rep(char(64 + i % 26 + 1), i % 5)
        \\end
        \\print(u)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    // Tier-0 truth first: the same source with tracing off.
    var truth: [64]u8 = undefined;
    var truth_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        truth_len = sink.buffered().len;
        @memcpy(truth[0..truth_len], sink.buffered());
        try testing.expect(truth_len > 0);
    }

    // Traced + native: byte-identical output, and the committed trace carries
    // the snew ops with alloc_bound == 4 (ssub, srev, schar1, srep2).
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    // The committed allocating trace really EXECUTED (tier-1a) — not just
    // recorded; entries==0 here would mean a vacuous tier-0-only comparison.
    try testing.expect(vm.trace.entries > 0);

    var found = false;
    for (vm.trace.registry.cache.items) |t| {
        if (t.code.alloc_bound == 0) continue;
        found = true;
        try testing.expectEqual(@as(u32, 4), t.code.alloc_bound);
        var has = [_]bool{ false, false, false, false };
        var n_guard_gc: usize = 0;
        for (t.code.instrs) |ins| {
            switch (ins.op) {
                .ssub => has[0] = true,
                .srev => has[1] = true,
                .schar1 => has[2] = true,
                .srep2 => has[3] = true,
                .guard_gc => {
                    n_guard_gc += 1;
                    try testing.expectEqual(@as(i32, 4), ins.aux);
                },
                else => {},
            }
        }
        for (has) |h| try testing.expect(h);
        try testing.expectEqual(@as(usize, 1), n_guard_gc);
    }
    try testing.expect(found);
}

test "doc 24 c4: gc_stress forces allocating traces back to tier-0 with identical output" {
    // Codex #1/#14: under `gc_stress` tier-0 collects at every safepoint; a
    // native burst would skip those collections, so the `!gc_stress` entry
    // conjunct must bounce EVERY entry of an allocating trace and the whole
    // loop runs tier-0-pure — with byte-identical output.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local sub = string.sub
        \\local rev = string.reverse
        \\local base = "abcdefghijklmnop"
        \\local u = 0
        \\for i = 1, 200 do
        \\  local t = sub(base, i % 8 + 1, i % 8 + 4)
        \\  u = u + #rev(t) + #tostring(i)
        \\end
        \\print(u)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    // Tier-0 truth WITHOUT stress (stress never changes output, only pacing).
    var truth: [64]u8 = undefined;
    var truth_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        truth_len = sink.buffered().len;
        @memcpy(truth[0..truth_len], sink.buffered());
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.heap.setGcStress(true);
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    // Tier-1a config, deliberately: this pins the TIER-1A guard_gc bounce
    // lane. (Historically also forced — pre-doc-25 the body's `%` had no
    // native lowering and `native_codegen`'s safety net would have declined
    // entry entirely; mod now lowers, but the tier-1a lane still deserves
    // its own pin, so the config stays.)
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    // The dispatcher DID keep trying the trace — each entry bounced at the
    // guard_gc header with zero allocations until the low-yield gate parked
    // the anchor; tier-0 (collecting at every safepoint) did all the work.
    try testing.expect(vm.trace.entries > 0);
}

test "doc 24 c4: observation blackout — an armed safepoint recorder keeps allocating traces OUT of the executors" {
    // Codex #2: with `record_safepoint_lines` armed (keyframe/suspend
    // observation), replay must see every tier-0 safepoint line — a native or
    // tier-1a burst of an allocating trace would swallow them. The c2 trial-
    // walk + driveChain skips must therefore decline entry entirely: the
    // allocating trace still RECORDS and COMMITS (recording is entry-neutral),
    // but `vm.trace.entries` stays 0 and the output is tier-0's.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local rep = string.rep
        \\local char = string.char
        \\local u = 0
        \\for i = 1, 200 do
        \\  u = u + #rep(char(65 + i % 26), i % 5)
        \\end
        \\print(u)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.setRecordSafepointLines(true);
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    // Tier-1a config, deliberately: with `native_codegen` on, this mod-laden
    // body would be declined by the native safety net regardless of the
    // blackout, making the `entries == 0` assertion below vacuous. Under
    // tier-1a config the ONLY thing keeping the trace out is the blackout
    // (the gc_stress test above proves this config otherwise enters).
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("400\n", sink.buffered()); // 40 x (0+1+2+3+4)

    // The allocating trace committed…
    var committed_alloc = false;
    for (vm.trace.registry.cache.items) |t| {
        if (t.code.alloc_bound > 0) committed_alloc = true;
    }
    try testing.expect(committed_alloc);
    // …but was never ENTERED (the blackout skip fires before the entry
    // counter bump; this program has no other hot trace to muddy the count).
    try testing.expectEqual(@as(u64, 0), vm.trace.entries);
}

test "doc 24 c4: a linked loop-done whose continuation the blackout skips resumes past the loop" {
    // The inner root runs in link mode because a `.link` continuation sits
    // at its post-loop pc, so its loop-done exit commits the final trip
    // there (`native_flushed_to_post`). The continuation allocates
    // (`tostring`), and an armed safepoint recorder keeps allocating
    // traces out of the chain, so nothing runs it. Tier 0 must resume at
    // the post-loop pc; at the loop header it would run the finished
    // loop's body again (it once did: c counted far past 15000). Both exit
    // contracts take the same route.
    const Setup = struct {
        fn blackout(vm: *Vm) anyerror!void {
            vm.setRecordSafepointLines(true);
        }
    };
    const source =
        \\local c = 0
        \\local acc = 0
        \\for round = 1, 300 do
        \\  for i = 1, 50 do c = c + 1 end
        \\  acc = acc + #tostring(c)
        \\end
        \\print(c, acc)
    ;
    inline for (.{ true, false }) |committed| {
        try util.expectProgramTuned(source, "15000\t1281\n", .{ .setup = Setup.blackout, .committed_exits = committed });
    }
}

test "doc 80 §3: big strings built on trace charge their bytes on the tier-0 collection schedule" {
    // `rep`/`reverse` of a 2.4-8.4 KB string on trace: each distinct result
    // charges 9-32 pacing units, so collections come every few dozen
    // iterations, and an
    // iteration whose charge could make one due mid-burst must decline that
    // op to tier-0. The collection count, the heap counters and the output
    // must match a pure tier-0 run exactly.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local rep, rev = string.rep, string.reverse
        \\local u = 0
        \\for i = 1, 3000 do
        \\  local s = rep("ab", 1200 + i)
        \\  local dead = rev(s)
        \\  u = u + #dead
        \\end
        \\print(u)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    const Run = struct { out: [64]u8 = undefined, len: usize = 0, objs: usize = 0, next_gc: usize = 0, next_id: u64 = 0, collections: u64 = 0, entries: u64 = 0 };
    var runs: [2]Run = .{ .{}, .{} };
    for (&runs, 0..) |*r, mode| {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        if (mode == 1) {
            vm.trace.config.enabled = true;
            vm.trace.config.execute = true;
            vm.trace.config.optimize = true;
            vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
            vm.trace.config.hotloop = 4;
        }
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        r.len = sink.buffered().len;
        @memcpy(r.out[0..r.len], sink.buffered());
        r.objs = vm.heap.object_count;
        r.next_gc = vm.heap.next_gc;
        r.next_id = vm.heap.next_obj_id;
        r.collections = vm.heap.collections;
        r.entries = vm.trace.entries;
    }
    try testing.expectEqualStrings(runs[0].out[0..runs[0].len], runs[1].out[0..runs[1].len]);
    // The bytes paced it: 6000 strings of ~20 units over a ~1000-object
    // floor collect far more often than the object count alone would.
    try testing.expect(runs[0].collections > 20);
    try testing.expectEqual(runs[0].collections, runs[1].collections);
    try testing.expectEqual(runs[0].objs, runs[1].objs);
    try testing.expectEqual(runs[0].next_gc, runs[1].next_gc);
    try testing.expectEqual(runs[0].next_id, runs[1].next_id);
    try testing.expect(runs[1].entries > 0);
}

test "doc 24 c4: threshold bouncing across real GC cycles — heap schedule and output identical across modes" {
    // The "guard_gc failing after many committed bursts" leg at VM scale: an
    // unbounded fresh-string loop (`tostring(i)` for 4000 distinct i) crosses
    // `next_gc` repeatedly. Tier-0 collects at its dispatch safepoints; the
    // traced run's guard_gc must bounce each crossing back to tier-0 so the
    // COLLECTION SCHEDULE is reproduced exactly — asserted via output byte-
    // identity AND final `object_count`/`next_gc`/`next_obj_id` equality.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local rev = string.reverse
        \\local u = 0
        \\for i = 1, 4000 do
        \\  local s = tostring(i)
        \\  local dead = rev(s)
        \\  u = u + #dead
        \\end
        \\print(u)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var t0_out: [64]u8 = undefined;
    var t0_len: usize = 0;
    var t0_objs: usize = 0;
    var t0_next_gc: usize = 0;
    var t0_next_id: u64 = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        t0_len = sink.buffered().len;
        @memcpy(t0_out[0..t0_len], sink.buffered());
        t0_objs = vm.heap.object_count;
        t0_next_gc = vm.heap.next_gc;
        t0_next_id = vm.heap.next_obj_id;
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(t0_out[0..t0_len], sink.buffered());
    try testing.expectEqual(t0_objs, vm.heap.object_count);
    try testing.expectEqual(t0_next_gc, vm.heap.next_gc);
    try testing.expectEqual(t0_next_id, vm.heap.next_obj_id);
    // Sanity: the trace really RAN (mod-free body, so nothing declines it) —
    // natively where the platform supports it. NB: when this was authored a
    // `%` anywhere in the loop flipped `native_codegen`'s safety net to
    // "decline entirely" (mod then had no lowering) and silently turned this
    // into a tier-0-only comparison; doc 25 has since lowered mod/idiv, but
    // the mod-free body stays — the entries asserts are the real guard.
    try testing.expect(vm.trace.entries > 0);
    if (@import("nativegen.zig").is_x64_linux)
        try testing.expect(vm.trace.native_entries > 0);
}
/// Doc 89 Phase 7: a loop whose store and carried update precede its first
/// allocation, so its lazily placed `guard_gc` follows the iteration's first
/// snapshot point and keeps its own record (`mergeEntryExits` cannot point
/// it at the iteration start).
const BUDGET_AFTER_STORE =
    \\local t = {0, 0, 0, 0, 0, 0, 0, 0}
    \\local rev = string.reverse
    \\local u = 0
    \\for i = 1, 4000 do
    \\  t[i % 8 + 1] = i
    \\  u = u + 1
    \\  local s = tostring(i)
    \\  u = u + #rev(s)
    \\end
    \\print(u, t[1], t[8])
;

/// The allocating trace's `guard_gc` index, after checking that it restores
/// its own record: the shape the Phase 7 tests exist for.
fn assertBudgetGuardCommits(vm: *Vm) !usize {
    for (vm.trace.registry.cache.items) |t| {
        if (t.code.alloc_bound == 0) continue;
        try testing.expect(t.code.deopt_mode == .committed);
        for (t.code.instrs, 0..) |ins, gi| {
            if (ins.op != .guard_gc) continue;
            try testing.expect(t.code.isBudgetExit(gi));
            try testing.expect(!t.code.exitReplaysEntry(gi));
            // Never hot-exit evidence (`noteTakenExit`): latched served at
            // commit, however often it fired.
            if (gi < t.exit_counts.len) try testing.expectEqual(trace.Trace.EXIT_COUNT_DONE, t.exit_counts[gi]);
            return gi;
        }
    }
    return error.TestExpectedEqual;
}

test "doc 89 Phase 7: a lazy guard_gc after a store commits the prefix; heap schedule identical across tiers" {
    // Each crossing of `next_gc` fails the guard mid-iteration, after the
    // iteration's store and carried update. The exit restores the guard's
    // record (the store applied once, `u` advanced once) and tier-0 resumes
    // at the allocating bytecode, collecting where a tier-0-only run does.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const native_ok = @import("nativegen.zig").is_x64_linux;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, BUDGET_AFTER_STORE, &diags);
    defer tree.deinit();

    const Run = struct { out: [64]u8 = undefined, len: usize = 0, objs: usize = 0, next_gc: usize = 0, next_id: u64 = 0, collections: u64 = 0 };
    // Tier-0, tier-1a, native.
    var runs: [3]Run = .{ .{}, .{}, .{} };
    for (&runs, 0..) |*r, mode| {
        if (mode == 2 and !native_ok) {
            r.* = runs[0];
            continue;
        }
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        if (mode != 0) {
            vm.trace.config.enabled = true;
            vm.trace.config.execute = true;
            vm.trace.config.optimize = true;
            vm.trace.config.native_codegen = mode == 2;
            vm.trace.config.hotloop = 4;
        }
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, BUDGET_AFTER_STORE, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        r.len = sink.buffered().len;
        @memcpy(r.out[0..r.len], sink.buffered());
        r.objs = vm.heap.object_count;
        r.next_gc = vm.heap.next_gc;
        r.next_id = vm.heap.next_obj_id;
        r.collections = vm.heap.collections;
        if (mode != 0) {
            _ = try assertBudgetGuardCommits(&vm);
            // Load-bearing: the budget guard failed mid-iteration and its
            // record was restored, on this tier.
            try testing.expect(vm.trace.committed_budget_exits > 0);
            if (mode == 2) try testing.expect(vm.trace.native_entries > 0);
        }
    }
    try testing.expect(runs[0].collections > 2);
    for (runs[1..]) |r| {
        try testing.expectEqualStrings(runs[0].out[0..runs[0].len], r.out[0..r.len]);
        try testing.expectEqual(runs[0].collections, r.collections);
        try testing.expectEqual(runs[0].objs, r.objs);
        try testing.expectEqual(runs[0].next_gc, r.next_gc);
        try testing.expectEqual(runs[0].next_id, r.next_id);
    }
}

test "doc 89 Phase 7: under gc_stress a committed budget exit strikes, so the anchor gates instead of turnstiling" {
    // Every entry fails the budget guard after the store, and its restore
    // commits that prefix. Counted as progress, each firing would clear the
    // anchor's penalty and the dispatcher would enter the trace on every
    // iteration (`committedExitWorked` says a budget exit never is).
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const native_ok = @import("nativegen.zig").is_x64_linux;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, BUDGET_AFTER_STORE, &diags);
    defer tree.deinit();

    var truth: [64]u8 = undefined;
    var truth_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, BUDGET_AFTER_STORE, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        truth_len = sink.buffered().len;
        @memcpy(truth[0..truth_len], sink.buffered());
    }
    for ([_]bool{ false, true }) |native| {
        if (native and !native_ok) continue;
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.heap.setGcStress(true);
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.optimize = true;
        vm.trace.config.native_codegen = native;
        vm.trace.config.hotloop = 4;
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, BUDGET_AFTER_STORE, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
        _ = try assertBudgetGuardCommits(&vm);
        try testing.expect(vm.trace.committed_budget_exits > 0);
        // 13 entries before the anchor gates (tier-1a); counting the budget
        // exit as progress, 3992 of the 4000 iterations entered the trace.
        try testing.expect(vm.trace.entries < 100);
    }
}

test "doc 89 §6.15 part 1b: a continuation's .link enters a seeded root proven, and the root's seeded check still refuses a changed global" {
    // The inner loop reads the global `K` through a seeded slot; the outer
    // continuation's `.link` re-enters it through the proven stub. A seeded
    // slot is never in the need list (the facts test pins that), so its
    // check runs after the seed on every entry; when `K` turns into a float
    // every leg prints the same.
    const Inspect = struct {
        fn run(vm: *Vm, mode: util.TraceMode) !void {
            if (mode != .record_execute_native or !@import("nativegen.zig").is_x64_linux) return;
            const reg = &vm.trace.registry.native_physical;
            try testing.expect(reg.proven_arms.proven.get(.link_terminal) > 0);
            var seeded_proven = false;
            for (reg.armedLinks()) |l| {
                if (l.proven and l.child.native == .compiled and l.child.native.compiled.seed_prologue) seeded_proven = true;
            }
            try testing.expect(seeded_proven);
        }
    };
    try util.expectProgramTuned(
        \\K = 3
        \\local s = 0
        \\for i = 1, 300 do
        \\  for j = 1, 4 do
        \\    s = s + K
        \\  end
        \\  s = s + 1
        \\  if i == 150 then K = 0.5 end
        \\end
        \\print(s)
    , "2400\n", .{ .inspect = Inspect.run });
}

test "doc 89 §6.15 part 1b: a .link whose parent never touched a slot the root checks enters checked" {
    // The continuation neither reads nor writes `x`, so its exit proves
    // nothing about it and its `.link` into the int-`x` inner root takes the
    // checked entry. Parity across the type change; the selection itself is
    // pinned by the registry's part 1b tests (once `x` changes, the `.link`
    // re-arms to the root its close validates, so no leg can reach a skip).
    try util.expectProgramTuned(
        \\local x = 1
        \\local s = 0
        \\for i = 1, 300 do
        \\  for j = 1, 4 do
        \\    s = s + x
        \\  end
        \\  s = s + 1
        \\  if i == 150 then x = 0.5 end
        \\end
        \\print(s)
    , "1200\n", .{});
}

/// Doc 89 §6.15 part 1b: three sequential loops in one outer loop. Each
/// loop's continuation ends in a `.link` into the next loop's root, so the
/// native tier runs a six-page cycle whose three `.link` hops all enter
/// proven. Recorded at the CLI's own `hotloop`: the harness's low threshold
/// records the outer loop first and forms another shape.
const PROVEN_CYCLE =
    \\local a, b, c = 0, 0, 0
    \\for i = 1, 3000 do
    \\  for j = 1, 4 do a = a + j end
    \\  for j = 1, 4 do b = b + a % 7 end
    \\  for j = 1, 4 do c = c + b % 5 end
    \\end
    \\print(a, b, c)
;

/// The native leg of `PROVEN_CYCLE` holds exactly three `.link_terminal`
/// arms, all proven, into three different roots, and each root's
/// `.exit_side` arm reaches the next `.link`'s parent: one cycle through
/// all six pages.
/// With `silent`, a promoted set ran every one of the three hops.
fn expectProvenCycle(vm: *Vm, mode: util.TraceMode, silent: bool) !void {
    if (mode != .record_execute_native or !@import("nativegen.zig").is_x64_linux) return;
    const native_registry = @import("trace_native_registry.zig");
    const ts = &vm.trace;
    const reg = &ts.registry.native_physical;
    try testing.expectEqual(@as(u64, 3), reg.proven_arms.arms.get(.link_terminal));
    try testing.expectEqual(@as(u64, 3), reg.proven_arms.proven.get(.link_terminal));
    var links: [3]native_registry.NativeLink = undefined;
    var n: usize = 0;
    for (reg.armedLinks()) |l| {
        if (l.kind != .link_terminal) continue;
        try testing.expect(n < 3);
        try testing.expect(l.proven);
        try testing.expect(l.child.native == .compiled);
        try testing.expectEqual(native_registry.linkTarget(.link_terminal, &l.child.native.compiled, true).?, l.parent.native.compiled.slots[l.physical_slot]);
        for (links[0..n]) |seen| {
            try testing.expect(seen.child != l.child);
            try testing.expect(seen.parent != l.parent);
        }
        links[n] = l;
        n += 1;
    }
    try testing.expectEqual(@as(usize, 3), n);
    // Walk the cycle from the first link: root, its way out, the next link.
    var at: usize = 0;
    var visited: [3]bool = @splat(false);
    for (0..3) |_| {
        try testing.expect(!visited[at]);
        visited[at] = true;
        const root = links[at].child;
        var next: ?usize = null;
        for (reg.armedLinks()) |h| {
            if (h.kind != .exit_side or h.parent != root) continue;
            for (links[0..3], 0..) |cand, i| {
                if (cand.parent == h.child) next = i;
            }
        }
        at = next orelse return error.TestUnexpectedResult;
    }
    try testing.expectEqual(@as(usize, 0), at);
    if (!std.debug.runtime_safety) return;
    try testing.expectEqual(@as(u64, 0), ts.witness.fusions.dropped);
    for (links[0..3]) |l| {
        const fused = ts.witness.fusions.count(l.parent.id, l.slot_index);
        const in_set = ts.witness.silent_fusions.count(l.parent.id, l.slot_index);
        // Nearly every one of the 3000 outer trips takes each hop natively.
        try testing.expect(fused > 2500);
        if (silent) try testing.expect(in_set > 2500) else try testing.expectEqual(@as(u64, 0), in_set);
    }
}

test "doc 89 §6.15 part 1b: three proven .link hops close one native cycle, and a promoted silent set holds them" {
    // Every leg prints tier 0's values; the tier-1a legs are the same traces
    // with no proven entry (proven stubs exist only on native pages).
    const Inspect = struct {
        fn promoted(vm: *Vm, mode: util.TraceMode) !void {
            try expectProvenCycle(vm, mode, true);
        }
        fn rowed(vm: *Vm, mode: util.TraceMode) !void {
            try expectProvenCycle(vm, mode, false);
        }
    };
    const hotloop = (trace.TraceConfig{}).hotloop;
    const expected = "30000\t36016\t24036\n";
    try util.expectProgramTuned(PROVEN_CYCLE, expected, .{ .inspect = Inspect.promoted, .hotloop = hotloop });
    // The same cycle with promotion off: the proven hops fuse through rowed
    // bursts, so the set is not what makes them proven.
    try util.expectProgramTuned(PROVEN_CYCLE, expected, .{ .inspect = Inspect.rowed, .hotloop = hotloop, .silent_promotion = false });
    // Committed exits off, values only: entry-patched roots leave the first
    // two loops without a linked continuation, so one `.link` forms (three
    // under `--jit-stats`, whose coverage accounting turns entry patching
    // off; TODO.md).
    try util.expectProgramTuned(PROVEN_CYCLE, expected, .{ .hotloop = hotloop, .committed_exits = false });
}

test "doc 25: a % / // loop runs NATIVELY end-to-end — mod no longer poisons native entry" {
    // The inversion of the arc-B vacuity trap: before doc 25, ONE `%` in a
    // trace made the native safety net decline it entirely (no lowering →
    // never tier-1a either), which is exactly what held scalar at tier-0.
    // This loop carries int `%`, int `//`, AND a mixed int%float (the kernel
    // callout lane) in one body and must (a) match tier-0 output and (b)
    // actually ENTER natively on x64 — `native_entries > 0` is the payoff
    // assertion, not a formality.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local u = 0
        \\local f = 0.0
        \\for i = 1, 2000 do
        \\  u = u + i % 10 + i // 7
        \\  f = f + i % 2.5
        \\end
        \\print(u)
        \\print(f)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var t0_out: [64]u8 = undefined;
    var t0_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        t0_len = sink.buffered().len;
        @memcpy(t0_out[0..t0_len], sink.buffered());
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(t0_out[0..t0_len], sink.buffered());
    try testing.expect(vm.trace.entries > 0);
    if (@import("nativegen.zig").is_x64_linux)
        try testing.expect(vm.trace.native_entries > 0);
}

test "doc 26 D1a: an error unwinding mid-recording aborts the recording (.raised) — no Franken-path commit" {
    // The pre-existing c3-class hazard: `schar1` records under `guard_int`
    // (3000000000 IS an int), then tier-0's `string.char` RAISES `bad
    // argument` — while the recording is active, under an ENCLOSING pcall.
    // Pre-D1a `rec.active` survived the unwind: the recorder would splice the
    // pcall continuation's instructions onto the partial iteration, and a
    // later reach of the anchor could commit the Franken-path. `execWith`'s
    // errdefer now kills the recording at the innermost unwind (.raised).
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local char = string.char
        \\local function worker(raise)
        \\  -- acc must be a LOCAL: an upvalue write is a set_upval nyi abort,
        \\  -- which would kill the recording before the raise ever happens.
        \\  local acc = 0
        \\  for i = 1, 400 do
        \\    -- hotloop=4 arms after 3 back-edges: iteration 4 is the recorded
        \\    -- one (verified by bisection — thresholds 3 and 5 both put the
        \\    -- raise OUTSIDE the recording and the .raised assert below fails
        \\    -- loudly, so a future tiering shift cannot silently devacuate
        \\    -- this test). Every i >= 4 is out of range, so the recorded
        \\    -- iteration raises mid-recording under the enclosing pcall.
        \\    local cp = 65
        \\    if raise and i >= 4 then cp = 3000000000 end
        \\    local s = char(cp)
        \\    acc = acc + #s
        \\  end
        \\  return acc
        \\end
        \\local ok = pcall(worker, true)
        \\local n = worker(false)
        \\print(ok, n)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = false; // recording in isolation — commits stay inert
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 4;
    vm.trace.config.record_aborts = true;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    // The raise was caught (ok=false) and the clean leg ran to completion.
    try testing.expectEqualStrings("false\t400\n", sink.buffered());
    // The poisoned recording died with the NEW reason, at the char call.
    var raised_rows: usize = 0;
    for (vm.trace.abort_log.items) |r| {
        if (r.reason == .raised) {
            raised_rows += 1;
            try testing.expectEqual(bytecode.OpCode.call, r.op);
        }
    }
    try testing.expectEqual(@as(usize, 1), raised_rows);
    // No recording is live at the end, and every committed trace is a clean
    // full-iteration recording from the clean leg (anchored at the loop
    // header, containing schar1 — never a partial/spliced body).
    try testing.expect(!vm.trace.isRecording());
    try testing.expect(vm.trace.registry.cache.items.len >= 1);
    for (vm.trace.registry.cache.items) |t| {
        var has_schar1 = false;
        for (t.code.instrs) |ins| {
            if (ins.op == .schar1) has_schar1 = true;
        }
        try testing.expect(has_schar1);
    }
}

test "doc 26: upper/lower/codepoint loop runs NATIVELY end-to-end — pin invariant, budget, one unicode_version effect, replay parity" {
    // The arc's flagship: the three doc-26 ops in one hot loop, executed
    // through the full pipeline (record → tropt → native), under effect
    // RECORDING — proving (a) byte parity with tier-0, (b) the D1 pin
    // invariant end-to-end (`unicode_version_pinned` true, the committed
    // trace stamped `requires_unicode_pin`, native really entered), (c) the
    // budget counts supper+slower but NOT scp (A = 2), and (d) the entire
    // traced run pins the Unicode version exactly ONCE — then a replay of
    // that one-entry log (re-recording from scratch, cache cleared by the
    // epoch) reproduces the output byte-identically.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local upper = string.upper
        \\local lower = string.lower
        \\local cp = string.codepoint
        \\local base = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 200 do
        \\  local u = upper(base)
        \\  local l = lower(u)
        \\  acc = acc + #u + #l + cp(l, 3)
        \\end
        \\print(acc)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var t0_out: [64]u8 = undefined;
    var t0_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        t0_len = sink.buffered().len;
        @memcpy(t0_out[0..t0_len], sink.buffered());
        try testing.expect(t0_len > 0);
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotloop = 4;
    vm.effect_mode = .record;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(t0_out[0..t0_len], sink.buffered());
    try testing.expect(vm.trace.entries > 0);
    if (@import("nativegen.zig").is_x64_linux)
        try testing.expect(vm.trace.native_entries > 0);

    // D1 end-to-end: the tier-0 upper that necessarily preceded any trace
    // commit pinned the version — ONCE, for 400 case calls + all trace
    // entries (recording shadows execution; executors never re-pin).
    try testing.expect(vm.unicode_version_pinned);
    try testing.expectEqual(@as(usize, 1), vm.effect_log.entries.items.len);
    try testing.expectEqual(interp.EffectKind.unicode_version, vm.effect_log.entries.items[0].kind);

    // The committed trace: all three ops present, `requires_unicode_pin`
    // stamped (M3), and the guard_gc bound counts EXACTLY the two case
    // producers — scp must not inflate A (D3).
    var found = false;
    for (vm.trace.registry.cache.items) |t| {
        var has_supper = false;
        var has_slower = false;
        var has_scp = false;
        var n_guard_gc: usize = 0;
        for (t.code.instrs) |ins| {
            switch (ins.op) {
                .supper => has_supper = true,
                .slower => has_slower = true,
                .scp => has_scp = true,
                .guard_gc => {
                    n_guard_gc += 1;
                    try testing.expectEqual(@as(i32, 2), ins.aux);
                },
                else => {},
            }
        }
        if (!(has_supper and has_slower and has_scp)) continue;
        found = true;
        try testing.expect(t.code.requires_unicode_pin);
        try testing.expectEqual(@as(u32, 2), t.code.alloc_bound);
        try testing.expectEqual(@as(usize, 1), n_guard_gc);
    }
    try testing.expect(found);

    // Replay the one-entry log: fresh epoch (cache cleared, pin reset by the
    // mode flip below), traces re-record DURING replay, the pin re-commits
    // from the log — output byte-identical, no new log entry.
    vm.effect_mode = .replay;
    vm.effect_cursor = 0;
    vm.unicode_version_pinned = false;
    var rep_buf: [64]u8 = undefined;
    var rep_sink = io.Writer.fixed(&rep_buf);
    vm.out = &rep_sink;
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(t0_out[0..t0_len], rep_sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.effect_log.entries.items.len);
    try testing.expectEqual(@as(usize, 1), vm.effect_cursor);
    try testing.expect(vm.unicode_version_pinned);
}

test "doc 26: scp argument-shape matrix — 1/2/3-arg + negative wrap record with the right operand refs, tier parity" {
    // The recorder's three source arities in one loop: 1-arg (both indices
    // default to konst 1, b == aux), 2-arg with a RUNTIME index (j defaults
    // to i — recBSCodepoint shares the ref, b == aux, non-konst), 2-arg
    // negative konst (wrap is codepointCore's job, recorded as a plain ref),
    // and 3-arg with distinct konsts (b != aux). Byte parity proves the
    // recorded refs resolve to tier-0's exact semantics.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local cp = string.codepoint
        \\local s = "héllo wörld"
        \\local acc = 0
        \\for i = 1, 100 do
        \\  acc = acc + cp(s)
        \\  acc = acc + cp(s, i % 8 + 1)
        \\  acc = acc + cp(s, -3)
        \\  acc = acc + cp(s, 2, 4)
        \\end
        \\print(acc)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var t0_out: [64]u8 = undefined;
    var t0_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        t0_len = sink.buffered().len;
        @memcpy(t0_out[0..t0_len], sink.buffered());
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(t0_out[0..t0_len], sink.buffered());
    try testing.expect(vm.trace.entries > 0);

    // Find the committed loop trace and pin the four operand shapes.
    var found = false;
    for (vm.trace.registry.cache.items) |t| {
        var n_scp: usize = 0;
        var shared_konst_one = false; // 1-arg: b == aux → konst 1
        var shared_runtime = false; // 2-arg runtime i: b == aux, NOT a konst
        var distinct = false; // 3-arg: b != aux
        for (t.code.instrs) |ins| {
            if (ins.op != .scp) continue;
            n_scp += 1;
            if (ins.b == @as(u16, @intCast(ins.aux))) {
                const opnd = t.code.instrs[ins.b];
                if (opnd.op == .konst) {
                    if (t.code.consts[@intCast(opnd.aux)].payload.bits == Value.int(1).payload.bits)
                        shared_konst_one = true;
                } else {
                    shared_runtime = true;
                }
            } else {
                distinct = true;
            }
        }
        if (n_scp == 0) continue;
        found = true;
        try testing.expectEqual(@as(usize, 4), n_scp);
        try testing.expect(shared_konst_one);
        try testing.expect(shared_runtime);
        try testing.expect(distinct);
        // A read-only op class: nothing here allocates, so no budget guard.
        try testing.expectEqual(@as(u32, 0), t.code.alloc_bound);
        try testing.expect(!t.code.requires_unicode_pin);
    }
    try testing.expect(found);
}

test "doc 26: empty-range scp side-exits with deopt-STATE parity — nil-consuming and raising continuations" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    // (a) Nil-consuming continuation, with an ALLOCATION earlier in the same
    // iteration (review M6): when i walks past #s the trace side-exits at the
    // scp; tier-0 replays the PARTIAL iteration — re-running the `sub` as an
    // intern hit — and takes the else branch. Output AND the final heap
    // schedule must match tier-0 exactly (the id-stream claim).
    {
        const source =
            \\local cp = string.codepoint
            \\local sub = string.sub
            \\local s = "héllo"
            \\local acc = 0
            \\for i = 1, 12 do
            \\  local t = sub(s, 1, 2)
            \\  local c = cp(s, i)
            \\  if c then acc = acc + c + #t else acc = acc + 1 end
            \\end
            \\print(acc)
        ;
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();

        var t0_out: [64]u8 = undefined;
        var t0_len: usize = 0;
        var t0_objs: usize = 0;
        var t0_next_id: u64 = 0;
        {
            var vm = try Vm.init(gpa);
            defer vm.deinit();
            var buf: [64]u8 = undefined;
            var sink = io.Writer.fixed(&buf);
            vm.out = &sink;
            var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
            defer chunk.deinit();
            try testing.expect(!diags.hasErrors());
            _ = try vm.run(chunk.proto);
            t0_len = sink.buffered().len;
            @memcpy(t0_out[0..t0_len], sink.buffered());
            t0_objs = vm.heap.object_count;
            t0_next_id = vm.heap.next_obj_id;
        }

        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.optimize = true;
        vm.trace.config.hotloop = 4;
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        try testing.expectEqualStrings(t0_out[0..t0_len], sink.buffered());
        try testing.expectEqual(t0_objs, vm.heap.object_count);
        try testing.expectEqual(t0_next_id, vm.heap.next_obj_id);
        try testing.expect(vm.trace.entries > 0);
    }

    // (b) RAISING continuation: `acc + nil` after the nil-producing call. The
    // traced run must raise the SAME error tier-0 raises (side-exit → tier-0
    // replay → arith raise), with nothing printed in either mode.
    {
        const source =
            \\local cp = string.codepoint
            \\local s = "héllo"
            \\local acc = 0
            \\for i = 1, 12 do
            \\  acc = acc + cp(s, i)
            \\end
            \\print(acc)
        ;
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();

        var t0_err: ?anyerror = null;
        {
            var vm = try Vm.init(gpa);
            defer vm.deinit();
            var buf: [64]u8 = undefined;
            var sink = io.Writer.fixed(&buf);
            vm.out = &sink;
            var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
            defer chunk.deinit();
            try testing.expect(!diags.hasErrors());
            _ = vm.run(chunk.proto) catch |e| {
                t0_err = e;
            };
            try testing.expect(t0_err != null);
            try testing.expectEqual(@as(usize, 0), sink.buffered().len);
        }

        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.optimize = true;
        vm.trace.config.hotloop = 4;
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        var traced_err: ?anyerror = null;
        _ = vm.run(chunk.proto) catch |e| {
            traced_err = e;
        };
        try testing.expectEqual(t0_err, traced_err);
        try testing.expectEqual(@as(usize, 0), sink.buffered().len);
        // The raise came through the traced path, not a tier-0-only run.
        try testing.expect(vm.trace.entries > 0);
    }
}

test "doc 26: `.pure3` contract — dead scp DCE'd, identical scps never CSE'd, compaction remaps scp.aux, budget untouched" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    // The ssub-test vehicle, retargeted at `.pure3`: the CSE'd second mul
    // SHIFTS the ref space (so the aux assertions below exercise a genuinely
    // remapped stream); the two identical LIVE scps must both survive (CSE is
    // deliberately fail-closed for `.pure3` in v1 even though the key covers
    // aux — review M4); the UNUSED third scp is dead and DCE (admitted) must
    // remove it.
    const source =
        \\local cp = string.codepoint
        \\local base = "abcdefgh"
        \\local acc = 0
        \\for i = 1, 50 do
        \\  acc = acc + i * 7 + i * 7
        \\  local x = cp(base, 2, 5)
        \\  local y = cp(base, 2, 5)
        \\  local dead = cp(base, 1, 1)
        \\  acc = acc + x + y
        \\end
        \\print(acc)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    vm.trace.config.enabled = true;
    vm.trace.config.execute = false; // inspect the committed, optimized trace
    vm.trace.config.optimize = true;
    vm.trace.config.hotloop = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;

    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    // 14 x (1+..+50) + 50 x (98 + 98) = 17850 + 9800.
    try testing.expectEqualStrings("27650\n", sink.buffered());

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var n_scp: usize = 0;
    var n_guard_gc: usize = 0;
    var muls: usize = 0;
    for (t.code.instrs) |ins| {
        switch (ins.op) {
            .scp => {
                n_scp += 1;
                // Every surviving scp is a LIVE cp(base, 2, 5): its aux (the
                // end-index ref) must resolve to konst 5 through the
                // compacted ref space. The dead cp(base, 1, 1)'s konst-1 aux
                // never appears — if the dead scp survived DCE, this
                // expectation fails on its aux.
                const jref = t.code.instrs[@intCast(ins.aux)];
                try testing.expectEqual(trace.IrOp.konst, jref.op);
                try testing.expectEqual(Value.int(5).payload.bits, t.code.consts[@intCast(jref.aux)].payload.bits);
            },
            .guard_gc => n_guard_gc += 1,
            .mul => muls += 1,
            else => {},
        }
    }
    // Both identical live scps survive; the dead one is gone.
    try testing.expectEqual(@as(usize, 2), n_scp);
    // CSE really ran (the second `i * 7` merged) — the refs genuinely shifted.
    try testing.expectEqual(@as(usize, 1), muls);
    // scp never inflates the budget: a case-op-free scp trace has NO
    // allocation bound and NO guard_gc at all — and needs no pin.
    try testing.expectEqual(@as(u32, 0), t.code.alloc_bound);
    try testing.expectEqual(@as(usize, 0), n_guard_gc);
    try testing.expect(!t.code.requires_unicode_pin);
}

test "doc 26: recorder fail-closed matrix — float index, multi-result codepoint, non-string arg" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    // (a) A FLOAT index: tier-0's optIntArg coerces 2.0 → 2, but the recorder
    // is int-only (the coercion stays tier-0-owned) — the recording aborts
    // and NO trace with an scp is ever cached. Tier-0 semantics (the coerced
    // read) are preserved bit-for-bit.
    // (b) Multi-result: `local a, b = cp(s, 1, 2)` wants TWO results — that
    // routes to the multi native (a host barrier), never to recBSCodepoint's
    // single-result shape.
    const source =
        \\local cp = string.codepoint
        \\local s = "héllo"
        \\local acc = 0
        \\for i = 1, 60 do
        \\  acc = acc + cp(s, 2.0)
        \\end
        \\local m = 0
        \\for i = 1, 60 do
        \\  local a, b = cp(s, 1, 2)
        \\  m = m + a + b
        \\end
        \\print(acc, m)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var t0_out: [64]u8 = undefined;
    var t0_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        t0_len = sink.buffered().len;
        @memcpy(t0_out[0..t0_len], sink.buffered());
    }

    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.optimize = true;
        vm.trace.config.hotloop = 4;
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        try testing.expectEqualStrings(t0_out[0..t0_len], sink.buffered());
        // Fail closed: whatever committed (or nothing did), no scp anywhere.
        for (vm.trace.registry.cache.items) |t| {
            for (t.code.instrs) |ins| try testing.expect(ins.op != .scp);
        }
        try testing.expect(!vm.trace.isRecording());
    }

    // (c) A NON-STRING argument raises in tier-0 (mahina never coerces case
    // ops); mid-loop that raise unwinds through an armed recording (D1a
    // territory) — the traced run must raise the identical error with the
    // identical partial output, and cache no supper.
    {
        const source_c =
            \\local upper = string.upper
            \\local acc = 0
            \\for i = 1, 60 do
            \\  local arg = "x"
            \\  if i >= 30 then arg = true end
            \\  acc = acc + #upper(arg)
            \\end
            \\print(acc)
        ;
        var diags_c = diag.Diagnostics.init(gpa);
        defer diags_c.deinit();
        var tree_c = try parser.parse(gpa, source_c, &diags_c);
        defer tree_c.deinit();

        var t0_err: ?anyerror = null;
        {
            var vm = try Vm.init(gpa);
            defer vm.deinit();
            var buf: [64]u8 = undefined;
            var sink = io.Writer.fixed(&buf);
            vm.out = &sink;
            var chunk = try compiler.compile(gpa, vm.heap, source_c, tree_c.root, &diags_c);
            defer chunk.deinit();
            try testing.expect(!diags_c.hasErrors());
            _ = vm.run(chunk.proto) catch |e| {
                t0_err = e;
            };
            try testing.expect(t0_err != null);
        }

        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.optimize = true;
        vm.trace.config.hotloop = 4;
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source_c, tree_c.root, &diags_c);
        defer chunk.deinit();
        try testing.expect(!diags_c.hasErrors());
        var traced_err: ?anyerror = null;
        _ = vm.run(chunk.proto) catch |e| {
            traced_err = e;
        };
        try testing.expectEqual(t0_err, traced_err);
        try testing.expect(!vm.trace.isRecording());
    }
}

// ---------------------------------------------------------------------------
// Doc 27 — MULTRET nested-call recording ("multinest"). The compiler encodes
// `f(g(x))` as an adjacent dynamic-multret pair (inner call `c=all_results`
// producer, outer call `b=all_results` consumer) and `return f(...)` as the
// `ret b=all_results` sibling; the recorder resolves both against its
// one-instruction multret shadow instead of aborting `.cross_frame`.
// ---------------------------------------------------------------------------

/// Doc 27 harness: full 10-leg parity via `expectProgram`, PLUS one dedicated
/// non-stress record+execute leg asserting the loop actually committed and
/// entered a trace. The arc's regression risk is a silent fallback to tier-0
/// (recording aborts, output stays right) — parity alone cannot see it, so
/// every shape that must RECORD pins `entries > 0` here.
fn expectRecordedProgram(source: [:0]const u8, expected: []const u8) !void {
    try expectProgram(source, expected);
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try util.runExecForTrace(&vm, gpa, source, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings(expected, sink.buffered());
    try testing.expect(vm.trace.entries > 0);
}

test "doc 27: nested lower(upper(s)) records, runs NATIVELY, chains provenance, and replays byte-identically" {
    // The arc's flagship: the exact shape that aborted `.cross_frame` before
    // doc 27 — a composed builtin call in last-arg position — through the full
    // pipeline (record → tropt → native) under effect RECORDING. Asserts
    // (a) byte parity with tier-0, (b) a real native entry, (c) the committed
    // trace contains `slower` consuming `supper`'s ref DIRECTLY with no
    // intervening `guard_string` (the doc-26 `isProvenStringRef` chain finally
    // firing on the nested form), (d) the D1 unicode pin invariant holds with
    // exactly ONE logged effect, and (e) a replay of that log reproduces the
    // output byte-identically.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local upper = string.upper
        \\local lower = string.lower
        \\local base = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 200 do
        \\  acc = acc + #lower(upper(base)) + i
        \\end
        \\print(acc)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var t0_out: [64]u8 = undefined;
    var t0_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        t0_len = sink.buffered().len;
        @memcpy(t0_out[0..t0_len], sink.buffered());
        try testing.expectEqualStrings("21900\n", t0_out[0..t0_len]);
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotloop = 4;
    vm.effect_mode = .record;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(t0_out[0..t0_len], sink.buffered());
    try testing.expect(vm.trace.entries > 0);
    if (@import("nativegen.zig").is_x64_linux)
        try testing.expect(vm.trace.native_entries > 0);
    try testing.expect(vm.unicode_version_pinned);
    try testing.expectEqual(@as(usize, 1), vm.effect_log.entries.items.len);
    try testing.expectEqual(interp.EffectKind.unicode_version, vm.effect_log.entries.items[0].kind);

    // Committed-trace shape: `slower` consumes `supper`'s ref directly, and no
    // `guard_string` re-checks the proven producer result in between.
    var found = false;
    for (vm.trace.registry.cache.items) |t| {
        var supper_ref: ?i64 = null;
        var chained = false;
        for (t.code.instrs, 0..) |ins, idx| {
            switch (ins.op) {
                .supper => supper_ref = @intCast(idx),
                .slower => if (supper_ref != null and ins.a == supper_ref.?) {
                    chained = true;
                },
                .guard_string => if (supper_ref != null) {
                    try testing.expect(ins.a != supper_ref.?);
                },
                else => {},
            }
        }
        if (supper_ref != null) {
            found = true;
            try testing.expect(chained);
        }
    }
    try testing.expect(found);

    // Replay the one-entry log: fresh epoch, traces re-record during replay,
    // output byte-identical, exactly the one logged effect consumed.
    vm.effect_mode = .replay;
    vm.effect_cursor = 0;
    vm.unicode_version_pinned = false;
    var rep_buf: [64]u8 = undefined;
    var rep_sink = io.Writer.fixed(&rep_buf);
    vm.out = &rep_sink;
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(t0_out[0..t0_len], rep_sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.effect_cursor);
}

test "doc 27: depth-3 builtin chain u(l(u(s))) records — no depth anywhere in the mechanism" {
    // The middle call is consumer AND producer at once (§3b: both sentinel
    // flags must be captured before the effective-instr rewrite).
    try expectRecordedProgram(
        \\local u = string.upper
        \\local l = string.lower
        \\local base = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + #u(l(u(base))) + i end
        \\print(acc)
    ,
        "5950\n",
    );
}

test "doc 27: mixed args — trailing producer after a fixed prefix resolves the full arity" {
    // `sub(base, 2, len(up(base)))`: the inner producer sits at `a_outer+3`,
    // so the consumer must resolve nargs = 3, not the depth-1 single-arg case.
    // A wrong resolution either aborts (entries == 0, caught by the harness)
    // or mis-slices (output diverges).
    try expectRecordedProgram(
        \\local sub = string.sub
        \\local len = string.len
        \\local up = string.upper
        \\local base = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 100 do
        \\  local piece = sub(base, 2, len(up(base)))
        \\  acc = acc + #piece + i
        \\end
        \\print(acc)
    ,
        "5850\n",
    );
}

test "doc 27: closure consumer — an inlined Lua callee takes a builtin producer's dynamic window (D3)" {
    try expectRecordedProgram(
        \\local up = string.upper
        \\local function count(s) return #s + 1 end
        \\local base = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + count(up(base)) + i end
        \\print(acc)
    ,
        "6050\n",
    );
}

test "doc 27: closure producer — an inlined callee's fixed ret feeds a builtin's dynamic window (D4)" {
    try expectRecordedProgram(
        \\local up = string.upper
        \\local function id(x) return x end
        \\local base = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + #up(id(base)) + i end
        \\print(acc)
    ,
        "5950\n",
    );
}

test "doc 27: D1+D2+D4+D5 composed — up(ap(low, base)) chains the shadow across a frame boundary" {
    // Inside `ap`, `return f(x)` is a builtin producer (D1) into a `ret
    // b=all_results` consumer (D5); the caller wanted a dynamic window, so
    // `recReturn` re-exports the shadow in caller frame-space (D4) for the
    // outer `up` consumer (D2). The builtin callee arrives as a PARAM (an
    // upvalue read inside an inlined callee would hit the pre-existing U0
    // barrier and mask the multret path).
    try expectRecordedProgram(
        \\local up = string.upper
        \\local low = string.lower
        \\local function ap(f, x) return f(x) end
        \\local base = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + #up(ap(low, base)) + i end
        \\print(acc)
    ,
        "5950\n",
    );
}

test "doc 27: return prefixes — `return prefix, g()` counts prefix + produced (zero/one/multi legs)" {
    // codex #7: exactly where an off-by-prefix or D4 frame-space error changes
    // VALUES silently. `two` = prefix + builtin producer (produced 2 into
    // want 2); `pz` = prefix + zero-returning closure (produced 1, want 2 →
    // nil-fill pinned by the `d == nil` branch); `pm` = prefix + two-value
    // closure (produced 3 into want 3). All callees are param-clean (no
    // upvalue reads inside inlined callees — U0 would mask the shapes).
    try expectRecordedProgram(
        \\local up = string.upper
        \\local base = "héLlo Αβγ"
        \\local function two(f, x) return #x, f(x) end
        \\local function zero() end
        \\local function pz(z, x) return #x, z() end
        \\local function multi() return 10, 20 end
        \\local function pm(m, x) return #x, m() end
        \\local acc = 0
        \\for i = 1, 100 do
        \\  local a, b = two(up, base)
        \\  acc = acc + a + #b
        \\  local c, d = pz(zero, base)
        \\  acc = acc + c + (d == nil and 5 or 0)
        \\  local e, f, g = pm(multi, base)
        \\  acc = acc + e + f + g
        \\end
        \\print(acc)
    ,
        "7100\n",
    );
}

test "doc 27: method-call consumer — obj:m(prefix, g()) stays byte-identical in every leg" {
    // codex #8: `compileMethodArgs` puts the implicit `self` before the dynamic
    // tail. The method lookup itself is not yet recordable (`get_index` NYI
    // aborts the recording), so this is a parity pin on the compiled multret
    // shape, not a recording assertion — when method calls become recordable,
    // wrap this in `expectRecordedProgram` to inherit the stronger check.
    try expectProgram(
        \\local len = string.len
        \\local obj = {}
        \\function obj.m(self, p, q) return p + q end
        \\local base = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + obj:m(2, len(base)) end
        \\print(acc)
    ,
        "1100\n",
    );
}

test "doc 27: select('#', g()) — the resolved arity IS the folded result (off-by-one is a wrong value)" {
    // codex #9: the effective `b` is semantically load-bearing. `select('#',
    // up(base))` resolves b = 2 and folds konst 1; any resolution error
    // changes the printed sum, not just trace shape.
    try expectRecordedProgram(
        \\local up = string.upper
        \\local base = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + select('#', up(base)) + i end
        \\print(acc)
    ,
        "5150\n",
    );
}

test "doc 27: rawset as producer — effective c=1 defines the result slot before the shadow publishes" {
    // codex #10: rawset's arm result write is conditional on `c == 1`; under
    // producer `c = all_results` the rewrite must still define slot `a` (the
    // consumer reads it as its argument). `rawget(t, 1)` pins the store
    // actually landed each iteration.
    try expectRecordedProgram(
        \\local t = {0}
        \\local acc = 0
        \\for i = 1, 100 do
        \\  acc = acc + select('#', rawset(t, 1, i)) + rawget(t, 1)
        \\end
        \\print(acc)
    ,
        "5150\n",
    );
}

test "doc 27: zero-produced — f(g()) with a void closure resolves nargs = 0 and keeps recording" {
    try expectRecordedProgram(
        \\local function seven() return 7 end
        \\local function zero() end
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + seven(zero()) + i end
        \\print(acc)
    ,
        "5750\n",
    );
}

test "doc 27: fail-closed — multi-result codepoint producer and vararg spread abort with parity" {
    // (a) `cp(s, 1, 3)` can produce ≠1 values: excluded from the D1 whitelist,
    // recording aborts `.cross_frame` (verified via --dump-aborts), output
    // identical in every leg.
    try expectProgram(
        \\local cp = string.codepoint
        \\local base = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + (type(cp(base, 1, 3)) == "number" and 1 or 0) + i end
        \\print(acc)
    ,
        "5150\n",
    );
    // (b) `f(...)` — a vararg spread producer never sets the shadow (the
    // vararg callee aborts recording first); parity across all legs.
    try expectProgram(
        \\local function fix(a, b, c) return (a or 0) + (b or 0) + (c or 0) end
        \\local function sp(...) return fix(...) end
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + sp(1, 2, i) end
        \\print(acc)
    ,
        "5350\n",
    );
}

test "doc 27 §3a: the multret shadow never survives reset or an abort" {
    // Lifetime regression (codex MUST-FIX): a `maxrecord` abort fires in
    // `recordInstr` BEFORE `recordOne`'s stash-and-clear, so without explicit
    // clearing a stale shadow could leak into the NEXT recording and bake a
    // garbage count. Two legs:
    //
    // (1) reset is the soundness boundary: a planted shadow is gone after
    //     `Recorder.reset`.
    // (2) a real recording killed by `maxrecord` (which repeatedly aborts
    //     mid-body across the run, wherever the budget lands — including
    //     between a producer and its consumer) leaves no shadow behind, and
    //     the program's output is unperturbed.
    const gpa = testing.allocator;
    {
        const parser = @import("parser.zig");
        const diag = @import("diag.zig");
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        const source = "print(1)";
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        vm.trace.rec.multret_top = 7; // plant a stale shadow
        try vm.trace.startRecordingForTest(gpa, .{ .proto = chunk.proto, .pc = 0, .proto_id = chunk.proto.id }, 4);
        try testing.expectEqual(@as(?u32, null), vm.trace.rec.multret_top);
    }
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.hotloop = 4;
        vm.trace.config.maxrecord = 8; // kill every recording almost immediately
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        try util.compileRun(gpa, &vm,
            \\local up = string.upper
            \\local low = string.lower
            \\local base = "héLlo Αβγ"
            \\local acc = 0
            \\for i = 1, 100 do acc = acc + #low(up(base)) + i end
            \\print(acc)
        );
        try testing.expectEqualStrings("5950\n", sink.buffered());
        try testing.expectEqual(@as(?u32, null), vm.trace.rec.multret_top);
    }
}

test "doc 27: deopt through the pair — side exits replay the whole iteration, reg_top set by tier-0 itself" {
    // §5: no exit ever resumes tier-0 between producer and consumer — the
    // deopt iteration re-runs from the loop header, re-executing the producer
    // in tier-0 (which sets `reg_top`) before the consumer needs it. The
    // `i % 30` branch guard fails three times mid-run; every leg must print
    // the same bytes.
    try expectRecordedProgram(
        \\local up = string.upper
        \\local low = string.lower
        \\local s = "héLlo Αβγ"
        \\local acc = 0
        \\for i = 1, 100 do
        \\  acc = acc + #low(up(s))
        \\  if i % 30 == 0 then acc = acc + 1000 end
        \\end
        \\print(acc)
    ,
        "3900\n",
    );
}

// ---------------------------------------------------------------------------
// MAX_TRACE_INPUTS (trace.zig) — the synthetic-entry-input budget for
// upvalue/global/hash_cell snapshots. Measured free through N=64 (flat jit
// cost, upvalue-vs-anchor-local control identical within noise; see
// CURRENT_TASK LATEST-94), so the constant is 64: a pure-policy backstop, not
// a tuning knob. These two tests pin both sides of the boundary.
// ---------------------------------------------------------------------------

test "input cap: 12 distinct upvalue inputs record — the old cap of 8 silently killed this shape" {
    // Before the 8→64 raise, the 9th `get_upval` at the anchor aborted
    // `.input_cap` (then still tagged `.too_deep`) and this loop fell back to
    // tier-0 forever with byte-perfect
    // output — exactly the silent regression `expectRecordedProgram` exists to
    // catch. 12 * (50*51/2) + (1+..+12) * 50 = 19200.
    try expectRecordedProgram(
        \\local f1 = function(x) return x + 1 end
        \\local f2 = function(x) return x + 2 end
        \\local f3 = function(x) return x + 3 end
        \\local f4 = function(x) return x + 4 end
        \\local f5 = function(x) return x + 5 end
        \\local f6 = function(x) return x + 6 end
        \\local f7 = function(x) return x + 7 end
        \\local f8 = function(x) return x + 8 end
        \\local f9 = function(x) return x + 9 end
        \\local f10 = function(x) return x + 10 end
        \\local f11 = function(x) return x + 11 end
        \\local f12 = function(x) return x + 12 end
        \\local function run()
        \\  local acc = 0
        \\  for i = 1, 50 do
        \\    acc = acc + f1(i) + f2(i) + f3(i) + f4(i) + f5(i) + f6(i)
        \\    acc = acc + f7(i) + f8(i) + f9(i) + f10(i) + f11(i) + f12(i)
        \\  end
        \\  return acc
        \\end
        \\print(run())
    ,
        "19200\n",
    );
}

test "input cap: 70 distinct upvalue inputs exceed the cap of 64 — fail-closed with parity, zero entries" {
    // The over-budget side: input #65 must abort `.input_cap` cleanly (never a
    // partial trace or wrong values), so the loop runs tier-0 with identical
    // output and NOTHING commits. 70 callees are comptime-generated.
    // 70 * (60*61/2) + (1+..+70) * 60 = 277200.
    const source: [:0]const u8 = comptime blk: {
        var s: [:0]const u8 = "";
        for (1..71) |k| {
            s = s ++ std.fmt.comptimePrint("local f{d} = function(x) return x + {d} end\n", .{ k, k });
        }
        s = s ++ "local function run()\n  local acc = 0\n  for i = 1, 60 do\n    acc = acc";
        for (1..71) |k| {
            s = s ++ std.fmt.comptimePrint(" + f{d}(i)", .{k});
        }
        s = s ++ "\n  end\n  return acc\nend\nprint(run())";
        break :blk s;
    };
    try expectProgram(source, "277200\n");
    // Dedicated record-attempt leg: recording runs (hotloop=4), every attempt
    // aborts at the 65th input, and no trace is ever entered. The abort table
    // must NAME the limit — `.input_cap`, not the once-overloaded `.too_deep`
    // that forced the LATEST-94 guesswork.
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.record_aborts = true;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try util.runExecForTrace(&vm, gpa, source, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("277200\n", sink.buffered());
    try testing.expect(vm.trace.entries == 0);
    var saw_input_cap = false;
    for (vm.trace.abort_log.items) |r| {
        try testing.expect(r.reason != .too_deep); // nothing here nests deeply
        if (r.reason == .input_cap) saw_input_cap = true;
    }
    try testing.expect(saw_input_cap);
}

test "input cap: writeTrace header reports the synthetic-input count against the budget" {
    // `--dump-traces` renders `inputs=N/cap` on every trace header so a dump
    // answers "how close to the input budget?" directly — the LATEST-94
    // misdiagnosis (str_manip read as cap-blocked while its main trace used
    // 7 of 8) happened because nothing printed this number. Two upvalues read
    // at the anchor (`up`, `base`) must show as exactly 2.
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local up = string.upper
        \\local base = "abc"
        \\local function run()
        \\  local acc = 0
        \\  for i = 1, 50 do acc = acc + #up(base) end
        \\  return acc
        \\end
        \\print(run())
    , true);
    defer chunk.deinit();
    var buf: [16384]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    try testing.expect(std.mem.indexOf(u8, text, "  inputs=2/") != null);
}

test "chunk rooting: a host-compiled retained chunk survives GC before it runs" {
    // docs/design/03 §"Chunk-constant rooting" — the regression. A host compiles chunk
    // B (whose distinctive literal is a `load_const`), retains it, runs chunk A (which
    // GCs at every safepoint under stress), then runs B. WITHOUT `retainChunk`, B's
    // "compdeferlit" is swept during A's run (B has no closure yet → its constants are
    // unrooted) and B's `load_const` dangles. WITH it, the retain roots B's whole tree
    // so the literal survives and B prints it. (Negative control: removing the
    // `retained_chunks` loop in `forEachRootHeader` reddens/UAFs this.)
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();

    const src_a: [:0]const u8 = "for i = 1, 3000 do local junk = {} end\n";
    const src_b: [:0]const u8 = "print(\"compdeferlit\")\n";

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.heap.setGcStress(true); // sweep at every safepoint during A's run

    // Compile B first (interns "compdeferlit"), then A. Neither is run yet.
    var tb = try parser.parse(gpa, src_b, &diags);
    defer tb.deinit();
    var cb = try compiler.compile(gpa, vm.heap, src_b, tb.root, &diags);
    defer cb.deinit();
    var ta = try parser.parse(gpa, src_a, &diags);
    defer ta.deinit();
    var ca = try compiler.compile(gpa, vm.heap, src_a, ta.root, &diags);
    defer ca.deinit();
    try testing.expect(!diags.hasErrors());

    try vm.retainChunk(cb.proto); // keep B alive across A's GC-heavy run — the fix

    var sink_a: [16]u8 = undefined;
    var wa = io.Writer.fixed(&sink_a);
    vm.out = &wa;
    _ = try vm.run(ca.proto); // GCs repeatedly; "compdeferlit" rooted only by the retain

    var sink_b: [32]u8 = undefined;
    var wb = io.Writer.fixed(&sink_b);
    vm.out = &wb;
    _ = try vm.run(cb.proto); // B's `load_const` must still resolve
    vm.releaseChunk(cb.proto);

    try testing.expectEqualStrings("compdeferlit\n", wb.buffered());
}

test "chunk rooting: releaseChunk unroots a retained chunk's constants" {
    // Retain roots the constants (survive a stress GC); release unroots them (swept by
    // the next stress GC). B is never run, so its only reference is the retain.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();

    const src_b: [:0]const u8 = "print(\"releaselit\")\n"; // never run; literal is a constant
    const src_c: [:0]const u8 = "for i = 1, 100 do local j = {} end\n"; // GC driver

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.heap.setGcStress(true);
    var sink: [16]u8 = undefined;
    var w = io.Writer.fixed(&sink);
    vm.out = &w;

    var tb = try parser.parse(gpa, src_b, &diags);
    defer tb.deinit();
    var cb = try compiler.compile(gpa, vm.heap, src_b, tb.root, &diags);
    defer cb.deinit();
    var tc = try parser.parse(gpa, src_c, &diags);
    defer tc.deinit();
    var cc = try compiler.compile(gpa, vm.heap, src_c, tc.root, &diags);
    defer cc.deinit();
    try testing.expect(!diags.hasErrors());

    try vm.retainChunk(cb.proto);
    _ = try vm.run(cc.proto); // stress GC — "releaselit" rooted by the retain
    try testing.expect(vm.heap.internedLookup("releaselit") != null);

    vm.releaseChunk(cb.proto);
    _ = try vm.run(cc.proto); // stress GC — now unrooted
    try testing.expect(vm.heap.internedLookup("releaselit") == null);
}

test "chunk rooting: appendLoadedChunk pins constants (survive GC without per-cycle rooting)" {
    // `loaded_chunks` constants are immortal via the pin set in
    // `appendLoadedChunk` — NOT via the `.gc` root walk, which skips the
    // loaded list entirely (re-walking every loaded tree each cycle made GC
    // O(all chunks ever loaded)). Three assertions: the pin bit is set, the
    // literal survives a stress GC even though the chunk never ran and nothing
    // else references it, and the `.gc` walk really does not enumerate it
    // (while the `.snapshot` walk still does — restore needs the ids).
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();

    const src_b: [:0]const u8 = "print(\"pinnedlit\")\n"; // never run
    const src_c: [:0]const u8 = "for i = 1, 100 do local j = {} end\n"; // GC driver

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.heap.setGcStress(true);
    var sink: [16]u8 = undefined;
    var w = io.Writer.fixed(&sink);
    vm.out = &w;

    var tb = try parser.parse(gpa, src_b, &diags);
    defer tb.deinit();
    const chunk_b = try compiler.compile(gpa, vm.heap, src_b, tb.root, &diags);
    var tc = try parser.parse(gpa, src_c, &diags);
    defer tc.deinit();
    var cc = try compiler.compile(gpa, vm.heap, src_c, tc.root, &diags);
    defer cc.deinit();
    try testing.expect(!diags.hasErrors());

    // Hand B to the VM the way load()/the C API do (VM owns chunk + source now).
    const owned: [:0]u8 = try gpa.dupeSentinel(u8, src_b, 0);
    try vm.appendLoadedChunk(.{ .chunk = chunk_b, .source = owned });

    const lit = vm.heap.internedLookup("pinnedlit") orelse return error.TestUnexpectedResult;
    try testing.expect(lit.header.flags.pinned);

    _ = try vm.run(cc.proto); // stress GC — survives via the pin alone
    try testing.expect(vm.heap.internedLookup("pinnedlit") != null);

    // The root walk must NOT enumerate the pinned constant: the pin alone keeps
    // it. (A keyframe carries it because it carries every unswept object.)
    const Counter = struct {
        target: *object.GcHeader,
        hits: usize = 0,
        fn cb(self: *@This(), h: *object.GcHeader) void {
            if (h == self.target) self.hits += 1;
        }
    };
    var gc_count: Counter = .{ .target = &lit.header };
    vm.forEachRootHeader(&gc_count, Counter.cb);
    try testing.expectEqual(@as(usize, 0), gc_count.hits);
}

test "chunk rooting: releaseChunk preserves survivor order (orderedRemove, not swapRemove)" {
    // Root-discovery order = retain order (docs/design/03), so releasing a NON-last
    // borrow must keep the survivors' relative order: releasing X from [X,Y,Z] leaves
    // [Y,Z]. A `swapRemove` would leave [Z,Y]. (Keyframes no longer depend on root
    // order — they serialize the whole heap by id, doc 61 Phase K — but the
    // retain list stays ordered so mark order stays a function of host actions.)
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();

    var vm = try Vm.init(gpa);
    defer vm.deinit();

    const sx: [:0]const u8 = "print(\"olx\")\n";
    const sy: [:0]const u8 = "print(\"oly\")\n";
    const sz: [:0]const u8 = "print(\"olz\")\n";
    var tx = try parser.parse(gpa, sx, &diags);
    defer tx.deinit();
    var cx = try compiler.compile(gpa, vm.heap, sx, tx.root, &diags);
    defer cx.deinit();
    var ty = try parser.parse(gpa, sy, &diags);
    defer ty.deinit();
    var cy = try compiler.compile(gpa, vm.heap, sy, ty.root, &diags);
    defer cy.deinit();
    var tz = try parser.parse(gpa, sz, &diags);
    defer tz.deinit();
    var cz = try compiler.compile(gpa, vm.heap, sz, tz.root, &diags);
    defer cz.deinit();
    try testing.expect(!diags.hasErrors());

    try vm.retainChunk(cx.proto);
    try vm.retainChunk(cy.proto);
    try vm.retainChunk(cz.proto);
    vm.releaseChunk(cx.proto); // remove the FIRST — the case that distinguishes the two

    try testing.expectEqual(@as(usize, 2), vm.retained_chunks.items.len);
    try testing.expectEqual(@as(*const Proto, cy.proto), vm.retained_chunks.items[0]);
    try testing.expectEqual(@as(*const Proto, cz.proto), vm.retained_chunks.items[1]);

    vm.releaseChunk(cy.proto);
    vm.releaseChunk(cz.proto);
}

test "chunk rooting: retained-chunk output is byte-identical across all 10 modes" {
    // Rooting retained chunks is a mode-invariant host action (unlike trace consts), so
    // a program that retains + runs a deferred chunk produces identical output in every
    // mode. B's literal `"alit"` is interned at B's compile (early), rooted across A's
    // GC-heavy run by the retain, and keeps an ID below the runtime-built marker.
    const gpa = testing.allocator;
    const src_a: [:0]const u8 = "for i = 1, 3000 do local junk = {} end\n";
    const src_b: [:0]const u8 =
        \\local s = 0
        \\for i = 1, 200 do s = s + i end
        \\local marker = "mar" .. "ker"
        \\print(object_id("alit") < object_id(marker))
    ;
    const H = struct {
        fn run(a: std.mem.Allocator, sa: [:0]const u8, sb: [:0]const u8, mode: TraceMode, stress: bool) ![]u8 {
            const parser = @import("parser.zig");
            const diag = @import("diag.zig");
            var diags = diag.Diagnostics.init(a);
            defer diags.deinit();
            var vm = try Vm.init(a);
            defer vm.deinit();
            vm.heap.setGcStress(stress);
            configTraceMode(&vm, mode);

            try util.installObjectId(&vm);
            var tbb = try parser.parse(a, sb, &diags);
            defer tbb.deinit();
            var cbb = try compiler.compile(a, vm.heap, sb, tbb.root, &diags);
            defer cbb.deinit();
            var taa = try parser.parse(a, sa, &diags);
            defer taa.deinit();
            var caa = try compiler.compile(a, vm.heap, sa, taa.root, &diags);
            defer caa.deinit();
            try testing.expect(!diags.hasErrors());

            try vm.retainChunk(cbb.proto);
            var dump: [16]u8 = undefined;
            var wd = io.Writer.fixed(&dump);
            vm.out = &wd;
            _ = try vm.run(caa.proto);

            var sink: [64]u8 = undefined;
            var w = io.Writer.fixed(&sink);
            vm.out = &w;
            _ = try vm.run(cbb.proto);
            vm.releaseChunk(cbb.proto);
            return a.dupe(u8, w.buffered());
        }
    };
    inline for (.{ false, true }) |stress| {
        const off = try H.run(gpa, src_a, src_b, .off, stress);
        defer gpa.free(off);
        inline for (.{ .record_only, .record_execute_noopt, .record_execute, .record_execute_native }) |mode| {
            const rec = try H.run(gpa, src_a, src_b, mode, stress);
            defer gpa.free(rec);
            try testing.expectEqualStrings(off, rec);
        }
        try testing.expectEqualStrings("true\n", off);
    }
}

test "trace toggle gates back-edge counting" {
    const gpa = testing.allocator;
    const source =
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + i end
        \\print(acc)
    ;
    // Disabled: the hotness seam is inert — no counters touched.
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var chunk = try runForTrace(&vm, gpa, source, false);
        defer chunk.deinit();
        try testing.expectEqual(@as(usize, 0), vm.trace.counters.count());
    }
    // Enabled: the loop's anchor goes hot and a trace is recorded.
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var chunk = try runForTrace(&vm, gpa, source, true);
        defer chunk.deinit();
        try testing.expect(vm.trace.counters.count() >= 1);
        // The hottest anchor crossed the hotness threshold (one back-edge per
        // iteration; one is consumed by trace close, so it lands just under 100).
        var it = vm.trace.counters.valueIterator();
        var max: u32 = 0;
        while (it.next()) |v| max = @max(max, v.*);
        try testing.expect(max >= vm.trace.config.hotloop);
        try testing.expect(max <= 100);
        // The simple counting loop is fully recordable → exactly one cached trace.
        try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    }
}

test "doc 19: a hot loop inside a load-chunk traces exactly like the static chunk" {
    // Flipped from the H-2 part 1 gate test (docs/design/19): loaded chunks now
    // trace. The identical hot loop records a trace whether it lives in the STATIC
    // main chunk or in a `load`ed chunk — safe because the chunk's proto-literal
    // konsts are rooted VM-lifetime via `loaded_chunks` in both root walks
    // (`forEachRootHeader`), so a trace konst over them is always redundant and the
    // old sole-root divergence is unreachable. Load-bearing: removing the
    // `loaded_chunks` loop from `forEachRootHeader` re-opens the H-2 hazard (see
    // the end-to-end determinism test below), while re-adding the old
    // `Proto.dynamic` arm gate reddens the dynamic half here.
    const gpa = testing.allocator;
    // STATIC: the loop is in the main chunk → records.
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var chunk = try runForTrace(&vm, gpa,
            \\local t = { victim = 1 }
            \\local s = 0
            \\for i = 1, 200 do s = s + t.victim end
            \\print(s)
        , true);
        defer chunk.deinit();
        try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    }
    // LOADED: the same loop, compiled at runtime via `load` → records identically.
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var chunk = try runForTrace(&vm, gpa,
            \\local f = load([[
            \\  local t = { victim = 1 }
            \\  local s = 0
            \\  for i = 1, 200 do s = s + t.victim end
            \\  return s
            \\]])
            \\print(f())
        , true);
        defer chunk.deinit();
        try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    }
}

test "doc 19: loaded literals retain their original intern ID after dropping the closure" {
    // The loaded chunk pins victim before marker exists. Without the pin,
    // a collection could give victim a newer ID. Check all ten legs directly.
    try util.expectProgramTuned(
        \\local f = load("local t = {victim=1} local s=0 for i=1,200 do s=s+t.victim end return s")
        \\local _ = f()
        \\f = nil
        \\local marker = "mar" .. "ker"
        \\for i = 1, 3000 do local junk = {} end
        \\local vic = "vic" .. "tim"
        \\print(object_id(vic) < object_id(marker))
    , "true\n", .{ .setup = util.installObjectId });
}

test "doc 19: a static trace inlines a loaded callee (flipped recCall gate)" {
    // Flipped from the H-2 recCall gate test (docs/design/19): a trace anchored in
    // a STATIC proto that inline-calls a `load`ed fixed-arity nested callee each
    // iteration now inlines it and commits, exactly like a static callee — the
    // callee's proto-literal konsts entering the trace const pool is safe because
    // the `loaded_chunks` root makes them redundant in both walks. The callee must
    // stay a fixed-arity NESTED function (a directly-loaded root is vararg via
    // `vararg_root = true` and aborts at `cp.is_vararg`, which would mask the
    // inline path this test pins).
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local g = load("return function(x) return x + 1 end")()
        \\local s = 0
        \\for i = 1, 300 do s = g(s) end
        \\print(s)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = false;
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 4;
    // 300 calls would also trip the doc-44 function-head anchor (hotcall=112)
    // and add a head trace of `g`'s body — this test pins the LOOP anchor's
    // cache shape, so park hot-call counting out of reach.
    vm.trace.config.hotcall = std.math.maxInt(u32);
    vm.trace.config.record_aborts = true; // populate abort_log so we can read the reason
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    // The static anchor records and commits, inlining the loaded callee.
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
}

/// Run `source` with tier-1a execution **and** exec-log recording on (small
/// `hotloop` so test loops go hot), capturing `print` output into `sink`. Returns
/// the compiled chunk so the caller can inspect `vm.trace.exec_logs` while the
/// anchor proto stays alive (free the chunk after asserting). `record` selects the
/// instrumented executor — pass false to exercise the uninstrumented path with an
/// otherwise identical config (the parity canary).
fn runForExecLog(vm: *Vm, gpa: std.mem.Allocator, source: [:0]const u8, sink: *io.Writer, record: bool) !compiler.Chunk {
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    vm.out = sink;
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.record_exec_log = record;
    vm.trace.config.hotloop = 4; // record short test loops

    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    errdefer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    return chunk;
}

test "exec log captures a hot loop's iterations and its exit ramp" {
    const gpa = testing.allocator;
    const source =
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + i end
        \\print(acc)
    ;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runForExecLog(&vm, gpa, source, &sink, true);
    defer chunk.deinit();

    // One cached trace → one exec log keyed by its stable Trace.id.
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(usize, 1), vm.trace.exec_logs.items.len);
    const log = vm.trace.exec_logs.items[0];
    try testing.expectEqual(vm.trace.registry.cache.items[0].id, log.trace_id);
    try testing.expect(!log.entries_capped);
    try testing.expect(log.entries.items.len >= 1);

    const entry = log.entries.items[0];
    // The trace spun real iterations before deopting.
    try testing.expect(entry.iterations > 0);
    // The event stream carries values, at least one surviving guard, commits, and a
    // terminal side-exit (the loop-bound guard failing is the exit ramp).
    var values: usize = 0;
    var guards: usize = 0;
    var commits: usize = 0;
    for (entry.events) |e| switch (e.kind) {
        .value => values += 1,
        .guard_pass => guards += 1,
        .commit => commits += 1,
        .exit => {},
    };
    try testing.expect(values > 0);
    try testing.expect(guards > 0);
    try testing.expect(commits > 0);
    // The last event is the exit ramp, and it names a real IR instruction.
    const last = entry.events[entry.events.len - 1];
    try testing.expectEqual(execlog.ExecEventKind.exit, last.kind);
    try testing.expect(last.ref < vm.trace.registry.cache.items[0].code.instrs.len);
    try testing.expectEqual(execlog.ExitKind.guard, entry.exit_kind);
    try testing.expectEqual(@as(u32, last.ref), entry.exit_ref);
}

test "exec-log string values are owned bytes: a sweep of the strings leaves the log serializable (doc 61 §7.1 item 7)" {
    // The traced loop loads a runtime-built heap string from a slot and guards
    // it (`value` + `guard_pass` events carrying the string). The string then
    // becomes garbage and a collection sweeps it — the trace pool no longer
    // roots it, and neither may the log. The log must still encode and
    // round-trip with the original bytes.
    const gpa = testing.allocator;
    const source =
        \\local function f(s) local n = 0 for i = 1, 40 do n = n + #s end return n end
        \\local t = 0
        \\for k = 1, 3 do t = t + f(string.format("word-%d", k)) end
        \\print(t)
    ;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runForExecLog(&vm, gpa, source, &sink, true);
    defer chunk.deinit();
    try testing.expectEqualStrings("720\n", sink.buffered());
    try testing.expect(vm.trace.exec_logs.items.len >= 1);

    // "word-1" was overwritten in its register by the later calls (the last
    // one, "word-3", still sits in main's scanned window), so it is garbage.
    vm.collect();
    try testing.expect(vm.heap.internedLookup("word-1") == null); // really swept

    const execlogser = @import("execlogser.zig");
    const bytes = try execlogser.encodeFile(gpa, vm.trace.exec_logs.items);
    defer gpa.free(bytes);
    const back = try execlogser.decodeFile(gpa, bytes);
    defer execlogser.freeLogs(gpa, back);

    var strings: usize = 0;
    var swept_seen = false;
    for (back) |log| {
        // Every surviving log joins to a live trace by id.
        try testing.expect(vm.trace.traceById(log.trace_id) != null);
        for (log.entries.items) |e| for (e.events) |ev| switch (ev.value) {
            .string => |s| {
                try testing.expect(std.mem.startsWith(u8, s, "word-"));
                swept_seen = swept_seen or std.mem.eql(u8, s, "word-1");
                strings += 1;
            },
            else => {},
        };
    }
    try testing.expect(strings > 0);
    try testing.expect(swept_seen); // the swept string's bytes survived in the log
}

test "exec logs after a retire and re-record: the retired trace's log is dropped, the new one joins by id (doc 61 §7.1 item 7)" {
    // `f`'s loop is traced over the pattern "%d+", which only the trace's
    // pool names once the call returns. `collect()` sweeps it, retiring the
    // trace and its log; the second call re-records the loop under a new
    // id over "%a+". The serialized logs must name only live traces, carry
    // no event from the retired trace, and carry the re-recorded one's.
    const gpa = testing.allocator;
    const source =
        \\local find = string.find
        \\local function f(p) local n = 0 for i = 1, 40 do if find("ab12", p) then n = n + 1 end end return n end
        \\local function g(class) return f(class .. "+") end
        \\print(g("%d"))
        \\collect()
        \\print(g("%a"))
    ;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    try util.installCollect(&vm);
    vm.trace.config.optimize = true; // the pattern pin makes "%d+" a pool constant
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runForExecLog(&vm, gpa, source, &sink, true);
    defer chunk.deinit();
    try testing.expectEqualStrings("40\n40\n", sink.buffered());
    try testing.expect(vm.trace.retired_traces >= 1);
    try testing.expect(vm.trace.registry.cache.items.len >= 1); // the re-record
    try testing.expect(vm.heap.internedLookup("%d+") == null);

    const execlogser = @import("execlogser.zig");
    const bytes = try execlogser.encodeFile(gpa, vm.trace.exec_logs.items);
    defer gpa.free(bytes);
    const back = try execlogser.decodeFile(gpa, bytes);
    defer execlogser.freeLogs(gpa, back);

    var new_pattern_seen = false;
    for (back) |log| {
        try testing.expect(vm.trace.traceById(log.trace_id) != null);
        for (log.entries.items) |e| for (e.events) |ev| switch (ev.value) {
            .string => |s| {
                try testing.expect(!std.mem.eql(u8, s, "%d+"));
                new_pattern_seen = new_pattern_seen or std.mem.eql(u8, s, "%a+");
            },
            else => {},
        };
    }
    try testing.expect(new_pattern_seen);
}

test "exec-log detail cap truncates iterations but keeps the count and exit" {
    const gpa = testing.allocator;
    const source =
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + i end
        \\print(acc)
    ;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.exec_log_max_iters = 2; // cap the spinning detail hard
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runForExecLog(&vm, gpa, source, &sink, true);
    defer chunk.deinit();

    const entry = vm.trace.exec_logs.items[0].entries.items[0];
    try testing.expect(entry.capped); // detail truncated
    // Detail truncated to <= 2 committed iterations of events…
    var commits: usize = 0;
    for (entry.events) |e| {
        if (e.kind == .commit) commits += 1;
    }
    try testing.expect(commits <= 2);
    // …but the real yield is still recorded, and the exit ramp survives the cap.
    try testing.expect(entry.iterations > 2);
    try testing.expectEqual(execlog.ExecEventKind.exit, entry.events[entry.events.len - 1].kind);
}

test "exec-log entry cap stops recording further entries" {
    const gpa = testing.allocator;
    const source =
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + i end
        \\print(acc)
    ;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.exec_log_max_entries = 0; // record nothing, just flag it
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runForExecLog(&vm, gpa, source, &sink, true);
    defer chunk.deinit();

    const log = vm.trace.exec_logs.items[0];
    try testing.expect(log.entries_capped);
    try testing.expectEqual(@as(usize, 0), log.entries.items.len);
}

test "exec-log recording is observation-only (record on/off agree)" {
    const gpa = testing.allocator;
    const source =
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + i end
        \\print(acc)
    ;
    var off_buf: [64]u8 = undefined;
    var off_sink = io.Writer.fixed(&off_buf);
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var chunk = try runForExecLog(&vm, gpa, source, &off_sink, false);
        defer chunk.deinit();
        try testing.expectEqual(@as(usize, 0), vm.trace.exec_logs.items.len);
    }
    var on_buf: [64]u8 = undefined;
    var on_sink = io.Writer.fixed(&on_buf);
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var chunk = try runForExecLog(&vm, gpa, source, &on_sink, true);
        defer chunk.deinit();
    }
    // Instrumentation must not perturb the program's observable output.
    try testing.expectEqualStrings(off_sink.buffered(), on_sink.buffered());
}

test "per-guard PC: last_exit_instr is set on zero-iteration guard failure" {
    // A loop where types change mid-run so the recorded trace fails a guard
    // on its very first execution. With hotloop=4, iteration 5 records and
    // iteration 6 executes — the `if i == 6` branch changes direction, so
    // guard_false on the eq result fails with completed=0.
    const gpa = testing.allocator;
    const source =
        \\local x = 0
        \\for i = 1, 100 do
        \\    if i == 6 then x = x + 0.5 else x = x + 1 end
        \\end
        \\print(x)
    ;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.hotguard = 1000; // prevent fingerprint-miss side traces
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runForExecLog(&vm, gpa, source, &sink, true);
    defer chunk.deinit();

    // The trace MUST have been executed and failed at a guard.
    try testing.expect(vm.trace.last_exit_instr != std.math.maxInt(u32));
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    const ei = vm.trace.last_exit_instr;
    try testing.expect(ei < t.code.instrs.len);

    // The failing instruction must be a guard.
    const failed = t.code.instrs[ei];
    try testing.expect(switch (failed.op) {
        .guard_int, .guard_float, .guard_number, .guard_true, .guard_false => true,
        else => false,
    });
    // And its aux must carry the bytecode PC where it was recorded.
    try testing.expect(failed.aux > 0);
}

test "side traces: type-changing loop records a second trace at the same anchor" {
    // When a guard in the root trace fails repeatedly (type change), a side
    // trace is recorded at the same loop header, and same-anchor chaining
    // runs the correct trace for each iteration's types.
    const gpa = testing.allocator;
    const source =
        \\local x = 0
        \\for i = 1, 20 do
        \\    if i == 6 then x = x + 0.5 else x = x + 1 end
        \\end
        \\print(x)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    try testing.expect(!diags.hasErrors());

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotguard = 3; // low threshold for test
    vm.trace.config.min_trip_entry = 0; // exercise side traces on a short test loop
    vm.trace.config.record_exec_log = true;

    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;

    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    _ = try vm.run(chunk.proto);

    // Two traces should exist at the same anchor: the root trace (int path)
    // and the side trace (float path, recorded after guard failures).
    try testing.expect(vm.trace.registry.cache.items.len >= 2);
    // Guard failures are cleared when the side trace arms, and no new
    // failures are counted once 2+ traces exist (avoids unbounded growth).
    // Output must be correct despite the type change mid-loop.
    // i=1..5: x=5 (int); i=6: x=5.5 (float); i=7..20: x=19.5.
    try testing.expectEqualStrings("19.5\n", sink.buffered());
}

test "side traces: without side traces the anchor blacklists; with them it stays live" {
    // Run the same type-changing program twice: once with a hotguard threshold
    // so high that no side trace fires (the anchor blacklists), and once with
    // a low threshold (side trace keeps the anchor alive).  Both must produce
    // correct output — side traces are a performance optimisation, not a
    // correctness requirement.
    const gpa = testing.allocator;
    const source =
        \\local x = 0
        \\for i = 1, 30 do
        \\    if i == 6 then x = x + 0.5 else x = x + 1 end
        \\end
        \\print(x)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    // --- Run 1: no side traces (hotguard > iteration count) ---
    {
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        try testing.expect(!diags.hasErrors());

        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.hotloop = 4;
        vm.trace.config.hotguard = 1000; // effectively never
        vm.trace.config.min_trip_entry = 0; // exercise entry on a short test loop
        vm.trace.config.max_penalty = 8; // blacklists after 8 zero-yield entries

        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        _ = try vm.run(chunk.proto);

        // Only the root trace exists — no side trace was ever recorded.
        try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
        // The anchor is NOT blacklisted: type fingerprinting skips the
        // trace when x becomes float instead of entering-and-failing,
        // so no penalty accumulates.
        try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
        // Output is still correct — tier-0 handles the type-changed iterations.
        // i=1..5: x=5; i=6: x=5.5; i=7..30: x = 5.5 + 24 = 29.5.
        try testing.expectEqualStrings("29.5\n", sink.buffered());
    }

    // --- Run 2: side traces enabled (hotguard = 3) ---
    {
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        try testing.expect(!diags.hasErrors());

        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.hotloop = 4;
        vm.trace.config.hotguard = 3; // fire a side trace after 3 guard failures
        vm.trace.config.min_trip_entry = 0; // exercise side traces on a short test loop
        vm.trace.config.max_penalty = 8; // (would blacklist without side traces)

        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        _ = try vm.run(chunk.proto);

        // Two traces: the root trace (int path) and the side trace (float path).
        try testing.expect(vm.trace.registry.cache.items.len >= 2);
        // The anchor is NOT blacklisted — the float side trace commits useful
        // iterations (> min_useful), clearing the penalty before it maxes out.
        try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
        // Same correct output.
        try testing.expectEqualStrings("29.5\n", sink.buffered());
    }
}

/// Disassemble a `vm`'s sole cached trace into `buf` for shape assertions. `buf`
/// is sized comfortably above any test trace. The caller must keep the trace's
/// `anchor.proto` alive (see `runForTrace`) — `writeTrace` prints `proto.name`.
fn dumpTrace(buf: []u8, vm: *Vm) ![]const u8 {
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    var w = io.Writer.fixed(buf);
    try trace.writeTrace(&w, vm.trace.registry.cache.items[0]);
    return w.buffered();
}

test "recorder: a numeric-for loop records guards + arithmetic + a loop close" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local acc = 0
        \\for i = 1, 50 do acc = acc + i end
        \\print(acc)
    , true);
    defer chunk.deinit(); // keep the proto alive: the trace's anchor points into it

    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    // Inputs are read as slot_loads; integer operands are pinned with guard_int;
    // the body `acc + i` and the for-loop increment are `add`; the iteration is
    // closed by `loop`.
    try testing.expect(std.mem.indexOf(u8, text, "slot_load") != null);
    try testing.expect(std.mem.indexOf(u8, text, "guard_int") != null);
    try testing.expect(std.mem.indexOf(u8, text, "add") != null);
    try testing.expect(std.mem.indexOf(u8, text, "guard_true") != null); // for-loop continuation
    try testing.expect(std.mem.indexOf(u8, text, "loop") != null);

    const t = vm.trace.registry.cache.items[0];
    // acc and the loop index are loop-carried, so they surface as slot-bound φs.
    var n_phi: usize = 0;
    for (t.code.instrs) |ins| {
        if (ins.op == .phi and ins.aux >= 0) n_phi += 1;
    }
    try testing.expect(n_phi >= 1);
    try testing.expect(t.code.entry_slots.len >= 1);
    // No host/cross-frame op was hit, so nothing was blacklisted.
    try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
}

test "recorder: a while loop records a truthiness guard on its condition" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local i = 1
        \\local acc = 0
        \\while i <= 50 do acc = acc + i; i = i + 1 end
        \\print(acc)
    , true);
    defer chunk.deinit(); // keep the proto alive: the trace's anchor points into it

    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    // The `i <= 50` test compiles to `le` + a conditional jump; tier-0 takes the
    // loop body, so the recorder pins the condition true (guard_true).
    try testing.expect(std.mem.indexOf(u8, text, "le") != null);
    try testing.expect(std.mem.indexOf(u8, text, "guard_true") != null);
    try testing.expect(std.mem.indexOf(u8, text, "add") != null);
    try testing.expect(std.mem.indexOf(u8, text, "loop") != null);
}

test "recorder: dead expression temporaries are dropped from the exit snapshot (task A)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `(i + 7) * (i + 7)` computes through expression-stack temporaries at slots
    // >= base+4. They are written and re-read within the iteration (never
    // slot_loaded → write-only), and dead at the loop header / after the loop, so
    // the dead-φ filter (doc 61 §5) gives them no φ.
    var chunk = try runForTrace(&vm, gpa,
        \\local acc = 0
        \\for i = 1, 50 do acc = acc + (i + 7) * (i + 7) end
        \\print(acc)
    , true);
    defer chunk.deinit(); // keep the proto alive: the trace's anchor points into it

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];

    // Recover the numeric-for base from the bytecode so the assertion does not
    // hard-code the compiler's register allocation. Control regs are base..base+3;
    // base+4 is the first temporary slot.
    var base: ?u16 = null;
    for (chunk.proto.code) |ins| {
        if (ins.op == .for_loop) {
            base = ins.a;
            break;
        }
    }
    const first_temp: usize = @as(usize, base.?) + 4;

    // Every surviving slot-bound φ is either a real local / loop control or a
    // slot the trace actually read — never a dead temporary.
    var saw_acc = false;
    for (t.code.instrs) |ins| {
        if (ins.op != .phi or ins.aux < 0) continue;
        const slot: u16 = @intCast(ins.aux);
        const was_read = std.mem.indexOfScalar(u16, t.code.entry_slots, slot) != null;
        try testing.expect(@as(usize, slot) < first_temp or was_read);
        if (slot == 0) saw_acc = true; // `acc` is the first local → slot 0
    }
    // The loop-carried accumulator is still committed.
    try testing.expect(saw_acc);
}

/// The write-only φ slots of the first cached trace: written back at the
/// close but never read by the trace at entry.
fn writeOnlyPhiSlots(t: *const trace.Trace, out: *std.ArrayList(u16), gpa: std.mem.Allocator) !void {
    for (t.code.instrs) |ins| {
        if (ins.op != .phi or ins.aux == trace_ir.PHI_INTERNAL) continue;
        const slot: u16 = @intCast(ins.aux);
        if (std.mem.indexOfScalar(u16, t.code.entry_slots, slot) == null) try out.append(gpa, slot);
    }
}

test "recorder: a while loop writes back no temporary dead at its header" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // The `i <= 50` condition computes into a write-only temporary that is
    // dead at the loop header (the only pc tier-0 resumes at after a
    // back-edge commit), so liveness drops its φ: nothing stores it every
    // iteration. (The numeric-for watermark this replaced never filtered a
    // while loop.)
    var chunk = try runForTrace(&vm, gpa,
        \\local i = 1
        \\local acc = 0
        \\while i <= 50 do acc = acc + i; i = i + 1 end
        \\print(acc)
    , true);
    defer chunk.deinit(); // keep the proto alive: the trace's anchor points into it

    var slots: std.ArrayList(u16) = .empty;
    defer slots.deinit(gpa);
    try writeOnlyPhiSlots(vm.trace.registry.cache.items[0], &slots, gpa);
    try testing.expectEqual(@as(usize, 0), slots.items.len);
}

test "recorder: an allocating loop writes back no string temporary dead at its header (doc 61 §9b)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `s` holds a fresh string every iteration (`tostring` allocates on
    // trace; `..` is not recorded) and is dead at the header, as are the
    // call's temporaries. Doc 24 D3 used to write back every slot an
    // allocating body wrote, because the collector rooted every register;
    // under masking they get no φ, as in a non-allocating loop.
    var chunk = try runForTrace(&vm, gpa,
        \\local i, n = 1, 0
        \\while i <= 50 do
        \\  local s = tostring(i)
        \\  n = n + #s
        \\  i = i + 1
        \\end
        \\print(n)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    // An ordinary allocating trace (committed, or entry replay), not a
    // precise one (which keeps every φ because it loads every slot at
    // entry).
    try testing.expect(t.code.alloc_bound > 0);
    try testing.expect(!t.code.inline_effects);
    var slots: std.ArrayList(u16) = .empty;
    defer slots.deinit(gpa);
    try writeOnlyPhiSlots(t, &slots, gpa);
    try testing.expectEqual(@as(usize, 0), slots.items.len);
}

const live_on_untaken_branch =
    \\local i, last, s = 1, 0, 0
    \\while i <= 50 do
    \\  if i == 40 then s = s + last end
    \\  last = i * 2
    \\  i = i + 1
    \\end
    \\print(s, last)
;

test "recorder: a write-only slot live at the anchor keeps its φ" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // The trace takes the `i ~= 40` direction, so it never reads `last`
    // (slot 1, locals allocate in order) and only writes it. But the other
    // direction reads it before the write, so it is live at the anchor and
    // its writeback stays.
    var chunk = try runForTrace(&vm, gpa, live_on_untaken_branch, true);
    defer chunk.deinit();

    var slots: std.ArrayList(u16) = .empty;
    defer slots.deinit(gpa);
    try writeOnlyPhiSlots(vm.trace.registry.cache.items[0], &slots, gpa);
    try testing.expect(std.mem.indexOfScalar(u16, slots.items, 1) != null);
}

test "recorder: a deopt onto a branch that reads a write-only slot sees its last write" {
    // At i == 40 the branch guard deopts to the anchor with the committed
    // registers; tier-0 then reads `last`, which must be i == 39's write.
    try expectProgram(live_on_untaken_branch, "78\t100\n");
}

test "recorder: φ liveness covers a loop-done exit's post-loop pc" {
    // `k` is dead at the inner loop's body start (`k = i` writes it first),
    // which is both the inner root's anchor and the continuation's `.link`
    // target. It is live after the inner loop, where a loop-done exit resumes
    // with the φ-written registers: the final `for_loop` test for the root,
    // and the `for_prep` first-trip test for the continuation (`n == 0`
    // skips the loop and must read the `k = 0` the continuation wrote).
    try expectProgram(
        \\local total = 0
        \\for j = 1, 400 do
        \\  local k = 0
        \\  local n = j % 7
        \\  for i = 1, n do k = i end
        \\  total = total + k * 10 + n
        \\end
        \\print(total)
    , "13178\n");
}

test "recorder: a recurring literal is interned to one const-pool entry" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `i * 7` appears twice; before konst interning that recorded two separate
    // `7` constants. runForTrace keeps the optimizer OFF, so the const pool here
    // reflects pure recording — the literal must appear exactly once.
    var chunk = try runForTrace(&vm, gpa,
        \\local acc = 0
        \\for i = 1, 50 do acc = acc + i * 7 + i * 7 end
        \\print(acc)
    , true);
    defer chunk.deinit(); // keep the proto alive: the trace's anchor points into it

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var sevens: usize = 0;
    for (t.code.consts) |c| {
        if (c.isInt() and c.asInt() == 7) sevens += 1;
    }
    try testing.expectEqual(@as(usize, 1), sevens);
}

test "konst interning lets CSE collapse a repeated subexpression end-to-end" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    const source =
        \\local acc = 0
        \\for i = 1, 50 do acc = acc + i * 7 + i * 7 end
        \\print(acc)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    // Record AND run the optimizer at commit (execute stays on tier-0 — we only
    // inspect the committed, optimized trace, not tier-1a output).
    vm.trace.config.enabled = true;
    vm.trace.config.execute = false;
    vm.trace.config.optimize = true;
    vm.trace.config.hotloop = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;

    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit(); // keep the proto alive: the trace's anchor points into it
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    // The two `i * 7` subexpressions are now identical (same slot_load ref + same
    // interned konst ref), so CSE collapses them to a single `mul`. Before konst
    // interning, CSE could not fire here and both muls survived.
    var muls: usize = 0;
    for (t.code.instrs) |ins| {
        if (ins.op == .mul) muls += 1;
    }
    try testing.expectEqual(@as(usize, 1), muls);
}

test "doc 24 c3: identical ssubs are NEVER CSE'd, and compaction remaps ssub.aux (the three-operand op)" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    // Two IDENTICAL sub calls per iteration (same string, same konst bounds),
    // preceded by the proven CSE vehicle (`i * 7 + i * 7` — the second mul
    // collapses, see the konst-interning test above), so compaction SHIFTS
    // every later ref — the ssubs' aux (the end-index ref, invisible to the
    // two-operand remap path) must be explicitly remapped or it would dangle.
    const source =
        \\local sub = string.sub
        \\local base = "abcdefgh"
        \\local acc = 0
        \\for i = 1, 50 do
        \\  acc = acc + i * 7 + i * 7
        \\  local x = sub(base, 2, 5)
        \\  local y = sub(base, 2, 5)
        \\  acc = acc + #x + #y
        \\end
        \\print(acc)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    vm.trace.config.enabled = true;
    vm.trace.config.execute = false; // inspect the committed, optimized trace
    vm.trace.config.optimize = true;
    vm.trace.config.hotloop = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;

    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    // 14 x (1+..+50) + 50 x (4 + 4) = 17850 + 400.
    try testing.expectEqualStrings("18250\n", sink.buffered());

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    // The `.alloc` class is codex #8: a repeat is a FALLIBLE op tier-0
    // performs (host scratch precedes the intern), so identical ssubs must
    // BOTH survive — CSE'ing one away would drop an allocation the id-stream
    // bound accounts for. And each aux must still resolve to the konst 5 end
    // bound after DCE shifted the ref space.
    var n_ssub: usize = 0;
    for (t.code.instrs) |ins| {
        if (ins.op != .ssub) continue;
        n_ssub += 1;
        const jref = t.code.instrs[@intCast(ins.aux)];
        try testing.expectEqual(trace.IrOp.konst, jref.op);
        try testing.expectEqual(Value.int(5).payload.bits, t.code.consts[@intCast(jref.aux)].payload.bits);
    }
    try testing.expectEqual(@as(usize, 2), n_ssub);
    try testing.expectEqual(@as(u32, 2), t.code.alloc_bound);
    // The second `i * 7` was CSE'd — proof that compaction actually ran and
    // the aux checks above exercised a genuinely REMAPPED ref space.
    var muls: usize = 0;
    for (t.code.instrs) |ins| {
        if (ins.op == .mul) muls += 1;
    }
    try testing.expectEqual(@as(usize, 1), muls);
}

test "recorder: a non-recursive fixed-arity leaf call is inlined into one trace" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local function id(x) return x end
        \\local acc = 0
        \\for i = 1, 50 do acc = acc + id(i) end
        \\print(acc)
    , true);
    defer chunk.deinit();

    // Cross-frame tracing (Phase 0): the body's `call` to a fixed-arity, non-
    // recursive Lua leaf is inlined into the trace (guard_func + seeded callee
    // slots + return mapping) rather than aborting, so the loop records exactly
    // one trace, the recording closes cleanly, and the anchor is *not*
    // blacklisted (an aborted anchor would have been record-gated — doc 31:
    // aborts land in `record_gate`, so both maps must stay empty here).
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.record_gate.count());
    try testing.expect(!vm.trace.isRecording());
}

test "recorder: a vararg call in the loop body still aborts cleanly" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local function f(...) return 1 end
        \\local acc = 0
        \\for i = 1, 50 do acc = acc + f(i) end
        \\print(acc)
    , true);
    defer chunk.deinit();

    // A vararg callee has no compile-time-fixed register window to seed, so the
    // recorder must still abort (cross_frame) — no trace cached, recording done.
    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.record_gate.count() >= 1); // doc 31: aborts gate RECORDING
    try testing.expect(!vm.trace.isRecording());
}

test "recorder: a callee reached through an upvalue records a snapshot input + guard_func" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // Cluster sub-lever 1: `inner`'s hot loop calls `A`, reached through an upvalue
    // (`get_upval`). The recorder cannot read an upvalue in the executor, so it
    // snapshots the loop-invariant callee into a synthetic slab slot *above* the
    // anchor window, emits a `slot_load` on that slot (seeded by the dispatch loop)
    // and a `guard_func` pinning the runtime callee identity, and records exactly one
    // `InputSeed` describing how to re-resolve it on entry.
    var chunk = try runForTrace(&vm, gpa,
        \\local function A(i, j) return i * 100 + j end
        \\local function inner()
        \\  local s = 0
        \\  for j = 1, 80 do s = s + A(2, j) end
        \\  return s
        \\end
        \\print(inner())
    , true);
    defer chunk.deinit(); // keep the proto alive: the trace's anchor points into it

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];

    // Exactly one synthetic input, resolved from an upvalue, slotted above the anchor.
    try testing.expectEqual(@as(usize, 1), t.code.inputs.len);
    try testing.expectEqual(trace.InputKind.upvalue, t.code.inputs[0].kind);
    try testing.expect(t.code.inputs[0].slot >= vm.trace.rec.anchor_num_registers);

    // The snapshot is read by a `slot_load` on exactly that synthetic slot, and a
    // `guard_func` pins the callee proto.
    var saw_input_load = false;
    var saw_guard_func = false;
    for (t.code.instrs) |ins| {
        if (ins.op == .slot_load and ins.aux == @as(i32, t.code.inputs[0].slot)) saw_input_load = true;
        if (ins.op == .guard_func) saw_guard_func = true;
    }
    try testing.expect(saw_input_load);
    try testing.expect(saw_guard_func);
}

test "recorder(doc53): an open upvalue over the anchor window canonicalizes to the slot — validation seed, no snapshot" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `m` is a local of the ANCHOR frame (the chunk), captured by `f` as an
    // OPEN upvalue. Recording the chunk's loop inlines `f`; the `get_upval m`
    // resolves to a cell aliasing the trace-writable window — pre-doc-53 this
    // was a hard `.aliased_input` abort (no trace at all). Now the read
    // canonicalizes to the aliased slot's SSA value: NO `.upvalue` snapshot
    // seed, ONE validation-only `.upvalue_slot_alias` seed, and the read is a
    // plain anchor-window `slot_load`.
    var chunk = try runForTrace(&vm, gpa,
        \\local m = 7
        \\local function f(j) return m + j end
        \\local s = 0
        \\for j = 1, 80 do s = s + f(j) end
        \\print(s)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];

    try testing.expectEqual(@as(usize, 1), t.code.inputs.len);
    const seed = t.code.inputs[0];
    try testing.expectEqual(trace.InputKind.upvalue_slot_alias, seed.kind);
    // `slot` is the ALIASED anchor-window slot (`m`), not a synthetic one —
    // the inversion of the snapshot tests' `>= anchor_num_registers`.
    try testing.expect(seed.slot < vm.trace.rec.anchor_num_registers);
    // The callee (`f`) is re-resolved from a real anchor slab slot at entry.
    try testing.expect(seed.callee_slot < vm.trace.rec.anchor_num_registers);
    // `source` is f's upvalue index for `m` (its only upvalue).
    try testing.expectEqual(@as(u32, 0), seed.source);

    // The canonicalized read appears as a slot_load of the aliased slot.
    var saw_alias_load = false;
    for (t.code.instrs) |ins| {
        if (ins.op == .slot_load and ins.aux == @as(i32, seed.slot)) saw_alias_load = true;
    }
    try testing.expect(saw_alias_load);
}

test "doc53: canonicalized upvalue read sees the anchor's per-iteration store, not a per-entry snapshot" {
    // The anchor rebinds the captured local EVERY iteration; the inlined
    // callee reads it through the open cell. The cell IS the slot, so the
    // read must see the current iteration's value — a per-entry snapshot
    // (the pre-doc-53 mechanism, had it not aborted) would replay the
    // entry value and diverge. sum(j=1..80 of j) = 3240.
    try expectProgram(
        \\local m = 0
        \\local function f() return m end
        \\local s = 0
        \\for j = 1, 80 do
        \\  m = j
        \\  s = s + f()
        \\end
        \\print(s)
    , "3240\n");
}

test "doc53: a same-proto closure from another live activation declines entry (slot-alias validation)" {
    // Activation 1 of `outer` records the loop trace with `h = inner1`
    // canonicalized against ITS OWN frame (`s` slot). Activation 2 (still
    // holding activation 1 live below it) runs the same loop with h = inner1
    // — a closure that passes `guard_func` (same proto) but whose cell
    // aliases activation 1's frame, NOT the executing anchor frame. The
    // `.upvalue_slot_alias` entry validation must refuse the trace so h()
    // keeps reading activation 1's s (=107): correct total is
    // 80*107 + 80*107 = 17120. An unsound entry instead reads activation 2's
    // own s (=207) in the second loop: 80*107 + 80*207 = 25120.
    try expectProgram(
        \\local function outer(g, depth)
        \\  local s = depth * 100 + 7
        \\  local function inner() return s end
        \\  local h = g or inner
        \\  local acc = 0
        \\  for j = 1, 80 do acc = acc + h() end
        \\  if depth == 1 then
        \\    return acc + outer(inner, 2)
        \\  end
        \\  return acc
        \\end
        \\print(outer(nil, 1))
    , "17120\n");
}

test "recorder: a callee reached through a global records a snapshot input + guard_func" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // The global analogue: `A` is a loop-invariant global (`get_global`, a raw
    // `globals.get`). Same snapshot+guard mechanism, but the `InputSeed.kind` is
    // `.global` and `source` indexes the constant pool (the global key).
    var chunk = try runForTrace(&vm, gpa,
        \\function A(i, j) return i * 100 + j end
        \\local s = 0
        \\for j = 1, 80 do s = s + A(2, j) end
        \\print(s)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    try testing.expectEqual(@as(usize, 1), t.code.inputs.len);
    try testing.expectEqual(trace.InputKind.global, t.code.inputs[0].kind);
    try testing.expect(t.code.inputs[0].slot >= vm.trace.rec.anchor_num_registers);

    var saw_guard_func = false;
    for (t.code.instrs) |ins| {
        if (ins.op == .guard_func) saw_guard_func = true;
    }
    try testing.expect(saw_guard_func);
}

test "recorder: a set_upval in the loop body aborts cleanly" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // Snapshotting is only sound while the upvalue cell is *stable* across the traced
    // region. A `set_upval` writes the cell, so the recorder must abort (it is NOT in
    // the record switch) — no trace cached, the anchor gated.
    var chunk = try runForTrace(&vm, gpa,
        \\local up = 0
        \\local function inner()
        \\  for j = 1, 80 do up = up + j end
        \\  return up
        \\end
        \\print(inner())
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.record_gate.count() >= 1); // doc 31: aborts gate RECORDING
    try testing.expect(!vm.trace.isRecording());
}

/// The ops of `t`'s recorded IR that doc 81 §7's global stores add.
const GlobalStoreShape = struct { hload: usize = 0, hstore: usize = 0, globals_seeds: usize = 0, global_seeds: usize = 0 };

fn globalStoreShape(t: anytype) GlobalStoreShape {
    var s: GlobalStoreShape = .{};
    for (t.code.instrs) |ins| {
        if (ins.op == .hload) s.hload += 1;
        if (ins.op == .hstore) s.hstore += 1;
    }
    for (t.code.inputs) |seed| {
        if (seed.kind == .globals) s.globals_seeds += 1;
        if (seed.kind == .global) s.global_seeds += 1;
    }
    return s;
}

test "recorder (doc 81 §7): a write-only set_global records an hstore on the FIRST attempt" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `last = j` never reads `last` in the loop, so no snapshot names it and
    // the store records straight away, rooted on one `.globals` seed.
    var chunk = try runForTrace(&vm, gpa,
        \\last = 0
        \\local s = 0
        \\for j = 1, 80 do last = j; s = s + j end
        \\print(s, last)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(u32, 0), vm.trace.record_gate.count());
    try testing.expectEqual(@as(u32, 0), vm.trace.global_mutable_memo.count());
    const s = globalStoreShape(vm.trace.registry.cache.items[0]);
    try testing.expectEqual(@as(usize, 1), s.hstore);
    try testing.expectEqual(@as(usize, 0), s.hload);
    try testing.expectEqual(@as(usize, 1), s.globals_seeds);
    try testing.expectEqual(@as(usize, 0), s.global_seeds);
}

test "recorder (doc 81 §7): an RMW (g = g + j) aborts once with the memo, then the retry records hload+hstore" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // First attempt: the read of `g` is a snapshot, so the store to `g`
    // aborts `.global_mutable` and memos the anchor. 400 iterations outlast
    // the record gate's first window, and the retry loads `g` per iteration.
    var chunk = try runForTrace(&vm, gpa,
        \\g = 0
        \\local s = 0
        \\for j = 1, 400 do g = g + j; s = s + j end
        \\print(s, g)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.record_gate.count() >= 1);
    try testing.expectEqual(@as(u32, 1), vm.trace.global_mutable_memo.count());
    const s = globalStoreShape(vm.trace.registry.cache.items[0]);
    try testing.expectEqual(@as(usize, 1), s.hload);
    try testing.expectEqual(@as(usize, 1), s.hstore);
    try testing.expectEqual(@as(usize, 1), s.globals_seeds);
    try testing.expectEqual(@as(usize, 0), s.global_seeds);
}

test "recorder (doc 81 §7): a store to one global keeps the snapshot of another" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `step` is read and never stored, `pos` is stored and never read before
    // the store: `step` stays a per-entry snapshot, and no memo is needed.
    var chunk = try runForTrace(&vm, gpa,
        \\step = 3
        \\pos = 0
        \\local p = 0
        \\for j = 1, 80 do p = p + step; pos = p end
        \\print(pos)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(u32, 0), vm.trace.global_mutable_memo.count());
    const s = globalStoreShape(vm.trace.registry.cache.items[0]);
    try testing.expectEqual(@as(usize, 1), s.global_seeds);
    try testing.expectEqual(@as(usize, 1), s.hstore);
    try testing.expectEqual(@as(usize, 0), s.hload);
}

test "recorder (doc 81 §7 / doc 45 D3): a set_global of a function value promotes to precise tset" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // Heap-valued global stores promote to precise `tset` (with write barrier)
    // instead of aborting, while still tracking `global_store_keys`.
    var chunk = try runForTrace(&vm, gpa,
        \\local function a() end
        \\cb = a
        \\local s = 0
        \\for j = 1, 80 do cb = a; s = s + j end
        \\print(s)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const ct = vm.trace.registry.cache.items[0];
    try testing.expect(ct.code.inline_effects);
    var saw_tset = false;
    for (ct.code.instrs) |ins| {
        if (ins.op == .tset) saw_tset = true;
    }
    try testing.expect(saw_tset);
}

test "recorder S1: inlined callee slots are seeded — no callee-index slot_load" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // The callee reads its parameter `x` and a non-param local `t`. S1 seeds every
    // callee slot `.def` at the `.call` (params → the arg's SSA ref, the rest →
    // konst(nil)), so when the body records, `refOf` resolves those reads to the
    // seeded SSA values and NEVER emits a `slot_load` on a callee register index
    // (slot >= the anchor frame's `num_registers`). A `slot_load` there would be an
    // out-of-window trace input reading uninitialised slab — the exact OOB S1 stops.
    var chunk = try runForTrace(&vm, gpa,
        \\local function f(x) local t = x + 1 return t * t end
        \\local acc = 0
        \\for i = 1, 50 do acc = acc + f(i) end
        \\print(acc)
    , true);
    defer chunk.deinit(); // keep the proto alive: the trace's anchor points into it

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    const anchor_window: i32 = @intCast(chunk.proto.num_registers);

    // The inlining actually happened: a guard_func pins the runtime callee identity.
    var saw_guard_func = false;
    for (t.code.instrs) |ins| {
        if (ins.op == .guard_func) saw_guard_func = true;
        // S1 invariant: no trace input (`slot_load`) reads a callee-window slot.
        if (ins.op == .slot_load) try testing.expect(ins.aux < anchor_window);
    }
    try testing.expect(saw_guard_func);
}

test "recorder S2: callee SSA slots are dropped from the loop-closing phi set" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // Callee slots are dead at the outer loop boundary (the call returns before the
    // loop closes), so `commit()`'s phi loop must cap writeback to the anchor window
    // and drop them. Every slot-bound phi (`aux >= 0`) must name a slot strictly
    // below the anchor frame's `num_registers`; a phi at a callee index would make
    // the `.loop` flush write OOB past the executor's single RegWindow.
    var chunk = try runForTrace(&vm, gpa,
        \\local function f(x) local t = x + 1 return t * t end
        \\local acc = 0
        \\for i = 1, 50 do acc = acc + f(i) end
        \\print(acc)
    , true);
    defer chunk.deinit(); // keep the proto alive: the trace's anchor points into it

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    const anchor_window: i32 = @intCast(chunk.proto.num_registers);
    for (t.code.instrs) |ins| {
        if (ins.op != .phi or ins.aux < 0) continue; // skip the PHI_INTERNAL sentinel
        try testing.expect(ins.aux < anchor_window);
    }
}

test "recorder S3: the verifier window is the anchor frame, below the reserved scratch" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // S3 pins `assertWellFormed`'s slot bound to the executor's *real* window
    // (`anchor_num_registers`), NOT the grown `reg_map.len`. This test makes that
    // bound load-bearing: it confirms the recorder physically reserved callee
    // scratch ABOVE the anchor window (so callee slots were written at reg_map
    // indices the executor never touches), while the verifier bound stayed pinned
    // to the narrow anchor window. If the two coincided the S3 assertion would be
    // vacuous; here `reg_map.len` strictly exceeds it, so pinning to the narrow
    // bound is what actually catches an OOB callee `aux`.
    var chunk = try runForTrace(&vm, gpa,
        \\local function f(x) local t = x + 1 return t * t end
        \\local acc = 0
        \\for i = 1, 50 do acc = acc + f(i) end
        \\print(acc)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    // The recorder's window bound equals the anchor (top-level main) frame's regs.
    try testing.expectEqual(chunk.proto.num_registers, vm.trace.rec.anchor_num_registers);
    // …and the reserved scratch genuinely extends past it (callee windows live here).
    try testing.expect(vm.trace.rec.reg_map.len > @as(usize, vm.trace.rec.anchor_num_registers));
}

test "recorder: maxrecord bounds trace length (overlong traces abort)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // A body that emits more than two IR instructions per iteration; with a tiny
    // budget the recording trips `too_long` and is discarded.
    vm.trace.config.maxrecord = 2;
    var chunk = try runForTrace(&vm, gpa,
        \\local acc = 0
        \\for i = 1, 50 do acc = acc + i + i + i end
        \\print(acc)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.record_gate.count() >= 1); // doc 31: aborts gate RECORDING
    try testing.expect(!vm.trace.isRecording());
}

// --- hash-field (string-keyed) tracing recorder units (doc 11, H0) ----------
// `obj.field` lowers to `get_index`/`set_index` with an interned *string* key, so
// the recorder routes it to `recHashGet`/`recHashSet` instead of the integer-array
// path. These drive real Lua source through `runForTrace` (so the key is a genuine
// `load_const` `konst`, which the const-key rule requires) and assert the recorded
// IR shape / the abort behaviour. The 8-mode byte-identical proof lives in the
// `expectProgram` tests above; these pin the *shape* the optimizer/native consume.

test "recorder (hash field): a constant-key field read records href + guard_hash + hload + type guard" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {x = 7}
        \\local s = 0
        \\for i = 1, 50 do s = s + t.x end
        \\print(s)
    , true);
    defer chunk.deinit(); // keep the proto alive: the trace's anchor points into it

    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    // The read decomposes into: guard_table(table) → href(table, "x") →
    // guard_hash(href) → hload(href) → guard_int (the field is an int, pinned so a
    // later type change side-exits). Mirrors the array aref/aload sequence.
    try testing.expect(std.mem.indexOf(u8, text, "guard_table") != null);
    try testing.expect(std.mem.indexOf(u8, text, "href") != null);
    try testing.expect(std.mem.indexOf(u8, text, "guard_hash") != null);
    try testing.expect(std.mem.indexOf(u8, text, "hload") != null);
    try testing.expect(std.mem.indexOf(u8, text, "guard_int") != null);
    // A pure field read sinks no store.
    try testing.expect(std.mem.indexOf(u8, text, "hstore") == null);
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
}

test "recorder (hash field): an RMW field store (t.n = t.n + 1) sinks the hstore below the load" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {n = 0}
        \\for i = 1, 50 do t.n = t.n + 1 end
        \\print(t.n)
    , true);
    defer chunk.deinit();

    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    // The read records an hload; the write is a read-modify-write, so its hstore is
    // deferred (C1 store-sinking) and flushed at trace close — it must appear *after*
    // the hload in the stream, never before. A store that landed inline (before the
    // loop close) would diverge on deopt-replay.
    const i_load = std.mem.indexOf(u8, text, "hload");
    const i_store = std.mem.indexOf(u8, text, "hstore");
    try testing.expect(i_load != null);
    try testing.expect(i_store != null);
    try testing.expect(i_load.? < i_store.?);
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
}

test "recorder (hash field): a float-valued field RMW records (nbody-shaped arithmetic)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local p = {x = 0.0}
        \\for i = 1, 50 do p.x = p.x + 0.5 end
        \\print(p.x)
    , true);
    defer chunk.deinit();

    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    // A float field is in scope (int/float are the two scalar-guardable types); the
    // field is pinned with guard_float, and the RMW store still sinks.
    try testing.expect(std.mem.indexOf(u8, text, "hload") != null);
    try testing.expect(std.mem.indexOf(u8, text, "guard_float") != null);
    try testing.expect(std.mem.indexOf(u8, text, "hstore") != null);
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
}

test "recorder (hash field, P1): a bool field read records hload ty=.boolean with NO consumer guard" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {b = true}
        \\local n = 0
        \\for i = 1, 50 do if t.b then n = n + 1 end end
        \\print(n)
    , true);
    defer chunk.deinit();

    // Doc 43 P1: the bool field's strict type pin IS the `hload ty=.boolean`
    // fused tag exit — both tiers side-exit at the load on a tag flip — so the
    // recorder must emit NO guard_int/guard_float on the hload ref (there is no
    // numeric guard to give a bool), and the branch's guard_true consumes the
    // bool-proven ref directly.
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var hload_ref: ?usize = null;
    for (t.code.instrs, 0..) |ins, i| {
        if (ins.op == .hload) {
            try testing.expectEqual(trace.ObsType.boolean, ins.ty);
            hload_ref = i;
        }
    }
    try testing.expect(hload_ref != null);
    var saw_guard_true = false;
    for (t.code.instrs) |ins| {
        if ((ins.op == .guard_int or ins.op == .guard_float or ins.op == .guard_number) and
            ins.a == @as(trace.Ref, @intCast(hload_ref.?))) return error.TestUnexpectedResult;
        if (ins.op == .guard_true and ins.a == @as(trace.Ref, @intCast(hload_ref.?))) saw_guard_true = true;
    }
    try testing.expect(saw_guard_true);
}

test "recorder (hash field, P1): a konst-bool field store records an hstore (no value guard)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {b = false}
        \\for i = 1, 50 do t.b = true end
        \\print(t.b)
    , true);
    defer chunk.deinit();

    // A konst bool is statically bool-proven, so the store is admitted with no
    // runtime value guard (`guardNum` has no bool arm; the pin is the konst).
    // A pure write (no prior heap load) emits the hstore inline, as for scalars.
    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    try testing.expect(std.mem.indexOf(u8, text, "hstore") != null);
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
}

test "recorder (hash field, P1): a bool-proven copy (dst.f = src.g) records; hload feeds hstore" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local src = {g = true}
        \\local dst = {f = false}
        \\for i = 1, 50 do dst.f = src.g end
        \\print(dst.f)
    , true);
    defer chunk.deinit();

    // The store value ref is the `hload ty=.boolean` of `src.g` — statically
    // bool-proven (a tag flip on src.g side-exits at ITS load, upstream of the
    // store), so the store is admitted. The store follows a heap load, so C1
    // sinks it: hload strictly before hstore in the stream.
    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    const i_load = std.mem.indexOf(u8, text, "hload");
    const i_store = std.mem.indexOf(u8, text, "hstore");
    try testing.expect(i_load != null);
    try testing.expect(i_store != null);
    try testing.expect(i_load.? < i_store.?);
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
}

test "recorder (hash field, P1 + doc 57): a plain-local bool store is pinned, then stored as a konst" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `x` reaches the store as a `slot_load` ref. Before doc 57 nothing proved it
    // stayed a bool, so the recorder aborted fail-closed (a later iteration could
    // deliver a heap value into the cell). Doc 57 pins it: a `guard_is_true` on
    // the input, and the store writes the konst `true`. A later non-`true` value
    // fails the pin and exits, so the drifting-store hole stays shut.
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {b = false}
        \\local x = true
        \\for i = 1, 50 do t.b = x end
        \\print(t.b)
    , true);
    defer chunk.deinit();

    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    try testing.expect(std.mem.indexOf(u8, text, "guard_is_true") != null);
    try testing.expect(std.mem.indexOf(u8, text, "hstore") != null);
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(!vm.trace.isRecording());
}

test "recorder (hash field, P1): a comparison-result store (t.b = i < k) records (ty=.boolean producer)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {b = false}
        \\for i = 1, 50 do t.b = i < 25 end
        \\print(t.b)
    , true);
    defer chunk.deinit();

    // A comparison always produces a bool (`lt` carries `.ty = .boolean`), so the
    // ref is statically bool-proven and the store is admitted.
    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    try testing.expect(std.mem.indexOf(u8, text, "hstore") != null);
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
}

test "recorder (hash field, P2): a function field records hload ty=.heap + guard_func on the load" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local function getx(p) return p.x end
        \\local obj = { x = 3, getx = getx }
        \\local s = 0
        \\for i = 1, 50 do s = s + obj.getx(obj) end
        \\print(s)
    , true);
    defer chunk.deinit();

    // Doc 43 P2: the function field loads as `hload ty=.heap` and is pinned by
    // `guard_func(rload, aux=Proto.id)` right at the load; `recCall` re-emits
    // the same guard at the call site. This harness records UNOPTIMIZED IR, so
    // both appear here (identical (op, a, aux) — tropt's aux-keyed CSE folds
    // them to one on the optimized/native path, verified by the e2e legs). The
    // callee body then inlines (its `p.x` hload appears in the same trace).
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var heap_hload_ref: ?usize = null;
    var n_hload: usize = 0;
    for (t.code.instrs, 0..) |ins, i| {
        if (ins.op == .hload) {
            n_hload += 1;
            if (ins.ty == .heap) heap_hload_ref = i;
        }
    }
    try testing.expect(heap_hload_ref != null);
    try testing.expect(n_hload >= 2); // the function field AND the inlined body's p.x
    var n_guard_func_on_load: usize = 0;
    for (t.code.instrs) |ins| {
        if (ins.op == .guard_func and ins.a == @as(trace.Ref, @intCast(heap_hload_ref.?)))
            n_guard_func_on_load += 1;
    }
    try testing.expectEqual(@as(usize, 2), n_guard_func_on_load);
}

test "recorder (hash field, P2): an hload-loaded callee reads its own upvalue through the closure (doc 77 §6.6)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // Doc 43 §5 as amended by doc 77 §6.6: guard_func pins the PROTO id, and
    // the upvalue read is a `uvload` through the loaded closure itself, so
    // nothing about the cell is baked and two same-proto closures read their
    // own cells (the swap test below runs that on every leg).
    var chunk = try runForTrace(&vm, gpa,
        \\local function mk(n)
        \\  return function() return n end
        \\end
        \\local obj = { g = mk(10) }
        \\local s = 0
        \\for i = 1, 50 do s = s + obj.g() end
        \\print(s)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var uvload_ref: ?usize = null;
    for (t.code.instrs, 0..) |ins, i| {
        if (ins.op == .uvload) {
            try testing.expect(uvload_ref == null);
            uvload_ref = i;
            const callee = t.code.instrs[ins.a];
            try testing.expectEqual(trace_ir.IrOp.hload, callee.op);
            try testing.expectEqual(@as(u16, 0), trace_ir.UvloadAux.decode(ins.aux).index);
            try testing.expectEqual(trace_ir.ObsType.int, ins.ty);
        }
    }
    try testing.expect(uvload_ref != null);
}

test "doc 77 §6.6 end-to-end: a same-proto closure swap reads the new closure's cell; all ten legs" {
    try expectProgram(
        \\local function mk(n)
        \\  return function() return n end
        \\end
        \\local obj = { g = mk(10) }
        \\local s = 0
        \\for i = 1, 200 do
        \\  if i == 100 then obj.g = mk(1000) end
        \\  s = s + obj.g()
        \\end
        \\print(s)
    , "101990\n");
}

test "doc 77 §6.6 end-to-end: a method's upvalue read after a pending upvalue store; all ten legs" {
    // `c = c + 1` is `run`'s own cell, its store sunk below the read of
    // `f`'s cell. Recorded with `o.get` over another `make`'s cell, the
    // trace then meets `get1`, a closure of the same proto over `c` itself:
    // the read must see the iteration's store. (It read the cell's old
    // value, before the recorder refused the read while a store is pending.)
    try expectProgram(
        \\local function make()
        \\  local c = 0
        \\  local o = {}
        \\  local function get() return c end
        \\  local function run(n)
        \\    local s = 0
        \\    for i = 1, n do
        \\      local f = o.get
        \\      c = c + 1
        \\      s = s + f()
        \\    end
        \\    return s
        \\  end
        \\  return get, run, o
        \\end
        \\local get1, run1, o1 = make()
        \\local get2, run2, o2 = make()
        \\o1.get = get2
        \\print(run1(300))
        \\o1.get = get1
        \\print(run1(300))
    , "0\n135150\n");
}

test "doc 43 P5: two upvalue alias classes that reach one cell at entry decline it; all ten legs" {
    // `run`'s `c` (the anchor path) and `G`'s cell (a callee-slot path) were
    // two cells when the loop recorded, so the trace treats them as two
    // alias classes. The second call puts a closure over `run`'s own `c` in
    // `G`: the two paths now reach one cell, and the entry must decline
    // instead of losing one of the two stores.
    try expectProgram(
        \\local function make()
        \\  local c = 0
        \\  local function bump() c = c + 10; return c end
        \\  local function run(n)
        \\    local s = 0
        \\    for i = 1, n do
        \\      c = c + 1
        \\      s = s + G()
        \\    end
        \\    return s, c
        \\  end
        \\  return bump, run
        \\end
        \\local bump1, run1 = make()
        \\local bump2, run2 = make()
        \\G = bump2
        \\print(run1(300))
        \\G = bump1
        \\print(run1(300))
    , "451500\t300\n586650\t3600\n");
}

test "doc 43 P5: an upvalue snapshot of a cell an alias class writes declines the entry; all ten legs" {
    // `run` reads its `c` as a per-entry snapshot (nil is never routed
    // through a load); `put` writes its own cell through a callee-slot
    // alias class. Once `G` is a closure over `run`'s `c`, the snapshot
    // would go stale at the first store: the entry must decline.
    try expectProgram(
        \\local function make()
        \\  local c = nil
        \\  local function put(v) c = v; return 1 end
        \\  local function run(n)
        \\    local s = 0
        \\    for i = 1, n do
        \\      if c == nil then s = s + 1 else s = s + 100 end
        \\      s = s + G(i)
        \\    end
        \\    return s
        \\  end
        \\  return put, run
        \\end
        \\local put1, run1 = make()
        \\local put2, run2 = make()
        \\G = put2
        \\print(run1(300))
        \\G = put1
        \\print(run1(300))
    , "600\n30201\n");
}

test "doc 43 P5: a callee's upvalue snapshot of a cell an alias class writes declines the entry; all ten legs" {
    // The snapshot is `H`'s (a callee-slot `callee_upvalue` seed), the class
    // `G`'s. Once `G` is `put1`, both reach `peek1`'s cell.
    try expectProgram(
        \\local function make()
        \\  local c = nil
        \\  local function put(v) c = v; return 1 end
        \\  local function peek() if c == nil then return 1 end return 100 end
        \\  return put, peek
        \\end
        \\local put1, peek1 = make()
        \\local put2, peek2 = make()
        \\local function run(n)
        \\  local s = 0
        \\  for i = 1, n do
        \\    s = s + H() + G(i)
        \\  end
        \\  return s
        \\end
        \\H = peek1
        \\G = put2
        \\print(run(300))
        \\G = put1
        \\print(run(300))
    , "600\n30201\n");
}

test "doc 77 §6.6 end-to-end: per-object closures of one proto, mixed value types; all ten legs" {
    // One proto, many closures, alternating per iteration: an int, a float
    // and a string-valued cell. The tag exit takes the type changes.
    try expectProgram(
        \\local function mk(v)
        \\  return function() return v end
        \\end
        \\local objs = { { g = mk(1) }, { g = mk(2) }, { g = mk(2.5) }, { g = mk(3) } }
        \\local s = 0
        \\for i = 1, 400 do
        \\  local o = objs[i % 4 + 1]
        \\  s = s + o.g()
        \\end
        \\print(s)
    , "850\n");
}

test "doc 77 §6.6 end-to-end: an upvalue changed by the callee between calls is re-read; all ten legs" {
    // `o.set` writes the shared cell on the 7th iterations, a path the
    // trace leaves (a set_upval through a computed callee aborts), so the
    // trace's `o.get` read must see each value tier-0 stored between runs.
    try expectProgram(
        \\local function mk()
        \\  local n = 0
        \\  return { get = function() return n end, set = function(v) n = v end }
        \\end
        \\local o = mk()
        \\local s = 0
        \\for i = 1, 300 do
        \\  if i % 7 == 0 then o.set(i) end
        \\  s = s + o.get()
        \\end
        \\print(s)
    , "44247\n");
}

test "hash field P2 end-to-end: function-field call inlines; all ten legs" {
    try expectProgram(
        \\local function getx(p) return p.x end
        \\local obj = { x = 3, getx = getx }
        \\local s = 0
        \\for i = 1, 200 do s = s + obj.getx(obj) end
        \\print(s)
    , "600\n");
}

test "hash field P2 end-to-end: colon method with float self-field RMW; all ten legs" {
    // The real OOP shape (nbody-like): `o:advance(dt)` loads the method field,
    // inlines the body, and the body does a float hash-field RMW through self.
    // Float accumulation must stay byte-identical on every leg.
    try expectProgram(
        \\local obj = { x = 0.0, vx = 1.5 }
        \\function obj.advance(self, dt) self.x = self.x + dt * self.vx end
        \\local o = obj
        \\for i = 1, 200 do o:advance(0.01) end
        \\print(o.x)
    , "3.0000000000000027\n");
}

test "hash field P2 end-to-end: mid-loop method swap (different proto) side-exits exactly" {
    try expectProgram(
        \\local function m1(p) return 1 end
        \\local function m2(p) return 1000 end
        \\local obj = { m = m1 }
        \\local s = 0
        \\for i = 1, 200 do
        \\  if i == 100 then obj.m = m2 end
        \\  s = s + obj.m(obj)
        \\end
        \\print(s)
    , "101099\n");
}

test "hash field P2 end-to-end: closure swap SAME proto different cells stays exact (invariant shape)" {
    // The alias shape the hard invariant defends: obj.g flips between two
    // closures of ONE proto with different upvalue cells. Recording aborts
    // (`.cross_frame` at the callee's get_upval), so every tier runs tier-0
    // semantics — and must agree.
    try expectProgram(
        \\local function mk(n)
        \\  return function() return n end
        \\end
        \\local f10 = mk(10)
        \\local f99 = mk(99)
        \\local obj = { g = f10 }
        \\local s = 0
        \\for i = 1, 200 do
        \\  if i == 100 then obj.g = f99 end
        \\  s = s + obj.g()
        \\end
        \\print(s)
    , "10989\n");
}

test "recorder (hash field, P3): a table field records hload ty=.heap + guard_table on the load; aref roots at it" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local obj = { image = {} }
        \\for i = 1, 8 do obj.image[i] = 0 end
        \\local s = 0
        \\for i = 1, 50 do
        \\  local image = obj.image
        \\  image[3] = image[3] + 1
        \\  s = s + image[3]
        \\end
        \\print(s)
    , true);
    defer chunk.deinit();

    // Doc 43 P3: the table field loads as `hload ty=.heap`; its pin is
    // `guard_table(rload)` (type + metatable-free, per-iteration in native) —
    // the `.value`-lane element-table precedent — plus the `guard_lane` the
    // array access adds. The subsequent array ops root their aref AT THE HLOAD
    // REF (a dynamic root), not at a slot_load. (Since P4 narrowed the append
    // C1 bar to array reads, the INIT fill loop also records — search every
    // committed trace for the shape rather than pinning a count of one.)
    try testing.expect(vm.trace.registry.cache.items.len >= 1);
    var saw_shape = false;
    for (vm.trace.registry.cache.items) |t| {
        var heap_hload_ref: ?usize = null;
        for (t.code.instrs, 0..) |ins, i| {
            if (ins.op == .hload and ins.ty == .heap) heap_hload_ref = i;
        }
        if (heap_hload_ref == null) continue;
        const hr: trace.Ref = @intCast(heap_hload_ref.?);
        var saw_guard_table = false;
        var saw_dyn_aref = false;
        for (t.code.instrs) |ins| {
            if (ins.op == .guard_table and ins.a == hr) saw_guard_table = true;
            if (ins.op == .aref and ins.a == hr) saw_dyn_aref = true;
        }
        if (saw_guard_table and saw_dyn_aref) saw_shape = true;
    }
    try testing.expect(saw_shape);
}

test "recorder (hash field, P3): a table field WITH a metatable records; its present reads allow the metatable (doc 77 §5.3)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // Loading the field consults no metatable, and the present `image[3]`
    // read never consults the field table's: the field's guard_table allows
    // one (a miss would prove `__index` absent first, doc 77 §5.3).
    var chunk = try runForTrace(&vm, gpa,
        \\local obj = { image = setmetatable({}, {}) }
        \\for i = 1, 8 do obj.image[i] = 0 end
        \\local s = 0
        \\for i = 1, 50 do
        \\  local image = obj.image
        \\  s = s + image[3]
        \\end
        \\print(s)
    , true);
    defer chunk.deinit();

    var any_meta = false;
    for (vm.trace.registry.cache.items) |t| {
        for (t.code.instrs) |ins| {
            if (ins.op == .guard_table and ins.aux & trace_ir.GUARD_TABLE_ANY_META != 0) any_meta = true;
        }
    }
    try testing.expect(any_meta);
}

test "hash field P3 end-to-end: table field loaded INSIDE the loop, array RMW through it; all ten legs" {
    // The array3d shape: `local image = obj.image` inside the loop body makes
    // every array op root at the hload (a dynamic `.heap` root). Native lowers
    // per-iteration guard_table/guard_lane checks and reaches data/present/asize
    // through the root each iteration (arrayFieldReg's fallback) — and the
    // liveness extension keeps the root register alive through the LAST
    // reach-through consumer (the segfault this arc fixed).
    try expectProgram(
        \\local obj = { image = {} }
        \\local img = obj.image
        \\for i = 1, 8 do img[i] = 0 end
        \\local total = 0
        \\for round = 1, 50 do
        \\  for i = 1, 8 do
        \\    local image = obj.image
        \\    image[i] = image[i] + 1
        \\  end
        \\  total = total + obj.image[4]
        \\end
        \\print(total, obj.image[1], obj.image[8])
    , "1275\t50\t50\n");
}

test "hash field P3 end-to-end: mid-loop field table SWAP redirects writes exactly" {
    // guard_hash/hload re-resolve the CURRENT field value each iteration, so
    // swapping obj.image mid-run must redirect every subsequent write to the
    // new table with no leakage into the old one — on every leg.
    try expectProgram(
        \\local a, b = {}, {}
        \\for i = 1, 8 do a[i] = 0; b[i] = 100 end
        \\local obj = { image = a }
        \\for round = 1, 60 do
        \\  if round == 31 then obj.image = b end
        \\  for i = 1, 8 do
        \\    local image = obj.image
        \\    image[i] = image[i] + 1
        \\  end
        \\end
        \\print(a[1], b[1], a[8], b[8])
    , "30\t130\t30\t130\n");
}

test "hash field P3 end-to-end: metatable ADDED to the field table mid-run side-exits (dynamic guard_table)" {
    // The per-iteration guard_table checks type AND metatable == null against
    // the CURRENT table; setmetatable mid-run must side-exit, and the __index
    // miss after the loop must dispatch through the metatable on every leg.
    try expectProgram(
        \\local obj = { image = {} }
        \\for i = 1, 8 do obj.image[i] = 0 end
        \\for round = 1, 60 do
        \\  if round == 41 then setmetatable(obj.image, { __index = function() return -1 end }) end
        \\  for i = 1, 8 do
        \\    local image = obj.image
        \\    image[i] = image[i] + 1
        \\  end
        \\end
        \\print(obj.image[1], obj.image[8], obj.image[99])
    , "60\t60\t-1\n");
}

test "hash field P3 end-to-end: lane drift on the field table side-exits (dynamic guard_lane)" {
    // A float landing in the int-lane array rewrites the lane; the dynamic
    // guard_lane compares the lane byte per iteration and must catch it.
    try expectProgram(
        \\local obj = { image = {} }
        \\for i = 1, 8 do obj.image[i] = 0 end
        \\for round = 1, 60 do
        \\  if round == 31 then obj.image[1] = 0.5 end
        \\  for i = 2, 8 do
        \\    local image = obj.image
        \\    image[i] = image[i] + 1
        \\  end
        \\end
        \\print(obj.image[1], obj.image[2], obj.image[8])
    , "0.5\t60\t60\n");
}

test "hash field P3 end-to-end: cross-root aliasing — dynamic-root store visible to .ptr-root load, same iteration" {
    // The SAME table reached through an invariant `.ptr` slot root (t) AND the
    // dynamic hload root (obj.image) in one body: a store through one must be
    // visible to a load through the other with no stale hoisted state.
    try expectProgram(
        \\local t = {}
        \\for i = 1, 8 do t[i] = 0 end
        \\local obj = { image = t }
        \\local total = 0
        \\for round = 1, 50 do
        \\  for i = 1, 8 do
        \\    local image = obj.image
        \\    image[i] = image[i] + 1
        \\    total = total + t[i]
        \\  end
        \\end
        \\print(total, t[1], t[8])
    , "10200\t50\t50\n");
}

/// Doc 85 harness: ten-leg parity, PLUS a native leg asserting the loop ran
/// as machine code. A trace the native prover refuses falls to tier-1a and a
/// recording that aborts falls to tier-0, and the output stays right either
/// way, so parity alone cannot see a lost native body.
fn expectNativeProgram(source: [:0]const u8, expected: []const u8) !void {
    try expectProgram(source, expected);
    if (comptime !@import("nativegen.zig").is_x64_linux) return;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try util.runNativeForTrace(&vm, gpa, source, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings(expected, sink.buffered());
    try testing.expect(vm.trace.native_entries > 0);
}

test "recorder (hash field, doc 85): a native field records hload ty=.heap, pinned only by its call's guard_builtin" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local s = 0
        \\for i = 1, 50 do s = s + math.floor(i / 2) end
        \\print(s)
    , true);
    defer chunk.deinit();

    // `math` is a seeded global (a slot_load); `floor` is a field of it, so
    // the callee is the trace's one heap-typed hload. Nothing pins it at the
    // load: the call's `guard_builtin[floor]` is its only guard.
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var callee: ?usize = null;
    for (t.code.instrs, 0..) |ins, i| {
        if (ins.op == .hload and ins.ty == .heap) {
            try testing.expect(callee == null);
            callee = i;
        }
    }
    const ref: trace.Ref = @intCast(callee.?);
    var n_builtin: usize = 0;
    for (t.code.instrs) |ins| switch (ins.op) {
        .guard_builtin => if (ins.a == ref) {
            try testing.expectEqual(@as(i32, @backingInt(function.RecordedBuiltin.floor)), ins.aux);
            n_builtin += 1;
        },
        .guard_func, .guard_table, .guard_string => try testing.expect(ins.a != ref),
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), n_builtin);
}

test "recorder (hash field, doc 85): a string field records hload ty=.heap + guard_string on the load" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local obj = { name = "héllo" }
        \\local s = 0
        \\for i = 1, 50 do s = s + #obj.name end
        \\print(s)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var load: ?usize = null;
    for (t.code.instrs, 0..) |ins, i| {
        if (ins.op == .hload and ins.ty == .heap) {
            try testing.expect(load == null);
            load = i;
        }
    }
    const ref: trace.Ref = @intCast(load.?);
    // The pin sits right behind the load, before any consumer.
    try testing.expectEqual(trace.IrOp.guard_string, t.code.instrs[load.? + 1].op);
    try testing.expectEqual(ref, t.code.instrs[load.? + 1].a);
    var saw_slen = false;
    for (t.code.instrs) |ins| {
        if (ins.op == .slen and ins.a == ref) saw_slen = true;
    }
    try testing.expect(saw_slen);
}

test "hash field doc 85 end-to-end: math.floor by its qualified name runs native; all ten legs" {
    try expectNativeProgram(
        \\local s = 0
        \\for i = 1, 200 do s = s + math.floor(i / 2) end
        \\print(s)
    , "10000\n");
}

test "hash field doc 85 end-to-end: a string field's length and a number field; all ten legs" {
    try expectNativeProgram(
        \\local obj = { name = "héllo", n = 3 }
        \\local s = 0
        \\for i = 1, 200 do s = s + #obj.name + obj.n end
        \\print(s)
    , "1600\n");
}

test "hash field doc 85 end-to-end: string.* by qualified name, a producer feeding the next call; all ten legs" {
    try expectNativeProgram(
        \\local s = 0
        \\for i = 1, 200 do
        \\  local w = string.sub("abcdefgh", 2, i % 5 + 2)
        \\  s = s + #w + string.len(string.upper(w))
        \\end
        \\print(s)
    , "1200\n");
}

test "hash field doc 85 end-to-end: a string and a native out of one record; all ten legs" {
    try expectNativeProgram(
        \\local rec = { tag = "ab", f = math.floor }
        \\local s = 0
        \\for i = 1, 200 do
        \\  local t = rec.tag
        \\  s = s + #string.rep(t, i % 3 + 1) + rec.f(i / 3)
        \\end
        \\print(s)
    , "7435\n");
}

test "hash field doc 85 end-to-end: type() of a loaded native pins it with guard_builtin; all ten legs" {
    try expectNativeProgram(
        \\local s = 0
        \\for i = 1, 200 do
        \\  local f = math.floor
        \\  if type(f) == "function" then s = s + 1 end
        \\  if math.type(i) == "integer" then s = s + 1 end
        \\end
        \\print(s)
    , "400\n");
}

test "hash field doc 85 end-to-end: qualified calls and a string field inside inlined callees; all ten legs" {
    try expectNativeProgram(
        \\local function half(x) return math.floor(x / 2) end
        \\local function label(r) return r.name end
        \\local recs = { { name = "a" }, { name = "bcd" } }
        \\local s = 0
        \\for i = 1, 400 do
        \\  s = s + half(i) + #label(recs[i % 2 + 1])
        \\end
        \\print(s)
    , "40800\n");
}

test "hash field doc 85 end-to-end: a loaded string carried in a local across iterations runs native" {
    // `cur` is a carried slot whose writeback is the loaded field: the
    // carried-string rule takes a `guard_string`-covered load as its proof.
    try expectNativeProgram(
        \\local obj = { name = "héllo" }
        \\local cur = "x"
        \\local s = 0
        \\for i = 1, 200 do
        \\  s = s + #cur
        \\  cur = obj.name
        \\  if i == 120 then obj.name = "ab" end
        \\end
        \\print(s)
    , "759\n");
}

test "hash field doc 85 end-to-end: math.floor replaced by another builtin mid-loop side-exits exactly" {
    try expectProgram(
        \\local s = 0
        \\for i = 1, 200 do
        \\  if i == 100 then math.floor = math.ceil end
        \\  s = s + math.floor(i / 2)
        \\end
        \\print(s)
    , "10050\n");
}

test "hash field doc 85 end-to-end: math.floor replaced by a closure mid-loop side-exits exactly" {
    try expectProgram(
        \\local s = 0
        \\for i = 1, 200 do
        \\  if i == 100 then math.floor = function(x) return 1000 end end
        \\  s = s + math.floor(i / 2)
        \\end
        \\print(s)
    , "103450\n");
}

test "hash field doc 85 end-to-end: a string field turning into a table and back side-exits exactly" {
    // `#` of the table is its border, so the wrong type would still print a
    // number: only the dynamic guard_string keeps the legs equal.
    try expectProgram(
        \\local obj = { name = "héllo" }
        \\local s = 0
        \\for i = 1, 200 do
        \\  if i == 100 then obj.name = { 1, 2 } end
        \\  if i == 150 then obj.name = "xyz" end
        \\  s = s + #obj.name
        \\end
        \\print(s)
    , "748\n");
}

test "hash field doc 85 end-to-end: a loaded native carried in a local stays exact" {
    // Entry is a slot-loaded native, the writeback a loaded one: no native
    // body (the carried-slot rule has no row for it), every leg agrees.
    try expectProgram(
        \\local f = math.ceil
        \\local s = 0
        \\for i = 1, 200 do
        \\  s = s + f(i / 2)
        \\  f = math.floor
        \\end
        \\print(s)
    , "10001\n");
}

test "recorder (array element, doc 85): a string element records a typed aload + guard_string on the load" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local names = { "alpha", "be", "gamma" }
        \\local s = 0
        \\for i = 1, 50 do s = s + #names[i % 3 + 1] end
        \\print(s)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var load: ?usize = null;
    for (t.code.instrs, 0..) |ins, i| {
        if (ins.op == .aload and ins.ty == .heap) {
            try testing.expectEqual(@as(i32, @backingInt(array.Lane.value)), ins.aux);
            try testing.expect(load == null);
            load = i;
        }
    }
    const ref: trace.Ref = @intCast(load.?);
    try testing.expectEqual(trace.IrOp.guard_string, t.code.instrs[load.? + 1].op);
    try testing.expectEqual(ref, t.code.instrs[load.? + 1].a);
}

test "recorder (array element, doc 85): an element holding a coroutine aborts (no pin for that heap type)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local cos = { coroutine.create(function() end), 1 }
        \\local n = 0
        \\for i = 1, 50 do if cos[1] then n = n + 1 end end
        \\print(n)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expect(!vm.trace.isRecording());
}

test "array element doc 85 end-to-end: string elements' lengths run native; all ten legs" {
    try expectNativeProgram(
        \\local names = { "alpha", "be", "gamma" }
        \\local s = 0
        \\for i = 1, 200 do s = s + #names[i % 3 + 1] end
        \\print(s)
    , "799\n");
}

test "array element doc 85 end-to-end: a native element is called from the trace; all ten legs" {
    try expectNativeProgram(
        \\local fns = { math.floor, math.ceil }
        \\local s = 0
        \\for i = 1, 200 do s = s + fns[1](i / 2) end
        \\print(s)
    , "10000\n");
}

test "array element doc 85 end-to-end: two natives alternating in one call site stay exact" {
    // The call's guard_builtin is the element's only pin: the other native
    // fails it every other iteration.
    try expectProgram(
        \\local fns = { math.floor, math.ceil }
        \\local s = 0
        \\for i = 1, 200 do s = s + fns[i % 2 + 1](i / 2) end
        \\print(s)
    , "10100\n");
}

test "array element doc 85 end-to-end: closure elements are called from the trace, one replaced mid-loop" {
    try expectNativeProgram(
        \\local function inc(x) return x + 1 end
        \\local function two(x) return x + 2 end
        \\local hs = { inc, inc, inc }
        \\local acc = 0
        \\for i = 1, 200 do
        \\  if i == 100 then hs[2] = two end
        \\  acc = hs[i % 3 + 1](acc)
        \\end
        \\print(acc)
    , "234\n");
}

test "array element doc 85 end-to-end: bool elements of a .value array under a truth test and ==; all ten legs" {
    // The string makes the array a `.value` lane, so the bools are tagged
    // Values and the load's own tag check is their pin.
    try expectNativeProgram(
        \\local flags = { true, false, "x", true }
        \\local a, b = 0, 0
        \\for i = 1, 200 do
        \\  if flags[i % 4 + 1] then a = a + 1 end
        \\  if flags[i % 4 + 1] == true then b = b + 1 end
        \\end
        \\print(a, b)
    , "150\t100\n");
}

test "array element doc 85 end-to-end: a bool element turning into a hole side-exits exactly" {
    try expectProgram(
        \\local flags = { true, false, "x", true }
        \\local a, b = 0, 0
        \\for i = 1, 200 do
        \\  if i == 120 then flags[1] = nil end
        \\  if flags[i % 4 + 1] then a = a + 1 end
        \\  if flags[i % 4 + 1] == true then b = b + 1 end
        \\end
        \\print(a, b)
    , "129\t79\n");
}

test "array element doc 85 end-to-end: a string element turning into a table and back side-exits exactly" {
    // `#` of the table is its border, so the wrong type would still print a
    // number: only the dynamic guard_string keeps the legs equal.
    try expectProgram(
        \\local names = { "alpha", "be", "gamma" }
        \\local s = 0
        \\for i = 1, 200 do
        \\  if i == 100 then names[2] = { 1, 2, 3, 4 } end
        \\  if i == 150 then names[2] = "xyz" end
        \\  s = s + #names[i % 3 + 1]
        \\end
        \\print(s)
    , "850\n");
}

test "array element doc 85 end-to-end: strings and numbers mixed in one array stay exact" {
    try expectProgram(
        \\local mixed = { "a", 1, "bb", 2 }
        \\local acc = 0
        \\for i = 1, 200 do
        \\  local v = mixed[i % 4 + 1]
        \\  if type(v) == "string" then acc = acc + #v else acc = acc + v end
        \\end
        \\print(acc)
    , "300\n");
}

/// `expectProgram` on every leg, then a native run that must have entered
/// native code and hold a trace whose `alen` carries `probe`.
fn expectNativeAlen(source: [:0]const u8, expected: []const u8, probe: trace_ir.AlenProbe) !void {
    try expectProgram(source, expected);
    if (comptime !@import("nativegen.zig").is_x64_linux) return;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try util.runNativeForTrace(&vm, gpa, source, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings(expected, sink.buffered());
    try testing.expect(vm.trace.native_entries > 0);
    var found = false;
    for (vm.trace.registry.cache.items) |t| {
        for (t.code.instrs) |ins| {
            if (ins.op == .alen and trace_ir.AlenProbe.of(ins) == probe) found = true;
        }
    }
    try testing.expect(found);
}

test "#t of an array of tables in a loop condition records and runs native" {
    try expectNativeAlen(
        \\local items = {}
        \\for i = 1, 200 do items[i] = { n = i } end
        \\local s = 0
        \\local i = 1
        \\while i <= #items do
        \\  s = s + items[i].n
        \\  i = i + 1
        \\end
        \\print(s)
    , "20100\n", .value);
}

test "#t of an array of strings and of an array of booleans record" {
    try expectNativeAlen(
        \\local names = { "alpha", "be", "gamma" }
        \\local s = 0
        \\for i = 1, 300 do s = s + #names end
        \\print(s)
    , "900\n", .value);
    try expectNativeAlen(
        \\local flags = { true, false, true, true }
        \\local s = 0
        \\for i = 1, 300 do s = s + #flags end
        \\print(s)
    , "1200\n", .boolean);
}

test "#t of a list of records in a function called from a loop records" {
    try expectNativeAlen(
        \\local function total(list)
        \\  local n = 0
        \\  for i = 1, #list do n = n + list[i].n end
        \\  return n
        \\end
        \\local list = { { n = 1 }, { n = 2 }, { n = 3 }, { n = 4 }, { n = 5 } }
        \\local s = 0
        \\for round = 1, 200 do s = s + total(list) end
        \\print(s)
    , "3000\n", .value);
}

test "#t of a value-lane array stays exact when its last slot empties and its hash part fills" {
    // The border moves under a compiled trace twice: the last element goes
    // (a nil in the last slot, or a shorter extent), then a string key makes
    // the hash part non-empty, which is the op's other exit.
    try expectNativeAlen(
        \\local items = {}
        \\for i = 1, 8 do items[i] = { n = i } end
        \\local s = 0
        \\for i = 1, 300 do
        \\  if i == 150 then items[#items] = nil end
        \\  if i == 220 then
        \\    items[#items + 1] = { n = 1 }
        \\    items.extra = 1
        \\  end
        \\  s = s + #items
        \\end
        \\print(s)
    , "2330\n", .value);
}

test "#t of a boolean-lane array stays exact when its last slot empties" {
    try expectNativeAlen(
        \\local flags = { true, false, true, true }
        \\local s = 0
        \\for i = 1, 300 do
        \\  if i == 150 then flags[#flags] = nil end
        \\  s = s + #flags
        \\end
        \\print(s)
    , "1049\n", .boolean);
}

test "#t recorded on the boolean lane leaves when the array widens to the value lane" {
    // Sixteen elements, so the byte the boolean probe would read (data + 16)
    // is the tag of element 1 once the lane holds 16-byte values: non-zero,
    // while the last slot is empty. Only the op's lane check keeps the
    // answer at 15.
    try expectNativeAlen(
        \\local flags = {}
        \\for i = 1, 16 do flags[i] = (i % 2 == 0) end
        \\local s = 0
        \\for i = 1, 300 do
        \\  if i == 150 then
        \\    flags[16] = nil
        \\    flags[2] = "two"
        \\  end
        \\  s = s + #flags
        \\end
        \\print(s)
    , "4649\n", .boolean);
}

test "#t follows an array that widens from a scalar lane to the value lane" {
    // Recorded with the bitmap probe; the string store widens the lane, the
    // op leaves at its lane check, and the length is still 3.
    try expectProgram(
        \\local xs = { 1, 2, 3 }
        \\local s = 0
        \\for i = 1, 300 do
        \\  if i == 150 then xs[2] = "two" end
        \\  s = s + #xs
        \\end
        \\print(s)
    , "900\n");
}

test "type() of a string records: a loop over strings behind type(v) == \"string\" runs native" {
    try expectNativeProgram(
        \\local names = { "alpha", "be", "gamma" }
        \\local s = 0
        \\for i = 1, 200 do
        \\  local v = names[i % 3 + 1]
        \\  if type(v) == "string" then s = s + #v end
        \\end
        \\print(s)
    , "799\n");
}

test "type() of a string records: a string local, a string field and a tostring result" {
    // An invariant local, a loaded field, and a proven producer, which needs
    // no pin at all.
    try expectNativeProgram(
        \\local name = "delta"
        \\local obj = { tag = "x" }
        \\local n = 0
        \\for i = 1, 200 do
        \\  if type(name) == "string" then n = n + 1 end
        \\  if type(obj.tag) == "string" then n = n + 1 end
        \\  if type(tostring(i)) == "string" then n = n + 1 end
        \\end
        \\print(n)
    , "600\n");
}

test "math.type() of a string records and answers nil" {
    try expectNativeProgram(
        \\local names = { "alpha", "be", "gamma" }
        \\local n = 0
        \\for i = 1, 200 do
        \\  if math.type(names[i % 3 + 1]) == nil then n = n + 1 end
        \\end
        \\print(n)
    , "200\n");
}

test "string == records: element against a local and a literal, by identity, runs native" {
    // The loop's only abort before was the string `==` (`bad_type jeq`).
    try expectNativeProgram(
        \\local names = { "alpha", "be", "gamma" }
        \\local key = "be"
        \\local n, m = 0, 0
        \\for i = 1, 300 do
        \\  local v = names[i % 3 + 1]
        \\  if v == key then n = n + 1 end
        \\  if v ~= "gamma" then m = m + 1 end
        \\end
        \\print(n + m * 1000)
    , "200100\n");
}

test "string == records: a string against nil, a number and a table folds false" {
    try expectNativeProgram(
        \\local names = { "alpha", "be", "gamma" }
        \\local t = {}
        \\local a, b, c = 0, 0, 0
        \\for i = 1, 300 do
        \\  local v = names[i % 3 + 1]
        \\  if v == nil then a = a + 1 end
        \\  if v ~= 3 then b = b + 1 end
        \\  if v == t then c = c + 1 end
        \\end
        \\print(a * 1000000 + b * 1000 + c)
    , "300000\n");
}

test "string == records: a built string equals the literal, and an element turning number or table exits" {
    // `string.sub` builds "a" at run time; interning makes it the literal's
    // object. Mid-run one element becomes a number and another a table:
    // the `guard_string` pins exit and tier 0 compares them.
    try expectNativeProgram(
        \\local xs = { string.sub("ax", 1, 1), "b", "a" }
        \\local n = 0
        \\for i = 1, 300 do
        \\  if i == 150 then xs[2] = 7 end
        \\  if i == 200 then xs[3] = {} end
        \\  if xs[i % 3 + 1] == "a" then n = n + 1 end
        \\end
        \\print(n)
    , "166\n");
}

test "string == records: a field against a parameter, the records_script count shape" {
    try expectProgram(
        \\local function count(inv, kind)
        \\  local n = 0
        \\  for i = 1, #inv do
        \\    local item = inv[i]
        \\    if item.kind == kind then n = n + item.qty end
        \\  end
        \\  return n
        \\end
        \\local inv = {}
        \\for i = 1, 30 do inv[i] = { kind = (i % 3 == 0) and "gem" or "ore", qty = i } end
        \\local s = 0
        \\for r = 1, 50 do s = s + count(inv, "gem") + count(inv, "ore") * 2 end
        \\print(s)
    , "38250\n");
}

test "array element doc 85 end-to-end: a loaded string element carried in a local runs native" {
    try expectNativeProgram(
        \\local names = { "alpha", "be", "gamma" }
        \\local cur = "x"
        \\local s = 0
        \\for i = 1, 200 do
        \\  s = s + #cur
        \\  cur = names[i % 3 + 1]
        \\end
        \\print(s)
    , "795\n");
}

test "array element doc 85 end-to-end: a native element under a truth test, then replaced by false" {
    try expectProgram(
        \\local fns = { math.floor, "pad" }
        \\local n = 0
        \\for i = 1, 200 do
        \\  if i == 120 then fns[1] = false end
        \\  if fns[1] then n = n + 1 end
        \\end
        \\print(n)
    , "119\n");
}

test "recorder (assert, P4): statement-form assert records guard_builtin + guard_true, copies nothing" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local s = 0
        \\for i = 1, 50 do
        \\  assert(i < 100, "range")
        \\  s = s + 1
        \\end
        \\print(s)
    , true);
    defer chunk.deinit();

    // Doc 43 P4: assert dispatches through recBuiltin — the callee pins with
    // guard_builtin[assert]; the truthiness pin for the observed-bool argument
    // (a comparison result, ty=.boolean) is one guard_true on its ref. The
    // statement form (c == 0) copies no results. The message konst is
    // evaluated but never guarded.
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var saw_builtin = false;
    var lt_ref: ?usize = null;
    for (t.code.instrs, 0..) |ins, i| {
        if (ins.op == .guard_builtin and ins.aux == @backingInt(function.RecordedBuiltin.assert)) saw_builtin = true;
        if (ins.op == .lt) lt_ref = i;
    }
    try testing.expect(saw_builtin);
    try testing.expect(lt_ref != null);
    var saw_guard_true = false;
    for (t.code.instrs) |ins| {
        if (ins.op == .guard_true and ins.a == @as(trace.Ref, @intCast(lt_ref.?))) saw_guard_true = true;
    }
    try testing.expect(saw_guard_true);
}

test "recorder (assert, P4): assert inside an INLINED callee records via the callee_global seed" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var chunk = try runForTrace(&vm, gpa,
        \\local function chk(self, i)
        \\  assert(i >= 1, "low")
        \\  return i + self.k
        \\end
        \\local obj = { k = 2, chk = chk }
        \\local s = 0
        \\for i = 1, 50 do s = s + obj.chk(obj, i) end
        \\print(s)
    , true);
    defer chunk.deinit();

    // The global `assert` is read INSIDE the inlined callee — its bytecode
    // const-pool index refers to the callee's proto, so the seed carries the
    // key VALUE in the trace's own const pool: kind `.callee_global` with
    // `ct.consts[source]` == the interned "assert" string (proto-free entry
    // resolution, the hash_cell precedent).
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var saw_cg = false;
    for (t.code.inputs) |seed| {
        if (seed.kind != .callee_global) continue;
        const key = t.code.consts[seed.source];
        try testing.expect(key.isHeap() and key.heapType() == .string);
        saw_cg = true;
    }
    try testing.expect(saw_cg);
}

test "assert P4 end-to-end: statement + result + number-pin forms; all ten legs" {
    try expectProgram(
        \\local s = 0
        \\for i = 1, 60 do
        \\  assert(i >= 1 and i <= 60, "range")
        \\  s = s + i
        \\end
        \\local a, b = assert(41, "msg")
        \\local t = { v = 3 }
        \\local u = { w = 0.5 }
        \\local n = 0
        \\for i = 1, 60 do
        \\  n = n + assert(t.v)
        \\  n = n + assert(u.w)
        \\end
        \\print(s, a, b, n)
    , "1830\t41\tmsg\t210\n");
}

test "assert P4 end-to-end: assert inside an inlined method (the array3d shape); all ten legs" {
    try expectProgram(
        \\local function set(self, i, p)
        \\  assert(i >= 1 and i <= 8, "out of range")
        \\  local image = self.image
        \\  image[i] = p
        \\  self.changed = true
        \\end
        \\local obj = { image = {}, changed = false, set = set }
        \\for i = 1, 8 do obj.image[i] = 0 end
        \\for round = 1, 60 do
        \\  for i = 1, 8 do
        \\    obj.set(obj, i, i + round)
        \\  end
        \\end
        \\print(obj.image[1], obj.image[8], obj.changed)
    , "61\t68\ttrue\n");
}

test "assert P4 end-to-end: mid-loop falsy drift side-exits and raises identically (pcall)" {
    // The bool-field argument flips false mid-loop: the guard_true (or the
    // hload's fused tag path) must side-exit, and tier-0 must raise the
    // recorded-but-unguarded message on every leg.
    try expectProgram(
        \\local flag = { ok = true }
        \\local s = 0
        \\local function body()
        \\  for i = 1, 60 do
        \\    if i == 50 then flag.ok = false end
        \\    assert(flag.ok, "flipped")
        \\    s = s + 1
        \\  end
        \\end
        \\local ok, err = pcall(body)
        \\print(ok, err, s)
    , "false\tmain:6: flipped\t49\n");
}

test "doc 43 end-to-end: mini-array3d — iterator closure + method with assert + fields + append fill; all ten legs" {
    // The full cascade in one loop: generic-for over a closure iterator
    // (callee-upvalue reads incl. the pure PASS-THROUGH `y` the typed-SLOAD
    // pin exists for), an hload'd method callee, asserts via callee_global
    // seeds, a bool field branch, a table-field dynamic-root APPEND fill
    // (hloads preceding an append — the narrowed C1 bar), and sunk bool
    // hstores. The real array3d tiers up through exactly this shape.
    try expectProgram(
        \\local function aset(self, x, y, p)
        \\  assert(x >= 0 and x < self.nx, "x out")
        \\  assert(y >= 0 and y < self.ny, "y out")
        \\  local pos = y * self.nx + x
        \\  local image = self.image
        \\  if self.packed then
        \\    image[pos] = p * 2
        \\  else
        \\    image[pos] = p
        \\  end
        \\  self.changed = true
        \\end
        \\local function points(self)
        \\  local y = 0
        \\  return function(s2, x)
        \\    x = x + 1
        \\    if x >= s2.nx then
        \\      x = 0
        \\      y = y + 1
        \\      if y >= s2.ny then return nil, nil end
        \\    end
        \\    return x, y
        \\  end, self, -1
        \\end
        \\local arr = { nx = 12, ny = 12, packed = false, changed = false, image = {}, set = aset, points = points }
        \\for x, y in arr:points() do
        \\  arr:set(x, y, x * x)
        \\end
        \\local sum = 0
        \\for i = 0, arr.nx * arr.ny - 1 do sum = sum + arr.image[i] end
        \\print(sum, arr.changed)
    , "6072\ttrue\n");
}

test "hash field P1 end-to-end: bool field branch + konst store + proven copy, all ten legs" {
    // The full P1 shape from one loop: hload ty=.boolean feeding guard_true,
    // a comparison-result store, and a bool-proven cross-table copy. Byte-
    // identical across the ten-leg matrix (incl. native, where the hload tag
    // check and TAG_BOOL hstore arms carry the type discipline).
    try expectProgram(
        \\local obj = { packed = true, on = false }
        \\local src = { flag = true }
        \\local s = 0
        \\for i = 1, 200 do
        \\  if obj.packed then s = s + 2 else s = s + 1 end
        \\  obj.on = src.flag
        \\  obj.packed = (i < 150)
        \\end
        \\print(s, obj.packed, obj.on)
    , "350\tfalse\ttrue\n");
}

test "hash field P1 end-to-end: bool field type drift (bool->int->bool) side-exits and stays exact" {
    // Mid-loop the field turns int (the hload's fused tag exit must fire — it is
    // the bool field's ONLY pin) and later back to bool. Every tier must agree.
    try expectProgram(
        \\local obj = { flag = true }
        \\local s = 0
        \\for i = 1, 200 do
        \\  if obj.flag then s = s + 1 else s = s + 100 end
        \\  if i == 100 then obj.flag = 7 end
        \\  if i == 110 then obj.flag = false end
        \\end
        \\print(s, obj.flag)
    , "9110\tfalse\n");
}

test "hash field P1 end-to-end: C1 forwards a pending bool hstore to a same-iteration load" {
    // `o.f = v` sinks (a heap load precedes it); the immediately following
    // `if o.f` must forward the pending BOOL value ref (`forwardPendingHashLoad`
    // is type-agnostic — doc 43 P1 pins that with this test).
    try expectProgram(
        \\local o = { f = true, g = true }
        \\local s = 0
        \\for i = 1, 200 do
        \\  local v = o.g
        \\  o.f = v
        \\  if o.f then s = s + 1 end
        \\end
        \\print(s)
    , "200\n");
}

test "recorder (hash field): an absent constant-key access records a guarded nil" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // Metatable-free absence is a guarded load, not an unconditional nil.
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {x = 1}
        \\local c = 0
        \\for i = 1, 50 do if t.y then c = c + 1 end end
        \\print(c)
    , true);
    defer chunk.deinit();

    try testing.expect(vm.trace.registry.cache.items.len > 0);
    var witnessed = false;
    for (vm.trace.registry.cache.items) |ct| {
        for (ct.code.instrs) |ins| if (ins.op == .guard_absent) {
            witnessed = true;
        };
    }
    try testing.expect(witnessed);
    try testing.expect(!vm.trace.isRecording());
}

test "hash field (doc 45): a store after an absent read defers below the guard" {
    // C1 discipline for the absence slice: `guard_absent` counts as a heap
    // read, so the same-iteration present-cell store `t.x = i` must sink
    // BELOW it — an entry replay after a guard failure must re-run the read
    // against the unmutated heap and take the same branch (doc 45 D7: "a
    // following write cannot change which branch entry replay would take").
    // (A store to the absent key itself is unrecordable today — hash
    // insertion aborts — so the different-key deferral is the recordable
    // interplay; general tset ordering arrives with table construction.)
    try expectProgram(
        \\local t = { x = 1 }
        \\local c = 0
        \\for i = 1, 200 do
        \\  if t.y == nil then c = c + 1 end
        \\  t.x = i
        \\end
        \\print(c .. " " .. t.x)
    , "200 200\n");
}

test "recorder (hash field): a present field on a metatable-bearing table records (doc 77 §5.3)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // A present, constant-key, int field never consults the metatable. The
    // pinned cell's guard_hash exits if the slot goes absent, which is when
    // `__index` could fire.
    var chunk = try runForTrace(&vm, gpa,
        \\local t = setmetatable({x = 1}, {})
        \\local s = 0
        \\for i = 1, 50 do s = s + t.x end
        \\print(s)
    , true);
    defer chunk.deinit();

    var any_meta = false;
    var hash_guard = false;
    for (vm.trace.registry.cache.items) |t| {
        for (t.code.instrs) |ins| {
            if (ins.op == .guard_table and ins.aux & trace_ir.GUARD_TABLE_ANY_META != 0) any_meta = true;
            if (ins.op == .guard_hash) hash_guard = true;
        }
    }
    try testing.expect(any_meta);
    try testing.expect(hash_guard);
}

test "recorder (hash field): a field holding a coroutine aborts (no pin for that heap type)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // int/float/bool fields trace (doc 43 P1), function fields pin via
    // guard_func (P2), table fields via guard_table (P3), string fields via
    // guard_string and native fields at their consumer (doc 85). A coroutine
    // (like userdata) has no pin and aborts to tier-0.
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {x = coroutine.create(function() end)}
        \\local n = 0
        \\for i = 1, 50 do if t.x then n = n + 1 end end
        \\print(n)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.record_gate.count() >= 1); // doc 31: aborts gate RECORDING
    try testing.expect(!vm.trace.isRecording());
}

test "hash field doc 85: a string or native field under a truth test, then replaced by false; all ten legs" {
    // Any heap value is truthy, so the truth test needs no pin of its own:
    // the load's "some heap value" exit is what catches the `false`.
    try expectProgram(
        \\local t = { x = "hi", f = math.floor }
        \\local n = 0
        \\for i = 1, 200 do
        \\  if t.x then n = n + 1 end
        \\  if t.f then n = n + 2 end
        \\  if i == 120 then t.x = false end
        \\  if i == 160 then t.f = false end
        \\end
        \\print(n)
    , "440\n");
}

test "recorder (hash field): a computed (non-konst) string key records unseeded dynamic href" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `t[k]` with `k` a runtime string variable records `guard_string(k)` +
    // unseeded `href(t, k, aux=-1)` + `guard_hash` + `hload`.
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {a = 1}
        \\local k = "a"
        \\local s = 0
        \\for i = 1, 50 do s = s + t[k] end
        \\print(s)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const code = vm.trace.registry.cache.items[0].code;
    var saw_dyn_href = false;
    var saw_guard_string = false;
    for (code.instrs) |ins| {
        if (ins.op == .guard_string) saw_guard_string = true;
        if (ins.op == .href and code.instrs[ins.b].op != .konst and ins.aux == -1) saw_dyn_href = true;
    }
    try testing.expect(saw_guard_string);
    try testing.expect(saw_dyn_href);
}

// --- hash-cell alias classification after deferred stores (doc 08 §2026-08-20) --
// A hash-field load with hstores pending in the deferred-store buffer used to be a
// blanket abort. It now classifies each pending store against the load's (table
// ref, key konst): NO (different key, or an astore — a hash cell and an in-bounds
// array slot can never alias) keeps scanning and falls through to the heap read;
// MUST (same key konst + same table SSA ref) forwards the pending value with no
// re-emitted load chain; MAY (same key, *different* table refs) aborts fail-closed
// — never guard a runtime identity relation between loop-varying refs.

test "recorder (hash alias): different keys on one table classify NO — both RMWs record, neither load forwarded" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `t.b`'s read runs with `t.a`'s hstore still pending. Different key konst →
    // NO alias: the read falls through to a real heap load chain, both stores sink.
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {a = 0, b = 0}
        \\for i = 1, 50 do
        \\  t.a = t.a + 1
        \\  t.b = t.b + 2
        \\end
        \\print(t.a + t.b)
    , true);
    defer chunk.deinit();

    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    // Two heap reads (nothing forwarded), two sunk stores.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "hload"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "hstore"));
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
}

test "recorder (hash alias): same cell forwards MUST with last-writer-wins and no re-emitted load chain" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // Three reads of `t.x`, but only the FIRST touches the heap: the second RMW's
    // read forwards the first pending store's value, and `s = s + t.x` forwards the
    // *newest* pending store (last-writer-wins — the buffer is walked newest→oldest).
    // Both stores stay in the buffer and flush in source order at trace close.
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {x = 1}
        \\local s = 0
        \\for i = 1, 50 do
        \\  t.x = t.x + 1
        \\  t.x = t.x * 2
        \\  s = s + t.x
        \\end
        \\print(s)
    , true);
    defer chunk.deinit();

    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    // Structural: exactly ONE hload (the first read); the two forwarded reads emit
    // no href/guard_hash/hload of their own. The store side keeps its two hstores.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "hload"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "hstore"));
    // Ordered flush: the sunk stores appear after the load, in source order.
    const i_load = std.mem.indexOf(u8, text, "hload").?;
    const i_store = std.mem.indexOf(u8, text, "hstore").?;
    try testing.expect(i_load < i_store);
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
}

test "recorder (hash alias): every sunk hstore's VALUE ref carries its own numeric guard (the store-side type pin)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // The load-bearing structural assertion behind the type-drift e2e tests: the
    // upstream operand guards (recArith's) pin the store value in most reachable
    // shapes, so an e2e test alone cannot detect the loss of `recHashSet`'s
    // `guardNum` on the store VALUE — the pin that makes a drifted value side-exit
    // *before* the sunk write lands (and that keeps a MUST-forwarded read's type
    // honest). Assert it directly on the raw IR: each hstore's value operand (.b)
    // must be guarded by an earlier guard_int/guard_float ON THAT SAME REF.
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {n = 0}
        \\for i = 1, 50 do t.n = t.n + 1 end
        \\print(t.n)
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var n_hstore: usize = 0;
    for (t.code.instrs, 0..) |ins, i| {
        if (ins.op != .hstore) continue;
        n_hstore += 1;
        var pinned = false;
        for (t.code.instrs[0..i]) |prior| {
            if ((prior.op == .guard_int or prior.op == .guard_float) and prior.a == ins.b) {
                pinned = true;
                break;
            }
        }
        try testing.expect(pinned);
    }
    try testing.expect(n_hstore >= 1); // the loop above must have checked something
}

test "recorder (hash alias): same key through two table refs emits runtime ne guard (table identity)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `t` and `u` hold the SAME table at runtime, but they are different slots, so
    // the recorder materializes two distinct slot_load refs — it cannot prove they
    // alias (MUST) or don't (NO). The forwarding pass emits a runtime `ne` guard
    // on the table pointer identity: if they collide at runtime, side-exit.
    // Since `t` and `u` ARE the same table, the ne guard side-exits every iteration,
    // making the trace effectively dead (always side-exits), but it still records.
    var chunk = try runForTrace(&vm, gpa,
        \\local t = {x = 0}
        \\local u = t
        \\local s = 0
        \\for i = 1, 50 do
        \\  t.x = t.x + 1
        \\  s = s + u.x
        \\end
        \\print(s)
    , true);
    defer chunk.deinit();

    // The trace now commits (with ne guard on table identity) instead of aborting.
    // Verify correctness: at runtime the ne guard side-exits every iteration
    // (t == u), so tier-0 handles the actual computation — but the recording
    // succeeds. Verify correct output across all tiers.
    try expectProgram(
        \\local t = {x = 0}
        \\local u = t
        \\local s = 0
        \\for i = 1, 50 do
        \\  t.x = t.x + 1
        \\  s = s + u.x
        \\end
        \\print(s)
    , "1275\n");
}

test "recorder (hash alias): a pending astore never aliases a hash load (NO) — mixed loop records" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `t.x`'s read runs with `q[1]`'s astore pending. An in-bounds astore can't
    // grow/migrate the table, and a hash cell is never an array slot, so the
    // classification is airtight NO: the hash read falls through and both record.
    var chunk = try runForTrace(&vm, gpa,
        \\local q = {0}
        \\local t = {x = 5}
        \\local s = 0
        \\for i = 1, 50 do
        \\  q[1] = q[1] + 1
        \\  s = s + t.x
        \\end
        \\print(s + q[1])
    , true);
    defer chunk.deinit();

    var buf: [8192]u8 = undefined;
    const text = try dumpTrace(&buf, &vm);
    try testing.expect(std.mem.indexOf(u8, text, "astore") != null);
    try testing.expect(std.mem.indexOf(u8, text, "hload") != null);
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
}

test "hash alias e2e: nbody-shaped multi-field RMW loop is byte-identical across all legs" {
    // The type specimen this classification unblocks: nbody's `advance` defers
    // `bj.vx`'s hstore, then immediately reads `bj.vy` — pre-classification that
    // read was a blanket abort, so the whole O(n²) inner loop never traced. The
    // expected text is pinned from tier-0; every GC×trace-mode leg must reproduce
    // it exactly.
    try expectProgram(
        \\local b1 = {x = 0.0, vx = 1.0, vy = 2.0}
        \\local b2 = {x = 5.0, vx = -1.0, vy = 0.5}
        \\for i = 1, 100 do
        \\  local d = b2.x - b1.x
        \\  b1.vx = b1.vx + d * 0.01
        \\  b1.vy = b1.vy + d * 0.02
        \\  b2.vx = b2.vx - d * 0.01
        \\  b2.vy = b2.vy - d * 0.02
        \\  b1.x = b1.x + b1.vx * 0.001
        \\  b2.x = b2.x + b2.vx * 0.001
        \\end
        \\print(b1.x)
        \\print(b2.x)
        \\print(b1.vy)
    ,
        "0.34497907760571167\n4.655020922394289\n11.475260731016911\n",
    );
}

test "hash alias e2e: type drift on a MUST-forwarded cell side-exits cleanly" {
    // `t.x` is int while the trace records; iteration 60 stores a float off-trace
    // (the `i == 60` branch side-exits first). On re-entry the load's guard_int
    // fails and deopts — the forwarded reads must not have weakened the type pin.
    try expectProgram(
        \\local t = {x = 0}
        \\local s = 0
        \\for i = 1, 100 do
        \\  t.x = t.x + 1
        \\  s = s + t.x
        \\  if i == 60 then t.x = 0.5 end
        \\end
        \\print(s)
        \\print(t.x)
    ,
        "2670\n40.5\n",
    );
}

test "hash alias e2e: a side exit after a NO-classified read flushes the deferred store exactly once" {
    // The astore is pending when `t.x`'s NO-classified read records; the `i % 30`
    // branch side-exits mid-iteration. Deopt must replay the deferred store exactly
    // once — a double flush or a lost store diverges `q[1]` or `s` in some mode.
    try expectProgram(
        \\local q = {0}
        \\local t = {x = 1}
        \\local s = 0
        \\for i = 1, 100 do
        \\  q[1] = q[1] + 1
        \\  s = s + t.x
        \\  if i % 30 == 0 then s = s + 1000 end
        \\end
        \\print(s)
        \\print(q[1])
    ,
        "3100\n100\n",
    );
}

test "hash alias e2e: same-cell double store + forwarded read executes last-writer-wins in every leg" {
    // The executable counterpart of the structural last-writer-wins test: two
    // successive stores to `t.x` per iteration (the second RMW's read MUST-forwards
    // the first pending store; `s`'s read MUST-forwards the second), then both
    // pending hstores flush in source order at trace close. A wrong walk direction
    // (oldest→newest) or a wrong flush order diverges `s` and the final `t.x`.
    try expectProgram(
        \\local t = {x = 1}
        \\local s = 0
        \\for i = 1, 100 do
        \\  t.x = t.x + 1
        \\  t.x = t.x + i
        \\  s = s + t.x
        \\end
        \\print(s)
        \\print(t.x)
    ,
        "176850\n5151\n",
    );
}

test "hash alias e2e: store-VALUE type drift is caught before the forwarded read uses it" {
    // Complements the cell-drift test above: here `t.x` is still an int at loop
    // entry on the drift iteration — it is the freshly *stored* value (`t.x + inc`)
    // whose type flips when `inc` becomes float. The guards recorded up-stream of
    // the store (the operand type pins / the store-side `guardNum`) must side-exit
    // BEFORE the forwarded read (`s = s + t.x`) consumes a wrongly-typed pending
    // value; tier-0 then re-runs the whole iteration, keeping every leg identical.
    try expectProgram(
        \\local t = {x = 0}
        \\local s = 0
        \\local inc = 1
        \\for i = 1, 100 do
        \\  t.x = t.x + inc
        \\  s = s + t.x
        \\  if i == 60 then inc = 0.5 end
        \\end
        \\print(s)
        \\print(t.x)
    ,
        "4640\n80\n",
    );
}

test "doc 30 c5: the pattern/str2num loop runs NATIVELY end-to-end — find/match x2/tonumber + gmatch for-in, record/replay parity" {
    // The arc's flagship: the four recorded shapes in bench form (hoisted
    // builtins, TWO match calls in one body — interleaved projections against
    // different subjects — and tonumber over a match projection), plus the
    // composite gmatch for-in, through the full pipeline (record → tropt →
    // native) under effect RECORDING. Proves (a) byte parity with tier-0,
    // (b) native really entered, (c) the committed traces carry the doc 30
    // ops (sfindp, two smatch in ONE trace, str2num_i, and the sgmatch/
    // sgm_setpos composite with its guard_table state pin), (d) pattern
    // callouts log NO effects (pure by construction), and (e) a replay-mode
    // rerun re-records from scratch and reproduces the output byte-identically.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local find, match, gmatch = string.find, string.match, string.gmatch
        \\local text = "key=value; name=mahina; year=2026; lang=zig"
        \\local acc = 0
        \\for i = 1, 100 do
        \\  local s, e = find(text, "year", 1, true)
        \\  acc = acc + s + e
        \\  local k, v = match(text, "(%w+)=(%w+)")
        \\  acc = acc + #k + #v
        \\  local d = match("item-00420-x", "%d+")
        \\  acc = acc + tonumber(d)
        \\end
        \\for w in gmatch(text, "%a+") do
        \\  acc = acc + #w
        \\end
        \\print(acc)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var t0_out: [64]u8 = undefined;
    var t0_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        t0_len = sink.buffered().len;
        @memcpy(t0_out[0..t0_len], sink.buffered());
        try testing.expect(t0_len > 0);
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotloop = 4;
    vm.effect_mode = .record;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(t0_out[0..t0_len], sink.buffered());
    try testing.expect(vm.trace.entries > 0);
    if (@import("nativegen.zig").is_x64_linux)
        try testing.expect(vm.trace.native_entries > 0);
    // Pattern callouts are PURE: nothing may enter the effect log.
    try testing.expectEqual(@as(usize, 0), vm.effect_log.entries.items.len);

    // Structural: one committed trace carries the numeric-for body's ops —
    // sfindp (plain find, konst-folded end index), TWO smatch (interleaved
    // projections, different subjects), scap_str captures, and str2num_i
    // (tonumber over the %d+ projection). A separate trace carries the
    // gmatch composite: sgmatch + deferred sgm_setpos + scap_str.
    var found_body = false;
    var found_gm = false;
    for (vm.trace.registry.cache.items) |t| {
        var n_smatch: usize = 0;
        var has_sfindp = false;
        var has_str2num = false;
        var has_scap_str = false;
        var has_sgmatch = false;
        var has_setpos = false;
        for (t.code.instrs) |ins| switch (ins.op) {
            .smatch => n_smatch += 1,
            .sfindp => has_sfindp = true,
            .str2num_i => has_str2num = true,
            .scap_str => has_scap_str = true,
            .sgmatch => has_sgmatch = true,
            .sgm_setpos => has_setpos = true,
            else => {},
        };
        if (has_sfindp and n_smatch == 2 and has_str2num and has_scap_str) found_body = true;
        if (has_sgmatch and has_setpos and has_scap_str) found_gm = true;
    }
    try testing.expect(found_body);
    try testing.expect(found_gm);

    // Replay leg: mode flip, cursor reset — traces re-record during replay,
    // output byte-identical, the log stays empty (nothing to consume: the
    // whole program is deterministic pure compute).
    vm.effect_mode = .replay;
    vm.effect_cursor = 0;
    var rep_buf: [64]u8 = undefined;
    var rep_sink = io.Writer.fixed(&rep_buf);
    vm.out = &rep_sink;
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(t0_out[0..t0_len], rep_sink.buffered());
    try testing.expectEqual(@as(usize, 0), vm.effect_log.entries.items.len);
}

test "doc 30 c5: guard_sid identity pin — a pattern rebound between loop runs side-exits and re-records with the new census" {
    // §9 identity-guard shape: the pattern reaches the loop as a non-konst
    // local (a function parameter), so the arm pins it by IDENTITY
    // (guard_string + guard_sid vs the konst pool). A second run of the same
    // loop with a DIFFERENT pattern must fail the pin — never reuse the old
    // census — and produce tier-0-identical output; the machinery then
    // re-records against the new pattern.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local match = string.match
        \\local text = "abc 12345 def"
        \\local function scan(pat)
        \\  local acc = 0
        \\  for i = 1, 50 do
        \\    local m = match(text, pat)
        \\    acc = acc + #m
        \\  end
        \\  return acc
        \\end
        \\print(scan("%a+") + scan("%d+") + scan("%a+ %d+"))
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var t0_out: [64]u8 = undefined;
    var t0_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        t0_len = sink.buffered().len;
        @memcpy(t0_out[0..t0_len], sink.buffered());
        try testing.expect(t0_len > 0);
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(t0_out[0..t0_len], sink.buffered());
    try testing.expect(vm.trace.entries > 0);

    // The identity pin must be present in a committed trace, and its aux is
    // a konst-pool id whose const IS the pinned pattern string.
    var found_sid = false;
    for (vm.trace.registry.cache.items) |t| {
        for (t.code.instrs) |ins| {
            if (ins.op != .guard_sid) continue;
            found_sid = true;
            try testing.expect(ins.aux >= 0 and ins.aux < t.code.consts.len);
            const kv = t.code.consts[@intCast(ins.aux)];
            try testing.expect(kv.isHeap() and kv.heapType() == .string);
        }
    }
    try testing.expect(found_sid);
}

// ---------------------------------------------------------------------------
// Doc 43 P5: closed-cell upvalue stores (uref / uload / ustore, scalar v1).
// ---------------------------------------------------------------------------

test "recorder (upvalue cell, P5): a write-only closed-cell store records uref+ustore on the FIRST attempt" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `last = i` never READS the cell inside the loop, so no snapshot seed
    // exists for it and the store is admitted on the very first recording —
    // no `.upvalue_mutable` memo round-trip. The factory shape matters: the
    // cell must be CLOSED (make() returned) or recSetUpval declines.
    var chunk = try runForTrace(&vm, gpa,
        \\local function make()
        \\  local last = 0
        \\  return function(n)
        \\    for i = 1, n do last = i end
        \\    return last
        \\  end
        \\end
        \\local f = make()
        \\print(f(50))
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(u32, 0), vm.trace.record_gate.count());
    const t = vm.trace.registry.cache.items[0];
    var n_uref: usize = 0;
    var saw_ustore = false;
    for (t.code.instrs) |ins| {
        if (ins.op == .uref) n_uref += 1;
        if (ins.op == .ustore) saw_ustore = true;
        try testing.expect(ins.op != .uload); // pure write: no routed read
    }
    try testing.expectEqual(@as(usize, 1), n_uref); // one alias class → one uref
    try testing.expect(saw_ustore);
    // Exactly one upvalue_cell seed, and it is the WRITER (not a verifier).
    var n_cell_seeds: usize = 0;
    for (t.code.inputs) |seed| {
        if (seed.kind == .upvalue_cell) {
            n_cell_seeds += 1;
            try testing.expect(!seed.verify);
        }
    }
    try testing.expectEqual(@as(usize, 1), n_cell_seeds);
}

test "recorder (upvalue cell, P5): an RMW (c = c + 1) aborts once with the memo, then the retry records uref+uload+ustore" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // First attempt: the read routes to a snapshot seed (registering the cell in
    // `snapshot_read_cells`), so the store aborts `.upvalue_mutable` and memos the
    // anchor. The record gate's first window is backoff_base (128 ticks), so 400
    // iterations guarantee a retry — which routes the read through uload from the
    // start and commits.
    var chunk = try runForTrace(&vm, gpa,
        \\local function make()
        \\  local count = 0
        \\  return function(n)
        \\    for i = 1, n do count = count + 1 end
        \\    return count
        \\  end
        \\end
        \\local f = make()
        \\print(f(400))
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.record_gate.count() >= 1); // the memoized first abort struck the gate
    const t = vm.trace.registry.cache.items[0];
    var n_uref: usize = 0;
    var saw_uload = false;
    var saw_ustore = false;
    for (t.code.instrs) |ins| {
        if (ins.op == .uref) n_uref += 1;
        if (ins.op == .uload) saw_uload = true;
        if (ins.op == .ustore) saw_ustore = true;
    }
    try testing.expectEqual(@as(usize, 1), n_uref);
    try testing.expect(saw_uload);
    try testing.expect(saw_ustore);
}

test "recorder (upvalue cell, P5): two access paths to ONE cell share the uref and add a VERIFIER seed" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `setter` (inlined callee) and the anchor closure both close over the same
    // `x`. The retry records the first path as the class WRITER; the second path
    // resolves the same cell → same uref, plus a verify=true seed that re-proves
    // the record-time aliasing at every future entry (the s1-into-f2 trap).
    // 400 `setter` calls would also head-trace its body (doc 44); park hot-call
    // counting — this test pins the LOOP anchor's cache shape.
    vm.trace.config.hotcall = std.math.maxInt(u32);
    var chunk = try runForTrace(&vm, gpa,
        \\local function make()
        \\  local x = 0
        \\  local setter = function(d) x = x + d end
        \\  local f = function(n)
        \\    for i = 1, n do setter(2); x = x + 1 end
        \\    return x
        \\  end
        \\  return f
        \\end
        \\local f = make()
        \\print(f(400))
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    var n_uref: usize = 0;
    var saw_ustore = false;
    for (t.code.instrs) |ins| {
        if (ins.op == .uref) n_uref += 1;
        if (ins.op == .ustore) saw_ustore = true;
    }
    try testing.expectEqual(@as(usize, 1), n_uref); // ONE cell → ONE class → ONE uref
    try testing.expect(saw_ustore);
    var n_writer: usize = 0;
    var n_verifier: usize = 0;
    for (t.code.inputs) |seed| {
        if (seed.kind != .upvalue_cell) continue;
        if (seed.verify) n_verifier += 1 else n_writer += 1;
    }
    try testing.expectEqual(@as(usize, 1), n_writer);
    try testing.expectEqual(@as(usize, 1), n_verifier);
}

test "recorder (upvalue cell, P5): a store to an OPEN cell aborts (no trace)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `n` still lives on outer's active frame, so the cell is OPEN: the pointer
    // `&cell.loc.closed` doesn't exist yet and open-cell stores write through the
    // stack — v1 declines the shape entirely (fail closed, doc 43 §8).
    var chunk = try runForTrace(&vm, gpa,
        \\local function outer()
        \\  local n = 0
        \\  local function bump() n = n + 1 end
        \\  for i = 1, 50 do bump() end
        \\  return n
        \\end
        \\print(outer())
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.record_gate.count() >= 1);
    try testing.expect(!vm.trace.isRecording());
}

test "recorder (upvalue cell, P5): a HEAP-valued store aborts fail-closed (scalar v1)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // The stored value is a string konst — not int/float/bool. The scalar bar
    // sits BEFORE the mutable-read bar in recSetUpval, so this unfixable shape
    // aborts .bad_type without memoizing a pointless retry.
    var chunk = try runForTrace(&vm, gpa,
        \\local function make()
        \\  local s = "a"
        \\  return function(n)
        \\    for i = 1, n do s = "b" end
        \\    return s
        \\  end
        \\end
        \\local f = make()
        \\print(f(50))
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.record_gate.count() >= 1);
    try testing.expect(!vm.trace.isRecording());
}

test "recorder (upvalue cell, P5): an hload-backed (computed) callee's upvalue access aborts — the P2×P5 invariant" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `t.inc` is an hload'd function field (P2 inlines it fine), but its body
    // touches an upvalue: the access path needs a slot_load-backed callee to be
    // re-resolvable at entry, and an hload result is not one — abort, no trace.
    // 400 `t.inc()` calls would also head-trace its body (doc 44, a closed-cell
    // RMW that records fine as a head); park hot-call counting — this test pins
    // the LOOP anchor's abort.
    vm.trace.config.hotcall = std.math.maxInt(u32);
    var chunk = try runForTrace(&vm, gpa,
        \\local function make()
        \\  local c = 0
        \\  return { inc = function() c = c + 1 end }
        \\end
        \\local t = make()
        \\for i = 1, 400 do t.inc() end
        \\print("done")
    , true);
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.record_gate.count() >= 1);
    try testing.expect(!vm.trace.isRecording());
}

test "upvalue cell P5 end-to-end: steady-state counter closure (RMW via memo retry), all ten legs" {
    // The doc 43 §8 headline shape: a closed-over accumulator mutated every
    // iteration. First attempt memos, the retry commits uref/uload/ustore, and
    // the remaining iterations run on the trace; the second call re-seeds the
    // same cell and continues. Byte-identical across the ten-leg matrix.
    try expectProgram(
        \\local function make()
        \\  local count = 0
        \\  return function(n)
        \\    for i = 1, n do count = count + i end
        \\    return count
        \\  end
        \\end
        \\local f = make()
        \\print(f(500), f(3))
    , "125250\t125256\n");
}

test "upvalue cell P5 end-to-end: same-proto closure swap REBINDS the cell seed (g must not mutate f's cell)" {
    // The trace is recorded against f's cell; g enters the same anchor with its
    // OWN cell. The seed re-resolves per entry (the .upvalue snapshot-seed
    // discipline), so native writes must land in g's cell — a baked record-time
    // pointer would corrupt f. f(1) then proves f's cell was untouched by g.
    try expectProgram(
        \\local function make()
        \\  local c = 0
        \\  return function(n)
        \\    for i = 1, n do c = c + 1 end
        \\    return c
        \\  end
        \\end
        \\local f, g = make(), make()
        \\print(f(400), g(400), f(1))
    , "400\t400\t401\n");
}

test "upvalue cell P5 end-to-end: a verify-seed mismatch DECLINES the entry (record-time aliasing broken), stays exact" {
    // Recorded from f1, where `inc` IS f1's own setter: the verifier seed proves
    // inc's cell == the anchor's x cell. f2 borrows f1's setter (same proto — the
    // guard_func pin passes!), so only the verifier stands between the trace and
    // silently collapsing f2's two distinct cells into one. Every leg must agree:
    //   f1(400): 400·(2+1)            → 1200
    //   f2(400): f2.x gets +1/iter    → 400   (inc adds +2/iter to f1.x → 2000)
    //   f1(2):   2000 + 2·(2+1)       → 2006
    try expectProgram(
        \\local function make(inc)
        \\  local x = 0
        \\  local setter = function(d) x = x + d end
        \\  if inc == nil then inc = setter end
        \\  local f = function(n)
        \\    for i = 1, n do inc(2); x = x + 1 end
        \\    return x
        \\  end
        \\  return f, setter
        \\end
        \\local f1, s1 = make(nil)
        \\local f2, s2 = make(s1)
        \\print(f1(400), f2(400), f1(2))
    , "1200\t400\t2006\n");
}

test "upvalue cell P5 end-to-end: mixed ustore + hstore in one loop (C1 sinking + loop-done flush), all ten legs" {
    // `total` is a closed-cell RMW (uload → ustore) and `t.sum` a hash-field
    // store; the uload makes the trace heap-loading, so BOTH stores defer
    // through pending_stores and flush in order — including at the numeric
    // loop-done boundary (tier-1a flushNumericForLoopDone + the native linked
    // snapshot twin, whose whitelist now admits ustore).
    try expectProgram(
        \\local function make()
        \\  local total = 0
        \\  return function(t, n)
        \\    for i = 1, n do
        \\      total = total + i
        \\      t.sum = total
        \\    end
        \\    return total
        \\  end
        \\end
        \\local f = make()
        \\local acc = { sum = 0 }
        \\print(f(acc, 500), acc.sum)
    , "125250\t125250\n");
}

// ---------------------------------------------------------------------------
// Doc 44 P0: function-head anchors — hot-call counting → `.head` recording →
// `.terminal` close. Recording shape only: head *entry* (the `jfunc_head`
// patch) is P0 layer 4 and gets its own end-to-end tests when it lands.
// ---------------------------------------------------------------------------

/// `runForTrace` with a small `hotcall`, so a handful of straight-line calls
/// arms a function-head anchor. The default (112) would need an outer loop,
/// and that loop's own back-edge anchor would go hot first and muddy the
/// cache-shape assertions below.
fn runForHeadTrace(vm: *Vm, gpa: std.mem.Allocator, source: [:0]const u8) !compiler.Chunk {
    vm.trace.config.hotcall = 4;
    return runForTrace(vm, gpa, source, true);
}

test "recorder (head, doc 44 P0): a hot non-recursive call records a head trace closed by terminal/return_interp" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // Straight-line calls only — no loops, so the ONLY possible anchor is the
    // function head. Entry #4 trips `hotcall`, the pending anchor is consumed
    // at `add`'s pc 0, and the depth-0 `ret` closes the trace with a terminal.
    var chunk = try runForHeadTrace(&vm, gpa,
        \\local function add(a, b) return a + b end
        \\local r = 0
        \\r = add(r, 1)
        \\r = add(r, 2)
        \\r = add(r, 3)
        \\r = add(r, 4)
        \\r = add(r, 5)
        \\print(r)
    );
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(u32, 0), vm.trace.record_gate.count());
    const t = vm.trace.registry.cache.items[0];
    // Head identity: the sentinel pc, never bytecode pc 0.
    try testing.expectEqual(trace.FUNC_HEAD_PC, t.code.anchor.pc);
    // The terminator is the terminal, not a back-edge `loop`.
    const last = t.code.instrs[t.code.instrs.len - 1];
    try testing.expectEqual(trace.trace_ir.IrOp.terminal, last.op);
    try testing.expectEqual(
        @backingInt(trace.trace_ir.TerminalKind.return_interp),
        last.a,
    );
    // The end state publishes through φ writeback rows: `a + b` defines at
    // least one depth-0 slot the resumed `ret` will read.
    var saw_phi = false;
    for (t.code.instrs) |ins| {
        if (ins.op == .phi) saw_phi = true;
    }
    try testing.expect(saw_phi);
}

test "recorder (head, doc 44 P0): fib-shaped recursion records a head trace closed by terminal/self_call_interp" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // fib(12) → fib(11) → fib(10) → fib(9): the 4th entry (n = 9) arms the
    // head, takes the recursive branch, and the depth-0 self-call closes the
    // trace with `self_call_interp` — tier-0 re-executes the call generically.
    var chunk = try runForHeadTrace(&vm, gpa,
        \\local function fib(n)
        \\  if n < 2 then return n end
        \\  return fib(n - 1) + fib(n - 2)
        \\end
        \\print(fib(12))
    );
    defer chunk.deinit();

    // Doc 44 D12b: the same warmup now also forms CONTINUATION traces at
    // fib's two post-call resume pcs (returns count at `hotcall` too) — one
    // closing self_call_interp (after fib(n-1), the `+ fib(n-2)` call), one
    // return_interp (after fib(n-2), the add + ret). Count by kind.
    try testing.expectEqual(@as(u32, 0), vm.trace.record_gate.count());
    var heads: usize = 0;
    var conts: usize = 0;
    var saw_cont_self_call = false;
    var saw_cont_return = false;
    for (vm.trace.registry.cache.items) |t| {
        const last = t.code.instrs[t.code.instrs.len - 1];
        switch (trace.anchorKind(t.code.anchor.pc)) {
            .head => {
                heads += 1;
                try testing.expectEqual(trace.trace_ir.IrOp.terminal, last.op);
                try testing.expectEqual(
                    @backingInt(trace.trace_ir.TerminalKind.self_call_interp),
                    last.a,
                );
            },
            .cont => {
                conts += 1;
                try testing.expectEqual(trace.trace_ir.IrOp.terminal, last.op);
                switch (@as(trace.trace_ir.TerminalKind, @fromBackingInt(@intCast(@as(u16, @intCast(last.a)))))) {
                    .self_call_interp => saw_cont_self_call = true,
                    .return_interp => saw_cont_return = true,
                    .call_interp, .backedge_interp => return error.TestUnexpectedResult, // no host calls or loops in fib
                    .return_closed_interp => return error.TestUnexpectedResult, // no to-be-closed variables in fib
                }
            },
            .loop => return error.TestUnexpectedResult, // no loops in this program
            .framed => return error.TestUnexpectedResult, // a self-call is never inlined
        }
    }
    try testing.expectEqual(@as(usize, 1), heads);
    try testing.expectEqual(@as(usize, 2), conts);
    try testing.expect(saw_cont_self_call and saw_cont_return);
}

test "head exclusion (doc 44 D1): a head trace's guards never classify as bridge or loop-done, and contribute no successor edges" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // The real recorded fib head trace: its base-case branch guard carries
    // `.branch_cond` provenance with slot-bound φs below it — exactly the
    // shape `classifyBridgeCandidate`'s structural checks alone would admit
    // (the `exit_pc >= anchor.pc` cut is vacuous against the sentinel). The
    // D1 kind checks must refuse every classifier at every index.
    var chunk = try runForHeadTrace(&vm, gpa,
        \\local function fib(n)
        \\  if n < 2 then return n end
        \\  return fib(n - 1) + fib(n - 2)
        \\end
        \\print(fib(12))
    );
    defer chunk.deinit();

    // Doc 44 D12b: the warmup now commits ONE head trace plus fib's two cont
    // traces — and the D1 exclusions must hold for EVERY one-shot trace
    // (head and cont alike), so run the classifier sweep over all of them.
    try testing.expectEqual(@as(usize, 3), vm.trace.registry.cache.items.len);
    var heads: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        try testing.expect(trace.anchorKind(t.code.anchor.pc) != .loop);
        if (trace.anchorKind(t.code.anchor.pc) == .head) heads += 1;

        for (0..t.code.instrs.len) |i| {
            // Site 1 (trace_code.zig): loop-region bridging.
            try testing.expect(!t.code.classifyBridgeCandidate(i));
            try testing.expect(!t.code.isBridgeCandidate(i));
            // Site 2 (trace_code.zig): the loop-done guard classifier twin.
            try testing.expect(!t.code.isNumericForLoopDoneGuard(i));
            // Site 3 (trace.zig): the arming-side loop-done classifier.
            try testing.expect(!trace.isLoopDoneGuardIndex(t, i));
        }
        // Site 4 (trace_link.zig): the structural successor graph — no edge
        // from any one-shot trace's keyed exits.
        for (t.code.exit_prov) |ep| {
            try testing.expectEqual(
                @as(?trace.TraceState.SuccAnchor, null),
                vm.trace.resolveSuccessorAnchor(t, ep),
            );
        }
    }
    try testing.expectEqual(@as(usize, 1), heads);
}

test "recorder (cont, doc 44 D12b): a hot NON-recursive call site forms a continuation trace closed by return_interp" {
    // The generality pin: cont anchors are any hot call site's continuation,
    // not a recursion feature. `f` returns into `g` 40 times; at hotcall=4
    // the resume pc in `g` arms a `.cont` recording whose straight-line
    // continuation (`+ 1`, depth-0 ret) closes return_interp. The driver
    // loop is kept cold (hotloop huge) so the only committed traces are the
    // one-shot family's; the resume pc AFTER `g(i)` sits inside the loop
    // body, so its cont recording aborts `.cont_backedge` into the record
    // gate (asserted cont-kind, the designed loop-yielding refusal).
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local function f(x) return x * 2 end
        \\local function g(x) return f(x) + 1 end
        \\local total = 0
        \\for i = 1, 40 do total = total + g(i) end
        \\print(total)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = false;
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 1 << 24; // driver loop never arms
    vm.trace.config.hotcall = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("1680\n", sink.buffered());

    var cont_return = false;
    for (vm.trace.registry.cache.items) |t| {
        try testing.expect(trace.anchorKind(t.code.anchor.pc) != .loop);
        if (trace.anchorKind(t.code.anchor.pc) != .cont) continue;
        const last = t.code.instrs[t.code.instrs.len - 1];
        try testing.expectEqual(trace.trace_ir.IrOp.terminal, last.op);
        if (last.a == @backingInt(trace.trace_ir.TerminalKind.return_interp))
            cont_return = true;
    }
    try testing.expect(cont_return);
    // The in-loop resume pc's recording died on the back-edge, cont-gated.
    var saw_cont_gate = false;
    var it = vm.trace.record_gate.iterator();
    while (it.next()) |e| {
        if (trace.anchorKind(e.key_ptr.pc) == .cont) saw_cont_gate = true;
    }
    try testing.expect(saw_cont_gate);
}

test "cont collision refusal (doc 44 D12b): a resume pc holding a patchable-op site forms no cont anchor" {
    // `for i = 1, 8 do f(i) end` with the call as the body's last statement:
    // f's resume pc holds the loop's own `for_loop` back-edge — the exact pc
    // a `jfor_loop` patch would claim if the loop got hot. The physical-pc
    // collision rule (round 6 change 3) refuses cont formation at any such
    // site outright — no counter entry, no recording, no patch —
    // conservatively by OP via `patchedEntryOp` (fail-closed is the v1
    // contract; a multiplexed entry opcode is the recorded durable
    // follow-up).
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local function f(i) return i < 40 end
        \\for i = 1, 8 do f(i) end
        \\print("done")
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = false;
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 1 << 24; // isolate: the repeat loop never arms
    vm.trace.config.hotcall = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("done\n", sink.buffered());

    // The shape premise, pinned so a compiler change can't silently turn
    // this into a plain formation test: f's resume pc holds a patchable op
    // (the numeric for's own back-edge).
    var call_pc: ?usize = null;
    for (chunk.proto.code, 0..) |ins, ii| {
        if (ins.op == .call and call_pc == null) call_pc = ii;
    }
    try testing.expect(chunk.proto.code[call_pc.? + 1].op == .for_loop);
    // Stronger than "no cont trace": the collision rule bars COUNTING, so no
    // cont-kind key may exist in the warming counters or gates at all.
    var cit = vm.trace.counters.iterator();
    while (cit.next()) |e|
        try testing.expect(trace.anchorKind(e.key_ptr.pc) != .cont);
    var git = vm.trace.record_gate.iterator();
    while (git.next()) |e|
        try testing.expect(trace.anchorKind(e.key_ptr.pc) != .cont);
    for (vm.trace.registry.cache.items) |t|
        try testing.expect(trace.anchorKind(t.code.anchor.pc) != .cont);
}

test "self-terminal refusal (doc 44): a head or resume pc holding its `ret` forms no anchor" {
    // `e`'s pc 0 is its `ret`, and `v`'s recursive call is followed by its
    // `ret`. A one-shot trace at either pc closes at its own entry and
    // resumes tier-0 at its patched pc, which re-entered the trace forever
    // (the program hung once `e` went hot). Executing traces here proves
    // the run completes. Such a pc counts like any other, but its anchor
    // is refused at the threshold: it never arms, strikes or commits.
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local function e() end
        \\local function v(n) if n == 0 then return end v(n - 1) end
        \\local c = 0
        \\for i = 1, 40 do e() v(3) c = c + 1 end
        \\print(c)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.hotloop = 1 << 24; // the driver loop never arms
    vm.trace.config.hotcall = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("40\n", sink.buffered());

    // The shape premise: `e` is only its `ret`, and `v`'s call is followed
    // by one.
    const e = chunk.proto.protos[0].code;
    try testing.expectEqual(bytecode.OpCode.ret, e[0].op);
    const v = chunk.proto.protos[1].code;
    var call_then_ret = false;
    for (v[0 .. v.len - 1], 0..) |ins, i| {
        if (ins.op == .call and v[i + 1].op == .ret) call_then_ret = true;
    }
    try testing.expect(call_then_ret);
    // Neither pc counts into `counters`, gates, or commits: `.ret` heads and
    // resume pcs are refused before the counter (and `.ret` resume pcs settle).
    const atRet = struct {
        fn f(key: trace.AnchorKey) bool {
            if (trace.anchorKind(key.pc) == .loop) return false;
            return key.proto.code[trace.entryPc(key.pc)].op == .ret;
        }
    }.f;
    var hot: usize = 0;
    var cit = vm.trace.counters.iterator();
    while (cit.next()) |entry| {
        if (atRet(entry.key_ptr.*)) hot += 1;
    }
    try testing.expectEqual(@as(usize, 0), hot);
    var git = vm.trace.record_gate.iterator();
    while (git.next()) |entry| try testing.expect(!atRet(entry.key_ptr.*));
    for (vm.trace.registry.cache.items) |t| try testing.expect(!atRet(t.code.anchor));
}

test "recorder (head, doc 44 P0): a vararg callee never counts and never arms" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `onCallEntry` refuses vararg protos outright (doc 44 D2): no counter,
    // no pending anchor, no gate strike — six entries leave the cache empty.
    var chunk = try runForHeadTrace(&vm, gpa,
        \\local function f(...) return 1 end
        \\f() f() f() f() f() f()
        \\print("done")
    );
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(u32, 0), vm.trace.record_gate.count());
    try testing.expect(!vm.trace.isRecording());
}

test "head e2e (doc 44 P0): recursive fib steady state — head trace enters via jfunc_head, all ten legs" {
    // The arc's headline shape: fib records a `.head` trace closed by
    // `terminal/self_call_interp` (committed mid-run at the default
    // hotcall=112), the commit installs the pc-0 `jfunc_head` patch, and
    // every later fib entry runs the traced prefix on tier-1a, resuming
    // tier-0 at the unexecuted self-call. Base-case entries (n < 2) fail
    // the branch guard and deopt to pc 0 with regs untouched. Byte-identical
    // across the ten-leg matrix.
    try expectProgram(
        \\local function fib(n)
        \\  if n < 2 then return n end
        \\  return fib(n - 1) + fib(n - 2)
        \\end
        \\print(fib(18))
    , "2584\n");
}

test "head e2e (doc 44 P0): hot non-recursive call — terminal/return_interp resumes at the ret, all ten legs" {
    // A straight-line callee crossing hotcall inside a hot LOOP: the loop
    // trace goes hot first (inlining the call), the head anchor arms off the
    // still-interpreted warmup calls, and both coexist — the head's terminal
    // publishes the summed temp the resumed `ret` returns.
    try expectProgram(
        \\local function mix(a, b)
        \\  local s = a + b
        \\  return s * 2 - a
        \\end
        \\local acc = 0
        \\for i = 1, 300 do acc = acc + mix(acc % 7, i) end
        \\print(acc)
    , "91191\n");
}

test "head e2e (doc 44 P0): head trace with an upvalue read seed — same-proto closure swap re-resolves, all ten legs" {
    // The callee reads a closed-over scalar: the head trace carries an
    // `.upvalue` snapshot seed that must re-resolve per entry through the
    // ENTERING closure (g's cell, not record-time f's). f then proves its
    // own cell was never touched by g's entries.
    try expectProgram(
        \\local function make(k)
        \\  return function(x) return x + k end
        \\end
        \\local f, g = make(10), make(1000)
        \\local a = 0
        \\for i = 1, 200 do a = a + f(i) end
        \\local b = 0
        \\for i = 1, 200 do b = b + g(i) end
        \\print(a, b)
    , "22100\t220100\n");
}

test "head e2e (doc 44 D8): non-recursive two-path head — alternating calls grow a path sibling, all ten legs" {
    // Z-6 pin: head path siblings are general path-polymorphic
    // specialization, not a recursion feature. `pick` splits at its head on
    // the sign of `n`; strictly alternating calls guarantee whichever path
    // the incumbent records, every other call zero-exits it — the hot-exit
    // want, current-activation transfer, and sibling walk must all fire with
    // zero recursion anywhere. Byte-identical across the ten-leg matrix.
    try expectProgram(
        \\local function pick(n)
        \\  if n < 0 then return -n end
        \\  return n + 1
        \\end
        \\local acc = 0
        \\for i = 1, 300 do
        \\  if i % 2 == 0 then acc = acc + pick(-i) else acc = acc + pick(i) end
        \\end
        \\print(acc)
    , "45300\n");
}

test "recorder (head, doc 44 D8): the sibling lifecycle — want, transfer, second head trace, want retired" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // The sibling lifecycle needs EXECUTION (zero exits only happen when the
    // incumbent actually runs), so `runForTrace`'s recording-only harness
    // (execute=false) can't drive it — inline the executing variant.
    const source =
        \\local function pick(n)
        \\  if n < 0 then return -n end
        \\  return n + 1
        \\end
        \\local acc = 0
        \\for i = 1, 60 do
        \\  if i % 2 == 0 then acc = acc + pick(-i) else acc = acc + pick(i) end
        \\end
        \\print(acc)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    vm.trace.config.hotexit = 3; // few zero exits → want (default 10)
    // Doc 56 Phase 3: this pins the head-sibling lifecycle, which needs the
    // alternating `pick` calls to keep arriving from tier-0. With exit-side
    // routing the outer `for` trace's branch exit grows a child at its
    // resume pc that inlines the other path, so those calls stop reaching
    // the head anchor at all. F1 can also resume inside pick without a
    // head dispatch. Pin the entry-replay lifecycle this test exercises.
    vm.trace.config.committed_exits = false;
    vm.trace.config.exit_side = false;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    // Alternating two-path calls: the incumbent records one path, the other
    // path's calls zero-exit it hot, the want transfers on the current
    // activation, and the sibling records the other path. Both then complete
    // their own calls — the anchor ends with TWO head traces, the want
    // retired (cleared + DONE-latched by the sibling completion), and no
    // record gate.

    // The outer `for` records its own loop trace (hotloop=56 < 60 iters); the
    // head-anchored population is what this test pins.
    var heads: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        if (!trace.isHeadAnchorPc(t.code.anchor.pc)) continue;
        heads += 1;
        const last = t.code.instrs[t.code.instrs.len - 1];
        try testing.expectEqual(trace.trace_ir.IrOp.terminal, last.op);
    }
    try testing.expectEqual(@as(usize, 2), heads);
    // Doc 44 D12b: the post-call resume pcs sit INSIDE the outer `for` body,
    // so their cont recordings meet the loop back-edge and abort
    // `.cont_backedge` into the record gate — the designed v1 loop-yielding
    // refusal. The HEAD lifecycle pin stands: no gate entry at a head anchor.
    var it = vm.trace.record_gate.iterator();
    while (it.next()) |e| {
        try testing.expectEqual(trace.AnchorPcKind.cont, trace.anchorKind(e.key_ptr.pc));
    }
    // The want must not linger once the sibling covers the failing path
    // (review round 2 blocker 3 — a stuck want would re-record duplicates).
    try testing.expect(vm.trace.wants_head_sibling == null);
    try testing.expect(vm.trace.head_want_src == null);
}

test "head e2e (doc 44 D10): alternating two-path head under a low hotguard stays byte-identical, all ten legs" {
    // Output pin for the D10 machinery across the ten-leg matrix: with
    // `hotguard = 5`, the native legs can arm `.sibling_handoff` on the head
    // incumbent's branch-guard exit and fuse A→B bursts, while the tier-1a
    // legs keep walking unfused — the outputs must still agree byte-for-byte
    // (arms are native-physical only; guard re-verification preserves
    // committed state).
    try util.expectProgramTuned(
        \\local function pick(n)
        \\  if n < 0 then return -n end
        \\  return n + 1
        \\end
        \\local acc = 0
        \\for i = 1, 600 do
        \\  if i % 2 == 0 then acc = acc + pick(-i) else acc = acc + pick(i) end
        \\end
        \\print(acc)
    , "180600\n", .{ .hotguard = 5 });
}

test "head arm formation (doc 44 D10): the walk evidence channel arms a .sibling_handoff exit patch with a head parent" {
    // The D10 formation proof: the incumbent's branch-guard deopt plus the
    // sibling's terminal completion within ONE `enterPatchedTrace` walk
    // charge the Part-S watch (`head_walk_fail` → `noteSiblingTerminal`);
    // at `hotguard` the exit arms `.sibling_handoff` at the dispatcher's
    // next same-anchor selection. Without this assertion the ten-leg pin
    // above would silently pass on a regression that never arms (the scalar
    // walk is output-equivalent, just slower). Native-only: evidence and
    // arms are both native-physical.
    //
    // Native exit adapters OFF: with them on (the default since doc 58 B2)
    // the incumbent's branch exit is attachable, so doc 56's exit-side route
    // claims it first and binds a side trace at its resume pc — the Part-S
    // walk channel then never charges. Part S still serves every exit
    // exit-side refuses (peeled, precise, non-attachable); this pins that
    // channel, not the default route.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local function pick(n)
        \\  if n < 0 then return -n end
        \\  return n + 1
        \\end
        \\local acc = 0
        \\for i = 1, 600 do
        \\  if i % 2 == 0 then acc = acc + pick(-i) else acc = acc + pick(i) end
        \\end
        \\print(acc)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    vm.trace.config.hotexit = 3;
    vm.trace.config.hotguard = 5;
    vm.trace.config.exit_side_native = false;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("180600\n", sink.buffered());
    // At least one armed handoff whose PARENT is a head trace; every head
    // arm's child must share the head anchor (the validator's same-anchor
    // rule — a cross-anchor head arm would be a validator regression).
    var head_arms: usize = 0;
    for (vm.trace.registry.native_physical.armedLinks()) |l| {
        if (l.kind != .sibling_handoff) continue;
        if (!trace.isHeadAnchorPc(l.parent.code.anchor.pc)) continue;
        try testing.expect(trace.isHeadAnchorPc(l.child.code.anchor.pc));
        try testing.expect(l.parent.code.anchor.proto == l.child.code.anchor.proto);
        head_arms += 1;
    }
    try testing.expect(head_arms >= 1);
}

test "head e2e (doc 44 D11): deep linear self-recursion stays byte-identical, all ten legs" {
    // Output pin for the native frame-push descent: on the native legs a
    // committed `.terminal(self_call_interp)` page pushes real VM frames down
    // to the base case (which deopts at the branch guard and hands the leaf
    // to tier-0); the tier-1a legs keep the P0 interp terminal. Byte-identical
    // output across the matrix is the transparency claim.
    try util.expectProgram(
        \\local function sum(n)
        \\  if n == 0 then return 0 end
        \\  return n + sum(n - 1)
        \\end
        \\local s = 0
        \\for i = 1, 5 do s = s + sum(150) end
        \\print(s)
    , "56625\n");
}

test "head e2e (doc 44 D11): StackOverflow through a native descent — message and pcall catch identical, all ten legs" {
    // The depth wall: the second `pcall` descends natively (the head patched
    // after the first run's warmup) until the inline push sequence declines
    // at `max_call_depth`; the plain terminal resumes the leaf AT its self-call
    // and tier-0 re-executes it generically, raising `StackOverflow` with
    // intact frames — so the located message (`describeFault`) and the pcall
    // catch must be byte-identical to the pure tier-0 legs.
    try util.expectProgram(
        \\local function down(n)
        \\  if n > 300 then return n end
        \\  return 1 + down(n + 1)
        \\end
        \\local ok1, err1 = pcall(down, 1)
        \\local ok2, err2 = pcall(down, 1)
        \\print(ok1, err1)
        \\print(ok2, err2)
    , "false\tmain:3: stack overflow\nfalse\tmain:3: stack overflow\n");
}

test "head e2e (doc 44 D11): argument type change at depth deopts mid-descent, all ten legs" {
    // At d == 60 the step read flips int → float: the guard fails at that
    // depth, the deopt flushes into the CURRENT (descended) window, and the
    // pushed leaf frame resumes at pc 0 on tier-0 — the Piece-3 coherence
    // claim. The float then propagates through the remaining recursion on
    // tier-0/leaf-walk paths; output must not depend on where the descent cut.
    try util.expectProgram(
        \\local steps = {}
        \\for i = 1, 100 do steps[i] = 1 end
        \\steps[60] = 1.5
        \\local function g(n, d)
        \\  if n < 2 then return 1 end
        \\  return 1 + g(n - steps[d], d + 1)
        \\end
        \\local s = 0
        \\for i = 1, 8 do s = s + g(90, 1) end
        \\print(s)
    , "712\n");
}

test "head e2e (doc 44 D11): mid-run callee rebind through the recursion upvalue, all ten legs" {
    // The recursion upvalue is rebound to a DIFFERENT proto while old-proto
    // activations are still live. A function-valued `ustore` aborts recording
    // (doc 43 P5 scalar-only), so no committed trace can contain the rebind
    // itself — the helper's proto check is the fail-closed wall (unit matrix
    // below); this pin proves the surrounding machinery (deopt at the trigger
    // guard, generic tier-0 calls of the new callee from old bodies) stays
    // transparent.
    try util.expectProgram(
        \\local f
        \\local trigger = false
        \\f = function(n)
        \\  if trigger and n == 10 then f = function(m) return 1000 + m end end
        \\  if n < 2 then return n end
        \\  return f(n - 2) + f(n - 1)
        \\end
        \\local a = f(18)
        \\trigger = true
        \\local b = f(18)
        \\print(a, b)
    , "2584\t6073\n");
}

test "head descent formation (doc 44 D11): the self-call terminal actually pushes native frames" {
    // The formation proof: output equality alone cannot distinguish a live
    // descent from the (slower, output-equivalent) per-call episode
    // turnstile. Run a recursion under explicit low warmup and assert the
    // `self_call_pushes` witness advanced. Native-only: the push epilogue is
    // a nativegen lowering.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local function sum(n)
        \\  if n == 0 then return 0 end
        \\  return n + sum(n - 1)
        \\end
        \\local s = 0
        \\for i = 1, 5 do s = s + sum(150) end
        \\print(s)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("56625\n", sink.buffered());
    // Committed descents: each sum(150) after commit pushes ~149 frames.
    try testing.expect(vm.trace.self_call_pushes >= 100);
}

/// Doc 84 §4.2 helper: run the small-callee probe (a pure function called
/// from a loop that cannot trace: its `a ~= b` is the program's only
/// `jeq`, which `refuse_op` makes the recorder refuse) natively and return how many entries
/// took the one-shot lane. `tune` adjusts the VM before the run.
fn oneShotLaneProbe(comptime tune: fn (*Vm) void) !u64 {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local function f(n)
        \\  local x = (n * 16809) % 2147483647
        \\  return x % 7
        \\end
        \\local a, b = {}, {}
        \\local acc = 0
        \\for i = 1, 400 do
        \\  if a ~= b then acc = acc + f(i) end
        \\end
        \\print(acc)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    vm.trace.config.refuse_op = .jeq;
    tune(&vm);
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("1199\n", sink.buffered());
    return vm.trace.one_shot_lane_entries;
}

test "one-shot lane (doc 84 §4.2): a settled small call enters through the lane" {
    // Output equality cannot tell the lane from the long form (they are
    // byte-identical by construction), so the witness is the lane's own
    // counter: once the head trace is committed, every call takes the lane.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const lane = try oneShotLaneProbe(struct {
        fn tune(_: *Vm) void {}
    }.tune);
    try testing.expect(lane >= 350);
}

test "one-shot lane (doc 84 §4.2): an exec log, coverage and a held .full dispatch each refuse it" {
    // Each condition belongs to a different layer of the long form: the
    // exec log is in the handlers' bypass set, coverage in the quiet
    // predicate, and safepoint lines in `fast_block`. The program's output
    // is the same on every leg (asserted in the helper).
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    try testing.expectEqual(@as(u64, 0), try oneShotLaneProbe(struct {
        fn tune(vm: *Vm) void {
            vm.trace.config.record_exec_log = true;
        }
    }.tune));
    try testing.expectEqual(@as(u64, 0), try oneShotLaneProbe(struct {
        fn tune(vm: *Vm) void {
            vm.trace.config.coverage = true;
        }
    }.tune));
    try testing.expectEqual(@as(u64, 0), try oneShotLaneProbe(struct {
        fn tune(vm: *Vm) void {
            vm.setRecordSafepointLines(true);
        }
    }.tune));
}

/// Doc 84 §3.6 helper: one function called with two table shapes from a
/// loop that cannot trace (`refuse_op` refuses its `jeq`, as in
/// `oneShotLaneProbe`). Its head trace pins the array lane of whichever
/// shape recorded, so every call with the other shape is refused at entry
/// and runs on tier 0. Returns how many refused entries took the lane's
/// lean tail. `tune` adjusts the VM before the run.
fn laneDeclineProbe(comptime tune: fn (*Vm) void) !u64 {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local a, b = {}, {}
        \\local function weight(node)
        \\  if type(node) == "number" then
        \\    if a ~= b then return node + 1 end
        \\    return 0
        \\  end
        \\  return node[1]
        \\end
        \\local inner = 3
        \\local leaf = { 4 }
        \\local acc = 0
        \\for i = 1, 400 do
        \\  if a ~= b then acc = acc + weight(inner) + weight(leaf) end
        \\end
        \\print(acc)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    vm.trace.config.refuse_op = .jeq;
    tune(&vm);
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("3200\n", sink.buffered());
    return vm.trace.one_shot_lane_lean_declines;
}

test "one-shot lane (doc 84 §3.6): a refused sole incumbent takes the lean tail" {
    // The lean tail and the walk tail leave the same state (Safe builds
    // assert the walk tail's own tests on every lean decline), so the
    // witness is the lean tail's counter: about one refusal per iteration.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const lean = try laneDeclineProbe(struct {
        fn tune(_: *Vm) void {}
    }.tune);
    try testing.expect(lean >= 350);
}

test "one-shot lane (doc 84 §3.6): an anchor at sibling capacity keeps the walk tail" {
    // With room for one trace the sole incumbent is at capacity, so a
    // decline is a retirement strike and the walk tail must run.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    try testing.expectEqual(@as(u64, 0), try laneDeclineProbe(struct {
        fn tune(vm: *Vm) void {
            vm.trace.config.max_traces_per_anchor = 1;
        }
    }.tune));
}

/// Doc 87 §5.6: what one native run of a program left behind, as far as
/// tiering can be told from outside: the output, the dispatcher's entry
/// counters, and each cached trace's identity and receipts.
const LoopLaneRun = struct {
    out: [256]u8 = undefined,
    out_len: usize = 0,
    entries: u64 = 0,
    native_entries: u64 = 0,
    for_prep_patched: u64 = 0,
    lane_entries: u64 = 0,
    lane_lean: u64 = 0,
    lane_lean_committed: u64 = 0,
    traces: usize = 0,
    /// Of those, the traces with inline effects.
    inline_traces: usize = 0,
    /// Records restored out of them.
    precise_resumes: u64 = 0,
    /// Traces that start inside inlined frames (doc 89 §6.19).
    framed_traces: usize = 0,
    /// Per trace: id, anchor pc, instruction count, native state, hit
    /// count, and the sum of its per-exit counts.
    rows: [6 * 32]u64 = @splat(0),

    fn output(self: *const LoopLaneRun) []const u8 {
        return self.out[0..self.out_len];
    }
};

/// Run `source` natively with `tune` applied and report `LoopLaneRun`.
/// `refuse_op` refuses `jeq`, which every source below uses once, in its
/// driver loop (`a ~= b`), and nowhere in a helper: the driver stays on
/// tier 0, so each call is a visit of the helper's loop from tier 0.
fn loopLaneRun(source: [:0]const u8, comptime tune: fn (*Vm) void) !LoopLaneRun {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    vm.trace.config.refuse_op = .jeq;
    tune(&vm);
    var run: LoopLaneRun = .{};
    var sink = io.Writer.fixed(&run.out);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    run.out_len = sink.buffered().len;
    run.entries = vm.trace.entries;
    run.native_entries = vm.trace.native_entries;
    run.for_prep_patched = vm.trace.for_prep_patched;
    run.lane_entries = vm.trace.loop_lane_entries;
    run.lane_lean = vm.trace.loop_lane_lean;
    run.lane_lean_committed = vm.trace.loop_lane_lean_committed;
    const cache = vm.trace.registry.cache.items;
    run.traces = cache.len;
    run.precise_resumes = vm.trace.precise_resumes;
    for (cache) |t| {
        run.inline_traces += @intFromBool(t.code.inline_effects);
        run.framed_traces += @intFromBool(!t.code.entry_frames.isEmpty());
    }
    try testing.expect(cache.len <= run.rows.len / 6);
    for (cache, 0..) |t, i| {
        var exits: u64 = 0;
        for (t.exit_counts) |c| exits += c;
        run.rows[i * 6 ..][0..6].* = .{
            t.id,                  t.code.anchor.pc, t.code.instrs.len,
            @backingInt(t.native), t.hit_count,      exits,
        };
    }
    return run;
}

/// A helper with a numeric `for` loop, called from a loop that cannot
/// trace (its `a ~= b` is the program's only `jeq`, which `loopLaneRun`
/// has the recorder refuse): every call is one visit of the helper's loop
/// from tier 0.
const loop_lane_for_source =
    \\local function sum(t)
    \\  local s = 0
    \\  for i = 1, #t do s = s + t[i] end
    \\  return s
    \\end
    \\local t = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }
    \\local a, b = {}, {}
    \\local acc = 0
    \\for round = 1, 400 do
    \\  if a ~= b then acc = acc + sum(t) end
    \\end
    \\print(acc)
;

/// The same call shape around a `while` loop, whose exit is a failing
/// loop test and not a numeric `for`'s loop-done guard.
const loop_lane_while_source =
    \\local function count(n)
    \\  local i, s = 0, 0
    \\  while i < n do
    \\    s = s + i
    \\    i = i + 1
    \\  end
    \\  return s
    \\end
    \\local a, b = {}, {}
    \\local acc = 0
    \\for round = 1, 400 do
    \\  if a ~= b then acc = acc + count(16) end
    \\end
    \\print(acc)
;

test "loop lane (doc 87 §5.6): a settled loop visit from tier 0 enters through the lane and its lean arm" {
    // The lane and the long form leave the same state by construction, so
    // the witness is the lane's own counters: once the helper's loop trace
    // is committed, every visit enters through the lane, and a numeric
    // `for` that runs to its end is consumed by the lean arm.
    // Entry replay's lean arm: doc 89's below.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const run = try loopLaneRun(loop_lane_for_source, struct {
        fn tune(vm: *Vm) void {
            vm.trace.config.committed_exits = false;
        }
    }.tune);
    try testing.expectEqualStrings("54400\n", run.output());
    try testing.expect(run.lane_entries >= 350);
    try testing.expect(run.lane_lean >= 350);
}

test "loop lane (doc 87 §5.6): a while loop enters through the lane and leaves through the shared consumer" {
    // The lean arm consumes one outcome only (a numeric `for`'s loop-done
    // exit); a `while` loop's exit takes the lane's entry and then the
    // consumer every other entry uses.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const run = try loopLaneRun(loop_lane_while_source, struct {
        fn tune(vm: *Vm) void {
            vm.trace.config.committed_exits = false;
        }
    }.tune);
    try testing.expectEqualStrings("48000\n", run.output());
    try testing.expect(run.lane_entries >= 350);
    try testing.expectEqual(@as(u64, 0), run.lane_lean);
}

test "loop lane (doc 87 §5.6): an exec log, coverage, a held .full dispatch and the knob each refuse it" {
    // The first three belong to different layers of the long form (the
    // handlers' bypass set, the quiet predicate, `fast_block`); the knob is
    // the lane's own switch, which the differential below relies on.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const legs = [_]LoopLaneRun{
        try loopLaneRun(loop_lane_for_source, struct {
            fn tune(vm: *Vm) void {
                vm.trace.config.record_exec_log = true;
            }
        }.tune),
        try loopLaneRun(loop_lane_for_source, struct {
            fn tune(vm: *Vm) void {
                vm.trace.config.coverage = true;
            }
        }.tune),
        try loopLaneRun(loop_lane_for_source, struct {
            fn tune(vm: *Vm) void {
                vm.setRecordSafepointLines(true);
            }
        }.tune),
        try loopLaneRun(loop_lane_for_source, struct {
            fn tune(vm: *Vm) void {
                vm.trace.config.loop_lane = false;
            }
        }.tune),
    };
    for (legs) |run| {
        try testing.expectEqualStrings("54400\n", run.output());
        try testing.expectEqual(@as(u64, 0), run.lane_entries);
        try testing.expectEqual(@as(u64, 0), run.lane_lean);
    }
}

/// The programs of the loop lane differentials below: what a loop visit
/// can end in.
const loop_lane_differential_sources = [_][:0]const u8{
    loop_lane_for_source,
    loop_lane_while_source,
    // Trip counts from 0 to 22, so some visits never enter the body
    // and some run one iteration.
    \\local function tri(n)
    \\  local s = 0
    \\  for i = 1, n do s = s + i end
    \\  return s
    \\end
    \\local a, b = {}, {}
    \\local acc = 0
    \\for round = 1, 300 do
    \\  if a ~= b then acc = acc + tri((round * 7) % 23) end
    \\end
    \\print(acc)
    ,
    // A branch in the body that goes one way on one iteration of
    // each visit, at a position that moves between visits: side
    // exits in the middle of a visit, and the siblings and handoffs
    // that follow. (Written without `==`: see `loopLaneRun`.)
    \\local function mix(n, k)
    \\  local s = 0
    \\  for i = 1, n do
    \\    if i < k then s = s - 1 elseif i > k then s = s - 2 else s = s + i end
    \\  end
    \\  return s
    \\end
    \\local a, b = {}, {}
    \\local acc = 0
    \\for round = 1, 300 do
    \\  if a ~= b then acc = acc + mix(12, round % 12 + 1) end
    \\end
    \\print(acc)
    ,
    // A nested loop: the outer loop of the helper is entered from
    // tier 0, the inner one from the outer's trace or its exits.
    \\local function grid(n)
    \\  local s = 0
    \\  for i = 1, n do
    \\    for j = 1, 12 do s = s + j * i end
    \\  end
    \\  return s
    \\end
    \\local a, b = {}, {}
    \\local acc = 0
    \\for round = 1, 200 do
    \\  if a ~= b then acc = acc + grid(4) end
    \\end
    \\print(acc)
    ,
    // A generic `for` over a closure iterator (the kind that
    // records), whose patched entry is `.jloop`'s.
    \\local function upto(n)
    \\  local i = 0
    \\  return function()
    \\    i = i + 1
    \\    if i <= n then return i end
    \\  end
    \\end
    \\local function total(n)
    \\  local s = 0
    \\  for v in upto(n) do s = s + v end
    \\  return s
    \\end
    \\local a, b = {}, {}
    \\local acc = 0
    \\for round = 1, 200 do
    \\  if a ~= b then acc = acc + total(12) end
    \\end
    \\print(acc)
    ,
    // A `repeat` loop.
    \\local function halve(n)
    \\  local steps = 0
    \\  repeat
    \\    n = n // 2
    \\    steps = steps + 1
    \\  until n < 1
    \\  return steps
    \\end
    \\local a, b = {}, {}
    \\local acc = 0
    \\for round = 1, 200 do
    \\  if a ~= b then acc = acc + halve(100000 + round) end
    \\end
    \\print(acc)
    ,
};

test "loop lane (doc 87 §5.6): the lane and the long form leave the same output, entries and traces" {
    // Each program runs twice, with the lane and with `loop_lane` off, and
    // must leave the same output, entry counters and trace cache (ids,
    // anchors, sizes, native states, hit counts, per-exit counts). The
    // programs cover what a loop visit can end in: a numeric `for` done, a
    // `while` test, a zero-trip and a one-trip visit, a branch inside the
    // body taken at a moving position, a nested loop, a generic `for` and
    // a `repeat`. Each program has visits of 8 iterations or more, since
    // a loop root gets its patched entry (and so the lane) from a receipt
    // that completes `min_useful` of them.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // Entry replay; doc 89's twin is below.
    for (loop_lane_differential_sources, 0..) |source, i| {
        const lane = try loopLaneRun(source, struct {
            fn tune(vm: *Vm) void {
                vm.trace.config.committed_exits = false;
            }
        }.tune);
        const long = try loopLaneRun(source, struct {
            fn tune(vm: *Vm) void {
                vm.trace.config.committed_exits = false;
                vm.trace.config.loop_lane = false;
            }
        }.tune);
        expectSameLoopLaneRun(&long, &lane) catch |e| {
            std.debug.print("loop lane differential: program {d} (lane entries {d}, lean {d})\n", .{ i, lane.lane_entries, lane.lane_lean });
            return e;
        };
    }
}

test "loop lane (doc 89 Phase 4): committed exits leave a visit through the lean committed arm" {
    // With committed exits a `while` loop's failing test, and a numeric
    // `for`'s loop-done, restores its record, and the lane's lean
    // committed arm consumes it: the entered trace's own committed exit, a
    // single row, nothing to settle.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    inline for (.{ .{ loop_lane_while_source, "48000\n" }, .{ loop_lane_for_source, "54400\n" } }) |case| {
        const run = try loopLaneRun(case[0], struct {
            fn tune(vm: *Vm) void {
                vm.trace.config.committed_exits = true;
            }
        }.tune);
        try testing.expectEqualStrings(case[1], run.output());
        try testing.expect(run.lane_entries >= 350);
        try testing.expect(run.lane_lean_committed >= 350);
        try testing.expectEqual(@as(u64, 0), run.lane_lean);
    }
}

test "loop lane (doc 89 Phase 4): with committed exits the lane and the long form leave the same run" {
    // The differential above with the switch on: the lean committed arm
    // takes exactly the long form's steps, so output, entry counters and
    // the trace cache (receipts and per-exit counts included) agree.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    var any_committed = false;
    for (loop_lane_differential_sources, 0..) |source, i| {
        const lane = try loopLaneRun(source, struct {
            fn tune(vm: *Vm) void {
                vm.trace.config.committed_exits = true;
            }
        }.tune);
        const long = try loopLaneRun(source, struct {
            fn tune(vm: *Vm) void {
                vm.trace.config.committed_exits = true;
                vm.trace.config.loop_lane = false;
            }
        }.tune);
        if (lane.lane_lean_committed > 0) any_committed = true;
        expectSameLoopLaneRun(&long, &lane) catch |e| {
            std.debug.print("committed loop lane differential: program {d} (lane entries {d}, lean committed {d})\n", .{ i, lane.lane_entries, lane.lane_lean_committed });
            return e;
        };
    }
    try testing.expect(any_committed);
}

test "loop lane (doc 89 F4a): an exit inside an inlined callee heats in the lane and gets its child" {
    // `f` goes its rare way on a few laps in a hundred, so its exit is cold
    // when the visits start to enter through the lane, and is counted there.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const source =
        \\local function f(v, k) if v * k % 97 < 3 then return v * 2 end return v - 1 end
        \\local function sum(t, k)
        \\  local s = 0
        \\  for i = 1, #t do s = s + f(t[i], k) end
        \\  return s
        \\end
        \\local t = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }
        \\local a, b = {}, {}
        \\local acc = 0
        \\for round = 1, 400 do
        \\  if a ~= b then acc = acc + sum(t, round) end
        \\end
        \\print(acc)
    ;
    const lane = try loopLaneRun(source, struct {
        fn tune(_: *Vm) void {}
    }.tune);
    const long = try loopLaneRun(source, struct {
        fn tune(vm: *Vm) void {
            vm.trace.config.loop_lane = false;
        }
    }.tune);
    errdefer std.debug.print("lane entries {d}, lean committed {d}, framed {d}\n", .{ lane.lane_entries, lane.lane_lean_committed, lane.framed_traces });
    try testing.expect(lane.lane_lean_committed > 100);
    try testing.expect(lane.framed_traces >= 1);
    try testing.expectEqual(long.framed_traces, lane.framed_traces);
    try expectSameLoopLaneRun(&long, &lane);
}

/// `lane` (the lane on) and `long` (`loop_lane` off) are the same run.
fn expectSameLoopLaneRun(long: *const LoopLaneRun, lane: *const LoopLaneRun) !void {
    // The program must actually reach the lane, or the comparison proves
    // nothing.
    try testing.expect(lane.lane_entries > 0);
    try testing.expectEqual(@as(u64, 0), long.lane_entries);
    try testing.expectEqualStrings(long.output(), lane.output());
    try testing.expectEqual(long.entries, lane.entries);
    try testing.expectEqual(long.native_entries, lane.native_entries);
    try testing.expectEqual(long.for_prep_patched, lane.for_prep_patched);
    try testing.expectEqual(long.traces, lane.traces);
    try testing.expectEqualSlices(u64, &long.rows, &lane.rows);
}

test "return hook (doc 84 §4.5): an abandoned continuation's resume pc ends up settled" {
    // The loop's `a ~= b` is the program's only `jeq`, which `refuse_op`
    // makes the recorder refuse, so neither it nor the continuation after
    // `f(i)` can record: the continuation's anchor is
    // abandoned after `max_strikes` aborts, and from then on every return
    // from `f` stops at the settled bit in main's image. Safe builds check
    // each of those returns against the maps (`resumeSettledHolds`), so
    // running to the end is the exactness witness; the bit is the proof
    // that the short form was reached.
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local function f(n)
        \\  local x = (n * 16807) % 1000003
        \\  return x % 7
        \\end
        \\local a, b = {}, {}
        \\local acc = 0
        \\for i = 1, 3000 do
        \\  if a ~= b then acc = acc + f(i) end
        \\end
        \\print(acc)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    vm.trace.config.refuse_op = .jeq;
    vm.trace.config.backoff_base = 8;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("8829\n", sink.buffered());

    const EntryRegistry = trace.trace_entry_registry.EntryRegistry;
    const main = chunk.proto;
    const img = vm.trace.codeFor(main);
    try testing.expect(img.ptr != main.code.ptr);
    var settled: usize = 0;
    for (1..main.code.len) |pc| {
        if (!EntryRegistry.resumeSettled(main, img, @intCast(pc))) continue;
        settled += 1;
        // The one settled pc is the instruction after the call of `f`,
        // and its continuation anchor is abandoned with no trace.
        try testing.expectEqual(bytecode.OpCode.call, main.code[pc - 1].op);
        const key = trace.AnchorKey{ .proto = main, .pc = trace.contAnchorPc(@intCast(pc)), .proto_id = main.id };
        try testing.expect(vm.trace.recordingAbandoned(key));
        try testing.expect(!vm.trace.hasTrace(key));
    }
    try testing.expectEqual(@as(usize, 1), settled);
}

test "return hook: tail-position .ret resume pc settles without counting" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local function leaf(x) return x + 1 end
        \\local function wrap(x)
        \\  local y = leaf(x)
        \\  return y
        \\end
        \\local function tailwrap(x)
        \\  return leaf(x)
        \\end
        \\local s = 0
        \\for i = 1, 200 do
        \\  s = s + wrap(i) + tailwrap(i)
        \\end
        \\print(s)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.hotloop = 500; // keep loop unpatched so wrap/tailwrap return via tier-0 opRet
    vm.trace.config.hotcall = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("40600\n", sink.buffered());

    // Find `wrap` (its post-call resume pc is `.ret`) and confirm that pc settled.
    const EntryRegistry = trace.trace_entry_registry.EntryRegistry;
    var found_settled_ret = false;
    for (chunk.proto.protos) |p| {
        const img = vm.trace.codeFor(p);
        if (img.ptr == p.code.ptr) continue;
        for (1..p.code.len) |pc| {
            if (p.code[pc].op == .ret and EntryRegistry.resumeSettled(p, img, @intCast(pc))) {
                found_settled_ret = true;
            }
        }
    }
    try testing.expect(found_settled_ret);
}

test "an activation's proto never has a code image (enterCallee reads its canonical code)" {
    // `enterCallee` skips the closure memo for a resumable native's
    // activation and runs the proto's canonical code. That holds only
    // while nothing gives such a proto an image; Safe builds assert it at
    // every activation, here with the first loop's image present.
    try util.expectProgramTuned(
        \\local function key(c)
        \\  return c
        \\end
        \\local function lt(a, b)
        \\  return a < b
        \\end
        \\local acc = 0
        \\for i = 1, 100 do
        \\  acc = acc + i
        \\end
        \\for i = 1, 300 do
        \\  local s = string.gsub("a1b2c3", "%d", key)
        \\  local t = { 3, 1, 2 }
        \\  table.sort(t, lt)
        \\  acc = acc + #s + t[1]
        \\end
        \\print(acc)
    , "7150\n", .{ .hotguard = 2, .hotloop = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            const native_act = @import("native_act.zig");
            const reg = &vm.trace.registry.entry_registry;
            if (mode == .record_execute_native and comptime @import("nativegen.zig").is_x64_linux)
                try testing.expect(reg.code_images.count() > 0);
            inline for (.{ native_act.Kind.gsub, native_act.Kind.sort }) |kind| {
                const p = native_act.protoOf(kind);
                try testing.expect(reg.codeFor(p).ptr == p.code.ptr);
            }
        }
    }.inspect });
}

test "head handoff evidence symmetry (doc 44 D12a): the base-case-incumbent shape arms BOTH directions" {
    // Which sibling records FIRST is a deterministic function of hot-call
    // timing, and pre-D12a the base-case-incumbent shape (fib(27) in the
    // field) could arm NEITHER handoff direction: the entry walk's
    // "completion" is a productive descent (no terminal → no
    // `noteSiblingTerminal` pairing), and the descent-bottom deopt died with
    // the walk-start `head_walk_fail` reset. Steady state was one penalty
    // strike + two extra episodes per call, forever. This test pins the bad
    // shape ON PURPOSE — with `hotcall = 4`, warming with `fib(4)` makes the
    // 4th fib call `fib(1)` (a base case: calls go 4, 2, 0, 1 under the
    // n-2-first body), so the FIRST recorded trace is the base-case sibling
    // and it takes the entry patch — then asserts the two D12a evidence
    // flows arm BOTH directions (the lucky shape arms exactly one; ≥ 2 is
    // unreachable without the fix) while descents stay live and the output
    // stays exact. Native-only: descents are a nativegen lowering.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local function fib(n)
        \\  if n < 2 then return 1 end
        \\  return fib(n-2) + fib(n-1)
        \\end
        \\local warm = fib(4)
        \\local big = fib(20)
        \\print(warm, big)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("5\t10946\n", sink.buffered());
    // Both evidence flows fired: A1 (walk failer + productive descent) arms
    // base@guard → descender; A2 (descent-bottom carry + leaf completion)
    // arms descender@guard → base. The lucky shape produces exactly one arm.
    try testing.expect(vm.trace.sibling_handoff_arms >= 2);
    // And the descents themselves are live (not a scalar-turnstile pass).
    try testing.expect(vm.trace.self_call_pushes >= 100);
}

// (The doc 44 D11 "push helper refusal matrix" test lived here. Doc 54 P2
// deleted `nativeSelfCallPush` — cont pages now run the same inline push
// sequence as head pages — so the matrix's walls now live as: emit-time
// statics (aux bounds / non-call / all_results / vararg anchor are the
// commit-time `push_static` eligibility — an ineligible page emits no push
// epilogue at all, pinned by the fail-closed test below), the per-episode
// descent byte (`descent_ok` folds `reg_top_pending` — its own unit matrix
// below), the inline step-2 callee guard (tag / object type / proto pin
// covers the non-function and foreign-proto rows), the inline step-3 walls
// (depth, register capacity, call_seq space), and the doc 54 P2 step-0
// descent poll budget. The positive control's frame shape (depth, base,
// one-past-call cursor, tick, witness) is pinned by the formation witness
// above plus byte-identical ten-legs output on every recursion e2e.)

// (The doc 54 P0 "inline push formation with the cont helper removed" test
// lived here. Its discriminator — nulling `self_call_push_fn` so only the
// inline head-page sequence could push — became vacuous when doc 54 P2
// deleted the helper field outright: EVERY push is the inline sequence by
// construction now, and the formation-witness test above pins exactly the
// same claim on the same program.)

test "fail-closed compilation (doc 54 P0): absent frame_abi emits no push epilogue" {
    // Sabotage the emission gate: with `frame_abi` null (a hand-built-ctx
    // world), NO page may carry a push epilogue — the inline sequence is
    // the only push path since doc 54 P2 deleted the cont helper, and its
    // emission gates on the descriptor. The compiled traces run their
    // plain terminal exits and tier-0 executes every call generically.
    // Output stays exact and the witness stays at zero. This is the
    // fail-closed half of the P0 contract (an absent descriptor can never
    // miscompile, only decline).
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.registry.native_seed_ctx.?.frame_abi = null;
    const source =
        \\local function sum(n)
        \\  if n == 0 then return 0 end
        \\  return n + sum(n - 1)
        \\end
        \\local s = 0
        \\for i = 1, 5 do s = s + sum(150) end
        \\print(s)
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("56625\n", sink.buffered());
    try testing.expectEqual(@as(u64, 0), vm.trace.self_call_pushes);
    // Doc 54 P1: the pop epilogue is gated on the same descriptor — no
    // frame_abi, no inline pop (and with zero pushes the net floor would
    // refuse anyway; the zero witness pins that no pop sequence ran).
    try testing.expectEqual(@as(u64, 0), vm.trace.self_ret_pops);
}

test "descent gate publication (doc 54 P0): prepareNativeEpisode computes descent_ok from all three conjuncts" {
    // The descent-gate half of the sabotage protocol. The inline sequence
    // replaced the helper's per-push region/`reg_top_pending`/`final_cut`
    // re-derivation with the per-episode `descent_ok` byte, so break each
    // replaced conjunct and prove the publication bites. This is a UNIT
    // matrix over `prepareNativeEpisode` because a receipt planted before
    // `run()` is wiped by the top-level epoch (743 pushes happened
    // anyway). The region conjunct is `noOpenActivation()` — an open
    // `region_profit` row, which is what this plants. Until 2026-11-11 it
    // was `receiptsInert()`, which an admitted region's physical maps
    // alone turned false for the rest of the program; the integration
    // half of that is "frame motion: recursion after a linked loop nest
    // still pushes and pops natively" in `interp_native_test.zig`. The
    // emitted `cmp byte` CONSUMING the gate is pinned by the inline-push
    // formation test (pushes require the published 1) plus the comptime
    // `@offsetOf` the emission bakes.
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var proto = Proto{
        .code = &.{Instr{ .op = .ret }},
        .num_registers = 2,
        .name = "d54gate",
    };
    const cl = try vm.heap.newClosure(&proto, 0);
    try vm.pushFrame(cl, 0, 0, 0);
    const ctx = vm.trace.registry.native_seed_ctx.?;

    // Clean state: all three conjuncts hold → gate open.
    vm.prepareNativeEpisode(cl, &proto, 0);
    try testing.expectEqual(@as(u8, 1), ctx.descent_ok);

    // Live region receipts → closed; drained again → open.
    try vm.trace.region_policy.region_profit.put(gpa, .{ .region_id = @fromBackingInt(@intCast(999)), .activation = 1 }, .{
        .root_frame_depth = 1,
        .root_call_seq = 1,
    });
    vm.prepareNativeEpisode(cl, &proto, 0);
    try testing.expectEqual(@as(u8, 0), ctx.descent_ok);
    _ = vm.trace.region_policy.region_profit.remove(.{ .region_id = @fromBackingInt(@intCast(999)), .activation = 1 });
    vm.prepareNativeEpisode(cl, &proto, 0);
    try testing.expectEqual(@as(u8, 1), ctx.descent_ok);

    // Pending multret reg-top → closed; cleared → open.
    vm.reg_top_pending = true;
    vm.prepareNativeEpisode(cl, &proto, 0);
    try testing.expectEqual(@as(u8, 0), ctx.descent_ok);
    vm.reg_top_pending = false;
    vm.prepareNativeEpisode(cl, &proto, 0);
    try testing.expectEqual(@as(u8, 1), ctx.descent_ok);

    // Published final cut → closed; nulled → open.
    vm.setFinalCut(.{ .result_base = 0, .result_count = 0, .stack_top = 0 });
    vm.prepareNativeEpisode(cl, &proto, 0);
    try testing.expectEqual(@as(u8, 0), ctx.descent_ok);
    vm.setFinalCut(null);
    vm.prepareNativeEpisode(cl, &proto, 0);
    try testing.expectEqual(@as(u8, 1), ctx.descent_ok);
}

/// A heap-linked open cell over `vm`'s slot `i`, as `captureUpvalue` makes.
fn openCell(vm: *Vm, i: usize) !*function.Upvalue {
    return vm.heap.newUpvalue(i, &vm.tags[i], &vm.payloads[i]);
}

test "open-upvalue ceiling (doc 54 P1): centralized maintenance keeps the list slot-ordered and the watermark exact" {
    // The inline native pop and `closeUpvaluesFrom` decide "no open cell at
    // or above `from`" with one `ceiling <= from` compare, so the ceiling
    // must never go stale-LOW (unsound: a pop would free a window with a
    // live open cell above it). The list is slot-ordered, so a close pops a
    // suffix. Pin every maintenance site: an insert keeps the order (in any
    // insertion order), a close takes exactly the cells at or above `from`
    // and snapshots their slots, the ceiling is the last slot + 1 (0 on
    // empty), and clear resets.
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    try testing.expectEqual(@as(usize, 0), vm.open_upvalue_ceiling);
    // closeWith snapshots the live slot — give the slots defined values.
    vm.regSet(1, Value.int(11));
    vm.regSet(3, Value.int(13));
    vm.regSet(5, Value.int(15));
    vm.regSet(7, Value.int(17));
    vm.stack_top = 8;
    try vm.appendOpenUpvalue(3, try openCell(&vm, 3));
    try testing.expectEqual(@as(usize, 4), vm.open_upvalue_ceiling);
    try vm.appendOpenUpvalue(7, try openCell(&vm, 7));
    try testing.expectEqual(@as(usize, 8), vm.open_upvalue_ceiling);
    // A lower open never lowers the watermark, and goes in slot order.
    const one = try openCell(&vm, 1);
    try vm.appendOpenUpvalue(1, one);
    try testing.expectEqual(@as(usize, 8), vm.open_upvalue_ceiling);
    try vm.appendOpenUpvalue(5, try openCell(&vm, 5));
    var slots: [4]usize = undefined;
    for (vm.open_upvalues.items, 0..) |ou, k| slots[k] = ou.index;
    try testing.expectEqualSlices(usize, &.{ 1, 3, 5, 7 }, slots[0..vm.open_upvalues.items.len]);
    // Nothing at or above 8: one compare, nothing closed.
    vm.closeUpvaluesFrom(8);
    try testing.expectEqual(@as(usize, 4), vm.open_upvalues.items.len);
    // Partial close: the suffix at or above 4 closes over its slots' values,
    // and the ceiling drops to the surviving last slot.
    const seven = vm.open_upvalues.items[3].cell;
    vm.closeUpvaluesFrom(4);
    try testing.expectEqual(@as(usize, 4), vm.open_upvalue_ceiling);
    try testing.expectEqual(@as(usize, 2), vm.open_upvalues.items.len);
    try testing.expect(seven.loc == .closed and seven.loc.closed.asInt() == 17);
    try testing.expect(one.loc == .open);
    // A closed cell keeps its value when the slot is reused; an open one
    // reads the slot.
    vm.regSet(7, Value.int(70));
    vm.regSet(1, Value.int(10));
    try testing.expectEqual(@as(i64, 17), seven.get().asInt());
    try testing.expectEqual(@as(i64, 10), one.get().asInt());
    // Close-all: empty list ⇒ zero.
    vm.closeUpvaluesFrom(0);
    try testing.expectEqual(@as(usize, 0), vm.open_upvalue_ceiling);
    // The wholesale clear resets with the list.
    try vm.appendOpenUpvalue(5, try openCell(&vm, 5));
    try testing.expectEqual(@as(usize, 6), vm.open_upvalue_ceiling);
    vm.clearOpenUpvalues();
    try testing.expectEqual(@as(usize, 0), vm.open_upvalue_ceiling);
}

test "ret pop formation (doc 44 D12c): fused descents unwind through the native pop" {
    // The pop's formation proof, symmetric to the D11 push witness: output
    // equality cannot distinguish a native pop from the (slower) plain
    // terminal + tier-0 opRet, so assert the `self_ret_pops` witness
    // advanced. fib's fused descents (push chain + armed sibling handoff
    // into the base-case page, whose terminal is `return_interp`) are what
    // commit a pop: net > 0 with a same-proto episode-pushed top frame.
    // Native-only: the pop epilogue is a nativegen lowering.
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local function fib(n)
        \\  if n < 2 then return 1 end
        \\  return fib(n-2) + fib(n-1)
        \\end
        \\print(fib(20))
    ;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("10946\n", sink.buffered());
    // Descents live AND their unwinds pop natively. More importantly, pin the
    // whole four-page fib cycle: head + base sibling + both continuation pages
    // must all compile, both dynamic return PCs must arm and hit, and the first
    // continuation's second recursive call must form and use its call-head
    // link. This catches the circular bug where push was gated on an already
    // armed call-head slot (so no committed miss could ever request the arm).
    vm.trace.dbg("D12c witnesses: pushes={d} pops={d} ret hits={d} call hits={d}", .{ vm.trace.self_call_pushes, vm.trace.self_ret_pops, vm.trace.ret_cont_link_hits, vm.trace.call_head_link_hits });
    try testing.expect(vm.trace.self_call_pushes >= 100);
    try testing.expect(vm.trace.self_ret_pops >= 100);
    var native_traces: usize = 0;
    var native_conts: usize = 0;
    for (vm.trace.registry.cache.items) |t| switch (t.native) {
        .compiled => {
            native_traces += 1;
            if (trace.anchorKind(t.code.anchor.pc) == .cont) native_conts += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 4), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(usize, 4), native_traces);
    try testing.expectEqual(@as(usize, 2), native_conts);
    vm.trace.dbg("D12c formation: native={d} cont={d} ret arms/hits={d}/{d} call arms/hits={d}/{d}", .{ native_traces, native_conts, vm.trace.ret_cont_link_arms, vm.trace.ret_cont_link_hits, vm.trace.call_head_link_arms, vm.trace.call_head_link_hits });
    try testing.expect(vm.trace.ret_cont_link_arms >= 2);
    try testing.expect(vm.trace.ret_cont_link_hits >= 2);
    try testing.expect(vm.trace.call_head_link_arms >= 1);
    try testing.expect(vm.trace.call_head_link_hits >= 1);
    // Doc 54 P2 (as amended): frame-motion chains run ROW-FREE, so the old
    // mixed-chain capacity-cut witness (`frame_link_cap_yields > 0`) is
    // structurally unreachable on this workload — a positional frame ledger
    // never forms. Pin its absence, and pin the amendment's replacement
    // witness instead: the base-case sibling handoff must FOLLOW its arm
    // rowlessly post-motion (`sibling_link_hits`), the exact seam whose
    // refusal degenerated fib before the amendment (pops 32 vs 3.6M).
    try testing.expectEqual(@as(u64, 0), vm.trace.frame_link_cap_yields);
    try testing.expect(vm.trace.sibling_link_hits > 0);
}

test "a loop trace never closes at its anchor pc inside an inlined recursive call" {
    // `walk`'s loop body calls `walk`, which the recorder inlines; the
    // callee's own loop then reaches the anchor's (proto, pc) one frame
    // down. Closing there committed a loop that never advances the anchor's
    // own counter, and the program hung. Each loop kind has its own way
    // back to its header.
    try util.expectProgramTuned(
        \\local n = 0
        \\local function walk(d)
        \\  if d == 0 then n = n + 1 return end
        \\  for i = 1, 3 do walk(d - 1) end
        \\end
        \\for i = 1, 40 do walk(4) end
        \\print(n)
        \\local function wh(d)
        \\  if d == 0 then n = n + 1 return end
        \\  local i = 1
        \\  while i <= 3 do wh(d - 1) i = i + 1 end
        \\end
        \\for i = 1, 40 do wh(4) end
        \\print(n)
        \\local kids = {1, 2, 3}
        \\local function it(d)
        \\  if d == 0 then n = n + 1 return end
        \\  for _, k in ipairs(kids) do it(d - 1) end
        \\end
        \\for i = 1, 40 do it(4) end
        \\print(n)
    , "3240\n6480\n9720\n", .{ .hotguard = 2 });
}

test "a ret-cont link request whose resume pc takes no continuation is dropped, not held (doc 44 D12c)" {
    // The recursive call ends the loop body, so a native return pops into
    // the loop's own back-edge. That pc never anchors a
    // continuation (`resumeRefused`), and the return's request for a link to
    // one can never be met. Held, it kept every later dispatch in `.full`
    // and off the lean native entries (ray.lua ran 1.6x the instructions).
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    var vm = try Vm.init(testing.allocator);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    vm.trace.config.native_codegen = true;
    vm.trace.config.hotloop = 4;
    vm.trace.config.hotcall = 4;
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    try util.compileRun(testing.allocator, &vm,
        \\local function mk(d)
        \\  if d == 0 then return {} end
        \\  local t = {}
        \\  for i = 1, 4 do t[i] = mk(d - 1) end
        \\  return t
        \\end
        \\local best = {0}
        \\local function f(a, b) return a * b end
        \\local G = {}
        \\function G.walk(t, x)
        \\  local l = f(x, 1.5)
        \\  if l > best[1] then
        \\    for _, c in ipairs(t) do G.walk(c, x - 1) end
        \\  end
        \\end
        \\local t = mk(4)
        \\for i = 1, 400 do G.walk(t, i % 6) end
        \\print("ok")
    );
    try testing.expectEqualStrings("ok\n", sink.buffered());
    const Bit = trace.TraceState.FastBit;
    // Not vacuous: the pops ran, and requests were filed and not met.
    try testing.expect(vm.trace.self_ret_pops > 0);
    try testing.expect(vm.trace.frame_link_arm_drops > 0);
    try testing.expectEqual(@as(u16, 0), vm.trace.fast_block & (Bit.ret_cont_arm | Bit.call_head_arm));
}

test "D12c fused calls survive changed return types and protected overflow across ten legs" {
    try util.expectProgramTuned(
        \\local leaf = 1
        \\local function fib(n)
        \\  if n < 2 then return leaf end
        \\  return fib(n-2) + fib(n-1)
        \\end
        \\print(fib(16))
        \\leaf = 1.5
        \\print(fib(10))
        \\leaf = 1
        \\-- The FIRST n-2 descent must exceed the 200-frame wall before a leaf.
        \\-- 300 reaches a leaf first and starts exponential work, not a quick overflow.
        \\local ok, err = pcall(fib, 1000)
        \\print(ok, type(err))
        \\print(fib(10))
    , "1597\n133.5\nfalse\tstring\n89\n", .{
        .hotguard = 2,
        .inspect = &struct {
            fn inspect(vm: *Vm, mode: util.TraceMode) !void {
                if (mode != .record_execute_native or vm.heap.gc_stress or
                    !@import("nativegen.zig").is_x64_linux) return;
                try testing.expect(vm.trace.ret_cont_link_hits > 0);
                try testing.expect(vm.trace.call_head_link_hits > 0);
                // Doc 54 P2 (as amended): row-free chains never build the
                // positional frame ledger, so the capacity-cut witness is
                // structurally dead; the rowless sibling hop replaces it.
                try testing.expect(vm.trace.sibling_link_hits > 0);
            }
        }.inspect,
    });
}

// (The doc 44 D12c "pop helper refusal matrix" test lived here. Doc 54 P1
// deleted `nativeSelfRetPop`, so the matrix's walls now live as: emit-time
// statics (an ineligible page emits no pop epilogue — pinned by the
// fail-closed test above), the per-episode descent byte (its own unit
// matrix above), the inline net floor / ceiling / wiring walls (pinned by
// the formation witness plus the escaping-closure test below), and the
// frame-identity walls, which became jit-debug assert-callout invariants
// (`nativeFrameMotionAssert`, exercised on every pop of every jit-debug
// gate run).)

test "P2 amendment: two-sibling post-motion hop cycle stays bounded and byte-identical" {
    // The amendment's adversarial shape: a recursive body with a 2-way value
    // branch grows sibling pages whose armed handoffs point at each other
    // (D12a arms both directions). Post-motion, a deopt at either branch
    // guard now FOLLOWS its sibling arm rowlessly — and when the hopped-to
    // sibling immediately deopts back, `sibling_hop_taken` (already 1, no
    // committed motion between) forces the second hop into the refusal
    // bounce: at most ONE hidden hop between committed frame motions, so a
    // zero-progress ping-pong degenerates to the pre-amendment refusal
    // price instead of burning the 65,536 descent budget invisibly. The
    // pinned property is the semantic one — byte-identical output across
    // the whole mode matrix with alternating-parity inputs keeping both
    // siblings hot (a budget-burn bug shows up as the jit legs disagreeing
    // or the runtime-safety panics firing).
    try util.expectProgramTuned(
        \\local function f(n)
        \\  if n < 1 then return 0 end
        \\  if n % 2 == 0 then return f(n-1) + 1 end
        \\  return f(n-2) + 2
        \\end
        \\local acc = 0
        \\for i = 1, 40 do acc = acc + f(i) end
        \\print(acc)
    , "860\n", .{ .hotguard = 2 });
}

test "P2 amendment: three-sibling divergence chain pays one boundary and stays byte-identical" {
    // The legitimate divergence shape from the amendment: three recursion
    // paths (n%3) grow up to three sibling pages at the same anchor. A
    // post-motion chain A→B→C pays a dispatcher boundary at the refused
    // B→C hop (the one-hop window is consumed by A→B); whether C is
    // entered next is the ordinary exact-anchor walk's decision in a fresh
    // episode — an accepted trade-off of the conservative v1 bound, never
    // a semantic cost. Cycling i through all three residues keeps every
    // sibling live; the mode matrix pins byte-identical output.
    try util.expectProgramTuned(
        \\local function f(n)
        \\  if n < 1 then return 0 end
        \\  local m = n % 3
        \\  if m == 0 then return f(n-1) + 1 end
        \\  if m == 1 then return f(n-2) + 2 end
        \\  return f(n-3) + 3
        \\end
        \\local acc = 0
        \\for i = 1, 60 do acc = acc + f(i) end
        \\print(acc)
    , "1890\n", .{ .hotguard = 2 });
}

test "P2 amendment: episode gen saturation fails closed (descent dead, no publication)" {
    // Codex round-2 blocker pin: `episode_gen` SATURATES at maxInt(u64) —
    // skip-0-on-wrap was rejected because every nonzero generation is
    // eventually reused, and an ancient record stamped `gen = k` would
    // falsely match a reused `episode_gen = k`, silently skipping the
    // counter reset/touched publication. At saturation the descent gate
    // must be permanently dead: `descent_ok == 0` means no frame-motion
    // sequence commits, `frame_motion_taken` never sets, and therefore no
    // rowless follow and no counter publication can ever occur again for
    // this VM. The emitted paths already consult the descent byte, so the
    // Zig-level contract under test here (advance-first, saturate, fold
    // into `descent_ok`, reset `touched_len`) is the whole mechanism.
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // Vm.init installed the real per-VM ctx; drive IT (registry owns it).
    const ctx = vm.trace.registry.native_seed_ctx.?;
    // prepareNativeEpisode reads frames[depth-1].call_seq; give it a live
    // anchor frame. The closure/proto pointers are stored, never followed.
    vm.depth = 1;
    vm.frames[0].call_seq = 1;
    var dummy_closure: function.Closure = undefined;
    var dummy_proto: bytecode.Proto = undefined;
    const max = std.math.maxInt(u64);
    // Two steps below saturation: a normal episode — gen advances, the
    // gate opens (fresh VM: receipts inert, no pending reg-top, no final
    // cut), touched list empty.
    ctx.episode_gen = max - 2;
    ctx.touched_len = 7; // stale garbage the prepare must clear
    vm.prepareNativeEpisode(&dummy_closure, &dummy_proto, 0);
    try testing.expectEqual(max - 1, ctx.episode_gen);
    try testing.expectEqual(@as(u8, 1), ctx.descent_ok);
    try testing.expectEqual(@as(usize, 0), ctx.touched_len);
    // The step INTO saturation: advance-first (round-3 pin), so this very
    // episode already sees the dead gate — never a one-episode window
    // where gen == maxInt with an open gate.
    vm.prepareNativeEpisode(&dummy_closure, &dummy_proto, 0);
    try testing.expectEqual(max, ctx.episode_gen);
    try testing.expectEqual(@as(u8, 0), ctx.descent_ok);
    try testing.expectEqual(@as(usize, 0), ctx.touched_len);
    // Saturated forever: the gen stops moving (no wrap to the cold
    // sentinel 0, no reuse of live generations) and the gate stays dead.
    vm.prepareNativeEpisode(&dummy_closure, &dummy_proto, 0);
    try testing.expectEqual(max, ctx.episode_gen);
    try testing.expectEqual(@as(u8, 0), ctx.descent_ok);
    try testing.expectEqual(@as(usize, 0), ctx.touched_len);
}

test "inline pop ceiling (doc 54 P1): escaping closures over recursion frames stay correct across legs" {
    // A leaf that mints a closure over its own `n` leaves an OPEN upvalue
    // above the popping window. The ceiling wall must decline the inline
    // pop there (tier-0's opRet closes the cell properly); a stale-LOW
    // ceiling — the one unsound direction — would pop natively WITHOUT
    // closing, and every stored closure would read a dead slot: the second
    // printed sum is the sabotage-sensitive witness. f(14) = 610 leaves,
    // 377 of them with n == 1 (fib partition), so the sums are 610 / 377.
    try util.expectProgramTuned(
        \\local cells = {}
        \\local ncells = 0
        \\local function f(n)
        \\  if n < 2 then
        \\    ncells = ncells + 1
        \\    cells[ncells] = function() return n end
        \\    return 1
        \\  end
        \\  return f(n-2) + f(n-1)
        \\end
        \\print(f(14))
        \\local s = 0
        \\for i = 1, ncells do s = s + cells[i]() end
        \\print(s)
    , "610\n377\n", .{
        .hotguard = 2,
        .inspect = &struct {
            fn inspect(vm: *Vm, mode: util.TraceMode) !void {
                // Program end: every leaf cell was closed on its frame's
                // exit, so the exact recompute has returned the watermark
                // to zero — the maintenance stays coherent end to end.
                try testing.expectEqual(@as(usize, 0), vm.open_upvalue_ceiling);
                if (mode != .record_execute_native or vm.heap.gc_stress or
                    !@import("nativegen.zig").is_x64_linux) return;
                // The hot recursive branch still descends natively (the
                // closure mint sits on the leaf side exit, not the head
                // page's hot path).
                try testing.expect(vm.trace.self_call_pushes > 0);
            }
        }.inspect,
    });
}

test "recorder (head, doc 44 D4): a depth-0 multret-forwarding return closes with its resolved window on the terminal" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `return g(a)` forwards ALL of g's results. The trace never maintains
    // `reg_top`, so the recorder resolves the window from the multret shadow
    // (here g's two results in r2, r3) and carries its end + 1 on the
    // terminal for the consumers to publish. Only four `f` entries, so
    // `g`'s own counter (3 counted entries — the one during recording is
    // skipped) never goes hot and can't pollute the cache.
    var chunk = try runForHeadTrace(&vm, gpa,
        \\local function g(x) return x, 2 end
        \\local function f(a, b) return g(a) end
        \\f(1, 0) f(1, 0) f(1, 0) f(1, 0)
        \\print("done")
    );
    defer chunk.deinit();

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expectEqual(@as(u32, 0), vm.trace.record_gate.count());
    const t = vm.trace.registry.cache.items[0];
    const last = t.code.instrs[t.code.instrs.len - 1];
    try testing.expectEqual(trace.trace_ir.IrOp.terminal, last.op);
    try testing.expectEqual(@backingInt(trace.trace_ir.TerminalKind.return_interp), last.a);
    // Window [r2, r4): end + 1 = 5.
    try testing.expectEqual(@as(u16, 5), last.b);
}

test "recorder (head, doc 44 D4): a window with no results records an empty window; a fixed return carries none" {
    const gpa = testing.allocator;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var chunk = try runForHeadTrace(&vm, gpa,
            \\local function g(x) end
            \\local function f(a, b) local c = a + b; return g(c) end
            \\f(1, 0) f(1, 0) f(1, 0) f(1, 0)
            \\print("done")
        );
        defer chunk.deinit();
        try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
        const t = vm.trace.registry.cache.items[0];
        const last = t.code.instrs[t.code.instrs.len - 1];
        try testing.expectEqual(trace.trace_ir.IrOp.terminal, last.op);
        // The window is empty at r3 (`c` is r2): end + 1 = 4 (never 0, which
        // means "none").
        try testing.expectEqual(@as(u16, 4), last.b);
    }
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var chunk = try runForHeadTrace(&vm, gpa,
            \\local function f(a) local c = a + 1; return c end
            \\f(1) f(2) f(3) f(4) f(5)
            \\print("done")
        );
        defer chunk.deinit();
        try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
        const t = vm.trace.registry.cache.items[0];
        const last = t.code.instrs[t.code.instrs.len - 1];
        try testing.expectEqual(trace.trace_ir.IrOp.terminal, last.op);
        try testing.expectEqual(@as(u16, 0), last.b);
    }
}

test "recorder (head, doc 44 D4): a window past the frame's register file stays refused" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    // `f` has one register, `g` returns two: the second result has no anchor
    // register to be written back to, so the head close refuses (the values
    // would only exist in tier-0's slab scratch).
    var chunk = try runForHeadTrace(&vm, gpa,
        \\local function g() return 1, 2 end
        \\local function f() return g() end
        \\f() f() f() f()
        \\print("done")
    );
    defer chunk.deinit();
    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.record_gate.count() >= 1);
    try testing.expect(!vm.trace.isRecording());
}

test "doc 44 D4: a recursive base case that forwards a call's results is correct and (native) pops" {
    try util.expectProgramTuned(
        \\local function leaf(i) return i end
        \\local function deep(d, i)
        \\  if d <= 1 then return leaf(i) end
        \\  return deep(d - 1, i) + 0
        \\end
        \\local acc = 0
        \\for i = 1, 200 do acc = acc + deep(8, i) end
        \\print(acc)
    , "20100\n", .{
        .hotguard = 2,
        .inspect = &struct {
            fn inspect(vm: *Vm, mode: util.TraceMode) !void {
                if (mode != .record_execute_native or vm.heap.gc_stress or
                    !@import("nativegen.zig").is_x64_linux) return;
                // The base case's `ret a, all_results` pops natively with the
                // recorded count — before the fix its sibling never recorded
                // and no frame ever unwound natively.
                try testing.expect(vm.trace.self_call_pushes > 0);
                try testing.expect(vm.trace.self_ret_pops > 0);
            }
        }.inspect,
    });
}

test "doc 44 D4: a recursive base case that calls a host function closes at the call and unwinds natively" {
    try util.expectProgramTuned(
        \\local abs = math.abs
        \\local function deep(d, i)
        \\  if d <= 1 then local r = abs(i); return r end
        \\  return deep(d - 1, i) + 0
        \\end
        \\local function deept(d, i)
        \\  if d <= 1 then return abs(i) end
        \\  return deept(d - 1, i) + 0
        \\end
        \\local acc = 0
        \\for i = 1, 200 do acc = acc + deep(8, i) + deept(5, i) end
        \\print(acc)
    , "40200\n", .{
        .hotguard = 2,
        .inspect = &struct {
            fn inspect(vm: *Vm, mode: util.TraceMode) !void {
                if (mode != .record_execute_native or vm.heap.gc_stress or
                    !@import("nativegen.zig").is_x64_linux) return;
                // The base case's sibling closes at the host call
                // (`call_interp`); tier-0 runs the call and the leaf's `ret`,
                // then the callers' continuation pages pop their BORROWED
                // frames natively — before, the call aborted the sibling
                // (`host_barrier`) and every return paid a dispatcher entry.
                try testing.expect(vm.trace.self_call_pushes > 0);
                try testing.expect(vm.trace.self_ret_pops > 0);
            }
        }.inspect,
    });
}

test "doc 44 D4: borrowed pops decline at protected and reentrant frames" {
    // `pcall`'d frames carry `ctl.protect`; a `table.sort` comparator that is
    // also the recursing function enters through a reentrant boundary whose
    // parent is a same-proto frame with a native call in flight. Neither may
    // be popped inline (tier-0's `opRet` ends the dispatch / wires the
    // protected return itself).
    try util.expectProgramTuned(
        \\local abs = math.abs
        \\local function r(d, i)
        \\  if d == 0 then return abs(i) end
        \\  local ok, v = pcall(r, d - 1, i)
        \\  return v + 0
        \\end
        \\local acc = 0
        \\for i = 1, 200 do acc = acc + r(6, i) end
        \\print(acc)
    , "20100\n", .{ .hotguard = 2 });
    try util.expectProgramTuned(
        \\local abs = math.abs
        \\local depth = 0
        \\local function f(a, b)
        \\  if depth < 3 and a == 2 then
        \\    depth = depth + 1
        \\    local t = {4, 3, 2, 1, 5}
        \\    table.sort(t, f)
        \\    depth = depth - 1
        \\  end
        \\  return abs(a) < abs(b)
        \\end
        \\local out = 0
        \\for rep = 1, 60 do
        \\  local t = {5, 2, 8, 1, 9, 3, 7, 2, 6}
        \\  table.sort(t, f)
        \\  for i = 1, #t do out = out * 7 % 100003 + t[i] end
        \\end
        \\print(out)
    , "65476\n", .{ .hotguard = 2 });
}

test "doc 44 D4: a host call that raises at a base case unwinds the borrowed frames" {
    try util.expectProgramTuned(
        \\local function deep(d, i)
        \\  if d <= 1 then local r = string.rep("x", i % 5); return #r end
        \\  return deep(d - 1, i) + 0
        \\end
        \\local acc = 0
        \\for i = 1, 300 do acc = acc + deep(7, i) end
        \\local function bad(d)
        \\  if d <= 1 then return string.rep("x", -1, {}) .. nil end
        \\  return bad(d - 1) + 0
        \\end
        \\for i = 1, 20 do
        \\  local ok = pcall(bad, 6)
        \\  if not ok then acc = acc + 1 end
        \\end
        \\print(acc)
    , "620\n", .{ .hotguard = 2 });
}

test "doc 44 D4: forwarded result counts of zero, one and many reach the caller exactly" {
    try util.expectProgramTuned(
        \\local function none() end
        \\local function two(i) return i, i * 2 end
        \\local function pick(k, i)
        \\  if k == 0 then return none() elseif k == 1 then return i else return two(i) end
        \\end
        \\local function rec(d, k, i)
        \\  if d <= 0 then return pick(k, i) end
        \\  return rec(d - 1, k, i)
        \\end
        \\local cnt, total = 0, 0
        \\for i = 1, 300 do
        \\  local r = table.pack(rec(6, i % 3, i))
        \\  cnt = cnt + r.n
        \\  for j = 1, r.n do total = total + r[j] end
        \\end
        \\print(cnt, total)
    , "300\t60100\n", .{ .hotguard = 2 });
}

test "doc 44 D4: a prefix before a forwarded call's results, and a forwarded window feeding a self-call" {
    try util.expectProgramTuned(
        \\local function two(i) return i, 1 end
        \\local function f(n, m)
        \\  if n <= 0 then return m end
        \\  return f(two(n - 1))
        \\end
        \\local function pre(n)
        \\  return n, two(n)
        \\end
        \\local a, b = 0, 0
        \\for i = 1, 200 do
        \\  a = a + f(i % 7, 0)
        \\  local x, y, z = pre(i)
        \\  b = b + x + y + z
        \\end
        \\print(a, b)
    , "172\t40400\n", .{ .hotguard = 2 });
}

// ---------------------------------------------------------------------------
// Doc 89 §6.17 P0: a bytecode that stores a run of operands pins them all
// before its first effect.
// ---------------------------------------------------------------------------

/// No guard of a precise trace follows a `tnew`, `tclone` or `tset` of its
/// own bytecode: such a guard would exit through the bytecode's boundary
/// record and tier 0 would run the effect again. At least one precise trace
/// holding a `tset` was recorded, so the check saw the shape it is for (the
/// stress legs are not held to that: a collection frees `table.pack`'s key
/// string, the recorder cannot fold it, and the pack loops are not recorded).
/// It reads the `guard_*` ops, which is every exit a pin can emit.
fn expectNoGuardAfterOwnEffect(vm: *Vm, mode: TraceMode) !void {
    if (mode == .off) return;
    var stores: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        if (!t.code.inline_effects) continue;
        var ord: u32 = std.math.maxInt(u32);
        var effect_seen = false;
        for (t.code.instrs) |ins| {
            if (ins.snap == 0) continue;
            if (ins.ord != ord) {
                ord = ins.ord;
                effect_seen = false;
            }
            switch (ins.op) {
                .tnew, .tclone => effect_seen = true,
                .tset, .tset_run => {
                    effect_seen = true;
                    stores += 1;
                },
                else => if (effect_seen) try testing.expect(!std.mem.startsWith(u8, @tagName(ins.op), "guard_")),
            }
        }
    }
    if (!vm.heap.gc_stress) try testing.expect(stores > 0);
}

/// `mark()` for the test below: each call notes `precise_resumes`, so the
/// test can tell which stretch of the program an exit fired in.
const PackMarks = struct {
    var at: [4]u64 = undefined;
    var n: usize = 0;

    fn call(ctx: *anyopaque, _: []const Value) anyerror!Value {
        const v: *Vm = @ptrCast(@alignCast(ctx));
        if (n < at.len) at[n] = v.trace.precise_resumes;
        n += 1;
        return Value.nil();
    }

    fn install(vm: *Vm) anyerror!void {
        n = 0;
        const native = try vm.heap.newNative(&call, "mark");
        try vm.globals.set(vm.heap.gpa, try vm.heap.internValue("mark"), Value.heap(&native.header));
        try util.installObjectId(vm);
    }

    /// The pins' own exits fired: between each pair of marks the program
    /// only enters the compiled pack loop with an argument its pin refuses,
    /// and a refusal leaves through the bytecode's record. Tier 1a runs
    /// both pins in the body. A native page checks a closure's proto at its
    /// entry, before the body, so only the table's pin is held to it there.
    fn inspect(vm: *Vm, mode: TraceMode) anyerror!void {
        try expectNoGuardAfterOwnEffect(vm, mode);
        try testing.expectEqual(at.len, n);
        if (vm.heap.gc_stress) return;
        const tier1a = mode == .record_execute or mode == .record_execute_noopt;
        const native = mode == .record_execute_native and @import("nativegen.zig").is_x64_linux;
        if (tier1a) try testing.expect(at[1] > at[0]);
        if (tier1a or native) try testing.expect(at[3] > at[2]);
    }
};

test "doc 89 §6.17 P0: table.pack pins its arguments before the tnew, so a failing pin replays no allocation and object ids stay tier 0's" {
    // `x` is loop-invariant and first used by the pack, so its guard (the
    // closure's proto in `packf`, the table's metatable state in `packt`)
    // is the pin's own. The short calls enter the compiled loop with
    // another closure, another metatable state: the pin fails and tier 0
    // runs the `table.pack`. With the `tnew` ahead of the pin each such
    // exit left one table behind and every later id was one higher, so `m1`
    // came out late on the executing legs. A stress leg collects the pack's
    // key string `"n"` between calls, and each re-interning takes an id, on
    // every mode alike.
    try util.expectProgramByGc(
        \\local function f1() end
        \\local function f2() end
        \\local mt = {}
        \\local function packf(n, x)
        \\  local last
        \\  for i = 1, n do last = table.pack(x) end
        \\  return last
        \\end
        \\local function packt(n, x)
        \\  local last
        \\  for i = 1, n do last = table.pack(x) end
        \\  return last
        \\end
        \\local plain, meta = {}, setmetatable({}, mt)
        \\local m0 = {}
        \\packf(300, f1)
        \\mark()
        \\for k = 1, 5 do packf(3, f2) end
        \\mark()
        \\packt(300, plain)
        \\mark()
        \\for k = 1, 5 do packt(3, meta) end
        \\mark()
        \\local m1 = {}
        \\print(object_id(m1) - object_id(m0))
    , "632\n", "1261\n", .{ .setup = PackMarks.install, .inspect = PackMarks.inspect });
}

test "doc 89 §6.17 P0: set_list pins every value before its first tset" {
    // Replay is exact here (the same keys and values into the table
    // `new_table` made), so no output shows the order: the recorded trace
    // does.
    try util.expectProgramTuned(
        \\local function f1() return 1 end
        \\local function f2() return 2 end
        \\local function run(n, x, y)
        \\  local last
        \\  for i = 1, n do last = { x, y, i } end
        \\  return last[1]() * 100 + last[2]() * 10 + last[3]
        \\end
        \\local a = run(300, f1, f2)
        \\for k = 1, 5 do a = a + run(3, f2, f1) end
        \\print(a)
    , "1485\n", .{ .inspect = expectNoGuardAfterOwnEffect });
}

// ---------------------------------------------------------------------------
// Doc 45 D2: deterministic re-recording — the `.needs_precise` cancel/retry.
// ---------------------------------------------------------------------------

test "recorder (precise deopt, doc 45 D2): new_table cancels needs_precise ONCE, then the precise retry re-arms at the SAME loop anchor (not blacklisted)" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.record_aborts = true; // read the cancel/retry sequence below
    // A hot loop whose body constructs a table then hits an unrecorded host
    // barrier (`io.type`). First recording is non-precise → `new_table` cancels
    // `.needs_precise` (no gate strike, anchor memoized, counter rewound to
    // hotloop-1 so the retry arms on the very next back-edge). The retry arms
    // with `rec.precise`, records the construction itself as `tnew`, then dies
    // later at `io.type(t)` (`.call`, `.host_barrier`), striking the gate
    // normally. Net: exactly one non-penalized retry that provably got PAST
    // the construction.
    var chunk = try runForTrace(&vm, gpa,
        \\local iotype = io.type
        \\local s = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  iotype(t)
        \\  s = s + i
        \\end
        \\print(s)
    , true);
    defer chunk.deinit();

    // Nothing commits (the host barrier aborts every precise retry).
    try testing.expectEqual(@as(usize, 0), vm.trace.registry.cache.items.len);

    // The abort log carries the transition: one `.needs_precise` row on
    // `new_table`, and at least one retry row at the SAME anchor that aborted
    // PAST the construction (`call`, `.host_barrier`) — the retry
    // re-recorded from the real loop anchor (not blacklisted) and `tnew`
    // recording carried it through the `new_table` bytecode.
    var cancel_row: ?trace.AbortRecord = null;
    var retry_row: ?trace.AbortRecord = null;
    for (vm.trace.abort_log.items) |r| {
        if (r.op == .new_table and r.reason == .needs_precise) {
            try testing.expect(cancel_row == null); // deduped: one row
            cancel_row = r;
        }
        if (r.op == .call and r.reason == .host_barrier) retry_row = r;
        // The old pre-increment-5 outcome must be gone: no precise retry
        // ever aborts ON the construction bytecode again.
        try testing.expect(!(r.op == .new_table and r.reason == .nyi_opcode));
    }
    try testing.expect(cancel_row != null);
    try testing.expect(retry_row != null);
    try testing.expectEqual(@as(u64, 1), cancel_row.?.count); // memo held: cancelled exactly once
    try testing.expectEqual(cancel_row.?.anchor_pc, retry_row.?.anchor_pc);
    // The retry died STRICTLY PAST the construction bytecode...
    try testing.expect(retry_row.?.abort_pc > cancel_row.?.abort_pc);
    // ...and its partial trace is strictly longer: the precise entry-load
    // prologue plus the lazy `guard_gc` and the recorded `tnew` itself — the
    // observable signature of the precise re-arm reaching further.
    try testing.expect(retry_row.?.ir_len > cancel_row.?.ir_len);

    // Policy state: the anchor is memoized for precise mode, and the nyi
    // retry struck the record gate normally (ordinary strikes resumed — the
    // cancel is non-penalizing, not ungated-forever).
    const anchor = trace.AnchorKey{ .proto = cancel_row.?.proto, .pc = cancel_row.?.anchor_pc, .proto_id = cancel_row.?.proto.id };
    try testing.expect(vm.trace.precise_anchor_memo.contains(anchor));
    try testing.expect(vm.trace.record_gate.count() >= 1);
    try testing.expect(!vm.trace.isRecording());
}

test "executor (tset native, doc 45 D3): tnew + absent hash insert commits precise and runs natively" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    const src =
        \\local s = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  t.x = i
        \\  s = s + t.x
        \\end
        \\print(s)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings("80200\n", sink.buffered());
    var saw_tnew = false;
    var saw_tset = false;
    for (vm.trace.registry.cache.items) |ct| {
        if (ct.code.inline_effects) {
            for (ct.code.instrs) |ins| {
                if (ins.op == .tnew) saw_tnew = true;
                if (ins.op == .tset) saw_tset = true;
            }
        }
    }
    try testing.expect(saw_tnew and saw_tset);
    if (@import("nativegen.zig").is_x64_linux) {
        try testing.expect(vm.trace.native_entries > 0);
    }
}

test "executor (table mutators native): table.insert, table.remove, table.move, table.sort, and set_list compile and execute natively" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    const src =
        \\local acc = 0
        \\for i = 1, 200 do
        \\  local a = { 5, 2, 4, 1, 3 }
        \\  table.insert(a, 6)
        \\  table.insert(a, 2, 9)
        \\  local removed = table.remove(a, 2)
        \\  table.sort(a)
        \\  local b = {}
        \\  table.move(a, 1, 6, 1, b)
        \\  acc = acc + removed + b[1] + b[6]
        \\end
        \\print(acc)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings("3200\n", sink.buffered());
    var saw_tinsert = false;
    var saw_tremove = false;
    var saw_tmove = false;
    var saw_tsort = false;
    for (vm.trace.registry.cache.items) |ct| {
        if (ct.code.inline_effects) {
            for (ct.code.instrs) |ins| {
                if (ins.op == .tinsert) saw_tinsert = true;
                if (ins.op == .tremove) saw_tremove = true;
                if (ins.op == .tmove) saw_tmove = true;
                if (ins.op == .tsort) saw_tsort = true;
            }
        }
    }
    try testing.expect(saw_tinsert and saw_tremove and saw_tmove and saw_tsort);
    if (@import("nativegen.zig").is_x64_linux) {
        try testing.expect(vm.trace.native_entries > 0);
    }
}

test "recorder (precise deopt, doc 45 D2): a pre-seeded precise loop commits a sparse record per body bytecode" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    // Pure int arithmetic — records cleanly, no new_table/store to abort in
    // precise mode — so pre-seeding its anchor into `precise_anchor_memo`
    // makes the FIRST recording arm precise and COMMIT a precise trace we can
    // dissect. (Execution is declined for precise traces this increment; the
    // commit + snapshot metadata is the substrate under test.)
    const source: [:0]const u8 =
        \\local s = 0
        \\for i = 1, 400 do s = s + i * 2 end
        \\print(s)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = false; // inspect recording in isolation
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());

    // Seed every pc into the precise memo: only the real loop anchor's
    // counter ever crosses, so `arm()` consults exactly one and records this
    // loop precise. (Robust against the exact back-edge-target pc encoding.)
    var pc: u32 = 0;
    while (pc < chunk.proto.code.len) : (pc += 1)
        try vm.trace.precise_anchor_memo.put(gpa, .{ .proto = chunk.proto, .pc = pc, .proto_id = chunk.proto.id }, .{});

    _ = try vm.run(chunk.proto);

    // A precise trace committed at the anchor.
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = vm.trace.registry.cache.items[0];
    try testing.expect(t.code.inline_effects);
    try testing.expect(t.code.exit_snapshots.len > 0);

    // Structural validity + sparse shape (register_count == num_registers,
    // the named slots ascending and inside the window, resume_pc in range)
    // — the same predicate finalization enforced.
    try testing.expect(trace_snapshot.validateSparse(t.code.exit_snapshots, t.code.exit_snapshot_slots, @intCast(chunk.proto.code.len)));
    const nregs = chunk.proto.num_registers;
    for (t.code.exit_snapshots) |snap| {
        try testing.expectEqual(nregs, snap.register_count);
        try testing.expect(snap.slots_len <= nregs);
        try testing.expect(snap.resume_pc < chunk.proto.code.len);
    }

    // Doc 89 §6.17 P3: a precise trace with no allocation and no host site
    // has no `guard_gc` (the lazy guard every recording takes).
    try testing.expectEqual(@as(usize, 0), t.code.host_sites.len);
    try testing.expectEqual(@as(u32, 0), t.code.alloc_bound);
    for (t.code.instrs) |ins| try testing.expect(ins.op != .guard_gc);
    // Every potentially-failing BODY op carries a nonzero snap; an op ahead
    // of the first boundary (no ordinal) carries snap == 0.
    var body_guard_snaps: usize = 0;
    for (t.code.instrs, 0..) |ins, i| {
        if (ins.ord == 0) {
            try testing.expectEqual(@as(trace_ir.SnapIdx, 0), ins.snap); // prologue = entry replay
            continue;
        }
        if (trace_ir.isSideExitGuardOp(ins.op)) {
            try testing.expect(ins.snap != 0);
            // The captured refs are all defined before this use site.
            try testing.expect(trace_snapshot.refsDefinedAt(ins.snap, i, t.code.exit_snapshots, t.code.exit_snapshot_slots));
            body_guard_snaps += 1;
        }
    }
    try testing.expect(body_guard_snaps > 0);
}

test "executor (precise deopt, doc 45 D6): a mid-body guard failure precise-resumes on tier-1a and matches pure tier-0 output" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    // A value-lane array read whose element guard fails MID-LOOP (a[200] is a
    // float in an otherwise-int array): the recorded precise trace runs its
    // steady state on tier-1a, then the element guard fails mid-iteration and
    // the dispatcher must resume tier-0 at the snapshot's resume_pc — regs
    // restored to mid-iteration state — never at the anchor and never via a
    // sibling trial. The first loop (astore) never traces precise (stores are
    // refused this phase); only the read loop is under test.
    const source: [:0]const u8 =
        \\local a = {}
        \\for i = 1, 300 do a[i] = i end
        \\a[200] = 1.5
        \\local s = 0
        \\for i = 1, 300 do s = s + a[i] end
        \\print(s)
    ;

    // Tier-0 truth first.
    var truth: [64]u8 = undefined;
    var truth_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        truth_len = sink.buffered().len;
        @memcpy(truth[0..truth_len], sink.buffered());
    }

    // Precise-executing run: pre-seed every pc into the memo so the read
    // loop's first recording arms precise, and let tier-1a ENTER it.
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    var pc: u32 = 0;
    while (pc < chunk.proto.code.len) : (pc += 1)
        try vm.trace.precise_anchor_memo.put(gpa, .{ .proto = chunk.proto, .pc = pc, .proto_id = chunk.proto.id }, .{});

    _ = try vm.run(chunk.proto);

    // Output identity is necessary but not sufficient (for a pure body,
    // entry replay is observationally equivalent) — the witness counter
    // proves the precise restore path actually fired.
    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    try testing.expect(vm.trace.precise_resumes >= 1);
    // And the entered trace really was precise.
    var saw_precise = false;
    for (vm.trace.registry.cache.items) |ct| {
        if (ct.code.inline_effects) saw_precise = true;
    }
    try testing.expect(saw_precise);
}

test "executor (precise deopt, doc 45 D6): the snapshot restore writes mid-iteration values into the guest registers" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    // `x = i + 10` writes a register BEFORE `x // d` can fail — the arith
    // failure's snapshot must restore x's MID-ITERATION value (the doc 45 D2
    // boundary contract: completed instruction results only, resumed at the
    // failing bytecode). Recording runs with d == 1 (no failure); the direct
    // executor call below re-enters with a crafted d == 0.
    const source: [:0]const u8 =
        \\local d = 1
        \\local s = 0
        \\for i = 1, 400 do
        \\  local x = i + 10
        \\  s = s + x // d
        \\end
        \\print(s)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = false; // keep the committed trace un-entered
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    var pc: u32 = 0;
    while (pc < chunk.proto.code.len) : (pc += 1)
        try vm.trace.precise_anchor_memo.put(gpa, .{ .proto = chunk.proto, .pc = pc, .proto_id = chunk.proto.id }, .{});
    _ = try vm.run(chunk.proto);

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = &vm.trace.registry.cache.items[0].code;
    try testing.expect(t.inline_effects);

    // Structural slot discovery — no hardcoded compiler layout. The `//`
    // lowers to `.idiv`; its divisor ref is d's entry `slot_load` (d never
    // changes in the loop, dupe-path indices are identity).
    var idiv_idx: ?usize = null;
    for (t.instrs, 0..) |ins, i| {
        if (ins.op == .idiv) idiv_idx = i;
    }
    try testing.expect(idiv_idx != null);
    const div_b = t.instrs[idiv_idx.?].b;
    try testing.expectEqual(trace_ir.IrOp.slot_load, t.instrs[div_b].op);
    const d_slot: usize = @intCast(t.instrs[div_b].aux);
    // The numeric-for control base from the bytecode.
    var for_base: ?usize = null;
    for (chunk.proto.code) |ins| {
        if (ins.op == .for_prep) for_base = ins.a;
    }
    try testing.expect(for_base != null);
    const base = for_base.?;

    // Craft a coherent anchor-entry state. The loop anchor's entry contract
    // is POST-for_loop: `i` already holds the current iteration's value (the
    // recorded body uses it directly; the increment + done guard sit at the
    // body's END, LuaJIT-style). With i == 7 this iteration computes
    // x == 17, then divides by the crafted d == 0 and fails mid-body.
    const nregs: usize = chunk.proto.num_registers;
    const regs = try gpa.alloc(Value, nregs);
    defer gpa.free(regs);
    for (regs) |*r| r.* = Value.int(1);
    regs[base] = Value.int(7); // control index (current iteration)
    regs[base + 1] = Value.int(400); // limit
    regs[base + 2] = Value.int(1); // step
    regs[base + 3] = Value.int(7); // visible i
    regs[d_slot] = Value.int(0); // divide-by-zero mid-body
    const entry = try gpa.dupe(Value, regs);
    defer gpa.free(entry);

    const values = try gpa.alloc(Value, t.instrs.len);
    defer gpa.free(values);
    const result = irinterp.executeValuesCtx(.{ .heap = vm.heap }, t, regs, values);

    // The failing op is the idiv, at iteration 0, and the exit is a precise
    // resume carrying that op's one-based snapshot.
    try testing.expectEqual(@as(usize, 0), result.completed);
    try testing.expectEqual(trace_exec.ExitReason.committed, result.exit_reason);
    try testing.expectEqual(@as(usize, idiv_idx.?), @as(usize, result.exit_instr));
    try testing.expect(result.snapshot_id != 0);
    try testing.expectEqual(t.instrs[idiv_idx.?].snap, result.snapshot_id);
    const snap = t.exit_snapshots[result.snapshot_id - 1];
    try testing.expect(snap.resume_pc < chunk.proto.code.len);

    // Restored registers: x holds 17 — a value computed THIS iteration,
    // before the failure — the proof the restore wrote mid-iteration state
    // rather than leaving entry state or applying a φ flush. The other
    // changed slots are the compiler's operand-alias temps (bytecode moves
    // alias the recorder's reg_map, so their captured refs are the same
    // this-iteration values): a copy of i (7), of d (0), of x (17). Nothing
    // outside that envelope may change; in particular the loop controls are
    // untouched (the increment lives at the body's END and never ran) and s
    // keeps its entry value (the add after the div never executed).
    var saw_x = false;
    var diffs: usize = 0;
    for (regs, entry) |after, before| {
        if (after.eql(before)) continue;
        diffs += 1;
        try testing.expect(after.eql(Value.int(17)) or after.eql(Value.int(7)) or after.eql(Value.int(0)));
        if (after.eql(Value.int(17))) saw_x = true;
    }
    try testing.expect(diffs >= 1);
    try testing.expect(saw_x);
    try testing.expect(regs[base].eql(Value.int(7)));
    try testing.expect(regs[base + 1].eql(Value.int(400)));
    try testing.expect(regs[base + 2].eql(Value.int(1)));
    try testing.expect(regs[base + 3].eql(Value.int(7)));
}

test "executor (tnew, doc 45 D3): a pure construction loop commits precise, executes on tier-1a, and allocates exactly once per iteration" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    // The money shape for the whole increment: `local t = {}` per iteration.
    // The FIRST recording cancels `.needs_precise`; the natural retry arms
    // precise (no memo pre-seeding here — the full cancel/re-arm/commit/
    // execute pipeline is under test), records `tnew`, commits, and tier-1a
    // runs the loop. Identity bar: output, `next_obj_id` (a monotonic count
    // of every allocation ever — the exactly-once witness: a re-run of any
    // iteration's `tnew`, e.g. across the final loop-done deopt, would
    // advance it extra) and `object_count` must all match pure tier-0.
    const source: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  n = n + 1
        \\end
        \\print(n)
    ;

    // Tier-0 truth.
    var truth: [64]u8 = undefined;
    var truth_len: usize = 0;
    var truth_next_id: u32 = 0;
    var truth_obj_count: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        truth_len = sink.buffered().len;
        @memcpy(truth[0..truth_len], sink.buffered());
        truth_next_id = vm.heap.next_obj_id;
        truth_obj_count = vm.heap.object_count;
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    try testing.expectEqual(truth_next_id, vm.heap.next_obj_id);
    try testing.expectEqual(truth_obj_count, vm.heap.object_count);

    // A precise trace committed carrying the construction: exactly one
    // `tnew`, routed through `emitAlloc` — the lazy `guard_gc`'s stamped
    // bound is exactly 1 — and every fallible body op snapshot-stamped.
    var money: ?*const trace.Trace = null;
    for (vm.trace.registry.cache.items) |ct| {
        for (ct.code.instrs) |ins| {
            if (ins.op == .tnew) money = ct;
        }
    }
    try testing.expect(money != null);
    const t = &money.?.code;
    try testing.expect(t.inline_effects);
    var tnew_count: usize = 0;
    var gc_aux: ?i32 = null;
    for (t.instrs) |ins| {
        if (ins.op == .tnew) {
            tnew_count += 1;
            try testing.expect(ins.snap > 0); // requiresPreciseSnapshot held
        }
        if (ins.op == .guard_gc) gc_aux = ins.aux;
    }
    try testing.expectEqual(@as(usize, 1), tnew_count);
    try testing.expectEqual(@as(i32, 1), gc_aux.?);
    // The loop-done exit of a precise dupe-path trace is a body guard with a
    // snapshot — the run's clean completions surface as precise resumes.
    try testing.expect(vm.trace.precise_resumes >= 1);
}

test "executor (tnew OOM, doc 45 D5): a one-shot allocation failure exits precise_error with restored registers and zero heap effect" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const table_runtime = @import("table_runtime.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    const source: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  n = n + 1
        \\end
        \\print(n)
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = false; // keep the committed trace un-entered
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    var pcs: u32 = 0;
    while (pcs < chunk.proto.code.len) : (pcs += 1)
        try vm.trace.precise_anchor_memo.put(gpa, .{ .proto = chunk.proto, .pc = pcs, .proto_id = chunk.proto.id }, .{});
    _ = try vm.run(chunk.proto);

    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    const t = &vm.trace.registry.cache.items[0].code;
    try testing.expect(t.inline_effects);
    var tnew_idx: ?usize = null;
    for (t.instrs, 0..) |ins, i| {
        if (ins.op == .tnew) tnew_idx = i;
    }
    try testing.expect(tnew_idx != null);

    // Coherent anchor-entry state (POST-for_loop contract), limit 20 so the
    // success run below stays far under the GC trigger.
    var for_base: ?usize = null;
    for (chunk.proto.code) |ins| {
        if (ins.op == .for_prep) for_base = ins.a;
    }
    try testing.expect(for_base != null);
    const base = for_base.?;
    const nregs: usize = chunk.proto.num_registers;
    const regs = try gpa.alloc(Value, nregs);
    defer gpa.free(regs);
    for (regs) |*r| r.* = Value.int(1);
    regs[base] = Value.int(7); // control index (current iteration)
    regs[base + 1] = Value.int(20); // limit
    regs[base + 2] = Value.int(1); // step
    regs[base + 3] = Value.int(7); // visible i
    const entry = try gpa.dupe(Value, regs);
    defer gpa.free(entry);
    const values = try gpa.alloc(Value, t.instrs.len);
    defer gpa.free(values);
    vm.heap.setGcTarget(1_000_000); // keep guard_gc out of the way

    // One-shot failing allocator over the heap's real gpa: the FIRST heap
    // allocation attempt (this iteration's `tnew`) fails.
    const FailNth = struct {
        inner: std.mem.Allocator,
        fail_at: usize, // 1-based allocation call that fails; others forward
        count: usize = 0,
        const VT = std.mem.Allocator.VTable{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn };
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &VT };
        }
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            if (self.count == self.fail_at) return null;
            return self.inner.vtable.alloc(self.inner.ptr, len, alignment, ret_addr);
        }
        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.vtable.resize(self.inner.ptr, memory, alignment, new_len, ret_addr);
        }
        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.vtable.remap(self.inner.ptr, memory, alignment, new_len, ret_addr);
        }
        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inner.vtable.free(self.inner.ptr, memory, alignment, ret_addr);
        }
    };
    var failing = FailNth{ .inner = vm.heap.gpa, .fail_at = 1 };
    const real_gpa = vm.heap.gpa;
    vm.heap.gpa = failing.allocator();
    const id_before = vm.heap.next_obj_id;
    const count_before = vm.heap.object_count;
    const oom = irinterp.executeValuesCtx(.{ .heap = vm.heap }, t, regs, values);
    vm.heap.gpa = real_gpa;

    // D5: the failing `tnew` performed NOTHING — no object linked, no id
    // consumed — and the exit carries the op's snapshot with the shim's
    // status; the registers are the exact pre-instruction (== entry, nothing
    // was written yet this iteration) state.
    try testing.expectEqual(@as(usize, 0), oom.completed);
    try testing.expectEqual(trace_exec.ExitReason.raise, oom.exit_reason);
    try testing.expectEqual(@as(u32, @backingInt(table_runtime.Status.out_of_memory)), oom.runtime_error);
    try testing.expectEqual(@as(usize, tnew_idx.?), @as(usize, oom.exit_instr));
    try testing.expectEqual(t.instrs[tnew_idx.?].snap, oom.snapshot_id);
    try testing.expectEqual(@as(u32, 0), oom.activation_base);
    try testing.expectEqual(@as(u32, 0), oom.activation_depth);
    try testing.expectEqual(id_before, vm.heap.next_obj_id);
    try testing.expectEqual(count_before, vm.heap.object_count);
    for (regs, entry) |after, before| try testing.expect(after.eql(before));

    // Same entry against the REAL heap: i = 7..20 is 14 iterations, each
    // allocating exactly one table — the executor-level exactly-once count.
    @memcpy(regs, entry);
    const ok = irinterp.executeValuesCtx(.{ .heap = vm.heap }, t, regs, values);
    try testing.expectEqual(trace_exec.ExitReason.committed, ok.exit_reason);
    try testing.expectEqual(@as(u32, 14), vm.heap.next_obj_id - id_before);
    try testing.expectEqual(@as(usize, 14), vm.heap.object_count - count_before);
}

test "pipeline (tnew OOM, doc 45 D5): a mid-execution heap OOM raises identically to tier-0 through the precise_error path" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    const source: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  n = n + 1
        \\end
        \\print(n)
    ;

    // The K-th allocation THROUGH THE HEAP fails (guest allocations only —
    // the trace machinery holds its own copy of the VM allocator, so the
    // swap below never sees it). K = 150 lands mid-loop, well after the
    // precise trace commits (~iteration 10 at hotloop 4), so tier-1a is
    // executing when the OOM hits — the guest-visible outcome must be
    // byte-identical to tier-0 dying at the same allocation.
    const FailNth = struct {
        inner: std.mem.Allocator,
        fail_at: usize,
        count: usize = 0,
        const VT = std.mem.Allocator.VTable{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn };
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &VT };
        }
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            if (self.count == self.fail_at) return null;
            return self.inner.vtable.alloc(self.inner.ptr, len, alignment, ret_addr);
        }
        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.vtable.resize(self.inner.ptr, memory, alignment, new_len, ret_addr);
        }
        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.vtable.remap(self.inner.ptr, memory, alignment, new_len, ret_addr);
        }
        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inner.vtable.free(self.inner.ptr, memory, alignment, ret_addr);
        }
    };
    const K: usize = 150;

    // Tier-0 truth under the same failure schedule.
    var truth_next_id: u32 = 0;
    var truth_obj_count: usize = 0;
    var truth_parked_pc: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        var failing = FailNth{ .inner = vm.heap.gpa, .fail_at = K };
        vm.heap.gpa = failing.allocator();
        try testing.expectError(interp.Error.OutOfMemory, vm.run(chunk.proto));
        vm.heap.gpa = failing.inner;
        try testing.expectEqual(@as(usize, 0), sink.buffered().len); // died pre-print
        truth_next_id = vm.heap.next_obj_id;
        truth_obj_count = vm.heap.object_count;
        truth_parked_pc = vm.frames[0].pc;
    }

    // Traced run, same schedule: the OOM must surface as the SAME error with
    // the SAME partial heap (execute-once through `.raise` — a
    // double-run or a skip of any iteration's `tnew` shifts the failing
    // iteration and breaks the counts) and park at the SAME bytecode.
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    var failing = FailNth{ .inner = vm.heap.gpa, .fail_at = K };
    vm.heap.gpa = failing.allocator();
    try testing.expectError(interp.Error.OutOfMemory, vm.run(chunk.proto));
    vm.heap.gpa = failing.inner;

    try testing.expectEqual(@as(usize, 0), sink.buffered().len);
    try testing.expectEqual(truth_next_id, vm.heap.next_obj_id);
    try testing.expectEqual(truth_obj_count, vm.heap.object_count);
    try testing.expectEqual(truth_parked_pc, vm.frames[0].pc);
    // The witness: the OOM was raised THROUGH the tier-1a precise_error
    // consumer (state identity alone can't distinguish "the trace never
    // entered and tier-0 OOM'd on its own").
    try testing.expectEqual(@as(u64, 1), vm.trace.precise_errors);
}

/// Doc 45 D5 for the string helpers (doc 63 Prerequisite A): a precise trace
/// whose allocating string helper (`tostr_*`, the snew class, `scap_str`)
/// fails must surface the one-shot allocation failure exactly like tier-0 —
/// through `.raise`, never by resuming tier-0 at the bytecode to
/// retry the allocation (the retry succeeds under a one-shot failure, so the
/// traced run would outlive tier-0). The `{}` in each loop makes the
/// recording precise.
const PreciseStrOom = struct {
    const tostr_source: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  local s = tostring(i)
        \\  n = n + #s
        \\end
        \\print(n)
    ;

    /// One loop per helper; each iteration makes a string not seen before,
    /// so the helper allocates (an intern hit would not). The library
    /// functions are hoisted into locals: a `string.x` lookup in the body is
    /// a `get_index`, which precise recording does not support. Likewise a
    /// call nested as another call's last argument is a multret feed, so each
    /// result gets its own local.
    const Case = struct {
        name: []const u8,
        op: @import("trace_ir.zig").IrOp,
        source: [:0]const u8,
        /// The traced helper and tier-0's native make the same allocator
        /// calls (the ONE shared core), so the K-th call is the same logical
        /// allocation in both and the outcomes must match exactly. False when
        /// tier-0 reaches the result by another allocation path.
        same_schedule: bool,
    };
    const cases = [_]Case{
        .{ .name = "tostr_num", .op = .tostr_num, .same_schedule = true, .source =
        \\local tostr = tostring
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  local s = tostr(i + 0.5)
        \\  n = n + #s
        \\end
        \\print(n)
        },
        .{ .name = "ssub", .op = .ssub, .same_schedule = true, .source =
        \\local sub = string.sub
        \\local big = string.rep("AbCdEfGhIj", 50)
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  local s = sub(big, 1, i)
        \\  n = n + #s
        \\end
        \\print(n)
        },
        .{ .name = "srev", .op = .srev, .same_schedule = true, .source =
        \\local sub, rev = string.sub, string.reverse
        \\local big = string.rep("AbCdEfGhIj", 50)
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  local p = sub(big, 1, i)
        \\  local s = rev(p)
        \\  n = n + #s
        \\end
        \\print(n)
        },
        .{ .name = "srep2", .op = .srep2, .same_schedule = true, .source =
        \\local rep = string.rep
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  local s = rep("ab", i)
        \\  n = n + #s
        \\end
        \\print(n)
        },
        .{ .name = "supper", .op = .supper, .same_schedule = true, .source =
        \\local sub, upper = string.sub, string.upper
        \\local big = string.rep("AbCdEfGhIj", 50)
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  local p = sub(big, 1, i)
        \\  local s = upper(p)
        \\  n = n + #s
        \\end
        \\print(n)
        },
        .{ .name = "slower", .op = .slower, .same_schedule = true, .source =
        \\local sub, lower = string.sub, string.lower
        \\local big = string.rep("AbCdEfGhIj", 50)
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  local p = sub(big, 1, i)
        \\  local s = lower(p)
        \\  n = n + #s
        \\end
        \\print(n)
        },
        .{ .name = "schar1", .op = .schar1, .same_schedule = false, .source =
        \\local char = string.char
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  local s = char(0x4E00 + i)
        \\  n = n + #s
        \\end
        \\print(n)
        },
        .{ .name = "scap_str", .op = .scap_str, .same_schedule = false, .source =
        \\local sub, match = string.sub, string.match
        \\local big = string.rep("AbCdEfGhIj", 50)
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  local p = sub(big, 1, i)
        \\  local s = match(p, "%a(%a*)")
        \\  n = n + #s
        \\end
        \\print(n)
        },
    };

    const FailNth = struct {
        inner: std.mem.Allocator,
        fail_at: usize,
        /// Every call from `fail_at` on fails, so a retried allocation fails
        /// again; otherwise only that one call does.
        sticky: bool = false,
        count: usize = 0,
        const VT = std.mem.Allocator.VTable{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn };
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &VT };
        }
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            if (self.count == self.fail_at or (self.sticky and self.count > self.fail_at)) return null;
            return self.inner.vtable.alloc(self.inner.ptr, len, alignment, ret_addr);
        }
        // In-place growth is refused, so every growth is a counted `alloc`.
        // Whether the backing allocator could grow a block in place depends
        // on its memory layout, which differs between the tier-0 and the
        // traced VM (the trace's own allocations share it). Counting only
        // `alloc` while forwarding `remap` made the schedule depend on that
        // layout, not on the VM: a `string.rep` scratch buffer grew in place
        // in one run and by a fresh allocation in the other.
        fn resizeFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }
        fn remapFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }
        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inner.vtable.free(self.inner.ptr, memory, alignment, ret_addr);
        }
    };

    const Outcome = struct {
        oom: bool,
        /// The injected failure was reached (the run made ≥ `fail_at`
        /// allocator calls). Nothing in the VM retries an allocation, so a
        /// fired failure must end the run in OOM — in every tier.
        fired: bool,
        next_id: u32,
        obj_count: usize,
        parked_pc: usize,
        /// The run raised at the call to the helper under test — the
        /// source's last call before `print(n)` — not at the loop's
        /// `new_table` or an earlier feeding call.
        at_helper: bool,
        precise_errors: u64,
        native_entries: u64,
        /// Trace entries on any tier.
        entries: u64,
        /// Hot-exit counts at the op under test, summed over the cached
        /// traces: nonzero when a trace left at that instruction.
        op_exits: u64,
        /// Some committed trace contains the op under test.
        has_op: bool,
        /// How many cached traces have inline effects.
        inline_traces: usize,
        /// Doc 89 §6.17 P3: the last trace exit was a raise-only op (a
        /// `tset`, say) that an effect of its own bytecode precedes, in an
        /// inline-effects trace: the exit the own-effect rule exempts.
        raised_after_own_effect: bool = false,
    };

    /// Pc of the call to the helper under test: every source ends with the
    /// loop then `print(n)`, so it is the second-to-last `call`. Null for a
    /// source whose loop makes no call (`P1Precise`'s table stores).
    fn helperCallPc(code: []const @import("bytecode.zig").Instr) ?usize {
        var last: ?usize = null;
        var prev: ?usize = null;
        for (code, 0..) |ins, pc| {
            if (ins.op == .call) {
                prev = last;
                last = pc;
            }
        }
        return prev;
    }

    const Tier = enum { tier0, tier1a, native };

    const RunOpts = struct { sticky: bool = false, committed_exits: bool = true };

    fn run(gpa: std.mem.Allocator, source: [:0]const u8, op: @import("trace_ir.zig").IrOp, fail_at: usize, tier: Tier) !Outcome {
        return runWith(gpa, source, op, fail_at, tier, .{});
    }

    fn runWith(gpa: std.mem.Allocator, source: [:0]const u8, op: @import("trace_ir.zig").IrOp, fail_at: usize, tier: Tier, opts: RunOpts) !Outcome {
        const parser = @import("parser.zig");
        const diag = @import("diag.zig");
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        if (tier != .tier0) {
            vm.trace.config.enabled = true;
            vm.trace.config.execute = true;
            vm.trace.config.optimize = false;
            vm.trace.config.native_codegen = tier == .native;
            vm.trace.config.hotloop = 4;
            vm.trace.config.committed_exits = opts.committed_exits;
        }
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        var failing = FailNth{ .inner = vm.heap.gpa, .fail_at = fail_at, .sticky = opts.sticky };
        vm.heap.gpa = failing.allocator();
        const res = vm.run(chunk.proto);
        vm.heap.gpa = failing.inner;
        const oom = if (res) |_| false else |e| blk: {
            try testing.expectEqual(interp.Error.OutOfMemory, e);
            break :blk true;
        };
        var has_op = false;
        var op_exits: u64 = 0;
        var inline_traces: usize = 0;
        // The exit names an instruction, not its trace: count it only when
        // exactly one cached inline trace has a raise-only op there.
        var raise_candidates: usize = 0;
        var candidate_after_own_effect = false;
        const last = vm.trace.last_exit_instr;
        for (vm.trace.registry.cache.items) |t| {
            inline_traces += @intFromBool(t.code.inline_effects);
            if (oom and t.code.inline_effects and last < t.code.instrs.len and
                @import("trace_exit_attach.zig").raisesOnly(t.code.instrs[last].op))
            {
                raise_candidates += 1;
                candidate_after_own_effect = @import("trace_exit_attach.zig").ownEffectOf(&t.code, last) != null;
            }
            for (t.code.instrs, 0..) |ins, ei| {
                if (ins.op != op) continue;
                has_op = true;
                if (ei < t.exit_counts.len) op_exits += t.exit_counts[ei];
            }
        }
        return .{
            .oom = oom,
            .fired = failing.count >= fail_at,
            .next_id = vm.heap.next_obj_id,
            .obj_count = vm.heap.object_count,
            .parked_pc = vm.frames[0].pc,
            .at_helper = if (helperCallPc(chunk.proto.code)) |pc| oom and vm.frames[0].pc == pc else false,
            .precise_errors = vm.trace.precise_errors,
            .native_entries = vm.trace.native_entries,
            .entries = vm.trace.entries,
            .has_op = has_op,
            .op_exits = op_exits,
            .inline_traces = inline_traces,
            .raised_after_own_effect = raise_candidates == 1 and candidate_after_own_effect,
        };
    }

    /// Sweep the failure point across `window` consecutive mid-loop
    /// allocations from `lo` (after the precise trace commits), so it lands on
    /// both `tnew` and the string helper. A fired failure is never survived;
    /// with a shared allocation schedule every point also matches tier-0.
    /// Counts the runs raised through the precise_error consumer, and of
    /// those the ones whose failure was the helper under test itself.
    const Raised = struct { through_precise: usize = 0, at_helper: usize = 0 };

    fn sweep(source: [:0]const u8, op: @import("trace_ir.zig").IrOp, tier: Tier, same_schedule: bool, lo: usize, window: usize) !Raised {
        const gpa = testing.allocator;
        var raised: Raised = .{};
        for (lo..lo + window) |k| {
            const truth = try run(gpa, source, op, k, .tier0);
            const got = try run(gpa, source, op, k, tier);
            try testing.expect(truth.fired and truth.oom);
            try testing.expect(got.fired and got.oom);
            try testing.expect(got.has_op);
            if (same_schedule) {
                try testing.expectEqual(truth.next_id, got.next_id);
                try testing.expectEqual(truth.obj_count, got.obj_count);
                try testing.expectEqual(truth.parked_pc, got.parked_pc);
            }
            raised.through_precise += got.precise_errors;
            if (got.precise_errors != 0 and got.at_helper) raised.at_helper += 1;
            if (tier == .native and @import("nativegen.zig").is_x64_linux)
                try testing.expect(got.native_entries >= 1);
        }
        return raised;
    }

    fn checkTostr(tier: Tier) !void {
        // Every allocation in this window is a `tnew` or a `tostr_int`
        // intern, each raised through the precise_error consumer (never a
        // tier-0 retry).
        const raised = try sweep(tostr_source, .tostr_int, tier, true, 150, 20);
        try testing.expectEqual(@as(usize, 20), raised.through_precise);
        try testing.expect(raised.at_helper >= 1);
    }

    fn checkCase(c: Case, tier: Tier) !void {
        const raised = try sweep(c.source, c.op, tier, c.same_schedule, 150, 40);
        try testing.expect(raised.at_helper >= 1);
    }

    /// The native exit materializer flushes a helper's snapshot from the
    /// allocator's register/spill homes, which `operandReads` cannot see: the
    /// allocator must keep every captured ref live up to the helper, or the
    /// flush reads a recycled register. Checks the allocator's own
    /// `last_use` on each precise trace the source commits, and that the
    /// helper is one finalize and native admission require a snapshot for.
    /// Returns how many helper exits were checked.
    fn checkSnapshotLiveness(source: [:0]const u8) !usize {
        const gpa = testing.allocator;
        const parser = @import("parser.zig");
        const diag = @import("diag.zig");
        const nativegen = @import("nativegen.zig");
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.optimize = false;
        vm.trace.config.native_codegen = true;
        vm.trace.config.hotloop = 4;
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        var checked: usize = 0;
        for (vm.trace.registry.cache.items) |tr| {
            const t = &tr.code;
            if (!t.inline_effects) continue;
            const kinds = try gpa.alloc(nativegen.Kind, t.instrs.len);
            defer gpa.free(kinds);
            const slot_of = try gpa.alloc(i32, t.instrs.len);
            defer gpa.free(slot_of);
            try testing.expect(nativegen.proveKinds(gpa, t, kinds, slot_of));
            var alloc = nativegen.analyze(gpa, t, kinds, slot_of) orelse return error.AnalyzeBailed;
            defer alloc.deinit(gpa);
            for (t.instrs, 0..) |ins, i| {
                if (!@import("nativegen_emit.zig").isStrAllocOp(ins.op)) continue;
                try testing.expect(trace_ir.requiresPreciseSnapshot(ins.op));
                try testing.expect(ins.snap != 0);
                const rec = t.exit_snapshots[ins.snap - 1];
                for (t.exit_snapshot_slots[rec.slots_begin..][0..rec.slots_len]) |ss| {
                    // A constant is rebuilt from the pool, not kept live.
                    if (t.instrs[ss.ref].op == .konst) continue;
                    try testing.expect(alloc.last_use[ss.ref] >= i);
                }
                checked += 1;
            }
        }
        return checked;
    }

    /// Runs every case and names each failing one, so a regression shows
    /// its full extent rather than stopping at the first helper.
    fn checkCases(tier: Tier) !void {
        var failed = false;
        for (cases) |c| {
            checkCase(c, tier) catch |e| {
                std.debug.print("string helper OOM case {s}: {s}\n", .{ c.name, @errorName(e) });
                failed = true;
            };
        }
        try testing.expect(!failed);
    }
};

test "pipeline (string helper OOM, doc 45 D5): a precise trace's tostring allocation failure raises like tier-0, never retried (tier-1a)" {
    try PreciseStrOom.checkTostr(.tier1a);
}

test "pipeline (string helper OOM native, doc 45 D5): a precise trace's tostring allocation failure raises like tier-0, never retried (native)" {
    try PreciseStrOom.checkTostr(.native);
}

test "pipeline (string helper OOM, doc 45 D5): every allocating snew/scap helper's failure in a precise trace raises, never retried (tier-1a)" {
    try PreciseStrOom.checkCases(.tier1a);
}

test "pipeline (string helper OOM native, doc 45 D5): every allocating snew/scap helper's failure in a precise trace raises, never retried (native)" {
    try PreciseStrOom.checkCases(.native);
}

test "nativegen (precise string helper exits, doc 45 D6): the allocator keeps every snapshot-captured ref live up to the helper" {
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    try testing.expect(try PreciseStrOom.checkSnapshotLiveness(PreciseStrOom.tostr_source) >= 1);
    for (PreciseStrOom.cases) |c| {
        const checked = PreciseStrOom.checkSnapshotLiveness(c.source) catch |e| {
            std.debug.print("string helper liveness case {s}: {s}\n", .{ c.name, @errorName(e) });
            return e;
        };
        try testing.expect(checked >= 1);
    }
}

noinline fn stackDepthHere() usize {
    var buf: [64]usize = undefined;
    return std.debug.captureCurrentStackTrace(.{}, &buf).return_addresses.len;
}

test "jit_unwind: std's unwinder never searches its modules for a JIT frame, and still works after one" {
    // testing.allocator traces every allocation; one made by a helper the
    // native trace calls walks into the trace's frame. The installed
    // SelfInfo (tests/test_runner.zig) must answer that PC itself: std's
    // own answer to a PC outside every module is a full rebuild of its
    // unwind state, per allocation. Before the wrapper, the dev.813 std
    // instead broke for good at the first such PC: every later trace in
    // the process came back empty.
    const jit_unwind = @import("jit_unwind");
    try testing.expect(std.debug.SelfInfo == jit_unwind.TargetSelfInfo);
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const depth_before = stackDepthHere();
    const before = jit_unwind.interceptCount();
    const got = try PreciseStrOom.run(testing.allocator, PreciseStrOom.tostr_source, .tostr_int, std.math.maxInt(usize), .native);
    try testing.expect(!got.oom);
    try testing.expect(got.native_entries >= 1);
    try testing.expectEqual(depth_before, stackDepthHere());
    // SafeAllocator captures allocation traces only in Debug builds.
    if (@import("builtin").mode == .debug) {
        try testing.expect(depth_before > 0);
        try testing.expect(jit_unwind.interceptCount() > before);
    }
}

test "pipeline (string helper decline, doc 45 D5): an out-of-range string.char in a precise trace resumes tier-0, which raises the catchable located error" {
    // The decline arm of the `StrResult` protocol: `schar1` fails on a
    // codepoint past 0x10FFFF WITHOUT an OOM, so the precise exit must be
    // `.committed` — tier-0 re-executes the call and raises `bad
    // argument`, which pcall catches. Treating the decline as an OOM would
    // raise an uncatchable OOM instead. The codepoint crosses the range at
    // i = 256 with no branch in the body, so the failing op is `schar1`
    // itself, not a guard before it.
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    const source =
        \\local char = string.char
        \\local function f()
        \\  local n = 0
        \\  for i = 1, 400 do
        \\    local t = {}
        \\    local s = char(0x10FF00 + i)
        \\    n = n + #s
        \\  end
        \\  return n
        \\end
        \\print(pcall(f))
    ;
    var t0_buf: [256]u8 = undefined;
    var t0_len: usize = 0;
    for ([_]PreciseStrOom.Tier{ .tier0, .tier1a, .native }) |tier| {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        if (tier != .tier0) {
            vm.trace.config.enabled = true;
            vm.trace.config.execute = true;
            vm.trace.config.optimize = false;
            vm.trace.config.native_codegen = tier == .native;
            vm.trace.config.hotloop = 4;
        }
        var buf: [256]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        const out = sink.buffered();
        if (tier == .tier0) {
            try testing.expect(std.mem.startsWith(u8, out, "false\t"));
            try testing.expect(std.mem.indexOf(u8, out, "bad argument") != null);
            @memcpy(t0_buf[0..out.len], out);
            t0_len = out.len;
            continue;
        }
        try testing.expectEqualStrings(t0_buf[0..t0_len], out);
        var has_schar1 = false;
        for (vm.trace.registry.cache.items) |t| {
            for (t.code.instrs) |ins| {
                if (ins.op == .schar1) has_schar1 = true;
            }
        }
        try testing.expect(has_schar1);
        try testing.expectEqual(@as(u64, 0), vm.trace.precise_errors);
        if (tier == .native and @import("nativegen.zig").is_x64_linux)
            try testing.expect(vm.trace.native_entries >= 1);
    }
}

test "executor (tnew mixed body, doc 45 D3): an immediate store rides a precise construction trace and neither effect repeats across a mid-loop resume" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    // Codex-flagged coverage: `tnew` unlocks MIXED effect bodies (immediate
    // astores still emit in precise mode; only sunk stores are refused). At
    // i == 200 the element guard fails MID-ITERATION — after this
    // iteration's `tnew` AND `a[1] = i` already ran in-trace — and tier-0
    // resumes at the load bytecode. Exactly-once bar: `next_obj_id` (no
    // re-run of the tnew across the resume), `a[1]` (no doubled store), and
    // the printed sums all byte-match pure tier-0.
    const source: [:0]const u8 =
        \\local a = {}
        \\for i = 1, 300 do a[i] = i end
        \\a[200] = 1.5
        \\local s = 0
        \\local n = 0
        \\for i = 1, 300 do
        \\  local t = {}
        \\  a[1] = i
        \\  s = s + a[i]
        \\  n = n + 1
        \\end
        \\print(s)
        \\print(n)
        \\print(a[1])
    ;

    var truth: [64]u8 = undefined;
    var truth_len: usize = 0;
    var truth_next_id: u32 = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        truth_len = sink.buffered().len;
        @memcpy(truth[0..truth_len], sink.buffered());
        truth_next_id = vm.heap.next_obj_id;
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    try testing.expectEqual(truth_next_id, vm.heap.next_obj_id);
    try testing.expect(vm.trace.precise_resumes >= 1);
    // The mixed body really recorded: one precise trace carries BOTH the
    // `tnew` and an inline `astore` (were the store refused, this documents
    // the regression; were tnew refused, the trace never commits).
    var saw_mixed = false;
    for (vm.trace.registry.cache.items) |ct| {
        if (!ct.code.inline_effects) continue;
        var has_tnew = false;
        var has_store = false;
        for (ct.code.instrs) |ins| {
            if (ins.op == .tnew) has_tnew = true;
            if (ins.op == .astore) has_store = true;
        }
        if (has_tnew and has_store) saw_mixed = true;
    }
    try testing.expect(saw_mixed);
}

test "recorder (precise deopt, doc 89 §6.10): an exec-log session runs a precise trace and its snapshots round-trip" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.record_exec_log = true;
    // The increment-2 constructing loop. Wire v7 carries precise traces, so
    // an exec-log session takes the precise retry like any other, runs the
    // trace (its exec log joins to it by id) and serializes it whole.
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runForExecLog(&vm, gpa,
        \\local s = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  t.x = i
        \\  s = s + t.x
        \\end
        \\print(s)
    , &sink, true);
    defer chunk.deinit();
    try testing.expectEqualStrings("80200\n", sink.buffered());

    var precise: ?*const trace.Trace = null;
    for (vm.trace.registry.cache.items) |ct| {
        if (ct.code.inline_effects) precise = ct;
    }
    const pt = precise orelse return error.TestExpectedPreciseTrace;
    try testing.expect(pt.code.exit_snapshots.len != 0);
    var logged = false;
    for (vm.trace.exec_logs.items) |log| {
        if (log.trace_id == pt.id and log.entries.items.len != 0) logged = true;
    }
    try testing.expect(logged);

    const bytes = try vm.trace.encodeTraceFile(gpa);
    defer gpa.free(bytes);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const file = try traceser.schema.TraceFile.decode(arena.allocator(), bytes);
    var found = false;
    for (file.traces) |dt| {
        if (dt.id != pt.id) continue;
        found = true;
        try testing.expectEqual(@backingInt(pt.code.deopt_mode), dt.deopt_mode);
        try testing.expectEqual(pt.code.exit_snapshots.len, dt.exit_snapshots.len);
        for (pt.code.exit_snapshots, dt.exit_snapshots) |o, d| try testing.expectEqual(o.resume_pc, d.resume_pc);
        try testing.expectEqual(pt.code.exit_snapshot_slots.len, dt.exit_snapshot_slots.len);
        for (pt.code.exit_snapshot_slots, dt.exit_snapshot_slots) |o, d| try testing.expectEqual(o.ref, d.ref);
    }
    try testing.expect(found);
}

test "executor (tnew native, doc 45 D6): the construction loop runs on the NATIVE page and loop-done rides the precise materializer" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    // The D3 money shape with `native_codegen` ON: the precise trace must
    // compile to a native page (heap-armed `tnew` callout + inline snapshot
    // materializers), enter it, allocate exactly once per iteration through
    // the callout, and surface every clean completion as a `precise_resume`
    // via the loop-done materializer — never the linked/ordinary machinery.
    // Identity bar is the same as tier-1a: output, `next_obj_id`,
    // `object_count` byte-match pure tier-0. On non-x64 hosts the selection
    // change routes the same trace to tier-1a and the identity half still
    // runs; the native-entry asserts are gated.
    const source: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  n = n + 1
        \\end
        \\print(n)
    ;

    // Tier-0 truth.
    var truth: [64]u8 = undefined;
    var truth_len: usize = 0;
    var truth_next_id: u32 = 0;
    var truth_obj_count: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        truth_len = sink.buffered().len;
        @memcpy(truth[0..truth_len], sink.buffered());
        truth_next_id = vm.heap.next_obj_id;
        truth_obj_count = vm.heap.object_count;
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    try testing.expectEqual(truth_next_id, vm.heap.next_obj_id);
    try testing.expectEqual(truth_obj_count, vm.heap.object_count);

    // The precise construction trace committed (same shape as the D3 test).
    var money: ?*const trace.Trace = null;
    for (vm.trace.registry.cache.items) |ct| {
        for (ct.code.instrs) |ins| {
            if (ins.op == .tnew) money = ct;
        }
    }
    try testing.expect(money != null);
    try testing.expect(money.?.code.inline_effects);
    try testing.expect(vm.trace.precise_resumes >= 1);
    // The payoff assertion: on x64 the page really COMPILED and ENTERED —
    // a compileImpl bail here would silently demote to tier-1a and turn
    // this into a duplicate of the D3 test.
    if (@import("nativegen.zig").is_x64_linux)
        try testing.expect(vm.trace.native_entries >= 1);
}

test "pipeline (tnew OOM native, doc 45 D6): a mid-execution heap OOM inside the native page raises identically to tier-0" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    const source: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 400 do
        \\  local t = {}
        \\  n = n + 1
        \\end
        \\print(n)
    ;

    // Same failure schedule as the tier-1a pipeline twin: the K-th guest
    // heap allocation fails. K = 150 lands mid-loop, long after the native
    // page is compiled and entered (~iteration 10 at hotloop 4), so the
    // `tnew` CALLOUT is what observes the null — the stub must preserve the
    // shim's status across the register restore, run the error materializer,
    // and hand tier-0 a byte-identical death (same error, same partial heap,
    // same parked pc). JIT-side allocations never see the swap: the trace
    // machinery holds its own copy of the VM allocator.
    const FailNth = struct {
        inner: std.mem.Allocator,
        fail_at: usize,
        count: usize = 0,
        const VT = std.mem.Allocator.VTable{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn };
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &VT };
        }
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            if (self.count == self.fail_at) return null;
            return self.inner.vtable.alloc(self.inner.ptr, len, alignment, ret_addr);
        }
        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.vtable.resize(self.inner.ptr, memory, alignment, new_len, ret_addr);
        }
        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.vtable.remap(self.inner.ptr, memory, alignment, new_len, ret_addr);
        }
        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inner.vtable.free(self.inner.ptr, memory, alignment, ret_addr);
        }
    };
    const K: usize = 150;

    // Tier-0 truth under the same failure schedule.
    var truth_next_id: u32 = 0;
    var truth_obj_count: usize = 0;
    var truth_parked_pc: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        var failing = FailNth{ .inner = vm.heap.gpa, .fail_at = K };
        vm.heap.gpa = failing.allocator();
        try testing.expectError(interp.Error.OutOfMemory, vm.run(chunk.proto));
        vm.heap.gpa = failing.inner;
        try testing.expectEqual(@as(usize, 0), sink.buffered().len); // died pre-print
        truth_next_id = vm.heap.next_obj_id;
        truth_obj_count = vm.heap.object_count;
        truth_parked_pc = vm.frames[0].pc;
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    var failing = FailNth{ .inner = vm.heap.gpa, .fail_at = K };
    vm.heap.gpa = failing.allocator();
    try testing.expectError(interp.Error.OutOfMemory, vm.run(chunk.proto));
    vm.heap.gpa = failing.inner;

    try testing.expectEqual(@as(usize, 0), sink.buffered().len);
    try testing.expectEqual(truth_next_id, vm.heap.next_obj_id);
    try testing.expectEqual(truth_obj_count, vm.heap.object_count);
    try testing.expectEqual(truth_parked_pc, vm.frames[0].pc);
    // The OOM surfaced through the precise_error consumer exactly once, and
    // on x64 the trace was executing NATIVELY when it did.
    try testing.expectEqual(@as(u64, 1), vm.trace.precise_errors);
    if (@import("nativegen.zig").is_x64_linux)
        try testing.expect(vm.trace.native_entries >= 1);
}

test "executor (tnew mixed body native, doc 45 D6): a mid-loop element-guard exit restores through the native materializer exactly once" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    // The tier-1a mixed-body twin with `native_codegen` ON. At i == 200 the
    // `a[i]` element guard fails MID-ITERATION on the native page — after
    // this iteration's `tnew` callout AND the inline `a[1] = i` store
    // already ran — and the guard's materializer must flush the FULL
    // snapshot window (including the carried scalars and the freshly
    // allocated table's slot) so tier-0 resumes at the load bytecode with
    // nothing re-run and nothing lost. Exactly-once bar: `next_obj_id`,
    // `a[1]`, and both printed sums byte-match pure tier-0.
    const source: [:0]const u8 =
        \\local a = {}
        \\for i = 1, 300 do a[i] = i end
        \\a[200] = 1.5
        \\local s = 0
        \\local n = 0
        \\for i = 1, 300 do
        \\  local t = {}
        \\  a[1] = i
        \\  s = s + a[i]
        \\  n = n + 1
        \\end
        \\print(s)
        \\print(n)
        \\print(a[1])
    ;

    var truth: [64]u8 = undefined;
    var truth_len: usize = 0;
    var truth_next_id: u32 = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        truth_len = sink.buffered().len;
        @memcpy(truth[0..truth_len], sink.buffered());
        truth_next_id = vm.heap.next_obj_id;
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotloop = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    try testing.expectEqual(truth_next_id, vm.heap.next_obj_id);
    try testing.expect(vm.trace.precise_resumes >= 1);
    if (@import("nativegen.zig").is_x64_linux)
        try testing.expect(vm.trace.native_entries >= 1);
}

// Doc 45 D6.1 (codex-reviewed): the native safety net, one-shot flavor. A
// precise trace at a HEAD/CONT anchor can never compile natively (the D6
// acceptance checklist is loop-anchor-only), and running it on tier-1a per
// call — no iteration amortization — is a strict loss vs the tier-0 body
// (binary-trees paid +40% wall for exactly this). Under `native_codegen`,
// `enterPatchedTrace` must DECLINE such candidates without entering, and a
// full all-declined walk memoizes a fast tier-0 dispatch on the patch
// (`native_decline_gen`, invalidated by any `cache_gen` bump).
const D61_MK_SOURCE: [:0]const u8 =
    \\local function mk(a, b)
    \\  local t = {}
    \\  return a + b
    \\end
    \\local r = 0
    \\r = mk(r, 1)
    \\r = mk(r, 2)
    \\r = mk(r, 3)
    \\r = mk(r, 4)
    \\r = mk(r, 5)
    \\r = mk(r, 6)
    \\r = mk(r, 7)
    \\r = mk(r, 8)
    \\r = mk(r, 9)
    \\r = mk(r, 10)
    \\r = mk(r, 11)
    \\r = mk(r, 12)
    \\r = mk(r, 13)
    \\r = mk(r, 14)
    \\r = mk(r, 15)
    \\r = mk(r, 16)
    \\print(r)
;

fn d61Truth(gpa: std.mem.Allocator, out: *[64]u8) !usize {
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, D61_MK_SOURCE, &diags);
    defer tree.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, D61_MK_SOURCE, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    const len = sink.buffered().len;
    @memcpy(out[0..len], sink.buffered());
    return len;
}

// A precise head trace the D6.1 test makes native-unsupported with
// `native_max_instrs` (doc 89 §6.17 P1: its records restore through the
// descriptor, so no shape of it is refused any more), to exercise the
// native-unsupported decline + memo safety net.
const D61_UNSUPPORTED_SOURCE: [:0]const u8 =
    \\local function mk(a, b)
    \\  local v01, v02, v03, v04, v05, v06, v07, v08 = a+1, a+2, a+3, a+4, a+5, a+6, a+7, a+8
    \\  local v09, v10, v11, v12, v13, v14, v15, v16 = a+9, a+10, a+11, a+12, a+13, a+14, a+15, a+16
    \\  local v17, v18, v19, v20, v21, v22, v23, v24 = a+17, a+18, a+19, a+20, a+21, a+22, a+23, a+24
    \\  local v25, v26, v27, v28, v29, v30, v31, v32 = a+25, a+26, a+27, a+28, a+29, a+30, a+31, a+32
    \\  local t = {}
    \\  t[1] = v01; t[2] = v02; t[3] = v03; t[4] = v04; t[5] = v05; t[6] = v06; t[7] = v07; t[8] = v08
    \\  t[9] = v09; t[10] = v10; t[11] = v11; t[12] = v12; t[13] = v13; t[14] = v14; t[15] = v15; t[16] = v16
    \\  t[17] = v17; t[18] = v18; t[19] = v19; t[20] = v20; t[21] = v21; t[22] = v22; t[23] = v23; t[24] = v24
    \\  t[25] = v25; t[26] = v26; t[27] = v27; t[28] = v28; t[29] = v29; t[30] = v30; t[31] = v31; t[32] = v32
    \\  t[33] = v01; t[34] = v02; t[35] = v03; t[36] = v04; t[37] = v05; t[38] = v06; t[39] = v07; t[40] = v08
    \\  return a + b
    \\end
    \\local r = 0
    \\r = mk(r, 1)
    \\r = mk(r, 2)
    \\r = mk(r, 3)
    \\r = mk(r, 4)
    \\r = mk(r, 5)
    \\r = mk(r, 6)
    \\r = mk(r, 7)
    \\r = mk(r, 8)
    \\r = mk(r, 9)
    \\r = mk(r, 10)
    \\r = mk(r, 11)
    \\r = mk(r, 12)
    \\r = mk(r, 13)
    \\r = mk(r, 14)
    \\r = mk(r, 15)
    \\r = mk(r, 16)
    \\print(r)
;

test "selection (one-shot precise): compilable precise head trace runs natively" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    var truth: [64]u8 = undefined;
    const truth_len = try d61Truth(gpa, &truth);

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, D61_MK_SOURCE, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotcall = 4;
    vm.trace.config.max_strikes = 1;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, D61_MK_SOURCE, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    if (@import("nativegen.zig").is_x64_linux) {
        try testing.expect(vm.trace.native_entries > 0);
        try testing.expectEqual(vm.trace.entries, vm.trace.native_entries);
    }
}

test "selection (one-shot precise, doc 45 D6.1): under native mode an unsupported precise head trace is declined, memoized, and never runs tier-1a" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    var truth: [64]u8 = undefined;
    const truth_len = try d61Truth(gpa, &truth);

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, D61_UNSUPPORTED_SOURCE, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.native_max_instrs = 8;
    // Straight-line calls only: the shared `mk` HEAD anchor heats (hotcall
    // 4), while every call site's cont resume pc is distinct and stays cold.
    vm.trace.config.hotcall = 4;
    // A1' (task 27): the precise commit requests an ordinary probe; `mk`
    // constructs on EVERY path, so the forced attempt aborts with a strike.
    // In a straight-line program the back-edge tick never advances, so gate
    // cooldowns cannot elapse — one strike must be PERMANENT abandonment for
    // the probe to resolve (clearing it re-opens the D6.1 decline memo this
    // test asserts). This also exercises the probe's stop-at-the-gate path.
    vm.trace.config.max_strikes = 1;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, D61_UNSUPPORTED_SOURCE, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    // Vacuity guard: the precise HEAD trace really committed.
    var precise_head: ?*const trace.Trace = null;
    for (vm.trace.registry.cache.items) |ct| {
        if (ct.code.inline_effects and trace.anchorKind(ct.code.anchor.pc) != .loop)
            precise_head = ct;
    }
    try testing.expect(precise_head != null);
    // A1': the probe resolved (aborted attempt -> permanent gate -> cleared),
    // so no anchor still requests an ordinary probe.
    try testing.expectEqual(@as(u32, 0), vm.trace.ordinary_probe_count);
    if (@import("nativegen.zig").is_x64_linux) {
        // The decline: NOTHING ever entered — no native page exists for a
        // non-loop precise trace, and tier-1a must not be substituted.
        try testing.expectEqual(@as(u64, 0), vm.trace.entries);
        try testing.expectEqual(@as(u64, 0), vm.trace.native_entries);
        try testing.expectEqual(@as(u64, 0), vm.trace.precise_resumes);
        try testing.expectEqual(@as(u64, 0), vm.trace.precise_errors);
        // The memo: a full all-declined walk armed the fast tier-0 dispatch
        // (keyed to the LIVE cache_gen — nothing committed after it).
        var memoized = false;
        for (vm.trace.registry.entry_registry.entry_patches.items) |p| {
            if (p.live and p.native_decline_gen == vm.trace.registry.cache_gen)
                memoized = true;
        }
        try testing.expect(memoized);
    } else {
        // Non-x64: native_codegen stayed false, so tier-1a owns the trace.
        try testing.expect(vm.trace.entries > 0);
    }
}

test "selection (one-shot precise, doc 45 D6.1): tier-1a mode still enters the same precise head trace" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    var truth: [64]u8 = undefined;
    const truth_len = try d61Truth(gpa, &truth);

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, D61_MK_SOURCE, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    // native_codegen OFF: tier-1a is the precise executor and MUST keep
    // running one-shot precise traces (the decline is native-mode-only).
    vm.trace.config.hotcall = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, D61_MK_SOURCE, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    var precise_head: ?*const trace.Trace = null;
    for (vm.trace.registry.cache.items) |ct| {
        if (ct.code.inline_effects and trace.anchorKind(ct.code.anchor.pc) != .loop)
            precise_head = ct;
    }
    try testing.expect(precise_head != null);
    try testing.expect(vm.trace.entries > 0);
    try testing.expectEqual(@as(u64, 0), vm.trace.native_entries);
    // No memo in tier-1a mode: the decline path never ran.
    for (vm.trace.registry.entry_registry.entry_patches.items) |p| {
        try testing.expectEqual(@as(u32, 0), p.native_decline_gen);
    }
}

// A1' (doc 45 / task 27): mini binary-trees — leaf path constructs, descent
// path is clean. The first hot recording lands on a construction path and
// goes precise; the probe then grows an ORDINARY sibling from a clean path.
const A1_BTREE_SOURCE: [:0]const u8 =
    \\local function build(d)
    \\  if d > 0 then
    \\    local l = build(d - 1)
    \\    local r = build(d - 1)
    \\    return l + r
    \\  else
    \\    local t = {}
    \\    return 1
    \\  end
    \\end
    \\local total = 0
    \\for i = 1, 6 do
    \\  total = total + build(4)
    \\end
    \\print(total)
;

fn a1Truth(gpa: std.mem.Allocator, out: *[64]u8) !usize {
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, A1_BTREE_SOURCE, &diags);
    defer tree.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, A1_BTREE_SOURCE, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    const len = sink.buffered().len;
    @memcpy(out[0..len], sink.buffered());
    return len;
}

fn a1RunAndAssertPopulation(gpa: std.mem.Allocator, native: bool) !void {
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    var truth: [64]u8 = undefined;
    const truth_len = try a1Truth(gpa, &truth);

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, A1_BTREE_SOURCE, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.native_codegen = native;
    vm.trace.config.hotcall = 4;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, A1_BTREE_SOURCE, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    // Vacuity: a precise ONE-SHOT trace committed somewhere (the leaf-path
    // construction forced needs_precise at a head/cont anchor)...
    var precise_anchor: ?trace.AnchorKey = null;
    for (vm.trace.registry.cache.items) |ct| {
        if (ct.code.inline_effects and trace.anchorKind(ct.code.anchor.pc) != .loop)
            precise_anchor = ct.code.anchor;
    }
    try testing.expect(precise_anchor != null);
    // ...and the probe grew an ORDINARY sibling at that SAME anchor: without
    // A1' a precise incumbent permanently claims the anchor (sibling
    // recording only triggers on hot exits of entered traces).
    var ordinary_sibling = false;
    for (vm.trace.registry.cache.items) |ct| {
        if (ct.code.anchor.proto == precise_anchor.?.proto and
            ct.code.anchor.pc == precise_anchor.?.pc and
            !ct.code.inline_effects) ordinary_sibling = true;
    }
    try testing.expect(ordinary_sibling);
    // The probe resolved on the ordinary commit — no outstanding requests.
    try testing.expectEqual(@as(u32, 0), vm.trace.ordinary_probe_count);
}

test "population (ordinary probe, A1' task 27): a precise one-shot anchor grows an ordinary sibling — native mode" {
    // On non-x64 hosts native_codegen stays inert, making this the tier-1a
    // twin below — still a valid population assertion, just not distinct.
    try a1RunAndAssertPopulation(testing.allocator, @import("nativegen.zig").is_x64_linux);
}

test "population (ordinary probe, A1' task 27): tier-1a mode produces the SAME ordinary sibling (mode-independent population)" {
    try a1RunAndAssertPopulation(testing.allocator, false);
}

// B1' (task 27): X constructs on EVERY path — its head anchor goes
// precise-only and (under native) is declined, never entered. X's cont pages
// are clean, commit natively, and file call-head arm requests wanting an X
// head child that can never arrive: a permanently unsatisfiable request.
// Pre-B1' that request froze the single global pending slot and starved
// EVERY proto's frame links (binary-trees lost ItemCheck's links to
// BottomUpTree's poisoned anchor). Y (clean fib) must still arm.
const B1_STARVE_SOURCE: [:0]const u8 =
    \\local function xr(d)
    \\  local t = { d }
    \\  if d > 0 then
    \\    return xr(d - 1) + xr(d - 2) + t[1]
    \\  end
    \\  return 0
    \\end
    \\local function fib(n)
    \\  if n < 2 then return n end
    \\  return fib(n - 1) + fib(n - 2)
    \\end
    \\local acc = 0
    \\for i = 1, 30 do
    \\  acc = acc + xr(6) + fib(12)
    \\end
    \\print(acc)
;

test "frame-link liveness (B1' task 27): an unsatisfiable call-head request cannot starve another proto's arms" {
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");

    // Tier-0 truth.
    var truth: [64]u8 = undefined;
    var truth_len: usize = 0;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, B1_STARVE_SOURCE, &diags);
        defer tree.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, B1_STARVE_SOURCE, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        truth_len = sink.buffered().len;
        @memcpy(truth[0..truth_len], sink.buffered());
    }

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, B1_STARVE_SOURCE, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.native_codegen = @import("nativegen.zig").is_x64_linux;
    vm.trace.config.hotcall = 4;
    vm.trace.config.hotguard = 2;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, B1_STARVE_SOURCE, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    if (@import("nativegen.zig").is_x64_linux) {
        // The clean recursion's frame links armed despite the poisoned
        // anchor's stale request (displacement, B1'). Pre-B1' this is 0.
        try testing.expect(vm.trace.call_head_link_arms >= 1);
    }
}

// A generic `for`'s ctrl register is dead from `itern` (its last read) to
// `tfor_loop` (which overwrites it), so a collection in between may scrub it
// to nil (doc 61). The recorder's ctrl type pin used to read it at
// `tfor_loop`, saw nil under GC stress, and aborted every attempt: the loop
// kept no trace. It now pins where `itern` reads the register.
test "generic for: the ctrl pin survives a collection inside the recorded iteration" {
    const Inspect = struct {
        fn run(vm: *Vm, mode: util.TraceMode) anyerror!void {
            _ = mode;
            for (vm.trace.abort_log.items) |r| {
                try testing.expect(r.op != .tfor_loop);
            }
            var compiled = false;
            for (vm.trace.registry.cache.items) |t| {
                if (!std.mem.eql(u8, t.code.anchor.proto.name, "walk")) continue;
                if (t.native == .compiled) compiled = true;
            }
            try testing.expect(compiled);
        }
    };
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    try util.runCapturedTuned(testing.allocator,
        \\local function walk(f, s, c)
        \\  local n, acc = 0, 0
        \\  for k in f, s, c do
        \\    n = n + 1
        \\    acc = acc + #k
        \\  end
        \\  return n, acc
        \\end
        \\print(walk(string.gmatch(string.rep("ab cde ", 150), "%a+")))
        \\
    , &sink, true, .record_execute_native, .{ .record_aborts = true, .inspect = Inspect.run });
    try testing.expectEqualStrings("300\t750\n", sink.buffered());
}

/// How many cached traces end in terminal `kind`.
fn countTerminals(vm: *Vm, kind: trace.trace_ir.TerminalKind) usize {
    var n: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        const k = t.code.instrs.len;
        if (k == 0 or t.code.instrs[k - 1].op != .terminal) continue;
        if (t.code.instrs[k - 1].a == @backingInt(kind)) n += 1;
    }
    return n;
}

const stitch_inspect = struct {
    fn inspect(vm: *Vm, mode: util.TraceMode) !void {
        if (mode != .record_execute_native or vm.heap.gc_stress or
            !@import("nativegen.zig").is_x64_linux) return;
        // The loop root ends at the host call, the continuation after it
        // ends at the loop's back-edge; both ran as traces.
        try testing.expect(countTerminals(vm, .call_interp) >= 1);
        try testing.expect(countTerminals(vm, .backedge_interp) >= 1);
        try testing.expect(vm.trace.native_entries > 100);
    }
}.inspect;

test "doc 44 stitching: a numeric-for loop with a host call splits into a root and a continuation" {
    try util.expectProgramTuned(
        \\local iotype = io.type
        \\local function run(n)
        \\  local t = { 1, 2, 3, 4 }
        \\  local acc, x = 0, 0.5
        \\  for i = 1, n do
        \\    x = x * 0.5 + i * 0.25
        \\    local r = iotype(t)
        \\    acc = acc + (r == nil and #t or 0)
        \\    x = x + acc * 0.001
        \\  end
        \\  return acc, x
        \\end
        \\print(run(1000))
    , "4000\t507.492\n", .{ .hotguard = 2, .hotloop = 4, .minstitch = 0, .inspect = stitch_inspect });
}

test "doc 44 stitching: two host calls in one iteration chain through two continuations" {
    try util.expectProgramTuned(
        \\local iotype = io.type
        \\local function run(n)
        \\  local t = { 1, 2 }
        \\  local acc, x = 0, 1.5
        \\  for i = 1, n do
        \\    x = x * 0.5 + i
        \\    local r1 = iotype(t)
        \\    x = x + (r1 == nil and #t or 0)
        \\    local r2 = iotype(i)
        \\    acc = acc + (r2 == nil and #t or 0)
        \\    x = x * 0.25
        \\  end
        \\  return acc, x
        \\end
        \\print(run(1000))
    , "2000\t286.2448979591837\n", .{ .hotguard = 2, .hotloop = 4, .minstitch = 0, .inspect = stitch_inspect });
}

test "doc 44 stitching: the callee rebinds, the host call raises, the host call mutates what the trace read" {
    // The terminal closes before any callee guard (tier-0 calls whatever is
    // in the slot); a raise leaves the stitched halves cleanly; a callback
    // that writes a table the continuation then reads is seen, because the
    // continuation is entered after the call, never with pre-call values.
    try util.expectProgramTuned(
        \\local t = {0, 0, 0}
        \\local function bump(k) t[1] = t[1] + k; return t[1] end
        \\local f = bump
        \\local acc, x = 0, 0.0
        \\for i = 1, 600 do
        \\  x = x * 0.5 + i
        \\  if i == 300 then f = function(k) return k * 2 end end
        \\  local r = f(i)
        \\  acc = acc + r + t[1]
        \\  x = x + r * 0.5
        \\end
        \\print(acc, x)
        \\local function boom(i)
        \\  local s = 0.5
        \\  for k = 1, 400 do
        \\    s = s * 0.5 + k
        \\    local v = string.rep("a", k < 390 and 2 or {})
        \\    s = s + #v
        \\  end
        \\  return s
        \\end
        \\print((pcall(boom, 1)))
    , "22770650\t2396\nfalse\n", .{ .hotguard = 2, .hotloop = 4, .minstitch = 0 });
}

test "doc 44 stitching: minstitch keeps a short body in tier-0" {
    try util.expectProgramTuned(
        \\local iotype = io.type
        \\local acc = 0
        \\for i = 1, 600 do acc = acc + (iotype(i) == nil and 2 or 0) end
        \\print(acc)
    , "1200\n", .{ .hotguard = 2, .hotloop = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            _ = mode;
            try testing.expectEqual(@as(usize, 0), countTerminals(vm, .call_interp));
        }
    }.inspect });
}

test "concat records sconcat and __concat natively (including string_metatable seed)" {
    try util.expectProgramTuned(
        \\local acc = 0
        \\for i = 1, 80 do
        \\  local s = "p" .. i .. (i + 0.5) .. "q"
        \\  acc = acc + #s
        \\end
        \\local M = { __concat = function(a, b) return (type(a) == "table" and a.n or 1) + (type(b) == "table" and b.n or 2) end }
        \\local o = setmetatable({ n = 7 }, M)
        \\for i = 1, 80 do
        \\  acc = acc + ("x" .. o) + (o .. "y") + (i .. o)
        \\end
        \\print(acc)
    , "2622\n", .{ .hotguard = 2, .hotloop = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            var sconcats: usize = 0;
            var smt_seeds: usize = 0;
            var native_bodies: usize = 0;
            for (vm.trace.registry.cache.items) |ct| {
                for (ct.code.instrs) |ins| {
                    if (ins.op == .sconcat) sconcats += 1;
                }
                for (ct.code.inputs) |inp| {
                    if (inp.kind == .string_metatable) smt_seeds += 1;
                }
                if (ct.native == .compiled) native_bodies += 1;
            }
            if (mode == .record_only or mode == .record_execute or mode == .record_execute_native) {
                try testing.expect(sconcats >= 3);
                try testing.expect(smt_seeds >= 1);
            }
            if (mode == .record_execute_native and @import("nativegen.zig").is_x64_linux) {
                try testing.expect(native_bodies >= 2);
            }
        }
    }.inspect });
}

test "tostring (string) and setmetatable (tsetmt) compile natively" {
    // `tostring` of a table with a Lua `__tostring` is a host barrier (its
    // activation's closure takes an object id; "tostring() of a table with a
    // Lua __tostring keeps tier 0's object ids"), so only the string case is
    // here.
    try util.expectProgramTuned(
        \\local acc = 0
        \\for i = 1, 80 do
        \\  acc = acc + #tostring("hi")
        \\end
        \\local MT1 = { k = 3 }
        \\local MT2 = { k = 5 }
        \\for i = 1, 80 do
        \\  local t = setmetatable({ v = i }, MT1)
        \\  local a = getmetatable(t).k
        \\  setmetatable(t, MT2)
        \\  local b = getmetatable(t).k
        \\  setmetatable(t, nil)
        \\  local c = getmetatable(t)
        \\  acc = acc + t.v + a + b + (c == nil and 1 or 0)
        \\end
        \\print(acc)
    , "4120\n", .{ .hotguard = 2, .hotloop = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            var tsetmts: usize = 0;
            var native_bodies: usize = 0;
            for (vm.trace.registry.cache.items) |ct| {
                for (ct.code.instrs) |ins| {
                    if (ins.op == .tsetmt) tsetmts += 1;
                }
                if (ct.native == .compiled) native_bodies += 1;
            }
            if (mode == .record_only or mode == .record_execute or mode == .record_execute_native) {
                try testing.expect(tsetmts >= 3);
            }
            if (mode == .record_execute_native and @import("nativegen.zig").is_x64_linux) {
                try testing.expect(native_bodies >= 2);
            }
        }
    }.inspect });
}

test "string.encode/decode (tier-0 parity) and string.codes/gmatch compile natively" {
    // Doc 94 §3.1: string.encode/decode now return/take `bytes` and act as
    // trace barriers until native `bytes` lowering lands; string.codes and
    // string.gmatch continue to compile natively.
    try util.expectProgramTuned(
        \\local acc = 0
        \\for i = 1, 80 do
        \\  local b = string.encode("abé")
        \\  local s = string.decode(b)
        \\  acc = acc + #b + #s
        \\end
        \\for i = 1, 80 do
        \\  local fc, sc = string.codes("xy")
        \\  local idx, cp = fc(sc)
        \\  local fg, sg = string.gmatch("hello world", "%w+")
        \\  local w = fg(sg)
        \\  acc = acc + idx + cp + #w
        \\end
        \\print(acc)
    , "10640\n", .{ .hotguard = 2, .hotloop = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            var native_bodies: usize = 0;
            for (vm.trace.registry.cache.items) |ct| {
                if (ct.native == .compiled) native_bodies += 1;
            }
            if (mode == .record_execute_native and @import("nativegen.zig").is_x64_linux) {
                try testing.expect(native_bodies >= 1);
            }
        }
    }.inspect });
}

test "pcall and xpcall inline Lua closures and compile natively" {
    try util.expectProgramTuned(
        \\local function f(a, b) return a + b, a - b end
        \\local function h(e) return e end
        \\local acc = 0
        \\for i = 1, 80 do
        \\  local ok1, s, d = pcall(f, i, 2)
        \\  local ok2, x = xpcall(f, h, i, 3)
        \\  if ok1 and ok2 then acc = acc + s + d + x end
        \\end
        \\print(acc)
    , "9960\n", .{ .hotguard = 2, .hotloop = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            var native_bodies: usize = 0;
            for (vm.trace.registry.cache.items) |ct| {
                if (ct.native == .compiled) native_bodies += 1;
            }
            if (mode == .record_only or mode == .record_execute or mode == .record_execute_native) {
                try testing.expect(vm.trace.registry.cache.items.len >= 1);
            }
            if (mode == .record_execute_native and @import("nativegen.zig").is_x64_linux) {
                try testing.expect(native_bodies >= 1);
            }
        }
    }.inspect });
}

test "tlen: general #t records IrOp.tlen, reuses unmutated #t, and executes natively" {
    try util.expectProgramTuned(
        \\local t = {}
        \\for i = 1, 200 do t[#t + 1] = i end
        \\local acc = 0
        \\for _ = 1, 100 do
        \\  acc = acc + t[#t]
        \\  t[#t] = nil
        \\end
        \\for i = 1, 100 do t[#t + 1] = i * 3 end
        \\while #t > 0 do
        \\  acc = acc + t[#t]
        \\  t[#t] = nil
        \\end
        \\print(acc)
        \\
    , "35250\n", .{ .hotguard = 2, .hotloop = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            var tlen_ops: usize = 0;
            var native_bodies: usize = 0;
            for (vm.trace.registry.cache.items) |ct| {
                for (ct.code.instrs) |ins| {
                    if (ins.op == .tlen) tlen_ops += 1;
                }
                if (ct.native == .compiled) native_bodies += 1;
            }
            if (mode == .record_only or mode == .record_execute or mode == .record_execute_native) {
                try testing.expect(tlen_ops >= 3);
            }
            if (mode == .record_execute_native and @import("nativegen.zig").is_x64_linux) {
                try testing.expect(native_bodies >= 4);
            }
        }
    }.inspect });
}

test "dynamic string-key hash RMW records single reused href and compiles natively" {
    try util.expectProgramTuned(
        \\local counts = {}
        \\for i = 0, 7 do counts["k" .. tostring(i)] = 0 end
        \\for i = 1, 100 do
        \\  local k = "k" .. tostring(i % 8)
        \\  counts[k] = counts[k] + 1
        \\end
        \\local acc = 0
        \\for i = 0, 7 do acc = acc + counts["k" .. tostring(i)] end
        \\print(acc)
        \\
    , "100\n", .{ .hotguard = 2, .hotloop = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            var dyn_hrefs: usize = 0;
            var rmw_reused = false;
            var native_bodies: usize = 0;
            for (vm.trace.registry.cache.items) |ct| {
                var hrefs_in_trace: usize = 0;
                var has_hload = false;
                var has_hstore = false;
                for (ct.code.instrs) |ins| {
                    if (ins.op == .href and ct.code.instrs[ins.b].op != .konst) {
                        dyn_hrefs += 1;
                        hrefs_in_trace += 1;
                    }
                    if (ins.op == .hload) has_hload = true;
                    if (ins.op == .hstore) has_hstore = true;
                }
                if (hrefs_in_trace == 1 and has_hload and has_hstore) rmw_reused = true;
                if (ct.native == .compiled) native_bodies += 1;
            }
            if (mode == .record_only or mode == .record_execute or mode == .record_execute_native) {
                try testing.expect(dyn_hrefs >= 1);
                try testing.expect(rmw_reused);
            }
            if (mode == .record_execute_native and @import("nativegen.zig").is_x64_linux) {
                try testing.expect(native_bodies >= 1);
            }
        }
    }.inspect });
}

test "precise root: short inner for loop unrolls into outer precise trace and compiles natively" {
    try util.expectProgramTuned(
        \\local acc = 0
        \\for i = 1, 80 do
        \\  local t = {}
        \\  for j = 1, 5 do table.insert(t, j * 2) end
        \\  acc = acc + #t + t[5]
        \\end
        \\print(acc)
        \\
    , "1200\n", .{ .hotguard = 2, .hotloop = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            var outer_unrolled = false;
            var native_outer = false;
            for (vm.trace.registry.cache.items) |ct| {
                if (!ct.code.inline_effects) continue;
                var has_tnew = false;
                var tinserts: usize = 0;
                for (ct.code.instrs) |ins| {
                    if (ins.op == .tnew) has_tnew = true;
                    if (ins.op == .tinsert) tinserts += 1;
                }
                if (has_tnew and tinserts == 5) {
                    outer_unrolled = true;
                    if (ct.native == .compiled) native_outer = true;
                }
            }
            if (mode == .record_only or mode == .record_execute or mode == .record_execute_native) {
                try testing.expect(outer_unrolled);
            }
            if (mode == .record_execute_native and @import("nativegen.zig").is_x64_linux) {
                try testing.expect(native_outer);
            }
        }
    }.inspect });
}

test "one-shot polymorphic guard_lane: mixed-lane head records siblings and arms native sibling_handoff" {
    try util.expectProgramTuned(
        \\local function score(t)
        \\  if t[2] then
        \\    return t[1] + t[2][1]
        \\  else
        \\    return t[1]
        \\  end
        \\end
        \\local leaf = { 7 }
        \\local node = { 3, leaf }
        \\local fnode = { 2.5 }
        \\local acc = 0
        \\for i = 1, 200 do
        \\  local arg = (i % 3 == 0) and leaf or ((i % 3 == 1) and node or fnode)
        \\  acc = acc + score(setmetatable({}, nil) and arg)
        \\end
        \\print(acc)
        \\
    , "1299.5\n", .{ .hotguard = 4, .hotexit = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            if (mode != .record_execute_native or !@import("nativegen.zig").is_x64_linux) return;
            var score_heads: usize = 0;
            for (vm.trace.registry.cache.items) |ct| {
                if (trace.anchorKind(ct.code.anchor.pc) == .head and
                    std.mem.eql(u8, ct.code.anchor.proto.name, "score") and
                    ct.native == .compiled)
                {
                    score_heads += 1;
                }
            }
            try testing.expect(score_heads >= 2);
            try testing.expect(vm.trace.sibling_handoff_arms >= 1);
        }
    }.inspect });
}

test "one-shot prologue_fail: type-polymorphic head records second specialization" {
    try util.expectProgramTuned(
        \\local function val(x)
        \\  if type(x) == "number" then
        \\    return x + 1
        \\  else
        \\    return #x
        \\  end
        \\end
        \\local acc = 0
        \\for i = 1, 200 do
        \\  local arg = (i % 2 == 0) and i or "abcd"
        \\  acc = acc + val(setmetatable({}, nil) and arg)
        \\end
        \\print(acc)
        \\
    , "10600\n", .{ .hotguard = 4, .hotexit = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            if (mode != .record_execute_native or !@import("nativegen.zig").is_x64_linux) return;
            var val_heads: usize = 0;
            for (vm.trace.registry.cache.items) |ct| {
                if (trace.anchorKind(ct.code.anchor.pc) == .head and
                    std.mem.eql(u8, ct.code.anchor.proto.name, "val") and
                    ct.native == .compiled)
                {
                    val_heads += 1;
                }
            }
            try testing.expect(val_heads >= 2);
        }
    }.inspect });
}

test "one-shot precise native: recursive allocating tree builder runs natively with frame links and mid-descent precise_resume" {
    try util.expectProgramTuned(
        \\local function build(item, depth)
        \\  if depth > 0 then
        \\    local i = item + item
        \\    local l, r = build(i - 1, depth - 1), build(i, depth - 1)
        \\    return { item, l, r }
        \\  else
        \\    return { item }
        \\  end
        \\end
        \\local function sum(t)
        \\  if t[2] then return t[1] + sum(t[2]) - sum(t[3]) else return t[1] end
        \\end
        \\local acc = 0
        \\for i = 1, 20 do
        \\  acc = acc + sum(build(1, 5))
        \\end
        \\print(acc)
        \\
    , "0\n", .{ .hotguard = 4, .hotexit = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            if (mode != .record_execute_native or !@import("nativegen.zig").is_x64_linux) return;
            var compiled_precise_oneshot: usize = 0;
            for (vm.trace.registry.cache.items) |ct| {
                if (ct.code.inline_effects and
                    trace.anchorKind(ct.code.anchor.pc) != .loop and
                    ct.native == .compiled)
                {
                    compiled_precise_oneshot += 1;
                }
            }
            try testing.expect(compiled_precise_oneshot >= 2);
            try testing.expect(vm.trace.ret_cont_link_arms >= 2);
        }
    }.inspect });
}

test "inline native seed prologue: upvalue, global, callee_global, hash_cell hit fast path and fall back cleanly on _G rehash and mutation" {
    try util.expectProgramTuned(
        \\G_SCALE = 3
        \\G_ADD = 7
        \\local function helper(x)
        \\  return x * G_SCALE + G_ADD
        \\end
        \\local function make_adder(bias)
        \\  return function(tbl, n)
        \\    local s = 0
        \\    for i = 1, n do
        \\      s = s + helper(i) + tbl.step + bias + G_SCALE
        \\    end
        \\    return s
        \\  end
        \\end
        \\local open_bias = 5
        \\local function open_loop(tbl, n)
        \\  local s = 0
        \\  for i = 1, n do
        \\    s = s + tbl.step + open_bias + G_ADD
        \\  end
        \\  return s
        \\end
        \\local closed_fn = make_adder(11)
        \\local obj = { step = 2 }
        \\-- Warm up both traces so they compile natively with inline seed prologues.
        \\local a = closed_fn(obj, 60)
        \\local b = open_loop(obj, 60)
        \\-- Force `_G` to rehash (mask changes -> inline global probe must jump to seed_fallback).
        \\for k = 1, 200 do
        \\  _G["rehash_pad_" .. k] = k
        \\end
        \\G_SCALE = 5
        \\local c = closed_fn(obj, 40)
        \\-- Mutate open upvalue and drift obj's hash count (hash_cell fallback).
        \\open_bias = 9
        \\obj.extra = 99
        \\local d = open_loop(obj, 40)
        \\-- Delete a global (nil -> inline global probe sees TAG_NIL -> seed_fallback -> type guard deopt).
        \\G_ADD = nil
        \\local ok = pcall(function() return open_loop(obj, 5) end)
        \\print(a, b, c, d, ok)
        \\
    , "6870\t840\t5100\t720\tfalse\n", .{ .hotguard = 4, .hotexit = 4, .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            if (mode != .record_execute_native or !@import("nativegen.zig").is_x64_linux) return;
            var seeded_native: usize = 0;
            for (vm.trace.registry.cache.items) |ct| {
                if (ct.native == .compiled and ct.native.compiled.seed_plan.nonEmpty()) {
                    seeded_native += 1;
                }
            }
            try testing.expect(seeded_native >= 2);
        }
    }.inspect });
}

test "inline seed prologue: an inlined closure's upvalues seed inline, and a callee of another kind falls back" {
    // `run`'s inner loop inlines `f`, so its trace seeds `f`'s captured `k`
    // on every entry (`.callee_upvalue`). Another closure of the same proto
    // seeds its own `k`; a callable table holds no closure, so the prologue
    // goes to the callout, which seeds nil for `guard_func` to fail.
    try util.expectProgramTuned(
        \\local function make(k) return function(x) return x * k end end
        \\local function run(f, n)
        \\  local s = 0
        \\  for i = 1, n do s = s + f(i) end
        \\  return s
        \\end
        \\local three, five = make(3), make(5)
        \\local a, b = 0, 0
        \\for r = 1, 200 do a = a + run(three, 8) end
        \\for r = 1, 200 do b = b + run(five, 8) end
        \\local t = setmetatable({}, { __call = function(self, x) return x + 1 end })
        \\print(a, b, run(t, 8), run(make(2.5), 8))
    , "21600\t36000\t44\t90\n", .{
        .hotloop = 4,
        .hotexit = 4,
        .inspect = &struct {
            fn inspect(vm: *Vm, mode: util.TraceMode) !void {
                if (mode != .record_execute_native or !@import("nativegen.zig").is_x64_linux) return;
                var seen = false;
                for (vm.trace.registry.cache.items) |ct| {
                    if (ct.native != .compiled) continue;
                    for (ct.code.inputs, 0..) |seed, i| {
                        if (seed.kind == .callee_upvalue and (ct.native.compiled.seed_plan.bits >> @intCast(i)) & 1 != 0) seen = true;
                    }
                }
                try testing.expect(seen);
                // Hundreds of entries; only the callable table's may call out.
                try testing.expect(vm.trace.seed_callouts >= 1);
                try testing.expect(vm.trace.seed_callouts < 20);
            }
        }.inspect,
    });
}

test "inline seed prologue: a run of seeds checks its base once, and each seed still checks its own key" {
    // `t` and `u` have one shape, `v` another, and the reads interleave them
    // with the globals: seeds that took the previous seed's base for their
    // own would read the wrong table. Later a key past the first of a run
    // is gone, and a closure of a proto with fewer upvalues comes in.
    try util.expectProgramTuned(
        \\G1, G2, G3 = 1000, 2000, 3000
        \\local function mk(x, y, z) return function(i) return i * x + y * z end end
        \\local function one(x) return function(i) return i + x end end
        \\local function run(t, u, v, f, n)
        \\  local s = 0
        \\  for i = 1, n do
        \\    s = s + t.a + u.a + t.b + v.a + G1 + u.b + (t.c or 7) + G2 + v.c + f(i) + u.c + G3
        \\  end
        \\  return s
        \\end
        \\local t = { a = 1, b = 2, c = 3 }
        \\local u = { a = 10, b = 20, c = 30 }
        \\local v = { a = 100, b = 200, c = 300, d = 400, e = 500 }
        \\local x, y = 0, 0
        \\for r = 1, 200 do x = x + run(t, u, v, mk(2, 3, r), 4) end
        \\for r = 1, 200 do y = y + run(u, t, v, mk(5, r, 7), 4) end
        \\print(x, y, run(t, u, v, one(9), 4), run(v, u, t, mk(1, 1, 1), 4))
        \\t.c = nil
        \\t.z = 5
        \\G3 = 5
        \\print(run(t, u, v, mk(2, 3, 4), 4), run(v, v, v, one(1), 4))
    , "5418000\t5745600\t25910\t26670\n13968\t18434\n", .{
        .hotloop = 4,
        .hotexit = 4,
        .inspect = &struct {
            fn inspect(vm: *Vm, mode: util.TraceMode) !void {
                if (mode != .record_execute_native or !@import("nativegen.zig").is_x64_linux) return;
                var kinds: std.EnumSet(@FieldType(@import("trace.zig").InputSeed, "kind")) = .empty;
                for (vm.trace.registry.cache.items) |ct| {
                    if (ct.native != .compiled) continue;
                    for (ct.code.inputs, 0..) |seed, i| {
                        if (ct.native.compiled.seed_plan.isActive(i)) kinds.insert(seed.kind);
                    }
                }
                try testing.expect(kinds.contains(.hash_cell) and kinds.contains(.callee_upvalue));
                try testing.expect(kinds.contains(.global) or kinds.contains(.callee_global));
                // Hundreds of entries; only the few whose shapes drifted call out.
                try testing.expect(vm.trace.seed_callouts >= 1);
                try testing.expect(vm.trace.seed_callouts < 60);
            }
        }.inspect,
    });
}

test "--jit-counters: the counters print without coverage, and --jit-stats is them plus coverage" {
    // `config.coverage` turns entry patching off, so it changes tiering; the
    // counters and the live-trace census need none of it (the board reads
    // them from a run without it). `writeJitStats` is the header, the very
    // same counters, then the coverage half.
    try util.expectProgramTuned(
        \\local s = 0
        \\for i = 1, 200 do s = s + i end
        \\print(s)
    , "20100\n", .{ .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            if (mode != .record_execute_native) return;
            try testing.expect(!vm.trace.config.coverage);
            var cbuf: [16384]u8 = undefined;
            var cw = io.Writer.fixed(&cbuf);
            try trace.writeJitCounters(&cw, &vm.trace);
            const counters = cw.buffered();
            try testing.expect(std.mem.startsWith(u8, counters, "  event counters:\n"));
            try testing.expect(std.mem.indexOf(u8, counters, "exit snapshots:") != null);
            try testing.expect(std.mem.indexOf(u8, counters, "coverage by") == null);
            var sbuf: [32768]u8 = undefined;
            var sw = io.Writer.fixed(&sbuf);
            try trace.writeJitStats(&sw, &vm.trace, true);
            const stats = sw.buffered();
            const header = "mahina: JIT stats\n";
            try testing.expect(std.mem.startsWith(u8, stats, header));
            try testing.expect(std.mem.startsWith(u8, stats[header.len..], counters));
            try testing.expect(std.mem.startsWith(u8, stats[header.len + counters.len ..], "  coverage by loop iterations"));
        }
    }.inspect });
}

// ---------------------------------------------------------------------------
// Doc 89 §6.17 P1: precise records are sparse, mandatory, and restored by the
// one restore on both executors.
// ---------------------------------------------------------------------------

const P1Precise = struct {
    /// How many cached precise traces there are, each with a record for
    /// every exit site of its body.
    fn count(vm: *Vm) !usize {
        var n: usize = 0;
        for (vm.trace.registry.cache.items) |ct| {
            const t = &ct.code;
            if (!t.inline_effects) continue;
            n += 1;
            try testing.expect(t.exit_snapshots.len != 0);
            for (t.instrs) |ins| {
                if (ins.ord != 0 and trace_ir.isExitSiteOp(ins.op)) try testing.expect(ins.snap != 0);
            }
        }
        return n;
    }

    /// Whether some cached precise trace holds a `guard_gc`.
    fn gcGuarded(vm: *Vm) bool {
        for (vm.trace.registry.cache.items) |ct| {
            if (!ct.code.inline_effects) continue;
            for (ct.code.instrs) |ins| if (ins.op == .guard_gc) return true;
        }
        return false;
    }

    fn executed(vm: *Vm, mode: util.TraceMode) !void {
        switch (mode) {
            .off => return,
            .record_only => try testing.expect(try count(vm) >= 1),
            .record_execute_noopt, .record_execute, .record_execute_native => {
                try testing.expect(try count(vm) >= 1);
                // Under GC stress an allocating body's `guard_gc` ends
                // every entry before its later exits are reached. A body
                // with no `guard_gc` (doc 89 §6.17 P3: no allocation, no
                // host site) runs under stress to its own exits on both
                // tiers. (Natively it could not while the recorder forced
                // a load of every anchor register: those of dead scratch
                // registers started loop-carried phis whose tags the entry
                // checks, and the collector scrubs dead registers to nil
                // at every stress safepoint. P3's second change dropped
                // the loads.)
                if (vm.heap.gc_stress and gcGuarded(vm)) return;
                try testing.expect(vm.trace.precise_resumes >= 1);
                if (mode == .record_execute_native and comptime @import("nativegen.zig").is_x64_linux)
                    try testing.expect(vm.trace.native_entries >= 1);
            },
        }
    }

    fn setupUnmask(vm: *Vm) anyerror!void {
        try util.installUnmask(vm);
    }

    const Swept = struct {
        /// Runs that raised from a trace.
        through_precise: usize = 0,
        /// The distinct bytecodes those raises parked at.
        pcs: [4]usize = undefined,
        npcs: usize = 0,
        /// Raises from a raise-only op after an effect of its own bytecode
        /// (`Outcome.raised_after_own_effect`).
        after_own_effect: usize = 0,
    };

    /// Sweep a one-shot allocation failure over every allocator call from
    /// `lo` until the traced program finishes without reaching it. A
    /// failure that is reached is never survived: a raise turned into a
    /// replay would retry the allocation, which then succeeds. With
    /// `same_schedule` the traced run makes tier 0's allocator calls, so
    /// its heap and parked pc are compared with tier 0's under the same
    /// failure; a table store is not such a case (tier 0 grows a table
    /// through `Vm.gpa`, the VM's own copy of the allocator, which the
    /// injection into `heap.gpa` does not see).
    fn sweepOom(source: [:0]const u8, op: trace_ir.IrOp, tier: PreciseStrOom.Tier, same_schedule: bool, lo: usize) !Swept {
        const gpa = testing.allocator;
        var swept: Swept = .{};
        var k = lo;
        while (true) : (k += 1) {
            const got = try PreciseStrOom.run(gpa, source, op, k, tier);
            if (!got.fired) break;
            try testing.expect(got.oom);
            if (same_schedule) {
                const truth = try PreciseStrOom.run(gpa, source, op, k, .tier0);
                try testing.expect(truth.fired and truth.oom);
                try testing.expectEqual(truth.next_id, got.next_id);
                try testing.expectEqual(truth.obj_count, got.obj_count);
                try testing.expectEqual(truth.parked_pc, got.parked_pc);
            }
            if (got.precise_errors == 0) continue;
            try testing.expectEqual(@as(u64, 1), got.precise_errors);
            try testing.expect(got.has_op);
            swept.through_precise += 1;
            swept.after_own_effect += @intFromBool(got.raised_after_own_effect);
            if (std.mem.indexOfScalar(usize, swept.pcs[0..swept.npcs], got.parked_pc) == null) {
                swept.pcs[swept.npcs] = got.parked_pc;
                swept.npcs += 1;
            }
        }
        return swept;
    }

    const hash_insert: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 120 do
        \\  local t = {}
        \\  t.x = i
        \\  n = n + 1
        \\end
        \\print(n)
    ;
    const array_grow: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 120 do
        \\  local t = {}
        \\  t[1] = i
        \\  n = n + 1
        \\end
        \\print(n)
    ;
    /// The store is the body's first bytecode, on a table made outside the
    /// loop: its failure has no earlier exit site in the iteration.
    const first_store: [:0]const u8 =
        \\local keys = {}
        \\for i = 1, 301 do keys[i] = "k" .. i end
        \\local t = {}
        \\local n = 0
        \\local k = keys[1]
        \\for i = 1, 300 do
        \\  t[k] = i
        \\  local u = {}
        \\  k = keys[i + 1]
        \\  n = n + 1
        \\end
        \\print(n)
    ;
    /// The string helper is the body's first exit site.
    const first_tostr: [:0]const u8 =
        \\local ts = tostring
        \\local n = 0
        \\for i = 1, 120 do
        \\  local s = ts(i)
        \\  local t = {}
        \\  n = n + #s
        \\end
        \\print(n)
    ;

    fn checkOom(tier: PreciseStrOom.Tier) !void {
        if (tier == .native and comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
        // Each loop's failures land on its `tnew` and on the other
        // allocating op, so the raises park at two bytecodes at least.
        inline for (.{
            .{ hash_insert, trace_ir.IrOp.tset, false },
            .{ array_grow, trace_ir.IrOp.tset, false },
            .{ first_store, trace_ir.IrOp.tset, false },
            .{ first_tostr, trace_ir.IrOp.tostr_int, true },
        }) |c| {
            const swept = try sweepOom(c[0], c[1], tier, c[2], 30);
            try testing.expect(swept.through_precise >= 20);
            try testing.expect(swept.npcs >= 2);
        }
    }
};

test "doc 89 §6.17 P1: an exit after the tnew in a later iteration writes the carried counter from its home" {
    // `i` is loaded once and carried; the element guard at i == 199 fails
    // after this iteration's `tnew` and `tset`, so nothing may replay and
    // the window's `i` must be this iteration's.
    try util.expectProgramTuned(
        \\local a = {}
        \\for k = 1, 300 do a[k] = k end
        \\a[200] = 1.5
        \\local function f(n)
        \\  local i, s = 0, 0
        \\  while i < n do
        \\    local t = {}
        \\    t.v = i
        \\    s = s + a[i + 1] + t.v
        \\    i = i + 1
        \\  end
        \\  return s, i
        \\end
        \\print(f(300))
        \\print({})
        \\
    , "89801.5\t300\ntable: 0x1\n", .{ .inspect = &P1Precise.executed, .next_heap_id = .{ 0x2a7, 0x2a7 } });
}

test "doc 89 §6.17 P3: a precise loop with no allocation and no host site has no guard_gc and runs under GC stress" {
    // `table.insert`/`table.remove` keep the recording precise and
    // allocate no object. With the eager guard gone, the stress legs reach
    // the loop's own exits too, natively since P3's second change dropped the
    // forced loads (`P1Precise.executed` checks the restores there when no
    // precise trace holds a `guard_gc`).
    try util.expectProgramTuned(
        \\local t = {}
        \\local s = 0
        \\for i = 1, 300 do
        \\  table.insert(t, i)
        \\  s = s + table.remove(t)
        \\end
        \\print(s, #t)
        \\
    , "45150\t0\n", .{ .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) anyerror!void {
            try P1Precise.executed(vm, mode);
            if (mode != .off) try testing.expect(!P1Precise.gcGuarded(vm));
        }
    }.inspect });
}

test "doc 89 §6.17 P3: a precise anchor without forced loads matches tier 0 on all ten legs" {
    // `name`, `flag` and `data` (registers 0 to 2) are live across the loop
    // but never read in it. The recorder used to load every anchor register
    // at a precise recording's start; it now loads only what the body reads,
    // as every recording does, so no precise trace loads those three, and
    // the native stress legs reach the loop's own exits
    // (`P1Precise.executed`).
    try util.expectProgramTuned(
        \\local name, flag, data = "x", true, { 7 }
        \\local t = {}
        \\local s = 0
        \\for i = 1, 300 do
        \\  table.insert(t, i)
        \\  s = s + table.remove(t)
        \\end
        \\print(name, flag, data[1], s, #t)
        \\
    , "x\ttrue\t7\t45150\t0\n", .{ .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) anyerror!void {
            try P1Precise.executed(vm, mode);
            if (mode == .off) return;
            for (vm.trace.registry.cache.items) |ct| {
                if (!ct.code.inline_effects) continue;
                for (ct.code.instrs) |ins| {
                    if (ins.op == .slot_load) try testing.expect(ins.aux > 2);
                }
            }
        }
    }.inspect });
}

test "doc 89 §6.17 P1: a precise loop in a proto with no liveness table records and matches tier 0" {
    try util.expectProgramTuned(
        \\local a = {}
        \\for k = 1, 300 do a[k] = k end
        \\a[200] = 1.5
        \\local function f(n)
        \\  local s, dead = 0, 0
        \\  for i = 1, n do
        \\    local t = {}
        \\    t.v = i
        \\    dead = i * 2
        \\    s = s + a[i] + t.v
        \\  end
        \\  return s
        \\end
        \\unmask(f)
        \\print(f(300))
        \\
    , "90101.5\n", .{ .setup = &P1Precise.setupUnmask, .inspect = &P1Precise.executed });
}

test "doc 89 §6.17 P1: with committed exits off a precise trace keeps its records and resumes by them" {
    try util.expectProgramTuned(
        \\local a = {}
        \\for k = 1, 300 do a[k] = k end
        \\a[200] = 1.5
        \\local s = 0
        \\for i = 1, 300 do
        \\  local t = {}
        \\  t.v = i
        \\  s = s + a[i] + t.v
        \\end
        \\print(s)
        \\
    , "90101.5\n", .{ .committed_exits = false, .inspect = &P1Precise.executed });
}

test "doc 89 §6.17 P1: a precise page whose restores need more than 1,024 stores compiles" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var truth: [64]u8 = undefined;
    const truth_len = try d61Truth(gpa, &truth);
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, D61_UNSUPPORTED_SOURCE, &diags);
    defer tree.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = false;
    vm.trace.config.native_codegen = true;
    vm.trace.config.hotcall = 4;
    vm.trace.config.max_strikes = 1;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var chunk = try compiler.compile(gpa, vm.heap, D61_UNSUPPORTED_SOURCE, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings(truth[0..truth_len], sink.buffered());
    // The head trace's records name more slots between them than the old
    // per-page materializer budget held, and the page compiles and runs.
    var compiled = false;
    for (vm.trace.registry.cache.items) |ct| {
        if (!ct.code.inline_effects or trace.anchorKind(ct.code.anchor.pc) == .loop) continue;
        if (ct.native != .compiled) continue;
        var rows: usize = 0;
        for (ct.code.instrs) |ins| {
            if (ins.snap != 0) rows += ct.code.exit_snapshots[ins.snap - 1].slots_len;
        }
        try testing.expect(rows > 1024);
        compiled = true;
    }
    try testing.expect(compiled);
    try testing.expect(vm.trace.native_entries > 0);
}

// ---------------------------------------------------------------------------
// Doc 89 §6.17 P3, change 3: one own-effect rule for every recording, with
// `post` records and raise-only ops outside it.
// ---------------------------------------------------------------------------

const P3OwnEffect = struct {
    const exit_attach = @import("trace_exit_attach.zig");

    /// Each call's `tnew` and its `tset`s are one bytecode: a failing
    /// `tset` (the `n` field's hash insert) raises after the `tnew`.
    const pack_source: [:0]const u8 =
        \\local pack = table.pack
        \\local n = 0
        \\for i = 1, 120 do
        \\  local t = pack(i, i, i, i, i)
        \\  n = n + t.n
        \\end
        \\print(n)
    ;
    /// `set_list` lowers to one `tset_run` calling `Table.storeRun`, so
    /// array allocation OOMs at `set_list`, matching tier 0.
    const set_list_source: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 120 do
        \\  local t = { i, i + 1, i + 2, i + 3, i + 4 }
        \\  n = n + #t
        \\end
        \\print(n)
    ;

    fn checkRaises(tier: PreciseStrOom.Tier) !void {
        if (tier == .native and comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
        // `sweepOom` requires every reached failure to end the run (a raise
        // turned into a resume would retry the allocation and survive it).
        const pack = try P1Precise.sweepOom(pack_source, .tset, tier, false, 30);
        try testing.expect(pack.through_precise >= 20);
        try testing.expect(pack.after_own_effect >= 20);
        // Every raise parks at one bytecode, the call to `table.pack`, and
        // tier 0 raises the same error there: some tier-0 run of the same
        // program under a failing allocator parks at that pc with an OOM.
        try testing.expectEqual(@as(usize, 1), pack.npcs);
        try testing.expect(try tier0Parks(pack_source, pack.pcs[0]));
        const set_list = try P1Precise.sweepOom(set_list_source, .tset_run, tier, false, 30);
        try testing.expect(set_list.through_precise >= 20);
        // Both `new_table` (`tnew`) and `set_list` (`tset_run`) allocate on
        // `heap.gpa`, parking at their own bytecodes (on tier 0, `set_list`
        // grows through `vm.gpa` so `heap.gpa` injection only sees `new_table`).
        try testing.expectEqual(@as(usize, 2), set_list.npcs);
        const parser = @import("parser.zig");
        const diag = @import("diag.zig");
        var diags = diag.Diagnostics.init(testing.allocator);
        defer diags.deinit();
        var tree = try parser.parse(testing.allocator, set_list_source, &diags);
        defer tree.deinit();
        var vm = try Vm.init(testing.allocator);
        defer vm.deinit();
        var chunk = try compiler.compile(testing.allocator, vm.heap, set_list_source, tree.root, &diags);
        defer chunk.deinit();
        var saw_new_table = false;
        var saw_set_list = false;
        for (set_list.pcs[0..set_list.npcs]) |pc| {
            switch (chunk.proto.code[pc].op) {
                .new_table => {
                    saw_new_table = true;
                    try testing.expect(try tier0Parks(set_list_source, pc));
                },
                .set_list => saw_set_list = true,
                else => return error.TestUnexpectedResult,
            }
        }
        try testing.expect(saw_new_table and saw_set_list);
    }

    /// Whether a tier-0 run of `source` with a one-shot allocation failure
    /// raises OOM parked at `pc` for some failing call.
    fn tier0Parks(source: [:0]const u8, pc: usize) !bool {
        var k: usize = 1;
        while (true) : (k += 1) {
            const truth = try PreciseStrOom.run(testing.allocator, source, .tset, k, .tier0);
            if (!truth.fired) return false;
            try testing.expect(truth.oom);
            if (truth.parked_pc == pc) return true;
        }
    }

    /// Some inline-effects trace holds a raise-only op of `op` kind that an
    /// effect of its own bytecode precedes: a recording the rule keeps.
    fn holdsAfterOwnEffect(vm: *Vm, op: trace_ir.IrOp) bool {
        for (vm.trace.registry.cache.items) |ct| {
            if (!ct.code.inline_effects) continue;
            for (ct.code.instrs, 0..) |ins, i| {
                if (ins.op == op and exit_attach.ownEffectOf(&ct.code, i) != null) return true;
            }
        }
        return false;
    }
};

test "doc 89 §6.17 P3: a raising tset after an effect of its own bytecode raises from the trace and nothing runs again (tier-1a)" {
    try P3OwnEffect.checkRaises(.tier1a);
}

test "doc 89 §6.17 P3: a raising tset after an effect of its own bytecode raises from the trace and nothing runs again (native)" {
    try P3OwnEffect.checkRaises(.native);
}

test "doc 89 §6.17 P3: set_list records one tset_run matching tier-0 storeRun" {
    try util.expectProgramTuned(P3OwnEffect.set_list_source ++ "\n", "600\n", .{ .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) anyerror!void {
            if (mode == .off) return;
            var saw_tset_run = false;
            for (vm.trace.registry.cache.items) |ct| {
                if (!ct.code.inline_effects) continue;
                for (ct.code.instrs) |ins| {
                    if (ins.op == .tset_run) saw_tset_run = true;
                }
            }
            if (!vm.heap.gc_stress) try testing.expect(saw_tset_run);
        }
    }.inspect });
}

test "doc 89 §6.17 P3: an exit after a codes step, in the same iteration, sees the cursor advanced once" {
    // The step (`scodes_step` and its two `tset`s into the state table) is
    // the iteration's second bytecode; the branch on `c` after it fails on
    // every other character and resumes at that branch with the step's
    // stores made. Running the step again would skip a character: the sums
    // and the state's cursor would differ from tier 0's.
    try util.expectProgramTuned(
        \\local s = string.rep("aé", 150) .. "zzz"
        \\local it, st, ctl = s:codes()
        \\local n, m = 0, 0
        \\while true do
        \\  local u = {}
        \\  local p, c = it(st, ctl)
        \\  if p == nil then break end
        \\  if c > 200 then n = n + p else m = m + 1 end
        \\end
        \\print(n, m, st[2], st[3])
        \\
    , "22650\t153\t453\t303\n", .{
        .inspect = &struct {
            fn inspect(vm: *Vm, mode: util.TraceMode) anyerror!void {
                if (mode == .off) return;
                try testing.expect(P3OwnEffect.holdsAfterOwnEffect(vm, .tset));
                if (mode == .record_only or vm.heap.gc_stress) return;
                // The branch exits (about one per two characters) are the
                // run's only frequent ones.
                try testing.expect(vm.trace.precise_resumes >= 100);
            }
        }.inspect,
    });
}

test "doc 89 §6.17 P3: a string.char decline after an effect of an earlier bytecode resumes and tier 0 raises" {
    // The store into `t[i]` is an effect of a bytecode before the call;
    // the char's zero word at 0xD800 (a surrogate) resumes at the call,
    // which has no effect of its own before the helper, and tier 0 raises
    // the catchable error. The store adds one, so a second run of it would
    // show in the sum.
    try util.expectProgramTuned(
        \\local char = string.char
        \\local t = {}
        \\local function f()
        \\  for i = 1, 300 do
        \\    t[i] = (t[i] or 0) + 1
        \\    local u = {}
        \\    local s = char(0xD700 + i)
        \\  end
        \\end
        \\local ok, err = pcall(f)
        \\local sum = 0
        \\for _, v in ipairs(t) do sum = sum + v end
        \\print(#t, sum, ok, type(err))
        \\
    , "256\t256\tfalse\tstring\n", .{ .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) anyerror!void {
            if (mode == .off) return;
            var found = false;
            for (vm.trace.registry.cache.items) |ct| {
                if (!ct.code.inline_effects) continue;
                for (ct.code.instrs, 0..) |ins, i| {
                    if (ins.op != .schar1) continue;
                    try testing.expect(P3OwnEffect.exit_attach.ownEffectOf(&ct.code, i) == null);
                    for (ct.code.instrs[0..i]) |e| {
                        if (e.ord != 0 and e.ord < ins.ord and P3OwnEffect.exit_attach.isGuestEffect(e.op)) found = true;
                    }
                }
            }
            try testing.expect(found);
            if (mode == .record_only or vm.heap.gc_stress) return;
            try testing.expect(vm.trace.precise_resumes >= 1);
        }
    }.inspect });
}

test "doc 89 §6.17 P1: a failed table store or string helper raises from the trace with tier 0's heap, first in the body or not (tier-1a)" {
    try P1Precise.checkOom(.tier1a);
}

test "doc 89 §6.17 P1: a failed table store or string helper raises from the trace with tier 0's heap, first in the body or not (native)" {
    try P1Precise.checkOom(.native);
}

// ---------------------------------------------------------------------------
// Doc 89 §6.17 P2: one mode. A precise recording is a committed trace with
// inline effects.
// ---------------------------------------------------------------------------

const P2Inline = struct {
    const loop_source: [:0]const u8 =
        \\local a = {}
        \\for k = 1, 300 do a[k] = k end
        \\a[200] = 1.5
        \\local s = 0
        \\for i = 1, 300 do
        \\  local t = {}
        \\  t.v = i
        \\  s = s + a[i] + t.v
        \\end
        \\print(s)
        \\
    ;

    fn census(vm: *Vm, mode: util.TraceMode) !void {
        if (mode == .off) return;
        var n_inline: usize = 0;
        for (vm.trace.registry.cache.items) |ct| {
            if (!ct.code.inline_effects) continue;
            try testing.expectEqual(trace_snapshot.DeoptMode.committed, ct.code.deopt_mode);
            n_inline += 1;
        }
        try testing.expect(n_inline >= 1);
        const buf = try testing.allocator.alloc(u8, 1 << 16);
        defer testing.allocator.free(buf);
        var w = io.Writer.fixed(buf);
        try trace.writeJitCounters(&w, &vm.trace);
        const out = w.buffered();
        const at = std.mem.indexOf(u8, out, "    committed:  ") orelse return error.NoCensusLine;
        const line = out[at..][0 .. std.mem.indexOfScalar(u8, out[at..], '\n') orelse out.len - at];
        var want: [48]u8 = undefined;
        const frag = try std.fmt.bufPrint(&want, "(inline effects {d})", .{n_inline});
        try testing.expect(std.mem.indexOf(u8, line, frag) != null);
        try testing.expect(std.mem.indexOf(u8, line, "precise") == null);
    }

    fn pageless(vm: *Vm) anyerror!void {
        vm.trace.config.native_max_instrs = 8;
    }

    fn hotHeads(vm: *Vm) anyerror!void {
        vm.trace.config.hotcall = 4;
    }

    /// What `oneShot` saw on the tier-1a leg, for the native leg to match.
    var tier1a_seen: struct { heads: usize = 0, resumes: u64 = 0 } = .{};

    fn ranOnTier1a(vm: *Vm, mode: util.TraceMode) !void {
        if (mode != .record_execute_native or vm.heap.gc_stress) return;
        var ran = false;
        for (vm.trace.registry.cache.items) |ct| {
            if (!ct.code.inline_effects) continue;
            try testing.expect(ct.native != .compiled);
            if (ct.hit_count > 0) ran = true;
        }
        try testing.expect(ran);
        try testing.expect(vm.trace.precise_resumes >= 1);
        try testing.expectEqual(@as(u64, 0), vm.trace.native_entries);
    }

    /// The head trace of `mk` below. The first calls all construct, so the
    /// anchor's first trace is the constructing path, with inline effects;
    /// the clean path then gets the ordinary sibling. Its `if` is before the
    /// `new_table`, so its exit is merged; the element guard after the
    /// table's store keeps its record.
    fn oneShot(vm: *Vm, mode: util.TraceMode) !void {
        const trace_exit_attach = @import("trace_exit_attach.zig");
        // The unoptimised leg records no head trace for `mk`.
        if ((mode != .record_execute and mode != .record_execute_native) or vm.heap.gc_stress) return;
        if (mode == .record_execute_native and comptime !@import("nativegen.zig").is_x64_linux) return;
        var heads: usize = 0;
        var merged_taken: u64 = 0;
        var records: usize = 0;
        for (vm.trace.registry.cache.items) |ct| {
            if (trace.anchorKind(ct.code.anchor.pc) != .head) continue;
            if (!std.mem.eql(u8, ct.code.anchor.proto.name, "mk")) continue;
            heads += 1;
            if (!ct.code.inline_effects) continue;
            for (ct.code.instrs, 0..) |ins, ei| {
                if (ei >= ct.exit_counts.len) break;
                if (trace_exit_attach.isMergedInlineExit(&ct.code, ei)) {
                    merged_taken += ct.exit_counts[ei];
                } else if (ins.snap != 0) {
                    try testing.expect(trace_exit_attach.exitRestoresRecord(&ct.code, ei));
                    records += 1;
                }
            }
        }
        // The merged branch left through the head exit path on this tier:
        // its hot-exit count moved, which a restored record's never does.
        try testing.expect(merged_taken >= 1);
        // The element guard after the effects restored its record; nothing
        // replayed (the output would count `made.n` twice).
        try testing.expect(records >= 1);
        try testing.expect(vm.trace.precise_resumes >= 1);
        // The clean path got its ordinary sibling on both tiers.
        try testing.expect(heads >= 2);
        // The two tiers agree on which exits restore a record and which
        // leave at the entry: the same heads and the same restores. The
        // legs of one GC discipline run tier 1a first.
        if (mode == .record_execute) {
            tier1a_seen = .{ .heads = heads, .resumes = vm.trace.precise_resumes };
        } else {
            try testing.expectEqual(tier1a_seen.heads, heads);
            try testing.expectEqual(tier1a_seen.resumes, vm.trace.precise_resumes);
            // Natively the merged exit's slot is armed to the sibling.
            var merged_arms: usize = 0;
            for (vm.trace.registry.native_physical.armedLinks()) |l| {
                if (l.kind != .sibling_handoff or !l.parent.code.inline_effects) continue;
                try testing.expect(trace_exit_attach.isMergedInlineExit(&l.parent.code, l.slot_index));
                try testing.expect(!l.child.code.inline_effects);
                merged_arms += 1;
            }
            try testing.expect(merged_arms >= 1);
        }
    }
};

test "doc 89 §6.17 P2: the census counts an inline-effects trace as committed and names no precise refusal" {
    try util.expectProgramTuned(P2Inline.loop_source, "90101.5\n", .{ .inspect = &P2Inline.census });
}

test "doc 89 §6.17 P2: an inline-effects loop native refuses a page for runs on tier 1a under native" {
    try util.expectProgramTuned(P2Inline.loop_source, "90101.5\n", .{ .setup = &P2Inline.pageless, .inspect = &P2Inline.ranOnTier1a });
}

test "doc 89 §6.17 P2: a one-shot effect head leaves its pre-effect branch at the entry on both tiers and restores a record past the effect" {
    try util.expectProgramTuned(
        \\local a = {}
        \\for k = 1, 300 do a[k] = k end
        \\for k = 103, 300, 6 do a[k] = k + 0.5 end
        \\local made = { n = 0 }
        \\local function mk(x)
        \\  if x > 8 and x % 6 > 2 then return 0 end
        \\  local t = {}
        \\  made.n = made.n + 1
        \\  t.v = x
        \\  return t.v + a[x]
        \\end
        \\local s = 0
        \\for i = 1, 300 do
        \\  s = s + mk(setmetatable({}, nil) and i)
        \\end
        \\print(s, made.n)
        \\
    , "45040.5\t153\n", .{ .hotguard = 4, .hotexit = 4, .setup = &P2Inline.hotHeads, .inspect = &P2Inline.oneShot });
}

test "doc 89 §6.17 P2: an effect loop's visits leave the same run with the loop lane on and off" {
    if (!@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const source: [:0]const u8 =
        \\local function build(n)
        \\  local s = 0
        \\  for i = 1, n do
        \\    local t = {}
        \\    t.v = i
        \\    s = s + t.v
        \\  end
        \\  return s
        \\end
        \\local a, b = {}, {}
        \\local acc = 0
        \\for round = 1, 300 do
        \\  if a ~= b then acc = acc + build(12 + round % 5) end
        \\end
        \\print(acc)
    ;
    const lane = try loopLaneRun(source, struct {
        fn tune(_: *Vm) void {}
    }.tune);
    const long = try loopLaneRun(source, struct {
        fn tune(vm: *Vm) void {
            vm.trace.config.loop_lane = false;
        }
    }.tune);
    try expectSameLoopLaneRun(&long, &lane);
    try testing.expect(lane.inline_traces >= 1);
    try testing.expect(lane.precise_resumes >= 1);
    try testing.expectEqual(long.precise_resumes, lane.precise_resumes);
    // The lean committed arm is not for a record with no work count.
    try testing.expectEqual(@as(u64, 0), lane.lane_lean_committed);
}

test "doc 89 §6.17 P2: a failed string helper in an ordinary trace is discarded and tier 0 raises, committed or not" {
    // No table effect, so the loop's trace is ordinary: its `tostr_int`
    // that fails raises nothing from the trace. The trace leaves, tier 0
    // runs the bytecode again and raises there (the allocator keeps
    // failing), at tier 0's pc with tier 0's heap.
    const source: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 400 do
        \\  local s = tostring(i)
        \\  n = n + #s
        \\end
        \\print(n)
    ;
    const gpa = testing.allocator;
    const S = PreciseStrOom;
    inline for (.{ S.Tier.tier1a, S.Tier.native }) |tier| {
        if (tier == .native and comptime !@import("nativegen.zig").is_x64_linux) continue;
        inline for (.{ true, false }) |committed| {
            var through_trace: usize = 0;
            for (150..170) |k| {
                const truth = try S.runWith(gpa, source, .tostr_int, k, .tier0, .{ .sticky = true });
                const got = try S.runWith(gpa, source, .tostr_int, k, tier, .{ .sticky = true, .committed_exits = committed });
                try testing.expect(truth.fired and truth.oom);
                try testing.expect(got.fired and got.oom);
                try testing.expect(got.has_op);
                try testing.expectEqual(@as(usize, 0), got.inline_traces);
                try testing.expectEqual(@as(u64, 0), got.precise_errors);
                try testing.expectEqual(truth.next_id, got.next_id);
                try testing.expectEqual(truth.obj_count, got.obj_count);
                try testing.expectEqual(truth.parked_pc, got.parked_pc);
                // An ordinary trace leaves at `tostr_int` only when the
                // helper fails: the failure happened inside the trace.
                through_trace += @intFromBool(got.op_exits >= 1);
                // The native leg ran machine code, not a second tier 1a.
                if (tier == .native) try testing.expect(got.native_entries >= 1);
            }
            try testing.expect(through_trace >= 1);
        }
    }
}

// ---------------------------------------------------------------------------
// An inlined call keeps tier 0's frame walls: a trace that inlines a call
// at a depth where tier 0's push raises StackOverflow must raise it too.
// ---------------------------------------------------------------------------

test "an inlined call two frames deep raises tier 0's stack overflow at the depth tier 0 does" {
    // `deep(5, 0)` records the loop with `leaf -> leaf2` inlined; the later
    // runs enter that trace before the call is first taken (`i > k`), at a
    // depth where the second inlined frame no longer fits. The last
    // iteration, which tier 0 runs after the loop test's exit, takes no
    // call, so every call is the trace's: without the guard, tier 1a and
    // native both return 300 where tier 0 raises.
    try util.expectProgramTuned(
        \\local function leaf2(x) return x + 1 end
        \\local function leaf(x) return leaf2(x) end
        \\local function deep(n, k)
        \\  if n == 0 then
        \\    local s = 0
        \\    for i = 1, 300 do
        \\      if i > k and i < 300 then s = leaf(s) else s = s + 1 end
        \\    end
        \\    return s
        \\  end
        \\  return deep(n - 1, k)
        \\end
        \\print(deep(5, 0), deep(5, 0))
        \\for n = 194, 198 do
        \\  local ok, r = pcall(deep, n, 150)
        \\  print(n, ok, ok and r or "err")
        \\end
        \\
    , "300\t300\n194\ttrue\t300\n195\ttrue\t300\n196\ttrue\t300\n197\tfalse\terr\n198\tfalse\terr\n", .{});
}

test "an inlined call past the register slab's end raises tier 0's stack overflow where tier 0 does" {
    // `f`'s base sits above `n` varargs, so the higher `n` runs leave room
    // for `f`'s window but not for `h`'s 16 registers. The first runs record
    // the loop with `h` inlined; the later ones enter that trace before the
    // call is first taken (`i > 1`), where tier 0's push runs off the slab.
    // As in the depth test, the last iteration takes no call. `h` is a
    // parameter, not an upvalue: an upvalue would be seeded into a slot
    // above `f`'s window, whose capacity check declines the entry first.
    try util.expectProgramTuned(
        \\local function g(x)
        \\  local a, b, c, d, e, f2, g2, h2, i2, j2, k2, l2, m2, n2, o2, p2 = x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x
        \\  return a + 1
        \\end
        \\local function f(h, ...)
        \\  local s = 0
        \\  for i = 1, 200 do
        \\    if i > 1 and i < 200 then s = h(s) end
        \\  end
        \\  return s
        \\end
        \\local t = {}
        \\for i = 1, 65536 do t[i] = i end
        \\for n = 65494, 65507 do
        \\  local ok, v = pcall(f, g, table.unpack(t, 1, n))
        \\  print(n, ok, ok and v or "err")
        \\end
        \\
    , "65494\ttrue\t198\n65495\ttrue\t198\n65496\ttrue\t198\n65497\ttrue\t198\n65498\ttrue\t198\n65499\ttrue\t198\n65500\ttrue\t198\n" ++
        "65501\tfalse\terr\n65502\tfalse\terr\n65503\tfalse\terr\n65504\tfalse\terr\n65505\tfalse\terr\n65506\tfalse\terr\n65507\tfalse\terr\n", .{});
}

test "tostring() of a table with a Lua __tostring keeps tier 0's object ids" {
    // Tier 0 runs the handler from the `.tostring` native activation, whose
    // fresh closure takes an object id. A trace that inlined the handler
    // minted no closure, so every later id shifted on both traced tiers
    // (review round 28). The call is a host barrier now. Read that allocation
    // stream through the test witness and verify that the overridden table
    // takes no display number.
    try util.expectProgramTuned(
        \\local obj = setmetatable({}, {__tostring = function(t) return "x" end})
        \\local before = {}
        \\tostring(before)
        \\local s = 0
        \\for i = 1, 2000 do s = s + #tostring(obj) end
        \\local after = {}
        \\print(s, object_id(after) - object_id(before), tostring(after))
        \\
    , "2000\t2002\ttable: 0x2\n", .{ .setup = util.installObjectId });
}

test "an inlined template __tostring handler raises tier 0's stack overflow at the depth tier 0 does" {
    // The interpolation path (`recTostrHandler`) calls the handler directly,
    // one tier-0 frame (`pushMetaFrame`), and keeps inlining it.
    try util.expectProgramTuned(
        \\local obj = setmetatable({}, {__tostring = function(t) return "x" end})
        \\local function deep(n, k)
        \\  if n == 0 then
        \\    local s = 0
        \\    for i = 1, 300 do
        \\      if i > k and i < 300 then s = s + #`{obj}` else s = s + 1 end
        \\    end
        \\    return s
        \\  end
        \\  return deep(n - 1, k)
        \\end
        \\print(deep(5, 0), deep(5, 0))
        \\for n = 194, 199 do
        \\  local ok, r = pcall(deep, n, 150)
        \\  print(n, ok, ok and r or "err")
        \\end
        \\
    , "300\t300\n194\ttrue\t300\n195\ttrue\t300\n196\ttrue\t300\n197\ttrue\t300\n198\tfalse\terr\n199\tfalse\terr\n", .{});
}

test "inlined __index, __call and pcall callees raise tier 0's stack overflow at the depth tier 0 does" {
    // The other inlined push sites (`recMetaCall`, `recMetaCallAt`'s
    // `__call` span, the protected call), each in the depth pattern. Each
    // callee makes no call of its own, so no deeper push's guard can stand
    // in for the site's own (review round 28, confirmation).
    try util.expectProgramTuned(
        \\local obj = setmetatable({}, {__index = function(t, k) return 2 end})
        \\local function deep(n, k)
        \\  if n == 0 then
        \\    local s = 0
        \\    for i = 1, 300 do
        \\      if i > k and i < 300 then s = s + obj.x else s = s + 1 end
        \\    end
        \\    return s
        \\  end
        \\  return deep(n - 1, k)
        \\end
        \\print(deep(5, 0), deep(5, 0))
        \\for n = 194, 199 do
        \\  local ok, r = pcall(deep, n, 150)
        \\  print(n, ok, ok and r or "err")
        \\end
        \\
    , "599\t599\n194\ttrue\t449\n195\ttrue\t449\n196\ttrue\t449\n197\ttrue\t449\n198\tfalse\terr\n199\tfalse\terr\n", .{});
    try util.expectProgramTuned(
        \\local obj = setmetatable({}, {__call = function(self, x) return x + 1 end})
        \\local function deep(n, k)
        \\  if n == 0 then
        \\    local s = 0
        \\    for i = 1, 300 do
        \\      if i > k and i < 300 then s = obj(s) else s = s + 1 end
        \\    end
        \\    return s
        \\  end
        \\  return deep(n - 1, k)
        \\end
        \\print(deep(5, 0), deep(5, 0))
        \\for n = 194, 199 do
        \\  local ok, r = pcall(deep, n, 150)
        \\  print(n, ok, ok and r or "err")
        \\end
        \\
    , "300\t300\n194\ttrue\t300\n195\ttrue\t300\n196\ttrue\t300\n197\ttrue\t300\n198\tfalse\terr\n199\tfalse\terr\n", .{});
    try util.expectProgramTuned(
        \\local function leaf(x) return x + 1 end
        \\local function deep(n, k)
        \\  if n == 0 then
        \\    local s = 0
        \\    for i = 1, 300 do
        \\      if i > k and i < 300 then local ok, v = pcall(leaf, s); s = v else s = s + 1 end
        \\    end
        \\    return s
        \\  end
        \\  return deep(n - 1, k)
        \\end
        \\print(deep(5, 0), deep(5, 0))
        \\for n = 194, 199 do
        \\  local ok, r = pcall(deep, n, 150)
        \\  print(n, ok, ok and r or "err")
        \\end
        \\
    , "300\t300\n194\ttrue\t300\n195\ttrue\t300\n196\ttrue\t300\n197\ttrue\t300\n198\tfalse\terr\n199\tfalse\terr\n", .{});
}

test "retargetBranchExit: refusing addShared at max_records clears snap on non-glue comparison exit" {
    const Case = struct {
        src: [:0]const u8,
        expected: []const u8,
    };
    const mkRepeat = struct {
        fn make(comptime mm: []const u8, comptime op: []const u8) Case {
            return .{
                .src = "local state = { calls = 0 }\n" ++
                    "local mt = {\n" ++
                    "  " ++ mm ++ " = function(x, y)\n" ++
                    "    state.calls = state.calls + 1\n" ++
                    "    return state.calls >= 80\n" ++
                    "  end,\n" ++
                    "}\n" ++
                    "local a = setmetatable({}, mt)\n" ++
                    "local b = setmetatable({}, mt)\n" ++
                    "local function run()\n" ++
                    "  local k = 0\n" ++
                    "  repeat\n" ++
                    "    k = k + 1\n" ++
                    "  until a " ++ op ++ " b\n" ++
                    "  return k\n" ++
                    "end\n" ++
                    "print(run(), state.calls)",
                .expected = "80\t80\n",
            };
        }
    }.make;
    const mkWhile = struct {
        fn make(comptime mm: []const u8, comptime op: []const u8) Case {
            return .{
                .src = "local state = { calls = 0 }\n" ++
                    "local mt = {\n" ++
                    "  " ++ mm ++ " = function(x, y)\n" ++
                    "    state.calls = state.calls + 1\n" ++
                    "    return state.calls < 80\n" ++
                    "  end,\n" ++
                    "}\n" ++
                    "local a = setmetatable({}, mt)\n" ++
                    "local b = setmetatable({}, mt)\n" ++
                    "local function run()\n" ++
                    "  local k = 0\n" ++
                    "  while a " ++ op ++ " b do\n" ++
                    "    k = k + 1\n" ++
                    "  end\n" ++
                    "  return k\n" ++
                    "end\n" ++
                    "print(run(), state.calls)",
                .expected = "79\t80\n",
            };
        }
    }.make;
    const mkIf = struct {
        fn make(comptime mm: []const u8, comptime op: []const u8) Case {
            return .{
                .src = "local state = { calls = 0 }\n" ++
                    "local mt = {\n" ++
                    "  " ++ mm ++ " = function(x, y)\n" ++
                    "    state.calls = state.calls + 1\n" ++
                    "    return state.calls >= 80\n" ++
                    "  end,\n" ++
                    "}\n" ++
                    "local a = setmetatable({}, mt)\n" ++
                    "local b = setmetatable({}, mt)\n" ++
                    "local function run()\n" ++
                    "  local k = 0\n" ++
                    "  while true do\n" ++
                    "    k = k + 1\n" ++
                    "    if a " ++ op ++ " b then break end\n" ++
                    "  end\n" ++
                    "  return k\n" ++
                    "end\n" ++
                    "print(run(), state.calls)",
                .expected = "80\t80\n",
            };
        }
    }.make;
    const cases = [_]Case{
        mkRepeat("__lt", "<"),
        mkRepeat("__le", "<="),
        mkRepeat("__eq", "=="),
        mkWhile("__lt", "<"),
        mkWhile("__le", "<="),
        mkWhile("__eq", "=="),
        mkIf("__lt", "<"),
        mkIf("__le", "<="),
        mkIf("__eq", "=="),
    };
    const S = struct {
        var limit: u32 = 0;
        fn setup(vm: *Vm) anyerror!void {
            vm.trace.config.snapshot_budget.max_records = limit;
        }
    };
    for (cases) |c| {
        for (1..45) |cap| {
            S.limit = @intCast(cap);
            try util.expectProgramTuned(c.src, c.expected, .{ .setup = &S.setup });
        }
    }
}

test "open upvalue snapshot: closed-then-open and foreign-then-open decline snapshot and specialize" {
    const Case = struct {
        name: []const u8,
        src: [:0]const u8,
        expected: []const u8,
    };
    const parity_only_cases = [_]Case{
        .{
            .name = "closed-then-open (set_upval)",
            .src =
            \\local function mk()
            \\  local y = 0
            \\  return function()
            \\    y = y + 1
            \\  end
            \\end
            \\local function run(g, n)
            \\  local x = 0
            \\  local function inc()
            \\    x = x + 1
            \\  end
            \\  local h = g or inc
            \\  for i = 1, n do
            \\    x = x + i
            \\    h()
            \\  end
            \\  return x
            \\end
            \\local g = mk()
            \\for k = 1, 8 do print(run(g, 10)) end
            \\for k = 1, 5 do print(run(nil, 200)) end
            ,
            .expected = "55\n55\n55\n55\n55\n55\n55\n55\n20300\n20300\n20300\n20300\n20300\n",
        },
        .{
            .name = "foreign-then-open (set_upval)",
            .src =
            \\local g
            \\local co = coroutine.wrap(function()
            \\  local y = 0
            \\  g = function()
            \\    y = y + 1
            \\  end
            \\  coroutine.yield()
            \\  return y
            \\end)
            \\co()
            \\local function run(ext, n)
            \\  local x = 0
            \\  local function inc()
            \\    x = x + 1
            \\  end
            \\  local h = ext or inc
            \\  for i = 1, n do
            \\    x = x + i
            \\    h()
            \\  end
            \\  return x
            \\end
            \\for k = 1, 8 do print(run(g, 10)) end
            \\for k = 1, 5 do print(run(nil, 200)) end
            ,
            .expected = "55\n55\n55\n55\n55\n55\n55\n55\n20300\n20300\n20300\n20300\n20300\n",
        },
    };
    for (parity_only_cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        try expectProgram(c.src, c.expected);
    }

    const cases = [_]Case{
        .{
            .name = "foreign-then-open (read closure specializes)",
            .src =
            \\local g
            \\local co = coroutine.wrap(function()
            \\  local y = 0
            \\  g = function() return y end
            \\  coroutine.yield()
            \\  return y
            \\end)
            \\co()
            \\local function run(ext, n)
            \\  local x = 0
            \\  local function get() return x end
            \\  local h = ext or get
            \\  local s = 0
            \\  for i = 1, n do
            \\    x = x + 1
            \\    s = s + h()
            \\  end
            \\  return s
            \\end
            \\for k = 1, 8 do print(run(g, 10)) end
            \\for k = 1, 5 do print(run(nil, 200)) end
            ,
            .expected = "0\n0\n0\n0\n0\n0\n0\n0\n20100\n20100\n20100\n20100\n20100\n",
        },
        .{
            .name = "read-only snapshot callee_upvalue closed then open (same proto)",
            .src =
            \\local function run(g, n)
            \\  local x = 0
            \\  local function get() return x end
            \\  local h = g or get
            \\  local s = 0
            \\  for i = 1, n do
            \\    x = x + 1
            \\    s = s + h()
            \\  end
            \\  return s, get
            \\end
            \\local _, old = run(nil, 3)
            \\for k = 1, 5 do print((run(old, 200))) end
            \\for k = 1, 5 do print((run(nil, 200))) end
            ,
            .expected = "600\n600\n600\n600\n600\n20100\n20100\n20100\n20100\n20100\n",
        },
        .{
            .name = "foreign-then-open (same proto)",
            .src =
            \\local function run(n, ext, y)
            \\  local x = 0
            \\  local function g() return x end
            \\  local h = ext or g
            \\  if y then coroutine.yield(g) end
            \\  local s = 0
            \\  for i = 1, n do
            \\    x = x + 1
            \\    s = s + h()
            \\  end
            \\  return s, g
            \\end
            \\local co = coroutine.wrap(function() run(1, nil, true) end)
            \\local old = co()
            \\for k = 1, 5 do print((run(200, old))) end
            \\for k = 1, 5 do print((run(200))) end
            ,
            .expected = "0\n0\n0\n0\n0\n20100\n20100\n20100\n20100\n20100\n",
        },
        .{
            .name = "read-only snapshot callee_upvalue via callout fallback (mixed seeds)",
            .src =
            \\local ext_a = 1
            \\local function run(g, n)
            \\  local x = 0
            \\  local function get() return x end
            \\  local h = g or get
            \\  local s = 0
            \\  for i = 1, n do
            \\    x = x + 1
            \\    s = s + h() + ext_a
            \\  end
            \\  return s, get
            \\end
            \\local _, old = run(nil, 3)
            \\for k = 1, 5 do print((run(old, 200))) end
            \\for k = 1, 5 do print((run(nil, 200))) end
            ,
            .expected = "800\n800\n800\n800\n800\n20300\n20300\n20300\n20300\n20300\n",
        },
    };
    const S = struct {
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            if (mode == .record_execute or mode == .record_execute_native) {
                var run_traces: usize = 0;
                var alias_hits: u64 = 0;
                for (vm.trace.registry.cache.items) |t| {
                    if (std.mem.eql(u8, t.code.anchor.proto.name, "run")) {
                        run_traces += 1;
                        for (t.code.inputs) |inp| {
                            if (inp.kind == .upvalue_slot_alias) {
                                alias_hits += t.hit_count;
                                break;
                            }
                        }
                    }
                }
                try testing.expect(run_traces >= 2);
                try testing.expect(alias_hits >= 5);
            }
        }
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        try util.expectProgramTuned(c.src, c.expected, .{ .inspect = &S.inspect });
    }
}

test "open upvalue cross-thread (general-18516): foreign coroutine open upvalues do not trigger recUpvalSlotAlias assert or misread" {
    // Regression for fuzz seed general-18516 (Fix 2a): a coroutine reading open
    // upvalues living on main's stack must treat them as non-local rather than
    // aliasing slots of the coroutine's own stack.
    const src_18516 =
        \\local _d1, _d2, _d3, _d4, _d5, _d6, _d7, _d8, _d9, _d10, _d11, _d12
        \\local function pc(f, i, x) local _, v = pcall(f, i, x) return v end
        \\local function f0() end
        \\local m = { __lt = f0 }
        \\local a, b = setmetatable({}, m), setmetatable({}, m)
        \\local function f0G() return a < b end
        \\local function f1(i, x) return x - x end
        \\local function f2(i, x) f0G() return i - x end
        \\local co = coroutine.wrap(function()
        \\  local s, w = 0, 1.5
        \\  for i = 1, 200 do
        \\    w = pc(f2, i, s) % 1000
        \\    s = (s + f1(i, s) * f1(i, w)) % 100003
        \\  end
        \\  return s
        \\end)
        \\print(co())
    ;
    try expectProgram(src_18516, "0\n");

    // Two closures reaching different open upvalues on main's stack from a
    // coroutine loop: a non-aborting value check so any stale `rel` read in
    // ReleaseFast diverges visibly as well.
    const src_multi =
        \\local _d1, _d2, _d3, _d4, _d5, _d6, _d7, _d8, _d9, _d10, _d11, _d12
        \\local a, b, c = 10, 20, 30
        \\local function g1() return a + b end
        \\local function g2() return b + c end
        \\local function wrap(f) return f() end
        \\local co = coroutine.wrap(function()
        \\  local s = 0
        \\  for i = 1, 200 do
        \\    s = s + wrap(g1) + wrap(g2)
        \\  end
        \\  return s
        \\end)
        \\print(co())
    ;
    try expectProgram(src_multi, "16000\n");
}

test "open upvalue snapshot: native link transitions (sibling_handoff, loop_done_linked, call_head/ret_cont, framed)" {
    // 1. sibling_handoff: anchor trace takes `(i % 2) == 0`, sibling trace takes `else -> x = x + 1; h()`.
    // Entering `run(200, nil)` takes `sibling_handoff` at the branch; if the sibling's
    // `.callee_upvalue` seed reads before `x = x + 1` without declining, `h()` sees stale `x`.
    try expectProgram(
        \\local function run(n, ext)
        \\  local x = 0
        \\  local function get() return x end
        \\  local h = ext or get
        \\  local s = 0
        \\  for i = 1, n do
        \\    if (i % 2) == 0 then
        \\      s = s + i
        \\    else
        \\      x = x + 1
        \\      s = s + h()
        \\    end
        \\  end
        \\  return s, get
        \\end
        \\local _, old = run(6)
        \\for k = 1, 5 do print((run(200, old))) end
        \\for k = 1, 5 do print((run(200))) end
    ,
        "10400\n10400\n10400\n10400\n10400\n15150\n15150\n15150\n15150\n15150\n",
    );

    // 2. loop_done_linked continuation entering open-on-running-stack callee
    try expectProgram(
        \\local function run(n, ext)
        \\  local x = 0
        \\  local function get() return x end
        \\  local h = ext or get
        \\  local total = 0
        \\  for outer = 1, n do
        \\    local sub = 0
        \\    for inner = 1, 20 do
        \\      sub = sub + inner
        \\    end
        \\    x = x + 1
        \\    total = total + sub + h()
        \\  end
        \\  return total, get
        \\end
        \\local _, old = run(2)
        \\for k = 1, 5 do print((run(60, old))) end
        \\for k = 1, 5 do print((run(60))) end
    ,
        "12720\n12720\n12720\n12720\n12720\n14430\n14430\n14430\n14430\n14430\n",
    );

    // 3. call_head / ret_cont recursive helper switching from closed same-proto to open
    try expectProgram(
        \\local function step(n, ext)
        \\  local x = 0
        \\  local function get() return x end
        \\  local h = ext or get
        \\  local function rec(d, fn)
        \\    if d <= 0 then
        \\      x = x + 1
        \\      return fn()
        \\    end
        \\    return rec(d - 1, fn) + fn()
        \\  end
        \\  local s = 0
        \\  for i = 1, n do
        \\    s = s + rec(3, h)
        \\  end
        \\  return s, get
        \\end
        \\local _, old = step(2)
        \\for k = 1, 5 do print((step(90, old))) end
        \\for k = 1, 5 do print((step(90))) end
    ,
        "720\n720\n720\n720\n720\n16380\n16380\n16380\n16380\n16380\n",
    );

    // 4. framed (`pcall`) entry recording closed snapshot then seeing open cell
    try expectProgram(
        \\local function run(n, ext)
        \\  local x = 0
        \\  local function get() return x end
        \\  local h = ext or get
        \\  local s = 0
        \\  for i = 1, n do
        \\    x = x + 1
        \\    local ok, v = pcall(h)
        \\    if ok then s = s + v end
        \\  end
        \\  return s, get
        \\end
        \\local _, old = run(3)
        \\for k = 1, 5 do print((run(200, old))) end
        \\for k = 1, 5 do print((run(200))) end
    ,
        "600\n600\n600\n600\n600\n20100\n20100\n20100\n20100\n20100\n",
    );
}

test "open upvalue decline: alternating closed, open, and foreign closures bounds traces and reports SEED_MISMATCH_DECLINE" {
    // All three closures (closed, live open on the running frame, and foreign
    // open on a yielded coroutine) share ONE proto (`g` inside `run`) so
    // `guard_func` cannot separate them. Starting with `g_closed` records a
    // snapshot `.callee_upvalue` trace first; alternating in live `g` must
    // decline via `seed_mismatch_decline` rather than misreading stale state.
    const src =
        \\local function run(mode, n, h_ext)
        \\  local x = mode == 2 and 10 or (mode == 0 and 5 or 1)
        \\  local function g() return x end
        \\  if mode == 2 then
        \\    coroutine.yield(g)
        \\    return x
        \\  end
        \\  if mode == 0 then
        \\    return g
        \\  end
        \\  local h = h_ext or g
        \\  local s = 0
        \\  for i = 1, n do
        \\    x = x + 1
        \\    s = s + h()
        \\  end
        \\  return s
        \\end
        \\local co = coroutine.wrap(function() return run(2, 0, nil) end)
        \\local g_foreign = co()
        \\local g_closed = run(0, 0, nil)
        \\local acc = 0
        \\for outer = 0, 239 do
        \\  local m = outer % 3
        \\  local r = (m == 0 and run(1, 80, g_closed))
        \\         or (m == 1 and run(1, 80, nil))
        \\         or run(1, 80, g_foreign)
        \\  acc = (acc * 3 + r) % 1000000007
        \\end
        \\print(acc)
    ;
    var ref_buf: [256]u8 = undefined;
    var ref_sink = io.Writer.fixed(&ref_buf);
    try util.runCapturedTuned(testing.allocator, src, &ref_sink, false, .off, .{});

    const S = struct {
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            if (mode == .record_execute or mode == .record_execute_native) {
                try testing.expect(vm.trace.seed_mismatch_declines > 0);
                try testing.expectEqual(@as(u64, 0), vm.trace.seed_capacity_declines);
                var max_per_anchor: usize = 0;
                for (vm.trace.registry.cache.items) |t| {
                    const n = vm.trace.countTracesAt(t.code.anchor);
                    if (n > max_per_anchor) max_per_anchor = n;
                }
                try testing.expect(max_per_anchor > 0);
                try testing.expect(max_per_anchor <= vm.trace.config.max_traces_per_anchor);
            }
        }
    };
    try util.expectProgramTuned(src, ref_sink.buffered(), .{ .inspect = &S.inspect });
}

test "AbiEvict: linked_loop_done sunk stores keep ABI shadow when exit snapshots are absent" {
    // 1. Minimal SnapshotLimit shape (general-22426-min): refused=no_snapshot
    // still compiles a native linked_loop_done stub whose sunk hstore writes
    // into an ABI-evicted address register; missing exit_read clobbers ExitResult
    // and double-counts `cnt` on tier-0 replay.
    const min_src =
        \\local rec = { x = 1, y = 2.5, n = 0, c = 0 }
        \\local cnt = 0
        \\local f0m = {}
        \\f0m.__index = function(o, i)
        \\  local a = o.v
        \\  return a * 2
        \\end
        \\f0m.__lt = function(o, y)
        \\  rec.c = rec.c + 1
        \\  local i = rec.n
        \\  return i < 75
        \\end
        \\f0m.__close = function(o)
        \\end
        \\local f0, f0b = setmetatable({ v = 3 }, f0m), setmetatable({ v = 1.5 }, f0m)
        \\local f0d = { f0 }
        \\do
        \\  local s = 0
        \\  for r = 1, 200 do
        \\    for i = 1, 10 do s = s + f0d[1][i] % 1000 end
        \\    for i = 1, 10 do
        \\      if i < 1500 then
        \\        if i < 150 then end
        \\        for j = 1, 2 do
        \\          do local c <close> = f0 local d <close> = f0b end
        \\          if f0 < f0b then cnt = cnt + 1 end
        \\        end
        \\      end
        \\    end
        \\  end
        \\end
        \\print(rec.x, rec.y, rec.c, cnt)
    ;
    const S = struct {
        var max_records: u32 = 0;
        var max_slots: u32 = 0;
        fn setupRecords(vm: *Vm) anyerror!void {
            vm.trace.config.snapshot_budget.max_records = max_records;
        }
        fn setupBoth(vm: *Vm) anyerror!void {
            vm.trace.config.snapshot_budget.max_records = max_records;
            vm.trace.config.snapshot_budget.max_slots = max_slots;
        }
    };
    for (1..13) |cap| {
        S.max_records = @intCast(cap);
        try util.expectProgramTuned(min_src, "1\t2.5\t4000\t4000\n", .{ .setup = &S.setupRecords });
    }

    // 2. Live sunk hstore values evicted to ABI regs + `mod` evicting rdx:
    // without shadowing, emitAbiRestore clobbers rdx/rdi/rsi before emitLinkedLoopDoneSnapshot,
    // writing garbage (pointers/NativeResult fields) into table cells.
    const multi_hstore_src =
        \\local rec = { c = 0, n = 0, f1 = 0, f2 = 0, f3 = 0, f4 = 0, f5 = 0, f6 = 0, f7 = 0, f8 = 0, f9 = 0, f10 = 0, f11 = 0, f12 = 0 }
        \\local function run(rec)
        \\  local cnt = 0
        \\  for r = 1, 200 do
        \\    if r < 1000 then
        \\      for j = 1, 3 do
        \\        if j < 100 then end
        \\        local rem = (rec.n + j) % 3
        \\        if rem < 10 and rec.n < 75 then cnt = cnt + 1 end
        \\        local c0 = rec.c + 1 + (rem - rem)
        \\        local v1 = c0 + 1
        \\        local v2 = c0 + 2
        \\        local v3 = c0 + 3
        \\        local v4 = c0 + 4
        \\        local v5 = c0 + 5
        \\        local v6 = c0 + 6
        \\        local v7 = c0 + 7
        \\        local v8 = c0 + 8
        \\        local v9 = c0 + 9
        \\        local v10 = c0 + 10
        \\        local v11 = c0 + 11
        \\        local v12 = c0 + 12
        \\        rec.c = v1
        \\        rec.f1 = v1
        \\        rec.f2 = v2
        \\        rec.f3 = v3
        \\        rec.f4 = v4
        \\        rec.f5 = v5
        \\        rec.f6 = v6
        \\        rec.f7 = v7
        \\        rec.f8 = v8
        \\        rec.f9 = v9
        \\        rec.f10 = v10
        \\        rec.f11 = v11
        \\        rec.f12 = v12
        \\      end
        \\    end
        \\  end
        \\  return rec.c, rec.f1, rec.f2, rec.f3, rec.f4, rec.f5, rec.f6, rec.f7, rec.f8, rec.f9, rec.f10, rec.f11, rec.f12, cnt
        \\end
        \\print(run(rec))
    ;
    const expected_multi = "1200\t1200\t1201\t1202\t1203\t1204\t1205\t1206\t1207\t1208\t1209\t1210\t1211\t600\n";
    S.max_slots = 32;
    for (1..9) |cap| {
        S.max_records = @intCast(cap);
        try util.expectProgramTuned(multi_hstore_src, expected_multi, .{ .setup = &S.setupBoth });
    }

    // 3. Default snapshot limits (max_records=2000, max_slots=65536): enough
    // hoisted guards before the `for j = 1, 3` exhaust the default slot budget
    // so only hoisted snapshots emit (`exit_snapshots` compacts to empty).
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll(
        \\local rec = { c = 0, n = 0, f1 = 0, f2 = 0, f3 = 0, f4 = 0, f5 = 0, f6 = 0, f7 = 0, f8 = 0, f9 = 0, f10 = 0, f11 = 0, f12 = 0 }
        \\local cfg = setmetatable({}, { __add = function(t, n) return 10 end })
        \\local function run(cfg, rec)
        \\  local cnt = 0
        \\  for r = 1, 200 do
        \\    if r < 1000 then
        \\      for j = 1, 3 do
        \\        local x0 = cfg + 1
        \\
    );
    for (1..226) |k| {
        try w.print("        local x{d} = x{d} + 1\n", .{ k, k - 1 });
    }
    try w.writeAll("        local y = x0\n");
    for (0..290) |_| {
        try w.writeAll("        y = y + 1\n");
    }
    try w.writeAll("        if j < 0 then\n          cnt = cnt + y\n");
    for (0..226) |k| {
        if (k % 30 == 0) try w.writeAll("          cnt = cnt");
        try w.print(" + x{d}", .{k});
        if (k % 30 == 29 or k == 225) try w.writeAll("\n");
    }
    try w.writeAll(
        \\        end
        \\        local rem = (rec.n + j) % 3
        \\        if rem < 10 and rec.n < 75 then cnt = cnt + 1 end
        \\        local c0 = rec.c + 1 + (rem - rem)
        \\        local v1 = c0 + 1
        \\        local v2 = c0 + 2
        \\        local v3 = c0 + 3
        \\        local v4 = c0 + 4
        \\        local v5 = c0 + 5
        \\        local v6 = c0 + 6
        \\        local v7 = c0 + 7
        \\        local v8 = c0 + 8
        \\        local v9 = c0 + 9
        \\        local v10 = c0 + 10
        \\        local v11 = c0 + 11
        \\        local v12 = c0 + 12
        \\        rec.c = v1
        \\        rec.f1 = v1
        \\        rec.f2 = v2
        \\        rec.f3 = v3
        \\        rec.f4 = v4
        \\        rec.f5 = v5
        \\        rec.f6 = v6
        \\        rec.f7 = v7
        \\        rec.f8 = v8
        \\        rec.f9 = v9
        \\        rec.f10 = v10
        \\        rec.f11 = v11
        \\        rec.f12 = v12
        \\      end
        \\    end
        \\  end
        \\  return rec.c, rec.f1, rec.f2, rec.f3, rec.f4, rec.f5, rec.f6, rec.f7, rec.f8, rec.f9, rec.f10, rec.f11, rec.f12, cnt
        \\end
        \\print(run(cfg, rec))
        \\
    );
    try w.writeByte(0);
    const written = aw.written();
    const default_src: [:0]const u8 = written[0 .. written.len - 1 :0];
    try util.expectProgramTuned(default_src, expected_multi, .{});
}

test "row_view: whole-row grid reads never leak raw row_view in tier-1a or tier-1b" {
    // 1. Exact f1.lua repro: pool of 400 inflated grids so each iteration visits
    // an un-deflated `.grid` table even past hotloop.
    try expectProgram(
        \\local gs = {}
        \\for i = 1, 400 do
        \\  gs[i] = { { 1, 2, 3 }, { 4, i, 6 }, { 7, 8, 9 } }
        \\  gs[i][1][2] = i
        \\end
        \\local last
        \\for i = 1, 400 do
        \\  local g = gs[i]
        \\  last = g[2]
        \\end
        \\local r = gs[400][2]
        \\last[2] = 77
        \\print(r[2], last[2])
        \\r[2] = 5
        \\print(last[2], gs[400][2][2])
    , "77\t77\n5\t5\n");

    // 2. `.precise` loop body (`inline_effects == true`): before the fix, this
    // leaked a raw `row_view` even under `--trace --jit-native` because native
    // bailed and tier-1a executed the UB-tainted trace.
    try expectProgram(
        \\local gs = {}
        \\for i = 1, 400 do
        \\  gs[i] = { { 1, 2, 3 }, { 4, i, 6 }, { 7, 8, 9 } }
        \\  gs[i][1][2] = i
        \\end
        \\local last, sink = nil, {}
        \\for i = 1, 400 do
        \\  local g = gs[i]
        \\  local tmp = { i }
        \\  sink[1] = tmp
        \\  last = g[2]
        \\end
        \\local r = gs[400][2]
        \\last[2] = 77
        \\print(r[2], last[2])
        \\r[2] = 5
        \\print(last[2], gs[400][2][2])
    , "77\t77\n5\t5\n");

    // 3. Writes through both handles, #, ==, and setmetatable on both row and parent.
    try expectProgram(
        \\local gs = {}
        \\for i = 1, 200 do
        \\  gs[i] = { { 1, 2, 3 }, { 4, i, 6 } }
        \\  gs[i][1][2] = i
        \\end
        \\local rows = {}
        \\for i = 1, 200 do
        \\  local g = gs[i]
        \\  rows[i] = g[2]
        \\end
        \\local rsum, gsum, eq = 0, 0, 0
        \\for i = 1, 200 do
        \\  local g = gs[i]
        \\  local row = rows[i]
        \\  if row == g[2] then eq = eq + 1 end
        \\  rsum = rsum + #row
        \\  gsum = gsum + #g
        \\  row[2] = row[2] + 10
        \\  g[2][3] = g[2][3] + i
        \\end
        \\local mt_row = { __index = function(_, k) return k * 100 end }
        \\local mt_outer = { __index = function(_, k) return k * 1000 end }
        \\setmetatable(rows[190], mt_row)
        \\setmetatable(gs[190], mt_outer)
        \\local a = gs[190]
        \\print(rows[190] == a[2], #rows[190], #a, eq, rsum, gsum, a[2][2], a[2][3], a[2][9], a[9])
    , "true\t3\t2\t200\t600\t400\t200\t196\t900\t9000\n");

    // 4. Mixed plain + grid tables on absent reads, hash reads, rawget, present reads,
    // and `{ __index = grid }` fused `get_index2` hops (`observedIndex`).
    try expectProgram(
        \\local function probe(t, k, rk)
        \\  local miss_i = t[9]
        \\  local miss_s = t.missing
        \\  local miss_r = rawget(t, rk)
        \\  local x = t[k]
        \\  return (x[2] or 0) + (miss_i or 1) + (miss_s or 2) + (miss_r and miss_r[2] or 3)
        \\end
        \\local plain = { { 1, 10, 3 }, { 4, 20, 6 } }
        \\local gs = {}
        \\for i = 1, 100 do
        \\  gs[i] = { { 1, 10, 3 }, { 4, 30, 6 } }
        \\  gs[i][1][2] = i
        \\end
        \\local acc = 0
        \\for i = 1, 200 do
        \\  local t = (i <= 100) and plain or gs[i - 100]
        \\  acc = acc + probe(t, 2, 10)
        \\  acc = acc + (t[2][2] == 20 and 0 or 1)
        \\end
        \\local proxies = {}
        \\for i = 1, 120 do
        \\  local g = { { 1, 2, 3 }, { 4, i, 6 } }
        \\  g[1][2] = i
        \\  proxies[i] = setmetatable({}, { __index = g })
        \\end
        \\local ps = 0
        \\for i = 1, 120 do
        \\  ps = ps + proxies[i][2][2]
        \\end
        \\print(acc, #gs[100], gs[100][2][2], ps)
    , "6300\t2\t30\t7260\n");
}

test "row_view: irinterp guard_lane and aload reject GRID_LANE instead of exposing row_view" {
    const gpa = testing.allocator;
    var heap = gc.Heap.init(gpa);
    defer heap.deinit();

    const outer = try heap.newTable();
    for (0..2) |ri| {
        const row = try heap.newTable();
        try row.set(gpa, Value.int(1), Value.int(@intCast(ri + 10)));
        try row.set(gpa, Value.int(2), Value.int(@intCast(ri + 20)));
        try outer.set(gpa, Value.int(@intCast(ri + 1)), Value.heap(&row.header));
    }
    try testing.expect(heap.inflateToGrid(outer));
    try testing.expect(outer.array.isGrid());

    const TraceCode = @import("trace_code.zig").TraceCode;
    const grid_lane = trace_ir.GRID_LANE;

    // 0. Default guard_table (aux = 0) must reject a `.grid` table so ops
    // whose tier-0 counterpart calls deflateGrid cannot skip deflation.
    var gt_consts = [_]Value{};
    var gt_instrs = [_]trace_ir.IrInstr{
        .{ .op = .slot_load, .aux = 0, .ty = .heap },
        .{ .op = .guard_table, .a = 0 },
        .{ .op = .loop },
    };
    const t_gt = TraceCode{
        .anchor = undefined,
        .instrs = &gt_instrs,
        .consts = &gt_consts,
        .entry_slots = &.{},
        .entry_guards = &.{},
    };
    var regs_gt = [_]Value{Value.heap(&outer.header)};
    var vals_gt: [gt_instrs.len]Value = undefined;
    const r_gt = irinterp.executeValuesCtx(.{ .heap = &heap }, &t_gt, &regs_gt, &vals_gt);
    try testing.expectEqual(@as(usize, 0), r_gt.completed);
    try testing.expectEqual(@as(u32, 1), r_gt.exit_instr);

    // 1. guard_lane(GRID_LANE) must fail-closed with a guard exit even when
    // guard_table carries GUARD_TABLE_ALLOW_GRID.
    var gl_consts = [_]Value{};
    var gl_instrs = [_]trace_ir.IrInstr{
        .{ .op = .slot_load, .aux = 0, .ty = .heap },
        .{ .op = .guard_table, .a = 0, .aux = trace_ir.GUARD_TABLE_ALLOW_GRID },
        .{ .op = .guard_lane, .a = 0, .aux = grid_lane },
        .{ .op = .loop },
    };
    const t_gl = TraceCode{
        .anchor = undefined,
        .instrs = &gl_instrs,
        .consts = &gl_consts,
        .entry_slots = &.{},
        .entry_guards = &.{},
    };
    var regs_gl = [_]Value{Value.heap(&outer.header)};
    var vals_gl: [gl_instrs.len]Value = undefined;
    const r_gl = irinterp.executeValuesCtx(.{ .heap = &heap }, &t_gl, &regs_gl, &vals_gl);
    try testing.expectEqual(@as(usize, 0), r_gl.completed);
    try testing.expectEqual(@as(u32, 2), r_gl.exit_instr);

    // 2. aload(GRID_LANE) must fail-closed with a guard exit instead of returning row_view.
    var al_consts = [_]Value{Value.int(1)};
    var al_instrs = [_]trace_ir.IrInstr{
        .{ .op = .slot_load, .aux = 0, .ty = .heap },
        .{ .op = .konst, .aux = 0, .ty = .int },
        .{ .op = .aref, .a = 0, .b = 1, .aux = grid_lane },
        .{ .op = .aload, .a = 2, .aux = grid_lane, .ty = .heap },
        .{ .op = .loop },
    };
    const t_al = TraceCode{
        .anchor = undefined,
        .instrs = &al_instrs,
        .consts = &al_consts,
        .entry_slots = &.{},
        .entry_guards = &.{},
    };
    var regs_al = [_]Value{Value.heap(&outer.header)};
    var vals_al: [al_instrs.len]Value = undefined;
    const r_al = irinterp.executeValuesCtx(.{ .heap = &heap }, &t_al, &regs_al, &vals_al);
    try testing.expectEqual(@as(usize, 0), r_al.completed);
    try testing.expectEqual(@as(u32, 3), r_al.exit_instr);
}

fn expectModesMatchTier0(source: [:0]const u8) !void {
    var base_buf: [256]u8 = undefined;
    var base_sink = io.Writer.fixed(&base_buf);
    try util.runCapturedTuned(testing.allocator, source, &base_sink, false, .off, .{});
    const expected = base_sink.buffered();
    try testing.expect(expected.len > 0);
    try expectProgram(source, expected);
}

test "grid_deflate: absent reads, rawget, ipairs EOF, and pure grid ops match tier-0 object ids" {
    // 1. Exact absent-get-skips-grid-deflate repro: plain[1..80] then grid[81],
    // absent string field read must side-exit and deflate g so tostring({}) id matches tier 0.
    try expectModesMatchTier0(
        \\local g = {}
        \\for i = 1, 4 do g[i] = { 1, 2, 3, 4 } end
        \\for i = 1, 4 do for j = 1, 4 do g[i][j] = i * j end end
        \\local plain, xs = {}, {}
        \\for i = 1, 80 do xs[i] = plain end
        \\xs[81] = g
        \\local n = 0
        \\for i = 1, 81 do
        \\  if xs[i].missing == nil then n = n + 1 end
        \\end
        \\print(n, tostring({}))
    );

    // 2. Absent numeric read (indexResolve) and rawget absent string/numeric reads.
    try expectModesMatchTier0(
        \\local function make_grid()
        \\  local g = {}
        \\  for i = 1, 4 do g[i] = { 1, 2, 3, 4 } end
        \\  for i = 1, 4 do for j = 1, 4 do g[i][j] = i + j end end
        \\  return g
        \\end
        \\local plain = {}
        \\local xs1, xs2, xs3 = {}, {}, {}
        \\for i = 1, 80 do
        \\  xs1[i] = plain
        \\  xs2[i] = plain
        \\  xs3[i] = plain
        \\end
        \\xs1[81] = make_grid()
        \\xs2[81] = make_grid()
        \\xs3[81] = make_grid()
        \\local n1, n2, n3 = 0, 0, 0
        \\for i = 1, 81 do
        \\  if xs1[i][9] == nil then n1 = n1 + 1 end
        \\end
        \\for i = 1, 81 do
        \\  if rawget(xs2[i], "missing") == nil then n2 = n2 + 1 end
        \\end
        \\for i = 1, 81 do
        \\  if rawget(xs3[i], 9) == nil then n3 = n3 + 1 end
        \\end
        \\print(n1, n2, n3, tostring({}))
    );

    // 3. Direct ipairs_iter EOF on mixed empty plain tables + grid: nInextN
    // calls iterableArg which deflates the grid; trace EOF must side-exit.
    try expectModesMatchTier0(
        \\local g = {}
        \\for i = 1, 4 do g[i] = { 1, 2, 3, 4 } end
        \\for i = 1, 4 do for j = 1, 4 do g[i][j] = i * j end end
        \\local plain, xs = {}, {}
        \\for i = 1, 80 do xs[i] = plain end
        \\xs[81] = g
        \\local it = ipairs(plain)
        \\local n = 0
        \\for i = 1, 81 do
        \\  if it(xs[i], 9) == nil then n = n + 1 end
        \\end
        \\print(n, tostring({}))
    );

    // 4. Grid-preserving pure ops (#, rawlen, type, getmetatable, rawequal, ==,
    // loading/storing a grid reference, fused g[i][j]) must NOT deflate the grid
    // and must keep identical object ids across all modes.
    try expectModesMatchTier0(
        \\local g = {}
        \\for i = 1, 4 do g[i] = { 1, 2, 3, 4 } end
        \\for i = 1, 4 do for j = 1, 4 do g[i][j] = i * j end end
        \\local xs = {}
        \\for i = 1, 100 do xs[i] = g end
        \\local s = 0
        \\for i = 1, 100 do
        \\  local t = xs[i]
        \\  s = s + #t + rawlen(t) + t[2][3]
        \\  if type(t) == "table" and getmetatable(t) == nil and rawequal(t, g) and t == g then
        \\    s = s + 1
        \\  end
        \\end
        \\print(s, tostring({}))
    );
}

test "JIT: string.encode in loop-carried string slot does not confuse Table as String" {
    try util.expectProgram(
        \\local function g(x)
        \\  local s, acc = x, 0
        \\  for i = 1, 2 do
        \\    acc = acc + #s
        \\    s = string.encode("abcdefgh")
        \\  end
        \\  return acc
        \\end
        \\local tot = 0
        \\for k = 1, 200 do tot = tot + g("hi") end
        \\print(tot)
    , "2000\n");

    try util.expectProgram(
        \\local function roundtrip(x)
        \\  local cur, acc = x, 0
        \\  for i = 1, 4 do
        \\    acc = acc + #cur
        \\    if type(cur) == "string" then
        \\      cur = string.encode(cur)
        \\    else
        \\      cur = string.decode(cur)
        \\    end
        \\  end
        \\  return acc
        \\end
        \\local tot = 0
        \\for k = 1, 150 do tot = tot + roundtrip("hello") end
        \\print(tot)
    , "3000\n");
}

test "JIT: loop-carried callee closures read upvalues per iteration (callee_upvalue, upvalue_slot_alias, upvalue_cell)" {
    // 1. Carried callee with read-only closed upvalue (.callee_upvalue):
    // must match tier 0 on both tiers AND stay traced via uvload.
    const carried_ro_src =
        \\local function make_adder(k)
        \\  return function(x) return x + k end
        \\end
        \\local f, g = make_adder(1), make_adder(100)
        \\local s = 0
        \\for i = 1, 100 do
        \\  s = s + f(i)
        \\  f, g = g, f
        \\end
        \\print(s)
    ;
    try util.expectProgram(carried_ro_src, "10100\n");
    {
        const gpa = testing.allocator;
        const parser = @import("parser.zig");
        const diag = @import("diag.zig");
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, carried_ro_src, &diags);
        defer tree.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.optimize = true;
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, carried_ro_src, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        _ = try vm.run(chunk.proto);
        try testing.expectEqualStrings("10100\n", sink.buffered());
        try testing.expect(vm.trace.carried_callee_memo.count() >= 1);
        var saw_uvload = false;
        for (vm.trace.registry.cache.items) |t| {
            for (t.code.instrs) |ins| {
                if (ins.op == .uvload) saw_uvload = true;
            }
        }
        try testing.expect(saw_uvload);
    }

    // 2. Carried callee with open upvalue aliasing anchor vs outer activation (.upvalue_slot_alias).
    try util.expectProgram(
        \\local function run(other)
        \\  local a = 10
        \\  local function read() return a end
        \\  if other == nil then return run(read) end
        \\  local f, g = read, other
        \\  local s = 0
        \\  for i = 1, 100 do
        \\    s = s + f()
        \\    a = i
        \\    f, g = g, f
        \\  end
        \\  return s
        \\end
        \\print(run(nil))
    , "2960\n");

    // 2b. Two carried closures BOTH aliasing the same anchor slot stay traced via guard_uvslot.
    const both_alias_src =
        \\local a = 1
        \\local function r1() return a + 1 end
        \\local function r2() return a + 1 end
        \\local f, g = r1, r2
        \\local s = 0
        \\for i = 1, 120 do
        \\  a = i
        \\  s = s + f()
        \\  f, g = g, f
        \\end
        \\print(s)
    ;
    try util.expectProgram(both_alias_src, "7380\n");

    // 3. Carried callee mutating a closed upvalue cell (.upvalue_cell).
    try util.expectProgram(
        \\local function make_ctr()
        \\  local c = 0
        \\  return function() c = c + 1; return c end
        \\end
        \\local f, g = make_ctr(), make_ctr()
        \\for i = 1, 250 do
        \\  f()
        \\  f, g = g, f
        \\end
        \\print(f(), g())
    , "126\t126\n");

    // 4. Transitive nested closure chain (carried f -> upvalue inner -> upvalue k).
    try util.expectProgram(
        \\local function make_nested(k)
        \\  local function inner(x) return x + k end
        \\  return function(x) return inner(x) end
        \\end
        \\local f, g = make_nested(3), make_nested(50)
        \\local s = 0
        \\for i = 1, 120 do
        \\  s = s + f(i)
        \\  f, g = g, f
        \\end
        \\print(s)
    , "10440\n");

    // 5. Callback reassigned via inlined return, plus an invariant sibling callee
    // in the same loop (invariant keeps its entry seed; carried routes via uvload).
    try util.expectProgram(
        \\local function make_inv(k) return function() return k end end
        \\local function make_step(k)
        \\  local nxt
        \\  local function fn(x) return x + k, nxt end
        \\  return fn, function(p) nxt = p end
        \\end
        \\local inv = make_inv(5)
        \\local fa, set_a = make_step(1)
        \\local fb, set_b = make_step(20)
        \\set_a(fb)
        \\set_b(fa)
        \\local s = 0
        \\for i = 1, 120 do
        \\  local v
        \\  v, fa = fa(i)
        \\  s = s + v + inv()
        \\end
        \\print(s)
    , "9120\n");
}

test "JIT: tset_run matches tier-0 array lanes, frozen bit, grid inflation, and keyframe bytes across all constructor shapes" {
    const ktu = @import("keyframeser_testutil.zig");
    const gpa = testing.allocator;

    const cases = [_][:0]const u8{
        // 1. Deopt between new_table and set_list (former TnewHint grid-inflation divergence):
        //    on the failing iteration tier 0 finishes set_list on a fresh cap==0 table.
        \\local flag = {}
        \\for i = 1, 100 do flag[i] = 1 end
        \\flag[80] = 1.5
        \\local function make(n)
        \\  local out = {}
        \\  for i = 1, n do
        \\    local a = flag[i]
        \\    out[i] = { a, 2 }
        \\  end
        \\  return out
        \\end
        \\local m = make(100)
        \\m[1][1] = 9
        \\print(m[1][1], m[80][2], tostring({}))
        ,
        // 2. Varying integer widths inside one traced loop (u8, i8, i16, i32, i64):
        //    each table's lane and frozen bit must depend only on its own runtime values.
        \\local vals = { 1, 200, -5, 1000, 100000, 5000000000 }
        \\res = {}
        \\for i = 1, 180 do
        \\  local v = vals[(i % 6) + 1]
        \\  res[i] = { v, v + 1, v + 2 }
        \\end
        \\print(res[1][1], res[6][3], tostring({}))
        ,
        // 3. Mixed types, nil holes, float widening, closures/natives:
        //    {1, "a"} starts narrow (frozen=true, lane=.value), {"a", 1} starts .value (frozen=false).
        \\local function f1() return 1 end
        \\local vals = { 1, "a", 1.5, f1, math.abs, nil }
        \\res = {}
        \\for i = 1, 150 do
        \\  local a = vals[(i % 6) + 1]
        \\  local b = vals[((i + 2) % 6) + 1]
        \\  res[i] = { a, b, i }
        \\end
        \\print(#res, res[1][3], tostring({}))
        ,
        // 4. Full 64-element set_list batch (gc.stage_max == bytecode.set_list_batch):
        \\res = {}
        \\for i = 1, 80 do
        \\  res[i] = {
        \\    i, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
        \\    17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32,
        \\    33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48,
        \\    49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 64,
        \\  }
        \\end
        \\print(#res[80], res[80][1], res[80][64], tostring({}))
        ,
    };

    const runOne = struct {
        fn call(alloc: std.mem.Allocator, src: [:0]const u8, mode: TraceMode) !struct { out: []u8, snap: []u8, entries: u64 } {
            const parser = @import("parser.zig");
            const diag = @import("diag.zig");
            const keyframeser = @import("keyframeser.zig");
            var diags = diag.Diagnostics.init(alloc);
            defer diags.deinit();
            var tree = try parser.parse(alloc, src, &diags);
            defer tree.deinit();
            var vm = try Vm.init(alloc);
            defer vm.deinit();
            var buf: [4096]u8 = undefined;
            var sink = io.Writer.fixed(&buf);
            vm.out = &sink;
            configTraceMode(&vm, mode);
            vm.trace.config.hotloop = 8;
            vm.trace.config.hotguard = 2;
            var chunk = try compiler.compile(alloc, vm.heap, src, tree.root, &diags);
            defer chunk.deinit();
            try testing.expect(!diags.hasErrors());
            _ = try vm.run(chunk.proto);
            return .{
                .out = try alloc.dupe(u8, sink.buffered()),
                .snap = try keyframeser.encodeSnapshot(alloc, &vm),
                .entries = vm.trace.entries,
            };
        }
    }.call;

    const modes = [_]TraceMode{ .record_execute, .record_execute_noopt, .record_execute_native };
    for (cases) |src| {
        const ref = try runOne(gpa, src, .off);
        defer gpa.free(ref.out);
        defer gpa.free(ref.snap);
        for (modes) |mode| {
            const got = try runOne(gpa, src, mode);
            defer gpa.free(got.out);
            defer gpa.free(got.snap);
            try testing.expectEqualStrings(ref.out, got.out);
            try testing.expect(got.entries > 0);
            try ktu.expectSameStateAcrossTiers(ref.snap, got.snap);
        }
    }
}

test "JIT: fresh-table alias freeze and setmetatable preserve guards and match tier 0 (including keyframes)" {
    const ktu = @import("keyframeser_testutil.zig");
    const gpa = testing.allocator;

    const cases = [_][:0]const u8{
        // 1. tnew escaped into bucket, frozen via alias, then t[1] = 99 (pcall outside loop):
        \\local b = { {} }
        \\local k = {}
        \\for i = 1, 200 do k[i] = 1 end
        \\k[120] = 2
        \\local last = 0
        \\local ok, err = pcall(function()
        \\  for i = 1, 200 do
        \\    local t = { i }
        \\    b[2] = t
        \\    local u = b[k[i]]
        \\    table.freeze(u)
        \\    t[1] = 99
        \\    last = i
        \\    b[1] = {}
        \\  end
        \\end)
        \\print(ok, last, tostring({}))
        ,
        // 2. tnew escaped into bucket, setmetatable(__newindex) via alias, then t[1] = 99:
        \\local b = { {} }
        \\local k = {}
        \\for i = 1, 200 do k[i] = 1 end
        \\k[120] = 2
        \\local hits = 0
        \\local mt = { __newindex = function(t, key, v) hits = hits + 1 rawset(t, key, v + 10) end }
        \\local sum = 0
        \\for i = 1, 200 do
        \\  local t = {}
        \\  b[2] = t
        \\  local u = b[k[i]]
        \\  setmetatable(u, mt)
        \\  t[1] = 99
        \\  sum = sum + (t[1] or 0)
        \\  b[1] = {}
        \\end
        \\print(hits, sum, tostring({}))
        ,
        // 3. tclone escaped into bucket, frozen via alias, then rawset(t, 1, 99):
        \\local src = { 10, 20 }
        \\local b = { {} }
        \\local k = {}
        \\for i = 1, 200 do k[i] = 1 end
        \\k[120] = 2
        \\local last = 0
        \\local ok = pcall(function()
        \\  for i = 1, 200 do
        \\    local t = table.clone(src)
        \\    b[2] = t
        \\    local u = b[k[i]]
        \\    table.freeze(u)
        \\    rawset(t, 1, 99)
        \\    last = i
        \\    b[1] = {}
        \\  end
        \\end)
        \\print(ok, last, tostring({}))
        ,
        // 4. tclone escaped into bucket, setmetatable(__newindex) via alias, then t.x = 7:
        \\local src = { 10, 20 }
        \\local b = { {} }
        \\local k = {}
        \\for i = 1, 200 do k[i] = 1 end
        \\k[120] = 2
        \\local hits, sum = 0, 0
        \\local mt = { __newindex = function(t, key, v) hits = hits + 1 rawset(t, key, v + 5) end }
        \\for i = 1, 200 do
        \\  local t = table.clone(src)
        \\  b[2] = t
        \\  local u = b[k[i]]
        \\  setmetatable(u, mt)
        \\  t.x = 7
        \\  sum = sum + t.x
        \\  b[1] = {}
        \\end
        \\print(hits, sum, tostring({}))
        ,
        // 5. A byte buffer is not a table. A late alias reaching table.freeze
        // must still fail at that call, after the same allocation and writes.
        \\local b = { {} }
        \\local k = {}
        \\for i = 1, 200 do k[i] = 1 end
        \\k[120] = 2
        \\local last = 0
        \\local ok = pcall(function()
        \\  for i = 1, 200 do
        \\    local t = string.encode("abc")
        \\    b[2] = t
        \\    local u = b[k[i]]
        \\    table.freeze(u)
        \\    t[1] = 99
        \\    last = i
        \\    b[1] = {}
        \\  end
        \\end)
        \\print(ok, last, b[2][1], tostring({}))
        ,
        // 6. tnew escaped via nested constructor ({ {}, t } -> sfmt_arg + tset_run) and frozen via alias:
        \\local k = {}
        \\for i = 1, 200 do k[i] = 1 end
        \\k[120] = 2
        \\local last = 0
        \\local ok = pcall(function()
        \\  for i = 1, 200 do
        \\    local t = { i }
        \\    local pair = { {}, t }
        \\    local u = pair[k[i]]
        \\    table.freeze(u)
        \\    t[1] = 99
        \\    last = i
        \\  end
        \\end)
        \\print(ok, last, tostring({}))
        ,
        // 7. Back-edge carried table frozen via alias on a late iteration:
        \\local prev = { 1 }
        \\local b = { {} }
        \\local k = {}
        \\for i = 1, 200 do k[i] = 1 end
        \\k[120] = 2
        \\local last = 0
        \\local ok = pcall(function()
        \\  for i = 1, 200 do
        \\    b[2] = prev
        \\    local u = b[k[i]]
        \\    table.freeze(u)
        \\    prev[1] = i
        \\    prev = { i }
        \\    last = i
        \\    b[1] = {}
        \\  end
        \\end)
        \\print(ok, last, prev[1], tostring({}))
        ,
        // 8. Table library mutators (insert, remove, sort) after alias freeze on fresh table:
        \\local function run_op(which)
        \\  local b = { {} }
        \\  local k = {}
        \\  for i = 1, 200 do k[i] = 1 end
        \\  k[120] = 2
        \\  local last = 0
        \\  local ok = pcall(function()
        \\    for i = 1, 200 do
        \\      local t = { 3, 1, 2 }
        \\      b[2] = t
        \\      local u = b[k[i]]
        \\      table.freeze(u)
        \\      if which == 1 then table.insert(t, 4)
        \\      elseif which == 2 then table.remove(t)
        \\      else table.sort(t) end
        \\      last = i
        \\      b[1] = {}
        \\    end
        \\  end)
        \\  return ok, last
        \\end
        \\local ok1, l1 = run_op(1)
        \\local ok2, l2 = run_op(2)
        \\local ok3, l3 = run_op(3)
        \\print(ok1, l1, ok2, l2, ok3, l3, tostring({}))
        ,
    };

    const runOne = struct {
        fn call(alloc: std.mem.Allocator, src: [:0]const u8, mode: TraceMode) !struct { out: []u8, snap: []u8 } {
            const parser = @import("parser.zig");
            const diag = @import("diag.zig");
            const keyframeser = @import("keyframeser.zig");
            var diags = diag.Diagnostics.init(alloc);
            defer diags.deinit();
            var tree = try parser.parse(alloc, src, &diags);
            defer tree.deinit();
            var vm = try Vm.init(alloc);
            defer vm.deinit();
            var buf: [4096]u8 = undefined;
            var sink = io.Writer.fixed(&buf);
            vm.out = &sink;
            configTraceMode(&vm, mode);
            vm.trace.config.hotloop = 8;
            vm.trace.config.hotguard = 2;
            var chunk = try compiler.compile(alloc, vm.heap, src, tree.root, &diags);
            defer chunk.deinit();
            try testing.expect(!diags.hasErrors());
            _ = try vm.run(chunk.proto);
            return .{
                .out = try alloc.dupe(u8, sink.buffered()),
                .snap = try keyframeser.encodeSnapshot(alloc, &vm),
            };
        }
    }.call;

    const modes = [_]TraceMode{ .record_execute_noopt, .record_execute, .record_execute_native };
    for (cases) |src| {
        const ref = try runOne(gpa, src, .off);
        defer gpa.free(ref.out);
        defer gpa.free(ref.snap);
        for (modes) |mode| {
            if (mode == .record_execute_native and comptime !@import("nativegen.zig").is_x64_linux) continue;
            const got = try runOne(gpa, src, mode);
            defer gpa.free(got.out);
            defer gpa.free(got.snap);
            try testing.expectEqualStrings(ref.out, got.out);
            try ktu.expectSameStateAcrossTiers(ref.snap, got.snap);
        }
    }
}

test "doc 94 §3: encode and decode literals record and consume the current bytes across tiers" {
    const source: [:0]const u8 =
        \\local encode, decode, cp = string.encode, string.decode, string.codepoint
        \\local total = 0
        \\for i = 1, 120 do
        \\  local b = encode("é")
        \\  local implicit = decode(b)
        \\  local strict = decode(b, "strict")
        \\  local defaulted = decode(b, nil)
        \\  b[1] = 65
        \\  local replaced = decode(b, "replace")
        \\  total = total + cp(implicit) + cp(strict) + cp(defaulted) + cp(replaced, 2)
        \\end
        \\print(total)
    ;
    const Check = struct {
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            if (mode == .off or mode == .record_only or vm.heap.gc_stress) return;
            if (mode == .record_execute_native and comptime !@import("nativegen.zig").is_x64_linux) return;
            for (vm.trace.registry.cache.items) |ct| {
                if (!ct.code.inline_effects or ct.hit_count == 0) continue;
                var encodes: usize = 0;
                var strict: usize = 0;
                var replace: usize = 0;
                for (ct.code.instrs) |ins| switch (ins.op) {
                    .sencode => encodes += 1,
                    .sdecode => if (ins.aux == 1) {
                        replace += 1;
                    } else {
                        strict += 1;
                    },
                    else => {},
                };
                if (encodes == 0 or strict != 3 or replace != 1) continue;
                try testing.expectEqual(@as(u32, 5), ct.code.alloc_bound);
                if (mode == .record_execute_native) try testing.expect(vm.trace.native_entries > 0);
                return;
            }
            return error.CodecTraceNotExecuted;
        }
    };
    try util.expectProgramTuned(source, "7947840\n", .{ .inspect = Check.inspect });
}

test "doc 94 §3: a late invalid UTF-8 decode resumes after the committed encode and byte store" {
    const source: [:0]const u8 =
        \\local encode, decode, cp = string.encode, string.decode, string.codepoint
        \\local function work()
        \\  local total = 0
        \\  for i = 1, 140 do
        \\    local b = encode("a")
        \\    b[1] = i
        \\    local s = decode(b)
        \\    total = total + cp(s)
        \\  end
        \\  print(total)
        \\end
        \\local ok, err = pcall(work)
        \\local at = string.find(err, "invalid UTF-8 in bytes", 1, true)
        \\print(ok, at ~= nil)
    ;
    const Result = struct { next_id: u32, object_count: usize, collections: u64 };
    const Run = struct {
        fn run(mode: TraceMode) !Result {
            const gpa = testing.allocator;
            var vm = try Vm.init(gpa);
            defer vm.deinit();
            configTraceMode(&vm, mode);
            var out: [64]u8 = undefined;
            var sink = io.Writer.fixed(&out);
            vm.out = &sink;
            try util.compileRun(gpa, &vm, source);
            try testing.expectEqualStrings("false\ttrue\n", sink.buffered());
            if (mode != .off) {
                var saw_decode_exit = false;
                for (vm.trace.registry.cache.items) |ct| {
                    const at = vm.trace.last_exit_instr;
                    if (ct.hit_count == 0 or at >= ct.code.instrs.len) continue;
                    if (ct.code.instrs[at].op == .sdecode) saw_decode_exit = true;
                }
                try testing.expect(saw_decode_exit);
                try testing.expect(vm.trace.precise_resumes > 0);
                if (mode == .record_execute_native) try testing.expect(vm.trace.native_entries > 0);
            }
            return .{ .next_id = vm.heap.next_obj_id, .object_count = vm.heap.object_count, .collections = vm.heap.collections };
        }
    };
    const tier0 = try Run.run(.off);
    try testing.expectEqual(tier0, try Run.run(.record_execute));
    if (comptime @import("nativegen.zig").is_x64_linux) try testing.expectEqual(tier0, try Run.run(.record_execute_native));
}

test "JIT: clean fresh-table loop elides all redundant guard_table ops via tropt.elideTableGuards" {
    const src: [:0]const u8 =
        \\local sum = 0
        \\for i = 1, 150 do
        \\  local t = { i, i + 1, i + 2 }
        \\  t[4] = i + 3
        \\  sum = sum + t[1] + t[4]
        \\end
        \\print(sum)
    ;
    try util.expectProgramTuned(src ++ "\n", "23100\n", .{ .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) anyerror!void {
            if (mode != .record_execute and mode != .record_execute_native) return;
            if (vm.heap.gc_stress) return;
            var saw_tnew = false;
            for (vm.trace.registry.cache.items) |ct| {
                if (!ct.code.inline_effects) continue;
                for (ct.code.instrs) |ins| {
                    if (ins.op == .tnew) saw_tnew = true;
                    if (ins.op == .guard_table) {
                        const target_op = ct.code.instrs[ins.a].op;
                        try testing.expect(!trace_ir.opSpec(target_op).fresh_table);
                    }
                }
            }
            try testing.expect(saw_tnew);
        }
    }.inspect });
}

test "sibling_handoff 0-progress cap-yield: 25-line hotguard=1 max_records=2 repro terminates and matches tier-0" {
    const src: [:0]const u8 =
        \\local t = { 3, 1, 4, 1, 5, 9, 2, 6, 5, 3, 5, 8 }
        \\local p = {} for i = 1, 32 do p[i] = (i % 3 == 0) end
        \\local h = { a = 1, b = 2, c = 3, m = 0 }
        \\local x, c, f = 0, 0, 0.0
        \\local function g(r, x0)
        \\  local lx = x0
        \\  for i = 1, 5 do
        \\    if (i + r) % 2 == 0 then lx = lx + t[(i % 12) + 1] else lx = lx + 1 end
        \\    if i % 2 == 0 then lx = lx + t[(i % 12) + 1] else lx = lx + 2 end
        \\    p[i] = not p[i]
        \\  end
        \\  return lx
        \\end
        \\for r = 1, 1800 do
        \\  local v = g(r, (r % 5 == 0 and x or 1))
        \\  if r > 450 and r <= 1200 then
        \\    if r % 2 == 0 then x = (x + v) % 2003 else c = (c + v) % 2003 end
        \\  elseif r > 1200 then
        \\    x = (x + v) % 2003
        \\  else
        \\    if r % 7 == 0 then x = (x + v) % 2003 end
        \\  end
        \\end
        \\local ps = 0 for i = 1, 32 do if p[i] then ps = ps + i end end
        \\print(x, c, f, h.a, h.m, ps)
        \\
    ;
    const gpa = testing.allocator;
    var buf0: [256]u8 = undefined;
    var w0 = io.Writer.fixed(&buf0);
    try util.runCapturedTuned(gpa, src, &w0, false, .off, .{});

    const S = struct {
        fn setup(vm: *Vm) !void {
            vm.trace.config.snapshot_budget.max_records = 2;
        }
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            if (mode == .record_execute_native and comptime @import("nativegen.zig").is_x64_linux) {
                try testing.expect(vm.trace.sibling_handoff_fused > 0);
            }
        }
    };
    var bufn: [256]u8 = undefined;
    var wn = io.Writer.fixed(&bufn);
    try util.runCapturedTuned(gpa, src, &wn, false, .record_execute_native, .{
        .hotloop = (trace.TraceConfig{}).hotloop,
        .hotguard = 1,
        .setup = &S.setup,
        .inspect = &S.inspect,
    });
    try testing.expectEqualStrings(w0.buffered(), wn.buffered());
}

test "sibling_handoff 0-progress cap-yield: no-committed-exits hotguard=3 repro terminates and matches tier-0" {
    const src: [:0]const u8 =
        \\local t={3,1,4,1,5,9,2,6}
        \\local p={} for i=1,30 do p[i]=i%3==0 end
        \\local x,c,f=0,0,0.0
        \\local j=1
        \\local function g(r,x0)
        \\  local x=x0
        \\  for i=1,2 do
        \\    if (i+j)%3==0 then x=x+t[i%8+1] else p[i]=not p[i] end
        \\    if i%2==0 then x=x+t[i%8+1] else x=x+1 end
        \\  end
        \\  return x
        \\end
        \\for r=1,4000 do
        \\  local v=g(r, r%4==0 and x or 1)
        \\  if r>400 then x=(x+v)%2003 end
        \\end
        \\print(x,c,f)
        \\
    ;
    const gpa = testing.allocator;
    var buf0: [256]u8 = undefined;
    var w0 = io.Writer.fixed(&buf0);
    try util.runCapturedTuned(gpa, src, &w0, false, .off, .{});

    const S = struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            if (mode == .record_execute_native and comptime @import("nativegen.zig").is_x64_linux) {
                try testing.expect(vm.trace.sibling_handoff_fused > 0);
            }
        }
    };
    var bufn: [256]u8 = undefined;
    var wn = io.Writer.fixed(&bufn);
    try util.runCapturedTuned(gpa, src, &wn, false, .record_execute_native, .{
        .hotloop = (trace.TraceConfig{}).hotloop,
        .hotguard = 3,
        .committed_exits = false,
        .inspect = &S.inspect,
    });
    try testing.expectEqualStrings(w0.buffered(), wn.buffered());
}

test "sibling_handoff 0-progress cap-yield: default-flags repro terminates and matches tier-0" {
    const gpa = testing.allocator;
    var src_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer src_buf.deinit(gpa);
    try src_buf.appendSlice(gpa,
        \\local p = {} for i = 1, 32 do p[i] = (i % 3 == 0) end
        \\local abort_b1_t0, abort_b1_t1, abort_b2 = false, false, false
        \\local inner_m = 1
        \\local function poison() return coroutine.running() end
        \\local function g(aa, bb)
        \\  local lx = 0
        \\  for i = 1, 5 do
        \\    lx = lx + 1
        \\    if aa[i] then
        \\      if abort_b1_t0 then poison() end
        \\      lx = lx + 3
        \\    else
        \\      if abort_b1_t1 then poison() end
        \\      lx = lx + 1
        \\    end
        \\    local k = 0
        \\    if bb[i] then
        \\      lx = lx + 5
        \\    else
        \\      repeat
        \\        k = k + 1
        \\        if abort_b2 then poison() end
        \\        lx = lx + 2
        \\      until k >= inner_m
        \\    end
        \\    local 
    );
    for (1..161) |i| {
        if (i > 1) try src_buf.appendSlice(gpa, ", ");
        var num_buf: [16]u8 = undefined;
        try src_buf.appendSlice(gpa, std.fmt.bufPrint(&num_buf, "v{d}", .{i}) catch unreachable);
    }
    try src_buf.appendSlice(gpa, " = ");
    for (1..161) |i| {
        if (i > 1) try src_buf.appendSlice(gpa, ", ");
        try src_buf.appendSlice(gpa, "1");
    }
    try src_buf.appendSlice(gpa, "\n");
    for (0..450) |_| {
        try src_buf.appendSlice(gpa, "    lx = lx + 1\n");
    }
    try src_buf.appendSlice(gpa, "    if lx < 0 then lx = lx");
    for (1..161) |i| {
        var num_buf: [16]u8 = undefined;
        try src_buf.appendSlice(gpa, std.fmt.bufPrint(&num_buf, " + v{d}", .{i}) catch unreachable);
    }
    try src_buf.appendSlice(gpa, " end\n    p[i] = not p[i]\n");
    try src_buf.appendSlice(gpa,
        \\  end
        \\  return lx
        \\end
        \\local x = 0
        \\local ft_a  = { false, false, false, false, false }
        \\local ft_b  = { true,  true,  true,  true,  true  }
        \\local a0_t1 = { false, false, false, true,  false }
        \\local tt_a  = { false, true,  true,  true,  true  }
        \\local a1_t0 = { false, true,  true,  true,  false }
        \\local tf_a  = { false, true,  true,  true,  true  }
        \\local tf_b  = { true,  true,  true,  true,  false }
        \\local ff_a  = { false, false, false, false, false }
        \\local ff_b  = { false, true,  true,  true,  true  }
        \\for r = 1, 20 do coroutine.running(); x = (x + g(ft_a, ft_b)) % 2003 end
        \\abort_b1_t0 = true
        \\for r = 1, 20 do coroutine.running(); x = (x + g(a0_t1, ft_b)) % 2003 end
        \\abort_b1_t0 = false
        \\for r = 1, 25 do coroutine.running(); x = (x + g(tt_a, ft_b)) % 2003 end
        \\abort_b1_t1 = true
        \\for r = 1, 25 do coroutine.running(); x = (x + g(a1_t0, ft_b)) % 2003 end
        \\abort_b1_t1 = false
        \\for r = 1, 80 do coroutine.running(); x = (x + g(a0_t1, ft_b)) % 2003 end
        \\abort_b2 = true
        \\for r = 1, 25 do coroutine.running(); x = (x + g(tf_a, tf_b)) % 2003 end
        \\abort_b2 = false
        \\for r = 1, 60 do coroutine.running(); x = (x + g(tf_a, tf_b)) % 2003 end
        \\inner_m = 300
        \\x = (x + g(ff_a, ff_b)) % 2003
        \\inner_m = 1
        \\for r = 1, 80 do coroutine.running(); x = (x + g(a0_t1, ft_b)) % 2003 end
        \\for r = 1, 500 do coroutine.running(); x = (x + g(ft_a, ft_b)) % 2003 end
        \\local arm0_a = { true,  true,  true,  true,  true  }
        \\local arm0_b = { true,  true,  true,  true,  false }
        \\for r = 1, 50 do coroutine.running(); x = (x + g(arm0_a, arm0_b)) % 2003; x = (x + g(ft_a, ft_b)) % 2003 end
        \\local hang_a = { false, false, false, false, true  }
        \\local hang_b = { true,  true,  true,  true,  false }
        \\x = (x + g(hang_a, hang_b)) % 2003
        \\print(x)
        \\
    );
    const src = try src_buf.toOwnedSliceSentinel(gpa, 0);
    defer gpa.free(src);

    var buf0: [64]u8 = undefined;
    var w0 = io.Writer.fixed(&buf0);
    try util.runCapturedTuned(gpa, src, &w0, false, .off, .{});
    try testing.expectEqualStrings("1917\n", w0.buffered());

    const S = struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            if (mode == .record_execute_native and comptime @import("nativegen.zig").is_x64_linux) {
                try testing.expect(vm.trace.sibling_handoff_fused > 0);
                try testing.expectEqual(@as(u64, 0), vm.trace.exit_side_revivals);
            }
        }
    };
    var bufn: [64]u8 = undefined;
    var wn = io.Writer.fixed(&bufn);
    try util.runCapturedTuned(gpa, src, &wn, false, .record_execute_native, .{
        .hotloop = (trace.TraceConfig{}).hotloop,
        .inspect = &S.inspect,
    });
    try testing.expectEqualStrings(w0.buffered(), wn.buffered());
}

test "tnew: recorded reservation survives optimization, duplicate keys and nil values" {
    const Check = struct {
        fn inspect(vm: *Vm, mode: TraceMode) !void {
            const Table = @import("table.zig").Table;
            const records = Table.fromHeader(vm.globals.get(try vm.heap.internValue("records")).asHeap());
            for (1..401) |i| {
                const t = Table.fromHeader(records.getInt(@intCast(i)).asHeap());
                // Five potential stores, but only three unique keys. Growing
                // from scratch would leave four slots instead of eight.
                try testing.expectEqual(@as(u32, 8), t.hash.capacity());
                try testing.expectEqual(@as(u32, 3), t.hash.count());
            }
            if (mode == .off) return;
            for (vm.trace.registry.cache.items) |ct| {
                for (ct.code.instrs) |ins| {
                    if (ins.op != .tnew or ins.aux == 0) continue;
                    try testing.expect(ct.code.inline_effects);
                    try testing.expectEqual(@as(i64, 5), ins.aux);
                    return;
                }
            }
            return error.MissingSizedAllocation;
        }
    };
    try util.expectProgramTuned(
        \\records = {}
        \\local s = 0
        \\for i = 1, 400 do
        \\  local t = {x=i, y=i, z=i, x=i+2, y=i+1, q=nil, ["a"]=nil}
        \\  records[i] = t
        \\  s = s + t.y
        \\end
        \\print(s)
    , "80600\n", .{ .inspect = Check.inspect });
}
