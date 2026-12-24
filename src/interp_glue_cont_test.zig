//! Doc 89 §6.18 G7.6–7: continuation witnesses at a glue guard's leaf.
//! `glue_probe` pairs events by activation; neither a published patch nor an
//! unrelated `.cont` at the same numeric pc is evidence of execution.

const std = @import("std");
const testing = std.testing;
const Vm = @import("interp.zig").Vm;
const io = @import("io.zig");
const trace = @import("trace.zig");
const util = @import("interp_testutil.zig");
const native = @import("nativegen.zig");
const TraceMode = util.TraceMode;

fn run(source: [:0]const u8, expected: []const u8, mode: TraceMode, opts: util.CapturedOpts) !void {
    var buffer: [128]u8 = undefined;
    var out = io.Writer.fixed(&buffer);
    try util.runCapturedTuned(testing.allocator, source, &out, false, mode, opts);
    try testing.expectEqualStrings(expected, out.buffered());
}

fn isNative(mode: TraceMode) bool {
    return native.is_x64_linux and mode == .record_execute_native;
}

fn checkPaired(site: anytype) !void {
    try testing.expect(site.native_entries <= site.entries);
    try testing.expect(site.terminals <= site.entries);
    try testing.expect(site.entries <= site.visits);
    try testing.expect(site.backedges <= site.terminals);
}

fn checkOwnRecord(vm: *Vm, site: anytype) !*trace.Trace {
    try testing.expect(site.snap != 0);
    try testing.expectEqual(1, site.pops);
    try testing.expectEqual(0, site.pushes);
    const owner = vm.trace.registry.traceById(site.owner) orelse return error.MissingGlueOwner;
    try testing.expect(owner.code.isGlue());
    try testing.expectEqual(site.snap, owner.code.instrs[site.exit].snap);
    const snap = owner.code.exit_snapshots[site.snap - 1];
    try testing.expectEqual(site.pc, snap.resume_pc);
    try testing.expectEqual(site.pops, snap.pops);
    try testing.expectEqual(site.pushes, snap.frames_len);
    const glue = owner.code.glue orelse return error.MissingGlueMetadata;
    try testing.expectEqual(site.proto, glue.pops[0].parent_proto);
    return owner;
}

fn checkReplay(site: anytype) !void {
    try testing.expectEqual(0, site.snap);
    try testing.expectEqual(0, site.pops);
    try testing.expectEqual(0, site.pushes);
}

fn expectPopsInDump(owner: *const trace.Trace, exit: u32) !void {
    var buf: [32768]u8 = undefined;
    var dump = io.Writer.fixed(&buf);
    try trace.writeTrace(&dump, owner);
    var label_buf: [32]u8 = undefined;
    const label = try std.mem.print(&label_buf, "  commit %{d:0>3} ", .{exit});
    const text = dump.buffered();
    const start = std.mem.find(u8, text, label) orelse return error.MissingGlueRecordDump;
    const tail = text[start..];
    const end = std.mem.findScalar(u8, tail, '\n') orelse tail.len;
    try testing.expect(std.mem.find(u8, tail[0..end], " pops=1") != null);
}

// Use the board programs as-is, not abbreviated copies that might choose a
// different initial arm. Zig's test run starts in the checkout root.
fn expectAlternateArm(path: []const u8, expected: []const u8, comptime leaf_pc: u32) !void {
    const source = try io.readFileZ(testing.allocator, testing.io, path);
    defer testing.allocator.free(source);
    try run(source, expected, .off, .{});
    const Inspect = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (!std.debug.runtime_safety) return;
            const commit = vm.trace.config.committed_exits;
            const pc: u32 = if (commit) leaf_pc else 4;
            var entries: u64 = 0;
            var terminals: u64 = 0;
            var native_entries: u64 = 0;
            for (vm.trace.glue_probe.sites()) |site| {
                if (!std.mem.eql(u8, site.proto.name, "frame") or site.pc != pc or site.visits < 1000) continue;
                try checkPaired(site);
                const owner = if (commit) try checkOwnRecord(vm, site) else blk: {
                    try checkReplay(site);
                    break :blk vm.trace.registry.traceById(site.owner) orelse return error.MissingGlueOwner;
                };
                const op = owner.code.instrs[site.exit].op;
                try testing.expect(op == .guard_true or op == .guard_false);
                try testing.expectEqual(0, site.backedges);
                entries += site.entries;
                terminals += site.terminals;
                native_entries += site.native_entries;
                if (commit) {
                    try testing.expect(owner.code.exit_snapshots[site.snap - 1].post);
                    try expectPopsInDump(owner, site.exit);
                }
            }
            try testing.expect(entries > 0);
            try testing.expect(terminals > 0);
            if (isNative(mode)) {
                // The documented reviewed path reached native 99,926 times;
                // ceil(99,926 * .99) is 98,927. Both legs use the same oracle.
                const floor = 98_927;
                try testing.expect(native_entries >= floor);
                try testing.expect(terminals >= floor);
            } else {
                try testing.expectEqual(0, native_entries);
            }
        }
    };
    for ([_]TraceMode{ .record_execute, .record_execute_native }) |mode| {
        for ([_]bool{ false, true }) |committed| {
            try run(source, expected, mode, .{
                .hotloop = (trace.TraceConfig{}).hotloop,
                .committed_exits = committed,
                .inspect = Inspect.check,
            });
        }
    }
}

test "doc 89 G7.6: effectful alternate arm restores and completes the d2 continuation" {
    try expectAlternateArm("bench/d2.lua", "4328475400\t200000\n", 19);
}

test "doc 89 G7.6: pure prefix restores and completes the p continuation" {
    try expectAlternateArm("bench/p.lua", "4323713200\t1665000000\n", 15);
}

const merge_head =
    \\local function inner(t, n)
    \\    local s = 0
    \\    for i = 1, n do s = s + t[i] end
    \\    return s
    \\end
    \\local t = {}
    \\for i = 1, 100 do t[i] = i end
    \\local G = {c = 0}
    \\local function merge_frame(box)
    \\    local s = inner(t, 100)
    \\
;
const merge_tail =
    \\    local x = s + box[3]
    \\    if box[2] == 0 then
    \\        x = x + inner(t, 99)
    \\    else
    \\        x = x * 2.0 + 0.5
    \\    end
    \\    return x
    \\end
    \\local box = {false, 0, 2}
    \\local acc = 0
    \\for r = 1, 20 do
    \\    for k = 1, 100 do
    \\        if k > 8 and k % 4 == 0 then
    \\            box[3] = 0.5
    \\            box[2] = 1
    \\        else
    \\            box[3] = 2
    \\            box[2] = 0
    \\        end
    \\        acc = acc + merge_frame(box)
    \\    end
    \\end
    \\print(acc, G.c)
;

fn expectMerge(comptime sunk: bool) !void {
    // Change the loaded value's type, not an entry slot's type. This fails the
    // actual guard on the `aload` result after returning, not the entry wall.
    // The boolean pins a mixed lane before recording: a lane transition
    // would fail guard_lane before the loaded-value guard ever runs. Use
    // index 3: index 1 would feed the upcoming loop’s initial-value phi,
    // placing the load after the first writeback producer.
    // A float also takes the alternate arm straight to the return terminal.
    const source = merge_head ++ (if (sunk) "    G.c = G.c + 1\n" else "") ++ merge_tail;
    const expected = if (sunk) "20049770\t2000\n" else "20049770\t0\n";
    const Inspect = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (!std.debug.runtime_safety) return;
            const commit = vm.trace.config.committed_exits;
            var visits: u64 = 0;
            var terminals: u64 = 0;
            for (vm.trace.glue_probe.sites()) |site| {
                if (!std.mem.eql(u8, site.proto.name, "merge_frame") or site.visits <= 1) continue;
                const owner = vm.trace.registry.traceById(site.owner) orelse return error.MissingGlueOwner;
                const guard = owner.code.instrs[site.exit];
                // A VALUE-lane aload guards the unboxed type itself.
                if (guard.op != .aload or guard.ty != .int) continue;
                try checkPaired(site);
                if (commit and sunk) {
                    _ = try checkOwnRecord(vm, site);
                    try testing.expect(!owner.code.exit_snapshots[site.snap - 1].post);
                } else {
                    try checkReplay(site);
                    try testing.expectEqual(4, site.pc);
                }
                try testing.expectEqual(site.snap, guard.snap);
                visits += site.visits;
                terminals += site.terminals;
                if (!isNative(mode)) try testing.expectEqual(0, site.native_entries);
            }
            try testing.expect(visits > 10);
            try testing.expect(terminals > 0);
        }
    };
    try run(source, expected, .off, .{});
    for ([_]TraceMode{ .record_execute, .record_execute_native }) |mode| {
        for ([_]bool{ false, true }) |committed| {
            try run(source, expected, mode, .{
                .hotloop = (trace.TraceConfig{}).hotloop,
                .committed_exits = committed,
                .inspect = Inspect.check,
            });
        }
    }
}

test "doc 89 G7.6: pure pre-exit merges through a logical return, but a sunk store prevents merge" {
    try expectMerge(false);
    try expectMerge(true);
}

const numeric_head =
    \\local function warm(t) return 5050 end
    \\local function inner(t)
    \\    local s = 0
    \\    for j = 1, 100 do s = s + t[j] end
    \\    return s
    \\end
    \\local t = {}
    \\local modes = {}
    \\for j = 1, 100 do t[j] = j end
    \\for j = 1, 4000 do
    \\    modes[j] = (j <= 128 and 0 or j % 8)
    \\end
    \\local G = {c = 0}
    \\local function driver(fn, n)
    \\    local a = 0
    \\    for k = 1, n do
    \\        local m = modes[k]
    \\        local v = fn(t) + k
    \\        G.c = G.c + 1
    \\        if m == 1 then v = v + 100 end
    \\
;
const second_site = "        if m == 2 then v = v + 200 end\n";
const short_suffix =
    \\        v = (v * 31 + 1) % 65521
    \\        v = (v * 31 + 2) % 65521
    \\        v = (v * 31 + 3) % 65521
    \\
;
const long_suffix = short_suffix ++
    \\        v = (v * 31 + 4) % 65521
    \\        v = (v * 31 + 5) % 65521
    \\        v = (v * 31 + 6) % 65521
    \\        v = (v * 31 + 7) % 65521
    \\        v = (v * 31 + 8) % 65521
    \\        v = (v * 31 + 9) % 65521
    \\        v = (v * 31 + 10) % 65521
    \\        v = (v * 31 + 11) % 65521
    \\        v = (v * 31 + 12) % 65521
    \\
;
const numeric_tail =
    \\        a = a + v
    \\    end
    \\    return a
    \\end
    \\driver(warm, 128)
    \\print(driver(inner, 4000), G.c)
;

const Numeric = enum { long, short, two };

fn expectNumeric(comptime fixture: Numeric, expected: []const u8) !void {
    // Warm the *same* outer loop on a cheap callee and record the default
    // branch, then change the callee to run the inner loop for real. Loading
    // the mode before the call gives both tests a common, caller-local exit
    // input. Warmup with all-zero modes gives one glue owner both cold arms.
    const source = numeric_head ++ (if (fixture == .two) second_site else "") ++
        (if (fixture == .short) short_suffix else long_suffix) ++ numeric_tail;
    const Inspect = struct {
        fn tune(vm: *Vm) !void {
            // Use a short deterministic backoff so the finite guest can pass
            // abandonment and still fire the *same* site hundreds of times.
            vm.trace.config.hotcall = 8;
            vm.trace.config.backoff_base = 4;
        }

        fn check(vm: *Vm, mode: TraceMode) !void {
            if (!std.debug.runtime_safety) return;
            var owner_id: ?u32 = null;
            var first_pc: ?u32 = null;
            var first_exit: u32 = undefined;
            var witnesses: usize = 0;
            const committed = vm.trace.config.committed_exits;
            for (vm.trace.glue_probe.sites()) |site| {
                if (!std.mem.eql(u8, site.proto.name, "driver") or site.visits < 100) continue;
                const owner = vm.trace.registry.traceById(site.owner) orelse return error.MissingGlueOwner;
                const ins = owner.code.instrs[site.exit];
                // Restrict to the hot alternate-arm exits, not the final for
                // test or a cold terminal contract guard.
                if (ins.op != .guard_false) continue;
                try checkPaired(site);
                if (!committed) {
                    try checkReplay(site);
                    try testing.expectEqual(10, site.pc);
                    witnesses += 1;
                    continue;
                }
                _ = try checkOwnRecord(vm, site);
                try testing.expect(owner.code.exit_snapshots[site.snap - 1].post);
                if (owner_id) |id| {
                    try testing.expectEqual(id, site.owner);
                    try testing.expect(first_pc.? != site.pc and first_exit != site.exit);
                } else {
                    owner_id = site.owner;
                    first_pc = site.pc;
                    first_exit = site.exit;
                }
                witnesses += 1;
                if (fixture == .short) {
                    try testing.expect(site.attempts > 0);
                    try testing.expectEqual(site.attempts, site.aborts);
                    try testing.expectEqual(vm.trace.config.max_strikes, site.attempts);
                    var backedge_aborts: u64 = 0;
                    for (vm.trace.abort_log.items) |aborted| {
                        if (aborted.proto != site.proto or aborted.anchor_pc != trace.contAnchorPc(site.pc)) continue;
                        try testing.expectEqual(trace.AbortReason.cont_backedge, aborted.reason);
                        try testing.expect(aborted.op == .for_loop);
                        backedge_aborts += aborted.count;
                    }
                    try testing.expectEqual(site.aborts, backedge_aborts);
                    // The observer counts subsequent settled probes, not a
                    // single abandoned verdict: plenty of real firings after
                    // settling did not produce any more attempts.
                    try testing.expect(site.settled > 100);
                    try testing.expectEqual(0, site.entries);
                    continue;
                }
                try testing.expect(site.attempts > 0);
                try testing.expect(site.backedges > 10);
                if (isNative(mode)) {
                    try testing.expect(site.native_entries > 10);
                } else {
                    try testing.expectEqual(0, site.native_entries);
                }
                var stitched = false;
                for (vm.trace.registry.cache.items) |cont| {
                    if (cont.code.anchor.proto != site.proto or cont.code.anchor.pc != trace.contAnchorPc(site.pc)) continue;
                    const ir = cont.code.instrs;
                    if (ir.len == 0 or ir[ir.len - 1].op != .terminal) continue;
                    if (ir[ir.len - 1].a != @backingInt(trace.trace_ir.TerminalKind.backedge_interp)) continue;
                    stitched = true;
                }
                try testing.expect(stitched);
            }
            try testing.expectEqual(@as(usize, if (fixture == .two) 2 else 1), witnesses);
        }
    };
    try run(source, expected, .off, .{});
    for ([_]TraceMode{ .record_execute, .record_execute_native }) |mode| {
        for ([_]bool{ false, true }) |committed| {
            try run(source, expected, mode, .{
                .hotloop = (trace.TraceConfig{}).hotloop,
                .committed_exits = committed,
                .setup = Inspect.tune,
                .inspect = Inspect.check,
                .record_aborts = fixture == .short,
            });
        }
    }
}

test "doc 89 G7.7: a long caller suffix stitches into a numeric backedge" {
    try expectNumeric(.long, "130964946\t4128\n");
}

test "doc 89 G7.7: a short caller suffix abandons and settles" {
    try expectNumeric(.short, "131005643\t4128\n");
}

test "doc 89 G7.7: two hot exits of one glue execute distinct leaf continuations" {
    try expectNumeric(.two, "130952686\t4128\n");
}

const meta_source =
    \\local function leaf(data)
    \\    local s = 0
    \\    for i = 1, 16 do s = s + data[i] end
    \\    return s
    \\end
    \\local function index(row, key)
    \\    local n = row[1]
    \\    if n > 128 and n % 4 == 0 then
    \\        local v = key + 3
    \\        v = (v * 31 + 1) % 65521
    \\        v = (v * 31 + 2) % 65521
    \\        v = (v * 31 + 3) % 65521
    \\        v = (v * 31 + 4) % 65521
    \\        v = (v * 31 + 5) % 65521
    \\        return v
    \\    end
    \\    return key + 1
    \\end
    \\local function drive(data, rows, row)
    \\    local sum = 0
    \\    for r = 1, 800 do
    \\        row[1] = r
    \\        local x = leaf(data)
    \\        local y = rows[1][2]
    \\        for i = 16, 1, -1 do x = x + data[i] end
    \\        sum = sum + x + y
    \\    end
    \\    return sum
    \\end
    \\local row = setmetatable({ 800 }, { __index = index })
    \\local data = {}
    \\for i = 1, 16 do data[i] = i end
    \\print(drive(data, { row }, row))
;

test "doc 89 G7.7: a pushed handler continuation completes its caller's finish_op once" {
    const Inspect = struct {
        fn check(vm: *Vm, mode: TraceMode) !void {
            if (!std.debug.runtime_safety or mode == .off) return;
            var terminals: u64 = 0;
            var native_entries: u64 = 0;
            for (vm.trace.glue_probe.sites()) |site| {
                if (site.snap == 0 or site.pops != 1 or site.pushes != 1 or !std.mem.eql(u8, site.proto.name, "index")) continue;
                const owner = vm.trace.traceById(site.owner) orelse return error.MissingGlueOwner;
                const rec = owner.code.exit_snapshots[site.snap - 1];
                const image = owner.code.exit_frames[rec.frames_begin];
                try testing.expectEqual(.finish_op, image.cont);
                try testing.expectEqual(1, image.phase);
                try checkPaired(site);
                try testing.expectEqual(site.terminals, site.finishes);
                terminals += site.terminals;
                native_entries += site.native_entries;
            }
            try testing.expect(terminals > 10);
            if (isNative(mode)) try testing.expect(native_entries > 10);
        }
    };
    // Unlike the parity-only phase-one test, both branches warm the same
    // restored handler activation's real continuation before finishOp.
    var v: u64 = 5;
    for (1..6) |i| v = (v * 31 + i) % 65521;
    var expected_buf: [64]u8 = undefined;
    const expected = try std.mem.print(&expected_buf, "{d}\n", .{800 * 275 + ((800 - 128) / 4) * (v - 3)});
    for ([_]TraceMode{ .off, .record_execute, .record_execute_native }) |mode| {
        try run(meta_source, expected, mode, .{ .inspect = Inspect.check });
    }
    var buffer: [128]u8 = undefined;
    var out = io.Writer.fixed(&buffer);
    try util.runCapturedTuned(testing.allocator, meta_source, &out, true, .record_execute, .{ .inspect = Inspect.check });
    try testing.expectEqualStrings(expected, out.buffered());
}
