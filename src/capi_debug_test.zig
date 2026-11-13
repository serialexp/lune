//! Doc 86 §9.4 (P6a): a debug session over a VM the host drives through the
//! C API. These tests attach a session to the box's VM directly, with a
//! scripted driver, so they exercise what capi does with it (terminate,
//! the exit funnel, the boundary raise hook) without the byte pump.

const std = @import("std");
const testing = std.testing;
const capi = @import("capi.zig");
const mahina = @import("mahina");

const session_mod = mahina.debug.session;
const Session = mahina.debug.Session;
const Stop = session_mod.Stop;
const Resume = session_mod.Resume;
const mh_value = capi.mh_value;
const mh_str = capi.mh_str;
const Status = capi.mh_status;

fn s(bytes: []const u8) mh_str {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

fn lastError(box: *capi.VmBox) []const u8 {
    const e = capi.mh_last_error(box);
    if (e.ptr) |p| return p[0..e.len];
    return "";
}

fn expectInt(v: mh_value, want: i64) !void {
    var got: i64 = 0;
    try testing.expectEqual(Status.ok, capi.mh_value_int(v, &got));
    try testing.expectEqual(want, got);
}

/// The driver: each stop is logged, and answered from `plan` (then
/// `continue`).
const Script = struct {
    plan: []const Resume = &.{},
    n: usize = 0,
    lines: [16]u32 = undefined,
    reasons: [16]session_mod.Reason = undefined,
    stops: usize = 0,

    fn driver(self: *Script) session_mod.Driver {
        return .{ .ctx = self, .stopped = &stopped };
    }

    fn stopped(ctx: *anyopaque, sess: *Session, stop: Stop) Resume {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (self.stops < self.lines.len) {
            self.lines[self.stops] = if (sess.stopped_at) |at| at.line() else 0;
            self.reasons[self.stops] = stop.reason;
        }
        self.stops += 1;
        if (self.n >= self.plan.len) return .@"continue";
        defer self.n += 1;
        return self.plan[self.n];
    }
};

/// A VM with a session attached; `deinit` detaches and frees both.
const Fixture = struct {
    box: *capi.VmBox,
    session: Session = undefined,
    script: Script = .{},

    fn init(self: *Fixture) !void {
        const env: c_uint = @as(u8, @bitCast(mahina.system.Groups{ .env = true }));
        self.* = .{ .box = try capi.createVm(testing.allocator, .{ .system = env }) };
        self.session.attach(testing.allocator, &self.box.vm, self.script.driver(), .{});
    }

    fn deinit(self: *Fixture) void {
        self.session.detach();
        std.debug.assert(capi.mh_vm_free(self.box) == .ok);
    }

    fn eval(self: *Fixture, src: []const u8, name: []const u8) !mh_value {
        var r: [1]mh_value = undefined;
        var n: usize = 0;
        const st = capi.mh_eval(self.box, s(src), s(name), &r, 1, &n);
        if (st != .ok) std.debug.print("eval: {s} ({s})\n", .{ @tagName(st), lastError(self.box) });
        try testing.expectEqual(Status.ok, st);
        return if (n == 0) capi.mh_nil() else r[0];
    }

    fn global(self: *Fixture, name: []const u8) !mh_value {
        var v: mh_value = undefined;
        try testing.expectEqual(Status.ok, capi.mh_global_get(self.box, s(name), &v));
        return v;
    }

    fn breakAt(self: *Fixture, source: []const u8, line: u32) !void {
        var out: [1]session_mod.Breakpoint = undefined;
        try self.session.setBreakpoints(source, &.{.{ .line = line }}, &out);
    }

    /// Nothing of the terminate is left: not on the box, not in the
    /// session's flags.
    fn expectSpent(self: *Fixture) !void {
        try testing.expect(!self.box.terminate_pending);
        try testing.expect(!self.box.vm.debug.?.terminateRequested());
    }
};

const work_src =
    \\function work()
    \\    runs = runs + 1
    \\    local a = 1
    \\    return a + 1
    \\end
    \\runs = 0
;

test "doc 86 P6a: a terminate at a breakpoint ends the host's call with MH_TERMINATED, and the VM goes on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.eval(work_src, "w");
    try f.breakAt("w", 3);
    f.script.plan = &.{.terminate};
    const work = try f.global("work");
    var r: [1]mh_value = undefined;
    var n: usize = 7;
    try testing.expectEqual(Status.terminated, capi.mh_call(f.box, work, null, 0, &r, 1, &n));
    try testing.expectEqual(@as(usize, 0), n);
    try testing.expectEqualStrings("the debugger ended the program", lastError(f.box));
    try testing.expectEqual(@as(usize, 1), f.script.stops);
    try testing.expectEqual(@as(u32, 3), f.script.lines[0]);
    try f.expectSpent();
    try testing.expect(!f.box.fatal);
    try testing.expectEqual(@as(u32, 0), f.box.vm.depth);
    // The terminate is spent: the next call stops again, and goes on.
    try testing.expectEqual(Status.ok, capi.mh_call(f.box, work, null, 0, &r, 1, &n));
    try expectInt(r[0], 2);
    try expectInt(try f.eval("return runs", "q"), 2);
}

fn bad_src() []const u8 {
    return "function bad()\n    error(\"boom\")\nend\n";
}

test "doc 86 P6a: a terminate at an error stop ends the call, though only a flag is set there" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.eval(bad_src(), "b");
    f.session.setExceptionFilters(.{ .uncaught = true, .caught = true });
    const bad = try f.global("bad");
    var r: [2]mh_value = undefined;
    var n: usize = 0;

    // Uncaught: the error reaches the host's entry as a runtime error, and
    // the terminate wins over it.
    f.script.plan = &.{.terminate};
    try testing.expectEqual(Status.terminated, capi.mh_call(f.box, bad, null, 0, &r, 2, &n));
    try testing.expectEqual(@as(usize, 1), f.script.stops);
    try testing.expectEqual(session_mod.Reason.exception, f.script.reasons[0]);
    try f.expectSpent();

    // Caught by a `pcall` the host called itself: no guest code runs after
    // the stop, so no prologue reads the flag; the entry's way out does.
    f.script.n = 0;
    const pcall = try f.global("pcall");
    try testing.expectEqual(Status.terminated, capi.mh_call(f.box, pcall, (&bad)[0..1], 1, &r, 2, &n));
    try testing.expectEqual(@as(usize, 2), f.script.stops);
    try testing.expectEqual(@as(usize, 0), n);
    try f.expectSpent();
    try testing.expect(!f.box.fatal);
    try expectInt(try f.eval("return 5", "q"), 5);
}

/// `callit(f)`: calls `f` twice through `mh_call` and returns OK whatever
/// they returned; records both statuses.
const Calls = struct { first: Status = .ok, second: Status = .ok };

fn hostCallTwice(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    _ = .{ results, max_results };
    const calls: *Calls = @ptrCast(@alignCast(userdata.?));
    if (nargs < 1) return .err_api;
    var n: usize = 0;
    calls.first = capi.mh_call(vm, args.?[0], null, 0, null, 0, &n);
    calls.second = capi.mh_call(vm, args.?[0], null, 0, null, 0, &n);
    nresults.* = 0;
    return .ok;
}

test "doc 86 P6a: a terminate in a nested entry ends the outermost one, whatever the callback returns" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var calls: Calls = .{};
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("callit"), &hostCallTwice, &calls, null));
    _ = try f.eval(work_src, "w");
    try f.breakAt("w", 3);
    const work = try f.global("work");
    const callit = try f.global("callit");
    var r: [1]mh_value = undefined;
    var n: usize = 0;

    // The host calls the native itself: its callback's calls start at
    // depth 0, yet are nested in the host's entry.
    f.script.plan = &.{.terminate};
    try testing.expectEqual(Status.terminated, capi.mh_call(f.box, callit, (&work)[0..1], 1, &r, 1, &n));
    try testing.expectEqual(Status.terminated, calls.first);
    // Begun while the terminate was pending: refused, and nothing ran.
    try testing.expectEqual(Status.terminated, calls.second);
    try testing.expectEqual(@as(usize, 1), f.script.stops);
    try f.expectSpent();
    try expectInt(try f.eval("return runs", "q"), 1);

    // From guest code: the native's caller is a frame of the program's.
    f.script.n = 0;
    calls = .{};
    var r2: [1]mh_value = undefined;
    try testing.expectEqual(Status.terminated, capi.mh_eval(f.box, s("callit(work)\nreturn 9"), s("g"), &r2, 1, &n));
    try testing.expectEqual(Status.terminated, calls.first);
    try testing.expectEqual(Status.terminated, calls.second);
    try f.expectSpent();
    try expectInt(try f.eval("return runs", "q"), 2);
}

test "doc 86 P6a: a terminate inside a coroutine unwinds it with the rest" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.eval(
        \\function co()
        \\    return coroutine.wrap(function()
        \\        local x = 1
        \\        x = x + 1
        \\        coroutine.yield(x)
        \\    end)()
        \\end
    , "c");
    try f.breakAt("c", 4);
    f.script.plan = &.{.terminate};
    var r: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(Status.terminated, capi.mh_call(f.box, try f.global("co"), null, 0, &r, 1, &n));
    try testing.expectEqual(@as(usize, 1), f.script.stops);
    try testing.expect(f.box.vm.current == null);
    try f.expectSpent();
    try testing.expectEqual(Status.ok, capi.mh_call(f.box, try f.global("co"), null, 0, &r, 1, &n));
    try expectInt(r[0], 2);
}

test "doc 86 P6a: a terminate in a chunk that runs as a task" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // `await` makes the chunk a task (no wait callback is set); `g` never
    // runs.
    const src =
        \\local function g() return await h() end
        \\local a = 1
        \\a = a + 1
        \\return a
    ;
    try f.breakAt("t", 3);
    f.script.plan = &.{.terminate};
    var r: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(Status.terminated, capi.mh_eval(f.box, s(src), s("t"), &r, 1, &n));
    try testing.expectEqual(@as(usize, 1), f.script.stops);
    try f.expectSpent();
    try testing.expectEqual(Status.ok, capi.mh_eval(f.box, s(src), s("t"), &r, 1, &n));
    try expectInt(r[0], 2);
}

/// `swallow()`: calls the `error` builtin through `mh_call` itself, keeps
/// the status, and returns OK, so no error leaves the native.
const Swallowed = struct { status: Status = .ok };

fn hostSwallowError(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    _ = .{ args, nargs, results, max_results };
    const sw: *Swallowed = @ptrCast(@alignCast(userdata.?));
    var err_fn: mh_value = undefined;
    if (capi.mh_global_get(vm, s("error"), &err_fn) != .ok) return .err_api;
    var msg: mh_value = undefined;
    if (capi.mh_string_new(vm, s("boom"), &msg) != .ok) return .err_api;
    var n: usize = 0;
    sw.status = capi.mh_call(vm, err_fn, (&msg)[0..1], 1, null, 0, &n);
    nresults.* = 0;
    return .ok;
}

test "doc 86 P6a: a native the host calls reports its error to the session, and stops only with a frame of the program's" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var sw: Swallowed = .{};
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("swallow"), &hostSwallowError, &sw, null));
    f.session.setExceptionFilters(.{ .uncaught = true, .caught = true });

    // Inside a callback of guest code's: the error never leaves the host
    // fn, yet it was raised, and the stop is at the guest call.
    _ = try f.eval("local x = 1\nswallow()\nreturn x", "g");
    try testing.expectEqual(Status.err_runtime, sw.status);
    try testing.expectEqual(@as(usize, 1), f.script.stops);
    try testing.expectEqual(session_mod.Reason.exception, f.script.reasons[0]);
    try testing.expectEqual(@as(u32, 2), f.script.lines[0]);

    // The host calls the builtin itself: no frame of the program's, so no
    // stop, and the host gets the error as ever.
    var msg: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_string_new(f.box, s("bare"), &msg));
    var n: usize = 0;
    try testing.expectEqual(Status.err_runtime, capi.mh_call(f.box, try f.global("error"), (&msg)[0..1], 1, null, 0, &n));
    try testing.expectEqualStrings("bare", lastError(f.box));
    try testing.expectEqual(@as(usize, 1), f.script.stops);
}
