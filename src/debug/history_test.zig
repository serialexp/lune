//! Tests for `history.zig` and the session's recording (doc 86 P4, §6).

const std = @import("std");
const testing = std.testing;
const history = @import("history.zig");
const session_mod = @import("session.zig");
const testutil = @import("testutil.zig");
const interp = @import("../interp.zig");
const io = @import("../io.zig");
const keyframeser = @import("../keyframeser.zig");

const Vm = interp.Vm;
const Session = session_mod.Session;
const Program = testutil.Program;
const Script = testutil.Script;
const History = history.History;

fn keyframe(gpa: std.mem.Allocator, step: u64, size: usize) !history.Keyframe {
    return .{ .step = step, .bytes = try gpa.alloc(u8, size), .hits = try gpa.alloc(history.HitCount, 0) };
}

/// The mark at `step` with the log at `cursor`.
fn mk(step: u64, cursor: usize) history.Mark {
    return .{ .step = step, .cursor = cursor };
}

test "doc 86 P4: keyframes stay in step order, one per step, and are found by step" {
    const gpa = testing.allocator;
    var h = History.init(gpa, .{ .program = keyframeser.Program.of("") });
    defer h.deinit();
    for ([_]u64{ 10, 30, 20, 30 }) |step| try h.add(try keyframe(gpa, step, 8));
    try testing.expectEqual(@as(usize, 3), h.keyframes.items.len);
    try testing.expectEqual(@as(u64, 10), h.keyframes.items[0].step);
    try testing.expectEqual(@as(u64, 20), h.keyframes.items[1].step);
    try testing.expectEqual(@as(u64, 30), h.keyframes.items[2].step);
    try testing.expectEqual(@as(?history.Mark, mk(10, 0)), h.start());
    try testing.expectEqual(@as(?usize, null), h.at(mk(9, 0)));
    try testing.expectEqual(@as(?usize, 0), h.at(mk(10, 0)));
    try testing.expectEqual(@as(?usize, 0), h.at(mk(19, 0)));
    try testing.expectEqual(@as(?usize, 1), h.at(mk(20, 0)));
    try testing.expectEqual(@as(?usize, 2), h.at(mk(1000, 0)));
}

test "doc 86 §9.6: keyframes at one step are kept apart by the log's length, in run order" {
    // The step stands still while the host works between entries, so an
    // embedded VM takes keyframes at one step with the log grown between
    // them: one per (step, cursor), found by both.
    const gpa = testing.allocator;
    var h = History.init(gpa, .{ .program = keyframeser.Program.of("") });
    defer h.deinit();
    for ([_]history.Mark{ mk(10, 5), mk(10, 2), mk(12, 0), mk(10, 2), mk(10, 9) }) |m| {
        var k = try keyframe(gpa, m.step, 8);
        k.cursor = m.cursor;
        try h.add(k);
    }
    const want = [_]history.Mark{ mk(10, 2), mk(10, 5), mk(10, 9), mk(12, 0) };
    try testing.expectEqual(want.len, h.keyframes.items.len);
    for (want, h.keyframes.items) |w, k| try testing.expectEqual(w, k.mark());
    try testing.expectEqual(@as(?usize, null), h.at(mk(10, 1)));
    try testing.expectEqual(@as(?usize, 0), h.at(mk(10, 4)));
    try testing.expectEqual(@as(?usize, 1), h.at(mk(10, 5)));
    try testing.expectEqual(@as(?usize, 2), h.at(mk(11, 0)));
    try testing.expectEqual(@as(?usize, 3), h.at(mk(12, 0)));

    // Positions order the same way, with the phase last.
    const P = session_mod.Position;
    try testing.expectEqual(std.math.Order.lt, P.at(mk(10, 2), .raise).order(P.at(mk(10, 5), .prologue)));
    try testing.expectEqual(std.math.Order.lt, P.at(mk(10, 5), .prologue).order(P.at(mk(10, 5), .raise)));
    try testing.expectEqual(std.math.Order.gt, P.at(mk(11, 0), .prologue).order(P.at(mk(10, 9), .ended)));
}

test "doc 86 P4: over the budget the oldest and newest stay and older ones thin at growing gaps" {
    const gpa = testing.allocator;
    var h = History.init(gpa, .{ .program = keyframeser.Program.of(""), .budget = 10 * 100 });
    defer h.deinit();
    var step: u64 = 0;
    while (step < 200) : (step += 1) {
        try h.add(try keyframe(gpa, step * 10, 100));
        try testing.expect(h.resident() <= 10 * 100);
    }
    const items = h.keyframes.items;
    try testing.expectEqual(@as(usize, 10), items.len);
    try testing.expectEqual(@as(u64, 0), items[0].step);
    try testing.expectEqual(@as(u64, 1990), items[items.len - 1].step);
    // Dense at the new end, sparse at the old one.
    const newest_gap = items[items.len - 1].step - items[items.len - 2].step;
    const oldest_gap = items[1].step - items[0].step;
    try testing.expect(newest_gap < oldest_gap);
    try testing.expect(oldest_gap >= 4 * newest_gap);
}

test "doc 86 P4: a zoom keyframe is thinned before a periodic one" {
    const gpa = testing.allocator;
    var h = History.init(gpa, .{ .program = keyframeser.Program.of(""), .budget = 4 * 100 });
    defer h.deinit();
    try h.add(try keyframe(gpa, 0, 100));
    var zoom = try keyframe(gpa, 500, 100);
    zoom.zoom = true;
    try h.add(zoom);
    try h.add(try keyframe(gpa, 1000, 100));
    try h.add(try keyframe(gpa, 2000, 100));
    try h.add(try keyframe(gpa, 3000, 100));
    try testing.expectEqual(@as(usize, 4), h.keyframes.items.len);
    for (h.keyframes.items) |k| try testing.expect(!k.zoom);
}

test "doc 86 P4: a keyframe larger than the budget replaces every other one" {
    const gpa = testing.allocator;
    var h = History.init(gpa, .{ .program = keyframeser.Program.of(""), .budget = 300 });
    defer h.deinit();
    try h.add(try keyframe(gpa, 0, 100));
    try h.add(try keyframe(gpa, 10, 100));
    try h.add(try keyframe(gpa, 20, 1000));
    try testing.expectEqual(@as(usize, 1), h.keyframes.items.len);
    try testing.expectEqual(@as(u64, 20), h.keyframes.items[0].step);
    try testing.expectEqual(@as(?history.Mark, mk(20, 0)), h.start());
}

const loop_source =
    \\local t = {}
    \\local function add(i)
    \\    t[#t + 1] = "n" .. i
    \\    return #t
    \\end
    \\local total = 0
    \\for i = 1, 300 do
    \\    total = total + add(i)
    \\    if i % 100 == 0 then print(i, total) end
    \\end
    \\return total
;

/// The options a session over `source` records with: keyframes every
/// `min_steps` steps (the ratio term off).
fn recording(source: []const u8, min_steps: u64) history.Options {
    return .{ .program = keyframeser.Program.of(source), .min_steps = min_steps, .ratio = 0, .budget = 64 << 20 };
}

/// What a plain tier-0 run recording its effects leaves behind: the output
/// and the final snapshot.
fn reference(gpa: std.mem.Allocator, source: [:0]const u8, out: []u8) !struct { out: []const u8, snap: []u8, steps: u64 } {
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink = io.Writer.fixed(out);
    vm.out = &sink;
    vm.effect_mode = .record;
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();
    vm.trace.raiseSuspend();
    _ = try vm.run(prog.chunk.proto);
    return .{ .out = sink.buffered(), .snap = try keyframeser.encodeSnapshot(gpa, &vm), .steps = vm.safepoint_seq };
}

test "doc 86 P4: a recording session takes keyframes, and leaves the run exactly as a plain one" {
    const gpa = testing.allocator;
    var ref_buf: [256]u8 = undefined;
    const ref = try reference(gpa, loop_source, &ref_buf);
    defer gpa.free(ref.snap);

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var prog = try Program.init(gpa, &vm, loop_source);
    defer prog.deinit();
    var script: Script = .{ .gpa = gpa, .decide = &testutil.alwaysContinue };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = recording(loop_source, 500) });
    defer s.detach();
    _ = try s.run(prog.chunk.proto);

    try testing.expectEqualStrings(ref.out, sink.buffered());
    try testing.expectEqual(ref.steps, vm.safepoint_seq);
    const snap = try keyframeser.encodeSnapshot(gpa, &vm);
    defer gpa.free(snap);
    try testing.expectEqualSlices(u8, ref.snap, snap);

    const h = &s.hist.?;
    try testing.expect(h.keyframes.items.len >= 3);
    var prev: u64 = 0;
    for (h.keyframes.items, 0..) |k, i| {
        if (i > 0) try testing.expect(k.step >= prev + 500);
        prev = k.step;
    }
    try testing.expectEqual(@as(usize, 0), h.keyframes.items[0].hits.len);
}

test "doc 86 P4: every keyframe of a session restores and replays to the run's own end" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var prog = try Program.init(gpa, &vm, loop_source);
    defer prog.deinit();
    var script: Script = .{ .gpa = gpa, .decide = &testutil.alwaysContinue };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = recording(loop_source, 400) });
    defer s.detach();
    _ = try s.run(prog.chunk.proto);
    const final = try keyframeser.encodeSnapshot(gpa, &vm);
    defer gpa.free(final);

    const h = &s.hist.?;
    try testing.expect(h.keyframes.items.len >= 3);
    for (h.keyframes.items) |k| {
        const r = try keyframeser.restore(gpa, k.bytes, h.options.program, h.options.natives);
        defer {
            r.deinit();
            gpa.destroy(r);
        }
        r.shareEffectLog(&h.log);
        r.effect_mode = .replay;
        var out: [256]u8 = undefined;
        var rsink = io.Writer.fixed(&out);
        r.out = &rsink;
        try testing.expect((try r.exec()) == .finished);
        const again = try keyframeser.encodeSnapshot(gpa, r);
        defer gpa.free(again);
        try testing.expectEqualSlices(u8, final, again);
    }
}

test "doc 86 P4: a session without history leaves the VM's own log and mode alone" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var prog = try Program.init(gpa, &vm, "return 1");
    defer prog.deinit();
    var script: Script = .{ .gpa = gpa, .decide = &testutil.alwaysContinue };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{});
    try testing.expectEqual(interp.EffectMode.off, vm.effect_mode);
    _ = try s.run(prog.chunk.proto);
    s.detach();
    try testing.expectEqual(interp.EffectMode.off, vm.effect_mode);
}

test "doc 86 P4: detaching a recording session hands the VM its own log and mode back" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var prog = try Program.init(gpa, &vm, "return 1");
    defer prog.deinit();
    var script: Script = .{ .gpa = gpa, .decide = &testutil.alwaysContinue };
    defer script.deinit();
    const limit = vm.effect_log_limit;
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = recording("return 1", 10) });
    try testing.expectEqual(interp.EffectMode.record, vm.effect_mode);
    try testing.expectEqual(@as(usize, 0), vm.effect_log_limit);
    _ = try s.run(prog.chunk.proto);
    s.detach();
    try testing.expectEqual(interp.EffectMode.off, vm.effect_mode);
    try testing.expectEqual(limit, vm.effect_log_limit);
    try testing.expect(vm.effect_log_owned);
}

const clock_source =
    \\local last = 0
    \\for i = 1, 600 do
    \\    last = os.clock()
    \\end
    \\return last
;

const CounterClock = struct {
    next: i64 = 1000,
    fn nowNs(ctx: *anyopaque) i64 {
        const self: *CounterClock = @ptrCast(@alignCast(ctx));
        self.next += 7;
        return self.next;
    }
    fn install(self: *CounterClock, vm: *Vm) !void {
        try vm.enableSystem(.{ .clock = true });
        vm.setClockSource(.{ .ctx = self, .nowNs = &CounterClock.nowNs });
    }
};

test "doc 86 P4: dropping the oldest keyframes cuts the log, and the rest still replay" {
    const gpa = testing.allocator;
    // The size of one keyframe, from a run with room to spare.
    const one: usize = size: {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var clock: CounterClock = .{};
        try clock.install(&vm);
        var prog = try Program.init(gpa, &vm, clock_source);
        defer prog.deinit();
        var script: Script = .{ .gpa = gpa, .decide = &testutil.alwaysContinue };
        defer script.deinit();
        var s: Session = undefined;
        s.attach(gpa, &vm, script.driver(), .{ .history = recording(clock_source, 300) });
        defer s.detach();
        _ = try s.run(prog.chunk.proto);
        try testing.expectEqual(@as(usize, 0), s.hist.?.log.base);
        break :size s.hist.?.keyframes.items[0].bytes.len;
    };

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var clock: CounterClock = .{};
    try clock.install(&vm);
    var prog = try Program.init(gpa, &vm, clock_source);
    defer prog.deinit();
    var script: Script = .{ .gpa = gpa, .decide = &testutil.alwaysContinue };
    defer script.deinit();
    var opts = recording(clock_source, 300);
    // Room for two keyframes plus ~256 log entries (8 KiB) independent of
    // bootstrap snapshot size, so trimming happens mid-run and >=2 keyframes survive.
    opts.budget = 2 * one + 8192;
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = opts });
    defer s.detach();
    _ = try s.run(prog.chunk.proto);
    const final = try keyframeser.encodeSnapshot(gpa, &vm);
    defer gpa.free(final);

    const h = &s.hist.?;
    try testing.expect(h.trimmed);
    try testing.expect(h.log.base > 0);
    try testing.expectEqual(h.keyframes.items[0].cursor, h.log.base);
    try testing.expect(h.keyframes.items.len >= 2);
    for (h.keyframes.items) |k| {
        const r = try keyframeser.restore(gpa, k.bytes, h.options.program, h.options.natives);
        defer {
            r.deinit();
            gpa.destroy(r);
        }
        r.shareEffectLog(&h.log);
        r.effect_mode = .replay;
        try testing.expect((try r.exec()) == .finished);
        const again = try keyframeser.encodeSnapshot(gpa, r);
        defer gpa.free(again);
        try testing.expectEqualSlices(u8, final, again);
    }
}

test "doc 86 P4: an unrecordable call is a barrier, and history starts again after it" {
    const gpa = testing.allocator;
    const system = @import("../system.zig");
    const FakeHost = @import("../interp_testutil.zig").FakeHost;
    const source: [:0]const u8 =
        \\local n = 0
        \\for i = 1, 300 do n = n + i end
        \\proc.run({'x', stdout = 'inherit'})
        \\for i = 1, 300 do n = n + i end
        \\return n
    ;
    var host = FakeHost.init(gpa);
    defer host.deinit();
    const stages = [_]system.ProcStage{.{ .status = .{ .exited = 0 }, .stderr = "" }};
    host.proc_result = .{ .done = .{ .stages = &stages, .stdout = "", .timed_out = false, .truncated = false } };

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    try vm.enableSystem(.{ .proc = true });
    vm.system = host.system();
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();
    var script: Script = .{ .gpa = gpa, .decide = &testutil.alwaysContinue };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = recording(source, 150) });
    defer s.detach();
    _ = try s.run(prog.chunk.proto);
    const final = try keyframeser.encodeSnapshot(gpa, &vm);
    defer gpa.free(final);

    // The call ran once, live, and was not recorded.
    try testing.expectEqual(@as(usize, 1), host.proc_calls);
    const h = &s.hist.?;
    try testing.expect(h.barrier);
    try testing.expect(!h.barrier_pending);
    try testing.expect(h.keyframes.items[0].step > 0);
    try testing.expectEqual(h.keyframes.items[0].cursor, h.log.base);
    // Every keyframe left restores and replays to the same end, without
    // running the call again.
    for (h.keyframes.items) |k| {
        const r = try keyframeser.restore(gpa, k.bytes, h.options.program, h.options.natives);
        defer {
            r.deinit();
            gpa.destroy(r);
        }
        r.shareEffectLog(&h.log);
        r.effect_mode = .replay;
        try testing.expect((try r.exec()) == .finished);
        const again = try keyframeser.encodeSnapshot(gpa, r);
        defer gpa.free(again);
        try testing.expectEqualSlices(u8, final, again);
    }
    try testing.expectEqual(@as(usize, 1), host.proc_calls);
}

test "doc 86 P4: a keyframe that cannot be stored is freed once, at every failing allocation" {
    var vm = try Vm.init(testing.allocator);
    defer vm.deinit();
    const hits = [_]history.HitCount{.{ .id = 1, .hits = 2 }};
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var h = History.init(failing.allocator(), .{ .program = keyframeser.Program.of("") });
        defer h.deinit();
        var stored: usize = 0;
        for ([_]u64{ 1, 2, 3 }) |step| {
            vm.safepoint_seq = step;
            h.capture(&vm, &hits, interp.CallFrame.no_visit) catch |e| {
                try testing.expectEqual(error.OutOfMemory, e);
                break;
            };
            stored += 1;
        }
        vm.safepoint_seq = 0;
        try testing.expectEqual(stored, h.keyframes.items.len);
        if (stored == 3) break;
    }
    try testing.expect(fail_index > 3);
}

test "doc 86 P4: a log that grows its share of the budget brings the next keyframe forward" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var clock: CounterClock = .{};
    try clock.install(&vm);
    var prog = try Program.init(gpa, &vm, clock_source);
    defer prog.deinit();
    var script: Script = .{ .gpa = gpa, .decide = &testutil.alwaysContinue };
    defer script.deinit();
    // No periodic keyframe after the first: only the log's growth asks.
    var opts = recording(clock_source, std.math.maxInt(u32));
    opts.log_share = opts.budget / 1024;
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = opts });
    defer s.detach();
    _ = try s.run(prog.chunk.proto);
    const h = &s.hist.?;
    // 600 clock readings, a keyframe for about every 1 KB of them.
    try testing.expect(h.keyframes.items.len >= 3);
    try testing.expect(h.log.encoded > 3 * 1024);
    // Each early keyframe came no later than the log passing its mark.
    for (h.keyframes.items[1..], h.keyframes.items[0 .. h.keyframes.items.len - 1]) |k, prev| {
        try testing.expect(k.cursor > prev.cursor);
    }
}

test "doc 86 §9.6: barriers coalesce: one pending changes nothing, and none is due sooner than min_steps after the last cut" {
    const gpa = testing.allocator;
    var h = History.init(gpa, recording("return 1", 100));
    defer h.deinit();
    // No cut yet: the barrier keyframe is due now.
    h.next_due = 10_000;
    h.markBarrier();
    try testing.expect(h.barrier_pending);
    try testing.expectEqual(@as(u64, 0), h.next_due);
    // A second barrier while the first is pending changes nothing.
    h.next_due = 7_000;
    h.markBarrier();
    try testing.expectEqual(@as(u64, 7_000), h.next_due);
    // After a cut at step 500, the next barrier keyframe waits for 600.
    h.barrier_pending = false;
    h.last_cut = 500;
    h.next_due = 10_000;
    h.markBarrier();
    try testing.expectEqual(@as(u64, 600), h.next_due);
    // A periodic keyframe due sooner than that stays as it was.
    h.barrier_pending = false;
    h.next_due = 550;
    h.markBarrier();
    try testing.expectEqual(@as(u64, 550), h.next_due);
}

const HostFns = struct {
    var calls: usize = 0;

    fn identity(_: ?*anyopaque, _: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
        calls += 1;
        if (out.len == 0) return 0;
        out[0] = args[0];
        return 1;
    }

    fn install(vm: *Vm, name: []const u8, registration: u64, kind: function.HostKind) !void {
        const g = vm.heap.gpa;
        const binding = try g.create(function.HostBinding);
        errdefer g.destroy(binding);
        binding.* = .{ .call = &identity, .name = try g.dupe(u8, name), .registration = registration, .kind = kind };
        errdefer g.free(binding.name);
        const n = try vm.heap.newHostNative(binding);
        try vm.globals.set(g, try vm.heap.internValue(name), Value.heap(&n.header));
    }
};

const function = @import("../function.zig");
const Value = @import("../value.zig").Value;

/// Run `source`, which calls `h`, under a recording session with
/// keyframes every `min_steps` steps; `h` is a host function of `kind`.
fn hostRun(gpa: std.mem.Allocator, source: [:0]const u8, kind: function.HostKind, min_steps: u64, history_on: bool, check: *const fn (s: *Session, vm: *Vm, script: *Script) anyerror!void) !void {
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    try HostFns.install(&vm, "h", 1, kind);
    HostFns.calls = 0;
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();
    var script: Script = .{ .gpa = gpa, .decide = &testutil.alwaysContinue };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = if (history_on) recording(source, min_steps) else null });
    defer s.detach();
    _ = try s.run(prog.chunk.proto);
    try check(&s, &vm, &script);
}

const thousand_calls: [:0]const u8 =
    \\local n = 0
    \\for i = 1, 1000 do n = n + h(i) end
    \\return n
;

fn consoleCount(script: *const Script, needle: []const u8) usize {
    var n: usize = 0;
    for (script.console_lines.items) |l| {
        if (std.mem.indexOf(u8, l, needle) != null) n += 1;
    }
    return n;
}

test "doc 86 §9.6: an unflagged host function is a barrier, coalesced to one keyframe per min_steps, and the console names it once" {
    const Check = struct {
        fn run(s: *Session, vm: *Vm, script: *Script) anyerror!void {
            try testing.expectEqual(@as(usize, 1000), HostFns.calls);
            const h = &s.hist.?;
            try testing.expect(h.barrier);
            // Every call is a barrier; without coalescing each would take a
            // keyframe. With it, captures stay at the periodic rate.
            const steps = vm.safepoint_seq;
            try testing.expect(steps > 2000);
            try testing.expect(h.taken <= steps / 50 + 2);
            try testing.expectEqual(@as(usize, 1), consoleCount(script, "host function 'h'"));
        }
    };
    try hostRun(testing.allocator, thousand_calls, .plain, 50, true, &Check.run);
}

test "doc 86 §9.6: an effect host function is a barrier in P6b, but not one to flag" {
    const Check = struct {
        fn run(s: *Session, _: *Vm, script: *Script) anyerror!void {
            try testing.expectEqual(@as(usize, 1000), HostFns.calls);
            try testing.expect(s.hist.?.barrier);
            try testing.expectEqual(@as(usize, 0), consoleCount(script, "host function 'h'"));
        }
    };
    try hostRun(testing.allocator, thousand_calls, .effect, 50, true, &Check.run);
}

test "doc 86 §9.6: a pure host function is no barrier" {
    const Check = struct {
        fn run(s: *Session, _: *Vm, script: *Script) anyerror!void {
            try testing.expectEqual(@as(usize, 1000), HostFns.calls);
            const h = &s.hist.?;
            try testing.expect(!h.barrier and !h.barrier_pending);
            // History was never cut back to a barrier.
            try testing.expect(h.last_cut == null);
            try testing.expectEqual(@as(usize, 0), consoleCount(script, "host function"));
        }
    };
    try hostRun(testing.allocator, thousand_calls, .pure, 50, true, &Check.run);
}

test "doc 86 §9.6: without history an unflagged host function runs as undebugged" {
    const Check = struct {
        fn run(s: *Session, _: *Vm, script: *Script) anyerror!void {
            try testing.expectEqual(@as(usize, 1000), HostFns.calls);
            try testing.expect(s.hist == null);
            try testing.expectEqual(@as(usize, 0), consoleCount(script, "host function"));
        }
    };
    try hostRun(testing.allocator, thousand_calls, .plain, 50, false, &Check.run);
}
