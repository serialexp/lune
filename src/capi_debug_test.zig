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
        try testing.expect(!self.box.block.terminate);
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
    try testing.expect(!f.box.block.fatal);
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
    try testing.expect(!f.box.block.fatal);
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
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("callit"), 0, &hostCallTwice, &calls, null));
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
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("swallow"), 0, &hostSwallowError, &sw, null));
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

// ---- the pump: a client through `mh_debug_*` --------------------------------

const Json = std.json.Value;

/// A DAP client behind the host's transport. `write` collects what the
/// adapter sends and reacts by queueing requests; `wait` feeds them, as a
/// host's reader would, or reports the client gone when it has none.
const Client = struct {
    gpa: std.mem.Allocator = testing.allocator,
    handle: ?*capi.DebugHandle = null,
    /// `res:command` or `evt:name` of each message, in order.
    names: std.ArrayList([]u8) = .empty,
    bodies: std.ArrayList([]u8) = .empty,
    /// Framed requests `wait` feeds next.
    pending: std.ArrayList(u8) = .empty,
    seq: i64 = 0,
    react: *const fn (*Client, []const u8, Json) anyerror!void = quiet,
    waits: usize = 0,
    /// Run inside `wait` before it feeds (a test's own move).
    on_wait: ?*const fn (*Client) void = null,
    /// `planClient`: what to send after each stop's stack trace, in order
    /// (then `continue`), and the top line of each stop.
    plan: []const []const u8 = &.{},
    state: usize = 0,
    lines: std.ArrayList(i64) = .empty,

    fn deinit(self: *Client) void {
        self.lines.deinit(self.gpa);
        for (self.names.items) |n| self.gpa.free(n);
        self.names.deinit(self.gpa);
        for (self.bodies.items) |b| self.gpa.free(b);
        self.bodies.deinit(self.gpa);
        self.pending.deinit(self.gpa);
    }

    fn opts(self: *Client, root: []const u8) capi.mh_debug_opts {
        return .{ .wait = &waitC, .write = &writeC, .userdata = self, .source_root = s(root) };
    }

    /// Frame a request into `pending`.
    fn queue(self: *Client, command: []const u8, args: []const u8) !void {
        self.seq += 1;
        var buf: [1024]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "{{\"seq\":{d},\"type\":\"request\",\"command\":\"{s}\",\"arguments\":{s}}}", .{ self.seq, command, args });
        var hdr: [64]u8 = undefined;
        try self.pending.appendSlice(self.gpa, try std.fmt.bufPrint(&hdr, "Content-Length: {d}\r\n\r\n", .{body.len}));
        try self.pending.appendSlice(self.gpa, body);
    }

    /// Feed what is queued now, from the test (the host's reader thread).
    fn send(self: *Client) !void {
        try testing.expectEqual(Status.ok, capi.mh_debug_feed(self.handle, self.pending.items.ptr, self.pending.items.len));
        self.pending.clearRetainingCapacity();
    }

    fn waitC(userdata: ?*anyopaque) callconv(.c) c_int {
        const self: *Client = @ptrCast(@alignCast(userdata.?));
        self.waits += 1;
        if (self.on_wait) |f| f(self);
        if (self.pending.items.len == 0) return 1;
        self.send() catch return 1;
        return 0;
    }

    fn writeC(userdata: ?*anyopaque, bytes: ?[*]const u8, len: usize) callconv(.c) void {
        const self: *Client = @ptrCast(@alignCast(userdata.?));
        self.take(bytes.?[0..len]) catch |e| std.debug.panic("client: {s}", .{@errorName(e)});
    }

    fn take(self: *Client, frame: []const u8) !void {
        const at = std.mem.indexOf(u8, frame, "\r\n\r\n") orelse return error.Unframed;
        const body = try self.gpa.dupe(u8, frame[at + 4 ..]);
        try self.bodies.append(self.gpa, body);
        var parsed = try std.json.parseFromSlice(Json, self.gpa, body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const kind = obj.get("type").?.string;
        const is_event = std.mem.eql(u8, kind, "event");
        const name = if (is_event) obj.get("event").?.string else obj.get("command").?.string;
        const label = try std.fmt.allocPrint(self.gpa, "{s}:{s}", .{ if (is_event) "evt" else "res", name });
        try self.names.append(self.gpa, label);
        try self.react(self, label, parsed.value);
    }

    fn count(self: *const Client, label: []const u8) usize {
        var n: usize = 0;
        for (self.names.items) |x| {
            if (std.mem.eql(u8, x, label)) n += 1;
        }
        return n;
    }

    fn trace(self: *const Client, a: std.mem.Allocator) ![]u8 {
        return std.mem.join(a, " ", self.names.items);
    }

    /// The text of every `output` event, joined.
    fn output(self: *const Client, a: std.mem.Allocator) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        for (self.names.items, self.bodies.items) |n, b| {
            if (!std.mem.eql(u8, n, "evt:output")) continue;
            const o = try std.json.parseFromSliceLeaky(Json, a, b, .{});
            try text.appendSlice(a, o.object.get("body").?.object.get("output").?.string);
        }
        return text.items;
    }

    /// Whether a failed response carried `text` in its message.
    fn failed(self: *const Client, text: []const u8) bool {
        for (self.bodies.items) |b| {
            if (std.mem.indexOf(u8, b, "\"success\":false") != null and std.mem.indexOf(u8, b, text) != null) return true;
        }
        return false;
    }

    fn quiet(_: *Client, _: []const u8, _: Json) anyerror!void {}
};

/// At each stop: a stack trace, then the next request of `plan` (then
/// `continue`). A reverse request that is refused leaves the program
/// stopped, so it is followed by a `continue`.
fn planClient(c: *Client, label: []const u8, msg: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped")) {
        try c.queue("stackTrace", "{\"threadId\":1,\"levels\":1}");
    } else if (std.mem.eql(u8, label, "res:stackTrace")) {
        const top = msg.object.get("body").?.object.get("stackFrames").?.array.items[0].object;
        try c.lines.append(c.gpa, top.get("line").?.integer);
        if (c.state < c.plan.len) {
            try c.queue(c.plan[c.state], "{\"threadId\":1}");
            c.state += 1;
        } else try c.queue("continue", "{}");
    } else if ((std.mem.eql(u8, label, "res:stepBack") or std.mem.eql(u8, label, "res:reverseContinue")) and !msg.object.get("success").?.bool) {
        try c.queue("continue", "{}");
    }
}

/// A VM with a debug handle and no session yet.
const Attached = struct {
    box: *capi.VmBox,
    client: Client = .{},

    fn init(self: *Attached) !void {
        self.* = .{ .box = try capi.createVm(testing.allocator, .{}) };
        var o = self.client.opts("/src");
        try testing.expectEqual(Status.ok, capi.mh_debug_attach(self.box, &o, &self.client.handle));
    }

    fn deinit(self: *Attached) void {
        if (self.client.handle) |h| std.debug.assert(capi.mh_debug_detach(h) == .ok);
        std.debug.assert(capi.mh_vm_free(self.box) == .ok);
        self.client.deinit();
    }

    fn eval(self: *Attached, src: []const u8, name: []const u8) !mh_value {
        var r: [1]mh_value = undefined;
        var n: usize = 0;
        const st = capi.mh_eval(self.box, s(src), s(name), &r, 1, &n);
        if (st != .ok) std.debug.print("eval: {s} ({s})\n", .{ @tagName(st), lastError(self.box) });
        try testing.expectEqual(Status.ok, st);
        return if (n == 0) capi.mh_nil() else r[0];
    }

    fn call(self: *Attached, name: []const u8) !mh_value {
        var f: mh_value = undefined;
        try testing.expectEqual(Status.ok, capi.mh_global_get(self.box, s(name), &f));
        var r: [1]mh_value = undefined;
        var n: usize = 0;
        const st = capi.mh_call(self.box, f, null, 0, &r, 1, &n);
        if (st != .ok) std.debug.print("call: {s} ({s})\n", .{ @tagName(st), lastError(self.box) });
        try testing.expectEqual(Status.ok, st);
        return if (n == 0) capi.mh_nil() else r[0];
    }

    fn poll(self: *Attached) !void {
        try testing.expectEqual(Status.ok, capi.mh_debug_poll(self.client.handle));
    }

    /// initialize, attach, then `extra`, then configurationDone, served at
    /// a poll.
    fn connect(self: *Attached, extra: []const [2][]const u8) !void {
        return self.connectWith("{}", extra);
    }

    /// `connect`, with `attach_args` as the attach request's arguments.
    fn connectWith(self: *Attached, attach_args: []const u8, extra: []const [2][]const u8) !void {
        try self.client.queue("initialize", "{}");
        try self.client.queue("attach", attach_args);
        for (extra) |e| try self.client.queue(e[0], e[1]);
        try self.client.queue("configurationDone", "{}");
        try self.client.send();
        try self.poll();
    }
};

fn stackThenContinue(c: *Client, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped")) {
        try c.queue("stackTrace", "{\"threadId\":1}");
        try c.queue("continue", "{}");
    }
}

const main_src =
    \\function work()
    \\    local a = 1
    \\    print("worked")
    \\    return a + 1
    \\end
;

test "doc 86 P6a: a stop inside mh_call is served through the host's wait" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    t.client.react = stackThenContinue;
    _ = try t.eval(main_src, "main.mah");
    try t.connect(&.{.{ "setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":3}]}" }});
    try expectInt(try t.call("work"), 2);
    try testing.expect(t.client.waits >= 1);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "res:initialize evt:initialized res:attach res:setBreakpoints res:configurationDone " ++
            "evt:stopped res:stackTrace res:continue evt:output",
        try t.client.trace(a),
    );
    // The breakpoint was verified under the client's path for the chunk.
    const bp = try std.json.parseFromSliceLeaky(Json, a, t.client.bodies.items[3], .{});
    try testing.expect(bp.object.get("body").?.object.get("breakpoints").?.array.items[0].object.get("verified").?.bool);
    // The host captured the output, and the client got it when the host's
    // call returned.
    try testing.expectEqualStrings("worked\n", try t.client.output(a));
    const out = capi.mh_output(t.box);
    try testing.expectEqualStrings("worked\n", out.ptr.?[0..out.len]);
}

// ---- history in an attach session (doc 86 §9.6, P6c) ------------------

/// The `supportsStepBack` of the `initialize` response.
fn stepBackOffered(c: *const Client) !bool {
    for (c.names.items, c.bodies.items) |n, b| {
        if (!std.mem.eql(u8, n, "res:initialize")) continue;
        const v = try std.json.parseFromSlice(Json, testing.allocator, b, .{});
        defer v.deinit();
        return v.value.object.get("body").?.object.get("supportsStepBack").?.bool;
    }
    return error.NoInitialize;
}

test "doc 86 P6c: an attach session keeps history from the attach, and steps back across the host's entries" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    t.client.react = planClient;
    // Stop 1, in the first call: on. Stop 2, the second call's first line:
    // back twice, into the first call, then forward to the present.
    t.client.plan = &.{ "continue", "stepBack", "stepBack", "continue" };
    _ = try t.eval(main_src, "main.mah");
    try t.connectWith("{\"verifyFrontier\":true}", &.{.{ "setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":2}]}" }});
    try testing.expect(try stepBackOffered(&t.client));
    try testing.expect(t.box.vm.host_flags.logged);
    try expectInt(try t.call("work"), 2);
    try expectInt(try t.call("work"), 2);
    try testing.expectEqualSlices(i64, &.{ 2, 2, 4, 3, 2 }, t.client.lines.items);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try t.client.output(a);
    try testing.expect(std.mem.indexOf(u8, out, "history: the program is at an earlier point") != null);
    try testing.expect(std.mem.indexOf(u8, out, "history: back at the present") != null);
    try testing.expect(std.mem.indexOf(u8, out, "differs from the live run") == null);
    try testing.expect(std.mem.indexOf(u8, out, "diverged") == null);
    // The program printed once per call, though the past was replayed.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "worked\n"));
    const host_out = capi.mh_output(t.box);
    try testing.expectEqualStrings("worked\nworked\n", host_out.ptr.?[0..host_out.len]);
    // Detaching frees the history, and the box no longer records.
    try testing.expectEqual(Status.ok, capi.mh_debug_detach(t.client.handle));
    t.client.handle = null;
    try testing.expect(!t.box.vm.host_flags.logged);
    try testing.expect(t.box.vm.effect_mode != .record);
    try expectInt(try t.call("work"), 2);
}

test "doc 86 P6c: an attach served while the host's call runs starts history once the call returns" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    t.client.react = planClient;
    // Call 1 stops on entry (line 2): no history yet. Then at the
    // breakpoint (line 4). Call 2 at the breakpoint: back one line, then
    // forward to the present.
    t.client.plan = &.{ "stepBack", "continue", "stepBack", "continue" };
    _ = try t.eval(main_src, "main.mah");
    try t.client.queue("initialize", "{}");
    try t.client.send();
    try t.poll();
    try t.client.queue("attach", "{\"stopOnEntry\":true}");
    try t.client.queue("setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":4}]}");
    try t.client.queue("configurationDone", "{}");
    try t.client.send();
    try expectInt(try t.call("work"), 2);
    try testing.expect(t.client.failed("history starts once the host's call returns"));
    try testing.expect(t.box.vm.host_flags.logged);
    try expectInt(try t.call("work"), 2);
    try testing.expectEqualSlices(i64, &.{ 2, 4, 4, 3, 4 }, t.client.lines.items);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try t.client.output(arena.allocator());
    try testing.expect(std.mem.indexOf(u8, out, "history: back at the present") != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "worked\n"));
}

const roll_src =
    \\function roll()
    \\    local r = math.random(1000)
    \\    io.write("rolled ", r, "\n")
    \\    return r
    \\end
;

test "doc 86 P6c: a program that used random and io before the attach restores as it was" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    t.client.react = planClient;
    t.client.plan = &.{ "stepBack", "continue" };
    _ = try t.eval("pre = math.random(1000) io.write(\"before\\n\")", "pre.mah");
    _ = try t.eval(roll_src, "main.mah");
    try t.connectWith("{\"verifyFrontier\":true}", &.{.{ "setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":3}]}" }});
    const v = try t.call("roll");
    try testing.expectEqualSlices(i64, &.{ 3, 2, 3 }, t.client.lines.items);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try t.client.output(arena.allocator());
    try testing.expect(std.mem.indexOf(u8, out, "differs from the live run") == null);
    try testing.expect(std.mem.indexOf(u8, out, "diverged") == null);
    // Printed once, with the value the call returned.
    var buf: [32]u8 = undefined;
    var n: i64 = undefined;
    try testing.expectEqual(Status.ok, capi.mh_value_int(v, &n));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, try std.fmt.bufPrint(&buf, "rolled {d}\n", .{n})));
}

test "doc 86 P6c: an attach without history refuses the reverse requests" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    t.client.react = planClient;
    t.client.plan = &.{ "stepBack", "reverseContinue" };
    _ = try t.eval(main_src, "main.mah");
    try t.connectWith("{\"history\":false}", &.{.{ "setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":3},{\"line\":4}]}" }});
    try testing.expect(!t.box.vm.host_flags.logged);
    try expectInt(try t.call("work"), 2);
    try testing.expectEqualSlices(i64, &.{ 3, 4 }, t.client.lines.items);
    try testing.expect(t.client.failed("\"command\":\"stepBack\",\"message\":\"the session was attached without history\""));
    try testing.expect(t.client.failed("\"command\":\"reverseContinue\",\"message\":\"the session was attached without history\""));
}

fn disconnectAtStop(c: *Client, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped")) try c.queue("disconnect", "{}");
}

fn callWork(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    _ = .{ userdata, args, nargs };
    var f: mh_value = undefined;
    if (capi.mh_global_get(vm, s("work"), &f) != .ok) return .err_api;
    // Busy: no poll may run inside a callback.
    const h = (vm.?).debug_handle.?;
    if (capi.mh_debug_poll(h) != .err_api) return .err_api;
    return capi.mh_call(vm, f, null, 0, results, max_results, nresults);
}

test "doc 86 P6a: a stop in a nested mh_call, then disconnect: the host goes on and the session is detached on the way out" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    t.client.react = disconnectAtStop;
    try testing.expectEqual(Status.ok, capi.mh_register_fn(t.box, s("callwork"), 0, &callWork, null, null));
    _ = try t.eval(main_src, "main.mah");
    _ = try t.eval("function outer() return callwork() end", "outer.mah");
    try t.connect(&.{.{ "setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":2}]}" }});
    try testing.expect(t.box.vm.debug != null);
    try expectInt(try t.call("outer"), 2);
    try testing.expectEqual(@as(usize, 1), t.client.count("evt:stopped"));
    try testing.expectEqual(@as(usize, 1), t.client.count("res:disconnect"));
    // Inert, then detached at the outermost entry's exit: the JIT runs
    // again, and the breakpoint stops nothing.
    try testing.expect(t.box.vm.debug == null);
    try testing.expect(!t.client.handle.?.pump.attached());
    try expectInt(try t.call("outer"), 2);
    try testing.expectEqual(@as(usize, 1), t.client.count("evt:stopped"));
    try testing.expectEqual(@as(usize, 0), t.client.count("evt:terminated"));
}

test "doc 86 P6a: a handle with no client costs nothing; the first client is served at the next poll" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.eval("function step(x) return x + 1 end", "loop.mah");
    var f: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_global_get(t.box, s("step"), &f));
    var r: [1]mh_value = undefined;
    var n: usize = 0;
    const chain_before = if (capi.hostcall_asm) capi.hostcall_counts.chain else 0;
    for (0..2000) |i| {
        const arg = capi.mh_int(@intCast(i));
        try testing.expectEqual(Status.ok, capi.mh_call(t.box, f, (&arg)[0..1], 1, &r, 1, &n));
    }
    // The hand-written entry took every call: nothing of the handle is
    // in its way.
    if (capi.hostcall_asm) try testing.expectEqual(chain_before + 2000, capi.hostcall_counts.chain);
    // Fed while the host runs: queued, and nothing looks at it yet.
    try t.client.queue("initialize", "{}");
    try t.client.send();
    const arg = capi.mh_int(1);
    try testing.expectEqual(Status.ok, capi.mh_call(t.box, f, (&arg)[0..1], 1, &r, 1, &n));
    try testing.expect(t.box.vm.debug == null);
    try testing.expectEqual(@as(usize, 0), t.client.names.items.len);
    try t.poll();
    try testing.expect(t.box.vm.debug != null);
    try testing.expectEqual(@as(usize, 1), t.client.count("res:initialize"));
}

/// At its first wait the client closes its connection, and a new client
/// sends its `initialize`.
/// Detach from inside a callback: the session in use ends now, and the
/// handle stays (pending) until the outermost entry returns.
fn detachInCallback(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    _ = .{ args, nargs, results, max_results };
    nresults.* = 0;
    const client: *Client = @ptrCast(@alignCast(userdata.?));
    const box = vm.?;
    const h = box.debug_handle.?;
    if (capi.mh_debug_detach(h) != .ok) return .err_api;
    client.handle = null;
    // Not freed yet: the session's frames may still be below this one.
    if (box.debug_handle != h or !h.detach_pending) return .err_api;
    // The host's code goes on, and calls into guest code again.
    var f: mh_value = undefined;
    if (capi.mh_global_get(vm, s("work"), &f) != .ok) return .err_api;
    var r: [1]mh_value = undefined;
    var n: usize = 0;
    return capi.mh_call(vm, f, null, 0, &r, 1, &n);
}

test "doc 86 P6a: a detach inside a callback ends the session now and frees the handle when the host's call returns" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.eval(main_src, "main.mah");
    try testing.expectEqual(Status.ok, capi.mh_register_fn(t.box, s("detach_me"), 0, &detachInCallback, &t.client, null));
    _ = try t.eval("function outer() detach_me() end", "outer.mah");
    try t.connect(&.{.{ "setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":3}]}" }});
    const writes = t.client.names.items.len;
    _ = try t.call("outer");
    // The breakpoint in `work` did not stop: the session had ended, and the
    // client heard nothing more through the host's callbacks. Before it
    // ended, the session (which records, by default) said once that
    // `detach_me` is neither pure nor an effect (doc 86 §9.6).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("evt:output evt:output", try std.mem.join(arena.allocator(), " ", t.client.names.items[writes..]));
    try testing.expect(std.mem.indexOf(u8, try t.client.output(arena.allocator()), "'detach_me' is neither MH_FN_PURE nor MH_FN_EFFECT") != null);
    try testing.expectEqual(@as(usize, 0), t.client.count("evt:stopped"));
    try testing.expectEqual(@as(?*capi.DebugHandle, null), t.box.debug_handle);
    try testing.expect(t.box.vm.debug == null);
    // A new handle can be attached.
    var o = t.client.opts("/src");
    try testing.expectEqual(Status.ok, capi.mh_debug_attach(t.box, &o, &t.client.handle));
}

fn detachNoSession(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    _ = .{ args, nargs, results, max_results };
    nresults.* = 0;
    const client: *Client = @ptrCast(@alignCast(userdata.?));
    if (capi.mh_debug_detach(vm.?.debug_handle.?) != .ok) return .err_api;
    client.handle = null;
    // With no session nothing in the VM refers to the handle: freed now.
    return if (vm.?.debug_handle == null) .ok else .err_api;
}

test "doc 86 P6a: a detach inside a callback with no session frees the handle at once" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    try testing.expectEqual(Status.ok, capi.mh_register_fn(t.box, s("detach_me"), 0, &detachNoSession, &t.client, null));
    _ = try t.eval("detach_me()", "main.mah");
    try testing.expectEqual(@as(?*capi.DebugHandle, null), t.box.debug_handle);
}

fn reconnectInWait(c: *Client) void {
    std.debug.assert(capi.mh_debug_close(c.handle) == .ok);
    c.pending.clearRetainingCapacity();
    c.queue("initialize", "{}") catch unreachable;
    c.on_wait = null;
}

test "doc 86 P6a: a client that reconnects while its session is stopped gets a session of its own once the host is idle" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    _ = try t.eval(main_src, "main.mah");
    try t.connect(&.{.{ "setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":2}]}" }});
    t.client.on_wait = reconnectInWait;
    // The old session reads end of input at its stop and goes inert; the
    // new client's message waits for a poll.
    try expectInt(try t.call("work"), 2);
    try testing.expectEqual(@as(usize, 1), t.client.count("res:initialize"));
    try testing.expect(t.box.vm.debug == null);
    try t.poll();
    try testing.expectEqual(@as(usize, 2), t.client.count("res:initialize"));
    try testing.expect(t.box.vm.debug != null);
}

test "doc 86 P6a: close drops what a connection left, and the next feed starts clean" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    // Close before the first poll: nothing is served.
    try t.client.queue("initialize", "{}");
    try t.client.send();
    try testing.expectEqual(Status.ok, capi.mh_debug_close(t.client.handle));
    try t.poll();
    try testing.expect(t.box.vm.debug == null);
    try testing.expectEqual(@as(usize, 0), t.client.names.items.len);
    // Half a frame, then close: none of it reaches the next client.
    const partial = "Content-Length: 40\r\n\r\n{\"seq\":1,";
    try testing.expectEqual(Status.ok, capi.mh_debug_feed(t.client.handle, partial.ptr, partial.len));
    try testing.expectEqual(Status.ok, capi.mh_debug_close(t.client.handle));
    try t.client.queue("initialize", "{}");
    try t.client.send();
    try t.poll();
    try testing.expectEqual(@as(usize, 1), t.client.count("res:initialize"));
    try testing.expectEqual(@as(usize, 2), t.client.names.items.len);
}

test "doc 86 P6a: a full queue takes nothing; a second attach and mh_vm_free are refused" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    t.client.handle.?.pump.max_queue_bytes = 64;
    try t.client.queue("initialize", "{}");
    try t.client.queue("attach", "{}");
    try testing.expectEqual(Status.err_api, capi.mh_debug_feed(t.client.handle, t.client.pending.items.ptr, t.client.pending.items.len));
    try t.poll();
    try testing.expect(t.box.vm.debug == null);
    var other: Client = .{};
    defer other.deinit();
    var o = other.opts("");
    var h2: ?*capi.DebugHandle = null;
    try testing.expectEqual(Status.err_api, capi.mh_debug_attach(t.box, &o, &h2));
    var bad = t.client.opts("");
    bad.wait = null;
    try testing.expectEqual(Status.err_api, capi.mh_debug_attach(t.box, &bad, &h2));
    try testing.expectEqual(Status.err_api, capi.mh_vm_free(t.box));
}

/// `poison()`: ask for the VM to be interrupted, which nothing may catch.
fn poison(vm: ?*capi.VmBox, _: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    vm.?.vm.heap.requestInterrupt();
    nresults.* = 0;
    return .ok;
}

test "doc 86 P6a: a VM a fatal error ended lets go of its debugger, and is freed" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    try testing.expectEqual(Status.ok, capi.mh_register_fn(t.box, s("poison"), capi.MH_FN_EFFECT, &poison, null, null));
    try t.connect(&.{});
    _ = try t.eval("function spin() poison() while true do end end", "w");
    var n: usize = 0;
    try testing.expectEqual(Status.err_runtime, capi.mh_eval(t.box, s("spin()"), s("x"), null, 0, &n));
    try testing.expectEqualStrings("interrupted", lastError(t.box));
    // Attached: still refused. Detached: gone at once, since no entry is
    // left to end the session first.
    try testing.expectEqual(Status.err_api, capi.mh_vm_free(t.box));
    try testing.expectEqual(Status.ok, capi.mh_debug_detach(t.client.handle));
    t.client.handle = null;
    try testing.expect(t.box.debug_handle == null and t.box.vm.debug == null);
}

fn callInWrite(c: *Client, label: []const u8, _: Json) anyerror!void {
    _ = label;
    // Inside the host's write only feed and close may be called.
    const box = c.handle.?.box;
    var r: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(Status.err_api, capi.mh_eval(box, s("return 1"), s("x"), &r, 1, &n));
    try testing.expectEqual(Status.ok, capi.mh_debug_feed(c.handle, null, 0));
}

test "doc 86 P6a: inside the host's write, entries are refused" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    t.client.react = callInWrite;
    try t.client.queue("initialize", "{}");
    try t.client.send();
    try t.poll();
    try testing.expectEqual(@as(usize, 2), t.client.names.items.len);
    try testing.expect(!t.box.block.servicing);
}

test "doc 86 P6a: detach puts the host's writers back and tells the client" {
    var t: Attached = undefined;
    try t.init();
    defer t.deinit();
    try t.connect(&.{});
    try testing.expect(t.box.vm.out != &t.box.out_sink.writer);
    try testing.expectEqual(Status.ok, capi.mh_debug_detach(t.client.handle));
    t.client.handle = null;
    try testing.expect(t.box.vm.out == &t.box.out_sink.writer);
    try testing.expect(t.box.vm.err == &t.box.err_sink.writer);
    try testing.expect(t.box.vm.debug == null);
    try testing.expectEqualStrings("evt:terminated", t.client.names.items[t.client.names.items.len - 1]);
}

test "doc 86 P6a: feeding and serving many small requests allocates a bounded number of times each" {
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    const box = try capi.createVm(counting.allocator(), .{});
    var client: Client = .{};
    defer client.deinit();
    var o = client.opts("");
    try testing.expectEqual(Status.ok, capi.mh_debug_attach(box, &o, &client.handle));
    try client.queue("initialize", "{}");
    try client.queue("attach", "{}");
    try client.send();
    try testing.expectEqual(Status.ok, capi.mh_debug_poll(client.handle));

    const requests = 10_000;
    const before = counting.allocations;
    for (0..requests) |_| try client.queue("threads", "{}");
    try client.send();
    const fed = counting.allocations - before;
    // One body each, and the queue's growth.
    try testing.expect(fed <= requests + 64);
    const before_serve = counting.allocations;
    try testing.expectEqual(Status.ok, capi.mh_debug_poll(client.handle));
    const served = counting.allocations - before_serve;
    try testing.expectEqual(@as(usize, requests), client.count("res:threads"));
    try testing.expect(served <= 4 * requests);

    try testing.expectEqual(Status.ok, capi.mh_debug_detach(client.handle));
    try testing.expectEqual(Status.ok, capi.mh_vm_free(box));
}

// ---- the TCP helper (doc 86 §9.4) -------------------------------------------

const net = std.Io.net;
const debug_tcp = @import("debug_tcp.zig");

/// A DAP client on a real loopback connection.
const TcpClient = struct {
    stream: net.Stream,
    rbuf: [8192]u8,
    reader: net.Stream.Reader,

    fn io() std.Io {
        return mahina.io.hostIo();
    }

    fn open(self: *TcpClient, port: u16) !void {
        const addr: net.IpAddress = .{ .ip4 = .loopback(port) };
        self.stream = try addr.connect(io(), .{ .mode = .stream });
        self.reader = self.stream.reader(io(), &self.rbuf);
    }

    fn close(self: *TcpClient) void {
        self.stream.close(io());
    }

    fn writeAll(self: *TcpClient, bytes: []const u8) !void {
        var wb: [512]u8 = undefined;
        var w = self.stream.writer(io(), &wb);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
    }

    fn request(self: *TcpClient, seq: u32, command: []const u8) !void {
        var buf: [256]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "{{\"seq\":{d},\"type\":\"request\",\"command\":\"{s}\",\"arguments\":{{}}}}", .{ seq, command });
        var frame: [320]u8 = undefined;
        try self.writeAll(try std.fmt.bufPrint(&frame, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
    }

    /// The next message's body, or null once the helper dropped the
    /// connection (its FIN, or a reset when it left bytes unread).
    fn next(self: *TcpClient, a: std.mem.Allocator) !?[]u8 {
        const r = &self.reader.interface;
        const line = r.takeDelimiterInclusive('\n') catch return null;
        const prefix = "Content-Length: ";
        try testing.expect(std.mem.startsWith(u8, line, prefix));
        const n = try std.fmt.parseInt(usize, std.mem.trimEnd(u8, line[prefix.len..], "\r\n"), 10);
        const blank = r.takeDelimiterInclusive('\n') catch return null;
        try testing.expectEqualStrings("\r\n", blank);
        const body = try a.alloc(u8, n);
        r.readSliceAll(body) catch return null;
        return body;
    }

    /// The next message's `res:command` / `evt:name`, or null at the end.
    fn nextLabel(self: *TcpClient, a: std.mem.Allocator) !?[]u8 {
        const body = try self.next(a) orelse return null;
        const v = try std.json.parseFromSliceLeaky(Json, a, body, .{});
        const kind = v.object.get("type").?.string;
        if (std.mem.eql(u8, kind, "event")) return try std.fmt.allocPrint(a, "evt:{s}", .{v.object.get("event").?.string});
        return try std.fmt.allocPrint(a, "res:{s}", .{v.object.get("command").?.string});
    }
};

/// A VM with a TCP debug handle.
const TcpAttached = struct {
    box: *capi.VmBox,
    handle: ?*capi.DebugHandle = null,
    port: u16 = 0,

    fn init(self: *TcpAttached) !void {
        self.* = .{ .box = try capi.createVm(testing.allocator, .{}) };
        try testing.expectEqual(Status.ok, capi.mh_debug_attach_tcp(self.box, 0, s("/src"), &self.port, &self.handle));
        try testing.expect(self.port != 0);
    }

    fn deinit(self: *TcpAttached) void {
        if (self.handle) |h| std.debug.assert(capi.mh_debug_detach(h) == .ok);
        std.debug.assert(capi.mh_vm_free(self.box) == .ok);
    }

    fn server(self: *TcpAttached) *debug_tcp.Server {
        return self.handle.?.tcp.?;
    }

    /// Block, as a stopped session would, until the helper has fed a
    /// frame that waits to be served.
    fn waitFed(self: *TcpAttached) void {
        const h = self.handle.?;
        while (!h.pump.hasQueued()) _ = debug_tcp.Server.waitC(self.server());
    }

    fn poll(self: *TcpAttached) !void {
        try testing.expectEqual(Status.ok, capi.mh_debug_poll(self.handle));
    }
};

test "doc 86 P6a tcp: a client is served at a poll, and detach tells it and lets it go" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: TcpAttached = undefined;
    try t.init();
    var detached = false;
    defer if (!detached) t.deinit();

    var c: TcpClient = undefined;
    try c.open(t.port);
    defer c.close();
    try c.request(1, "initialize");
    t.waitFed();
    try t.poll();
    try testing.expectEqualStrings("res:initialize", (try c.nextLabel(a)).?);
    try testing.expectEqualStrings("evt:initialized", (try c.nextLabel(a)).?);
    try testing.expect(t.handle.?.pump.attached());

    // The helper is the handle's only feeder.
    try testing.expectEqual(Status.err_api, capi.mh_debug_feed(t.handle, "x", 1));
    try testing.expectEqual(Status.err_api, capi.mh_debug_close(t.handle));
    // One handle per VM, TCP or not.
    var other: ?*capi.DebugHandle = null;
    try testing.expectEqual(Status.err_api, capi.mh_debug_attach_tcp(t.box, 0, .{}, null, &other));
    try testing.expectEqual(Status.err_api, capi.mh_vm_free(t.box));

    try testing.expectEqual(Status.ok, capi.mh_debug_detach(t.handle));
    t.handle = null;
    try testing.expectEqualStrings("evt:terminated", (try c.nextLabel(a)).?);
    try testing.expectEqual(@as(?[]u8, null), try c.next(a));
    t.deinit();
    detached = true;
}

test "doc 86 P6a tcp: the newest client wins, and the old one hears nothing of it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: TcpAttached = undefined;
    try t.init();
    defer t.deinit();

    var old: TcpClient = undefined;
    try old.open(t.port);
    defer old.close();
    try old.request(1, "initialize");
    t.waitFed();
    try t.poll();
    try testing.expectEqualStrings("res:initialize", (try old.nextLabel(a)).?);
    try testing.expectEqualStrings("evt:initialized", (try old.nextLabel(a)).?);

    // A restarted editor connects while the old socket is still open.
    var new: TcpClient = undefined;
    try new.open(t.port);
    defer new.close();
    try new.request(1, "initialize");
    // The old connection is ended, and its session's `terminated` reaches
    // no one: the old client sees only the end.
    try testing.expectEqual(@as(?[]u8, null), try old.next(a));
    t.waitFed();
    // The first poll lets the old session go; the next serves the new one.
    try t.poll();
    try t.poll();
    try testing.expectEqualStrings("res:initialize", (try new.nextLabel(a)).?);
    try testing.expectEqualStrings("evt:initialized", (try new.nextLabel(a)).?);
}

test "doc 86 P6a tcp: a connection that is not DAP framing is dropped before a byte is fed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: TcpAttached = undefined;
    try t.init();
    defer t.deinit();
    const pump = &t.handle.?.pump;

    const bad = [_][]const u8{
        // A browser's request, even one carrying a Content-Length.
        "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\n\r\n{}",
        // Any second header.
        "Content-Length: 2\r\nContent-Type: application/json\r\n\r\n{}",
        // A bare LF line ending.
        "Content-Length: 2\n\n{}",
        // A header block with no length.
        "\r\n{}",
        // A frame the queue could never hold.
        "Content-Length: 99999999\r\n\r\n{}",
    };
    for (bad) |bytes| {
        var c: TcpClient = undefined;
        try c.open(t.port);
        defer c.close();
        try c.writeAll(bytes);
        try testing.expectEqual(@as(?[]u8, null), try c.next(a));
    }
    try t.poll();
    try testing.expectEqual(@as(u64, 0), pump.fedTotal());
    try testing.expect(!pump.attached());
}

test "doc 86 P6a tcp: a reader the full queue refuses waits for room, and every frame is served" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: TcpAttached = undefined;
    try t.init();
    defer t.deinit();
    const pump = &t.handle.?.pump;
    // Room for one queued request at a time (each frame is about 85 bytes).
    pump.max_queue_bytes = 100;

    var c: TcpClient = undefined;
    try c.open(t.port);
    defer c.close();
    var frames: std.ArrayList(u8) = .empty;
    defer frames.deinit(testing.allocator);
    // All three in one write: the reader has the second while the first is
    // still queued.
    for ([_][]const u8{ "initialize", "threads", "threads" }, 1..) |command, seq| {
        var buf: [256]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "{{\"seq\":{d},\"type\":\"request\",\"command\":\"{s}\",\"arguments\":{{}}}}", .{ seq, command });
        var hdr: [64]u8 = undefined;
        try frames.appendSlice(testing.allocator, try std.fmt.bufPrint(&hdr, "Content-Length: {d}\r\n\r\n", .{body.len}));
        try frames.appendSlice(testing.allocator, body);
    }
    try c.writeAll(frames.items);
    while (pump.fedTotal() < 3 or pump.hasQueued()) {
        if (pump.hasQueued()) try t.poll() else _ = debug_tcp.Server.waitC(t.server());
    }
    var responses: usize = 0;
    while (responses < 3) {
        const label = (try c.nextLabel(a)) orelse return error.TestUnexpectedResult;
        if (std.mem.startsWith(u8, label, "res:")) responses += 1;
    }
    try testing.expect(t.server().rooms >= 1);
}
