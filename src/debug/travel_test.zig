//! Tests for going back in history (doc 86 P4, §6.4, §6.5): scratch VMs
//! restored from keyframes, `stepBack`, `reverseContinue`, and the hand-off
//! back to the live VM at the frontier.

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
const Stop = session_mod.Stop;
const Resume = session_mod.Resume;
const Reason = session_mod.Reason;
const Program = testutil.Program;
const Script = testutil.Script;
const Seen = testutil.Seen;

fn recording(source: []const u8, min_steps: u64) history.Options {
    return .{
        .program = keyframeser.Program.of(source),
        .min_steps = min_steps,
        .ratio = 0,
        .zoom_steps = 12,
        .budget = 64 << 20,
        .verify_frontier = true,
    };
}

const back_over: Resume = .{ .back = .{} };
const step_over: Resume = .{ .step = .{ .kind = .over } };

test "doc 86 P4: stepBack returns through the lines, forward steps return to the frontier, and output prints once" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local a = 1
        \\local b = a + 1
        \\print(b)
        \\local c = b + 1
        \\return c
    ;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();

    const plan = [_]Resume{
        step_over, step_over, step_over, // 1 -> 2 -> 3 -> 4 live
        back_over, back_over, back_over, // 3, 2, 1 in history
        back_over, // nothing earlier: the start of history, again
        step_over, step_over, step_over, // 2, 3, 4 and the frontier
    };
    var script: Script = .{ .gpa = gpa, .decide = &testutil.followPlan, .plan = &plan };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .stop_on_entry = true, .history = recording(source, 3) });
    defer s.detach();
    try testing.expectEqual(@as(i64, 3), (try s.run(prog.chunk.proto)).asInt());

    const Want = struct { reason: Reason, line: u32, history: bool };
    const want = [_]Want{
        .{ .reason = .entry, .line = 1, .history = false },
        .{ .reason = .step, .line = 2, .history = false },
        .{ .reason = .step, .line = 3, .history = false },
        .{ .reason = .step, .line = 4, .history = false },
        .{ .reason = .step, .line = 3, .history = true },
        .{ .reason = .step, .line = 2, .history = true },
        .{ .reason = .step, .line = 1, .history = true },
        .{ .reason = .entry, .line = 1, .history = true },
        .{ .reason = .step, .line = 2, .history = true },
        .{ .reason = .step, .line = 3, .history = true },
        .{ .reason = .step, .line = 4, .history = false },
        .{ .reason = .ended, .line = 0, .history = false },
    };
    try testing.expectEqual(want.len, script.seen.items.len);
    for (want, script.seen.items, 0..) |w, got, i| {
        errdefer std.debug.print("stop {d}: want {s} line {d} history {}, got {s} line {d} history {}\n", .{ i, @tagName(w.reason), w.line, w.history, @tagName(got.reason), got.line, got.history });
        try testing.expectEqual(w.reason, got.reason);
        try testing.expectEqual(w.line, got.line);
        try testing.expectEqual(w.history, got.history);
    }
    try testing.expect(script.seen.items[7].described);
    try testing.expect(!script.consoleHas("differs"));
    // The program printed once, whatever was replayed.
    try testing.expectEqualStrings("2\n", sink.buffered());
}

test "doc 86 P4: reverseContinue goes to the earlier breakpoint stops, then the start" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local s = 0
        \\for i = 1, 4 do
        \\    s = s + i
        \\end
        \\return s
    ;
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();

    // Live: the 1st, 2nd, 3rd and 4th hits of line 3 are four stops; at the
    // 4th, go back three times, then to the start, then forward again.
    const go_on: Resume = .@"continue";
    const plan = [_]Resume{
        go_on,             go_on,             go_on,
        .reverse_continue, .reverse_continue, .reverse_continue,
        .reverse_continue, go_on,             go_on,
        go_on,             go_on,
    };
    var script: Script = .{ .gpa = gpa, .decide = &testutil.followPlan, .plan = &plan };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = recording(source, 3) });
    defer s.detach();
    var out: [1]session_mod.Breakpoint = undefined;
    try s.setBreakpoints("main", &.{.{ .line = 3 }}, &out);
    try testing.expectEqual(@as(i64, 10), (try s.run(prog.chunk.proto)).asInt());

    const items = script.seen.items;
    // 4 live hits; 3 earlier hits; the start; 3 later hits in history, the
    // 4th hit at the frontier; the end.
    try testing.expectEqual(@as(usize, 13), items.len);
    for (items[0..4]) |x| try testing.expectEqual(Reason.breakpoint, x.reason);
    for (items[4..7]) |x| {
        try testing.expectEqual(Reason.breakpoint, x.reason);
        try testing.expect(x.history and x.line == 3 and x.hit == out[0].id);
    }
    // Hits go back in order: the steps fall.
    try testing.expect(items[4].step < items[3].step and items[5].step < items[4].step and items[6].step < items[5].step);
    try testing.expectEqual(Reason.entry, items[7].reason);
    try testing.expect(items[7].history and items[7].described);
    for (items[8..11]) |x| try testing.expect(x.reason == .breakpoint and x.history);
    try testing.expectEqual(items[3].step, items[11].step - 0);
    try testing.expect(items[11].reason == .breakpoint and !items[11].history);
    try testing.expectEqual(Reason.ended, items[12].reason);
}

test "doc 86 P4: stepping back one instruction at a time retraces the forward run exactly" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local t = {}
        \\local function add(i)
        \\    t[#t + 1] = i * 2
        \\    return #t
        \\end
        \\local total = 0
        \\for i = 1, 6 do
        \\    total = total + add(i)
        \\end
        \\return total
    ;
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();

    const Driver = struct {
        const Phase = enum { forward, back, on };
        var phase: Phase = .forward;
        fn decide(_: *Script, ses: *Session, stop: Stop) Resume {
            switch (phase) {
                .forward => {
                    if (stop.reason == .ended) {
                        phase = .back;
                        return .{ .back = .{ .in = true, .granularity = .instruction } };
                    }
                    ses.requestPause();
                    return .@"continue";
                },
                .back => {
                    // Back to the start, then on to the frontier and the end.
                    if (stop.reason == .entry and stop.in_history) {
                        phase = .on;
                        return .@"continue";
                    }
                    return .{ .back = .{ .in = true, .granularity = .instruction } };
                },
                .on => return .@"continue",
            }
        }
    };
    Driver.phase = .forward;
    var script: Script = .{ .gpa = gpa, .decide = &Driver.decide };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .stop_on_entry = true, .history = recording(source, 5) });
    defer s.detach();
    try testing.expectEqual(@as(i64, 21), (try s.run(prog.chunk.proto)).asInt());

    const items = script.seen.items;
    // Forward: the entry, a pause stop per instruction, the end.
    var ended_at: usize = 0;
    for (items, 0..) |x, i| if (x.reason == .ended) {
        ended_at = i;
        break;
    };
    try testing.expect(ended_at > 50);
    // Backward: from the end, one stop per forward stop in reverse, the
    // first position twice (the start of history), then forward to the
    // end again.
    const back = items[ended_at + 1 ..];
    var k: usize = 0;
    while (k < ended_at) : (k += 1) {
        const fwd = items[ended_at - 1 - k];
        const got = back[k];
        errdefer std.debug.print("back {d}: want step {d} line {d} depth {d}, got step {d} line {d} depth {d}\n", .{ k, fwd.step, fwd.line, fwd.depth, got.step, got.line, got.depth });
        try testing.expect(got.history);
        try testing.expectEqual(fwd.step, got.step);
        try testing.expectEqual(fwd.line, got.line);
        try testing.expectEqual(fwd.depth, got.depth);
    }
    // The start of history, then the replay forward to the frontier and the
    // end: the run's last stop is the end again.
    try testing.expectEqual(Reason.entry, back[k].reason);
    try testing.expect(back[k].history);
    try testing.expectEqual(Reason.ended, items[items.len - 1].reason);
}

test "doc 86 P4: error stops are positions too: reverseContinue finds the earlier raise, forward returns to the raising frontier" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local function f(n)
        \\    if n % 2 == 0 then
        \\        error("even " .. n)
        \\    end
        \\    return n
        \\end
        \\for i = 1, 4 do
        \\    pcall(f, i)
        \\end
        \\return 1
    ;
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();
    const go_on: Resume = .@"continue";
    const plan = [_]Resume{ go_on, .reverse_continue, .reverse_continue, go_on, go_on, go_on };
    var script: Script = .{ .gpa = gpa, .decide = &testutil.followPlan, .plan = &plan };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = recording(source, 4) });
    defer s.detach();
    s.setExceptionFilters(.{ .uncaught = true, .caught = true });
    try testing.expectEqual(@as(i64, 1), (try s.run(prog.chunk.proto)).asInt());

    const Want = struct { reason: Reason, history: bool, text: []const u8 = "" };
    const want = [_]Want{
        .{ .reason = .exception, .history = false, .text = "main:3: even 2" },
        .{ .reason = .exception, .history = false, .text = "main:3: even 4" },
        .{ .reason = .exception, .history = true, .text = "main:3: even 2" },
        .{ .reason = .entry, .history = true },
        .{ .reason = .exception, .history = true, .text = "main:3: even 2" },
        .{ .reason = .exception, .history = false, .text = "main:3: even 4" },
        .{ .reason = .ended, .history = false },
    };
    try testing.expectEqual(want.len, script.seen.items.len);
    for (want, script.seen.items, 0..) |w, got, i| {
        errdefer std.debug.print("stop {d}: want {s} history {} {s}, got {s} history {} {s}\n", .{ i, @tagName(w.reason), w.history, w.text, @tagName(got.reason), got.history, got.text });
        try testing.expectEqual(w.reason, got.reason);
        try testing.expectEqual(w.history, got.history);
        try testing.expectEqualStrings(w.text, got.text);
    }
}

test "doc 86 P4: terminate in history ends the program" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source = "local a = 1\nlocal b = 2\nlocal c = 3\nreturn a + b + c\n";
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();
    const plan = [_]Resume{ step_over, step_over, back_over, .terminate };
    var script: Script = .{ .gpa = gpa, .decide = &testutil.followPlan, .plan = &plan };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .stop_on_entry = true, .history = recording(source, 2) });
    defer s.detach();
    try testing.expectError(interp.Error.DebugTerminated, s.run(prog.chunk.proto));
    try testing.expectEqual(@as(usize, 4), script.seen.items.len);
    try testing.expect(script.seen.items[3].history);
    // The VM is idle and reusable.
    try testing.expectEqual(@as(usize, 0), vm.depth);
}

test "doc 86 P4: from the end after an uncaught error, back and forward return to the same end" {
    // (verify_frontier is on: the replay must equal the live run at the end.)
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source = "local t = nil\nlocal x = 1\nreturn t.field + x\n";
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();
    const go_on: Resume = .@"continue";
    // On from the exception stop to the end, back from the end twice, then
    // forward: the raise again (in history), then the end.
    const plan = [_]Resume{ go_on, back_over, back_over, go_on, go_on };
    var script: Script = .{ .gpa = gpa, .decide = &testutil.followPlanFromEnd, .plan = &plan };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = recording(source, 2) });
    defer s.detach();
    try testing.expectError(interp.Error.TypeError, s.run(prog.chunk.proto));

    const items = script.seen.items;
    try testing.expectEqual(@as(usize, 6), items.len);
    try testing.expectEqual(Reason.exception, items[0].reason);
    try testing.expect(!items[0].history);
    try testing.expectEqual(Reason.ended, items[1].reason);
    try testing.expect(!items[1].history);
    try testing.expect(items[2].history and items[3].history);
    try testing.expectEqual(Reason.exception, items[4].reason);
    try testing.expect(items[4].history);
    try testing.expectEqual(Reason.ended, items[5].reason);
    try testing.expect(!items[5].history);
}

test "doc 86 P4: from the exception stop after an uncaught error, back and forward return to it" {
    // (verify_frontier is on: the replay must equal the live run at the raise.)
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source = "local t = nil\nlocal x = 1\nreturn t.field + x\n";
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();
    const go_on: Resume = .@"continue";
    const plan = [_]Resume{ back_over, back_over, go_on, go_on };
    var script: Script = .{ .gpa = gpa, .decide = &testutil.followPlan, .plan = &plan };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = recording(source, 2) });
    defer s.detach();
    try testing.expectError(interp.Error.TypeError, s.run(prog.chunk.proto));

    const items = script.seen.items;
    // The exception stop (uncaught filter, on by default), the end; back
    // from the end reaches the earlier lines, forward comes back to the end.
    try testing.expectEqual(Reason.exception, items[0].reason);
    try testing.expectEqual(Reason.ended, items[items.len - 1].reason);
    try testing.expect(!items[items.len - 1].history);
}

test "doc 86 P4: history after a barrier starts at the barrier, and stepBack stops there" {
    const gpa = testing.allocator;
    const system = @import("../system.zig");
    const FakeHost = @import("../interp_testutil.zig").FakeHost;
    var host = FakeHost.init(gpa);
    defer host.deinit();
    const stages = [_]system.ProcStage{.{ .status = .{ .exited = 0 }, .stderr = "" }};
    host.proc_result = .{ .done = .{ .stages = &stages, .stdout = "", .timed_out = false, .truncated = false } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    try vm.enableSystem(.{ .proc = true });
    vm.system = host.system();
    const source =
        \\local a = 1
        \\local b = a + 1
        \\proc.run({'x', stdout = 'inherit'})
        \\local c = b + 1
        \\local d = c + 1
        \\return d
    ;
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();

    const plan = [_]Resume{
        step_over, step_over, step_over, step_over, // 2, 3, 4, 5 live
        back_over,    back_over, // 4, then the start of the history kept
        .@"continue",
    };
    var script: Script = .{ .gpa = gpa, .decide = &testutil.followPlan, .plan = &plan };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .stop_on_entry = true, .history = recording(source, 2) });
    defer s.detach();
    try testing.expectEqual(@as(i64, 4), (try s.run(prog.chunk.proto)).asInt());

    const Want = struct { reason: Reason, line: u32, history: bool };
    const want = [_]Want{
        .{ .reason = .entry, .line = 1, .history = false },
        .{ .reason = .step, .line = 2, .history = false },
        .{ .reason = .step, .line = 3, .history = false },
        .{ .reason = .step, .line = 4, .history = false },
        .{ .reason = .step, .line = 5, .history = false },
        .{ .reason = .step, .line = 4, .history = true },
        .{ .reason = .entry, .line = 4, .history = true },
        .{ .reason = .ended, .line = 0, .history = false },
    };
    try testing.expectEqual(want.len, script.seen.items.len);
    for (want, script.seen.items, 0..) |w, got, i| {
        errdefer std.debug.print("stop {d}: want {s} line {d} history {}, got {s} line {d} history {}\n", .{ i, @tagName(w.reason), w.line, w.history, @tagName(got.reason), got.line, got.history });
        try testing.expectEqual(w.reason, got.reason);
        try testing.expectEqual(w.line, got.line);
        try testing.expectEqual(w.history, got.history);
    }
    try testing.expect(script.seen.items[6].described);
    try testing.expect(!script.consoleHas("differs"));
    try testing.expect(s.hist.?.barrier);
    // The call ran once: replaying never ran it again.
    try testing.expectEqual(@as(usize, 1), host.proc_calls);
}

test "doc 86 P4: stepBack through a one-line loop stops at every pass the forward steps stopped at" {
    const gpa = testing.allocator;
    const source =
        \\local s = 0
        \\for i = 1, 6 do s = s + i end
        \\return s
    ;
    // Every keyframe interval, so a keyframe falls at each place a pass can
    // start.
    var min: u64 = 1;
    while (min <= 8) : (min += 1) {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var prog = try Program.init(gpa, &vm, source);
        defer prog.deinit();
        var plan: [32]Resume = undefined;
        for (plan[0..7]) |*r| r.* = step_over;
        for (plan[7..14]) |*r| r.* = back_over;
        for (plan[14..]) |*r| r.* = .@"continue";
        var script: Script = .{ .gpa = gpa, .decide = &testutil.followPlan, .plan = &plan };
        defer script.deinit();
        var s: Session = undefined;
        s.attach(gpa, &vm, script.driver(), .{ .stop_on_entry = true, .history = recording(source, min) });
        defer s.detach();
        try testing.expectEqual(@as(i64, 21), (try s.run(prog.chunk.proto)).asInt());
        const items = script.seen.items;
        errdefer for (items, 0..) |x, i| std.debug.print("min {d} stop {d}: {s} line {d} step {d} history {}\n", .{ min, i, @tagName(x.reason), x.line, x.step, x.history });
        // Entry, a stop at each of the six passes, line 3; then seven steps
        // back must stop at the same positions in reverse, then the run
        // continues to the frontier and the end.
        try testing.expectEqual(@as(usize, 1 + 7 + 7 + 1), items.len);
        const fwd = items[0..8];
        const back = items[8..15];
        for (back, 0..) |b, k| {
            const want = fwd[6 - k];
            try testing.expect(b.history);
            try testing.expectEqual(want.line, b.line);
            try testing.expectEqual(want.step, b.step);
        }
    }
}

test "doc 86 P4: reverseContinue in a coroutine's one-line loop stops at the hits the live run made" {
    const gpa = testing.allocator;
    const source =
        \\local co = coroutine.wrap(function()
        \\    for i = 1, 4 do coroutine.yield(i) end
        \\end)
        \\local s = 0
        \\for k = 1, 4 do s = s + co() end
        \\return s
    ;
    var min: u64 = 1;
    while (min <= 12) : (min += 1) {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var prog = try Program.init(gpa, &vm, source);
        defer prog.deinit();
        const go_on: Resume = .@"continue";
        var plan: [16]Resume = undefined;
        for (&plan) |*r| r.* = go_on;
        for (plan[3..7]) |*r| r.* = .reverse_continue;
        var script: Script = .{ .gpa = gpa, .decide = &testutil.followPlan, .plan = &plan };
        defer script.deinit();
        var s: Session = undefined;
        s.attach(gpa, &vm, script.driver(), .{ .history = recording(source, min) });
        defer s.detach();
        var out: [1]session_mod.Breakpoint = undefined;
        try s.setBreakpoints("main", &.{.{ .line = 2 }}, &out);
        try testing.expectEqual(@as(i64, 10), (try s.run(prog.chunk.proto)).asInt());
        const items = script.seen.items;
        errdefer for (items, 0..) |x, i| std.debug.print("min {d} stop {d}: {s} line {d} step {d} history {}\n", .{ min, i, @tagName(x.reason), x.line, x.step, x.history });
        // A hit at each pass: entering the body and each back-edge. Coming
        // back from a yield is the same visit. Then three hits back, the
        // start, the four again and the end.
        try testing.expectEqual(@as(usize, 4 + 3 + 1 + 4 + 1), items.len);
        for (items[0..4]) |x| try testing.expect(x.reason == .breakpoint and !x.history and x.line == 2);
        for (items[4..7], 0..) |x, k| {
            try testing.expect(x.reason == .breakpoint and x.history);
            try testing.expectEqual(items[2 - k].step, x.step);
        }
        try testing.expectEqual(Reason.entry, items[7].reason);
        for (items[8..12], 0..) |x, k| {
            try testing.expectEqual(Reason.breakpoint, x.reason);
            try testing.expectEqual(items[k].step, x.step);
        }
        try testing.expectEqual(Reason.ended, items[12].reason);
        try testing.expect(!script.consoleHas("differs"));
    }
}

/// From the end with no breakpoint: back three lines, then set the first
/// breakpoint while in history and continue.
fn firstBreakpointInHistory(self: *Script, s: *Session, _: Stop) Resume {
    defer self.n += 1;
    switch (self.n) {
        0, 1, 2 => return back_over,
        3 => {
            var out: [1]session_mod.Breakpoint = undefined;
            s.setBreakpoints("main", &.{.{ .line = 5 }}, &out) catch @panic("setBreakpoints");
            return .@"continue";
        },
        else => return .@"continue",
    }
}

test "doc 86 P4: the first breakpoint, set while in history, stops the replay" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    const source =
        \\local a = 1
        \\local b = 2
        \\local c = 3
        \\local d = 4
        \\return a + b + c + d
    ;
    var prog = try Program.init(gpa, &vm, source);
    defer prog.deinit();
    var script: Script = .{ .gpa = gpa, .decide = &firstBreakpointInHistory };
    defer script.deinit();
    var s: Session = undefined;
    s.attach(gpa, &vm, script.driver(), .{ .history = recording(source, 2) });
    defer s.detach();
    try testing.expectEqual(@as(i64, 10), (try s.run(prog.chunk.proto)).asInt());
    const items = script.seen.items;
    // The end, three steps back, the breakpoint on line 5, the end again.
    try testing.expectEqual(@as(usize, 6), items.len);
    try testing.expect(items[3].history and items[3].line < 5);
    try testing.expectEqual(Reason.breakpoint, items[4].reason);
    try testing.expect(items[4].history);
    try testing.expectEqual(@as(u32, 5), items[4].line);
    try testing.expectEqual(Reason.ended, items[5].reason);
}
