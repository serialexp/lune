//! The adapter, driven the way a client drives it: a scripted client reacts
//! to each message the adapter sends by queueing the requests it would send
//! next. No threads and no I/O: a blocking receive with nothing queued means
//! the client is silent for good, so it reads as end of input.

const std = @import("std");
const testing = std.testing;
const adapter_mod = @import("adapter.zig");
const interp = @import("../interp.zig");
const debug = @import("../debug.zig");

const Allocator = std.mem.Allocator;
const Adapter = adapter_mod.Adapter;
const Session = debug.Session;
const Vm = interp.Vm;
const Json = std.json.Value;

const program_path = "/t/a.lua";

const Script = struct {
    gpa: Allocator,
    queue: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    /// Every message the adapter sent, as text.
    log: std.ArrayList([]u8) = .empty,
    /// `kind:name` of each, in order: `res:launch`, `evt:stopped`, ...
    names: std.ArrayList([]u8) = .empty,
    seq: i64 = 0,
    session: ?*Session = null,
    react: *const fn (*Script, []const u8, Json) anyerror!void,
    source: [:0]const u8,
    /// Free for the client's use.
    state: usize = 0,
    clock: u64 = 0,
    /// The line each stop reported, from the stack trace the client asks for.
    lines: std.ArrayList(i64) = .empty,
    /// The first frame id of the first stack trace.
    first_frame: i64 = 0,
    /// Requests the adapter answered with `success: false`, as `command: message`.
    failures: std.ArrayList([]u8) = .empty,
    /// Whether the host offers `renew` (and so `restart`).
    can_renew: bool = true,
    /// `renew` refuses, as a host that cannot build a VM would.
    renew_fails: bool = false,
    /// Times `renew` rebuilt the VM.
    renews: usize = 0,
    /// The program as it reads after a restart: edited since the launch.
    next_source: ?[:0]const u8 = null,

    fn deinit(self: *Script) void {
        for (self.queue.items) |b| self.gpa.free(b);
        self.queue.deinit(self.gpa);
        for (self.log.items) |b| self.gpa.free(b);
        self.log.deinit(self.gpa);
        for (self.names.items) |b| self.gpa.free(b);
        self.names.deinit(self.gpa);
        for (self.failures.items) |b| self.gpa.free(b);
        self.failures.deinit(self.gpa);
        self.lines.deinit(self.gpa);
    }

    /// The text of every `output` event of `category`, joined.
    fn output(self: *Script, a: Allocator, category: []const u8) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        for (self.names.items, self.log.items) |n, body| {
            if (!std.mem.eql(u8, n, "evt:output")) continue;
            const o = try std.json.parseFromSlice(Json, a, body, .{});
            if (!std.mem.eql(u8, field(o.value, &.{ "body", "category" }).string, category)) continue;
            try text.appendSlice(a, field(o.value, &.{ "body", "output" }).string);
        }
        return text.items;
    }

    fn failed(self: *const Script, needle: []const u8) bool {
        for (self.failures.items) |f| {
            if (std.mem.indexOf(u8, f, needle) != null) return true;
        }
        return false;
    }

    fn push(self: *Script, command: []const u8, args: []const u8) !void {
        self.seq += 1;
        const body = try std.fmt.allocPrint(self.gpa, "{{\"seq\":{d},\"type\":\"request\",\"command\":\"{s}\",\"arguments\":{s}}}", .{ self.seq, command, args });
        try self.queue.append(self.gpa, body);
    }

    /// Wake the running program, as the host's reader thread does.
    fn wake(self: *Script) void {
        if (self.session) |s| s.notifyRequests();
    }

    fn host(self: *Script) adapter_mod.Host {
        return .{
            .ctx = self,
            .recv = recv,
            .send = send,
            .watch = watch,
            .now_ns = nowNs,
            .read_file = readFile,
            .configure = configure,
            .renew = if (self.can_renew) renew else null,
        };
    }

    fn renew(ctx: *anyopaque, vm: *Vm) ?[]const u8 {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (self.renew_fails) return "restart: no VM for you";
        const fresh = Vm.init(self.gpa) catch return "restart: out of memory";
        vm.deinit();
        vm.* = fresh;
        self.renews += 1;
        if (self.next_source) |src| self.source = src;
        return null;
    }

    fn recv(ctx: *anyopaque, gpa: Allocator, block: bool) adapter_mod.Recv {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (self.head == self.queue.items.len) return if (block) .eof else .empty;
        const b = self.queue.items[self.head];
        self.head += 1;
        return .{ .body = gpa.dupe(u8, b) catch return .eof };
    }

    fn send(ctx: *anyopaque, body: []const u8) void {
        const self: *Script = @ptrCast(@alignCast(ctx));
        self.deliver(body) catch |e| std.debug.panic("scripted client: {s}", .{@errorName(e)});
    }

    fn deliver(self: *Script, body: []const u8) !void {
        const copy = try self.gpa.dupe(u8, body);
        try self.log.append(self.gpa, copy);
        var parsed = try std.json.parseFromSlice(Json, self.gpa, copy, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const kind = obj.get("type").?.string;
        const name = if (std.mem.eql(u8, kind, "response")) obj.get("command").?.string else obj.get("event").?.string;
        const label = try std.fmt.allocPrint(self.gpa, "{s}:{s}", .{ if (std.mem.eql(u8, kind, "event")) "evt" else "res", name });
        try self.names.append(self.gpa, label);
        if (std.mem.eql(u8, kind, "response") and !obj.get("success").?.bool) {
            try self.failures.append(self.gpa, try std.fmt.allocPrint(self.gpa, "{s}: {s}", .{ name, obj.get("message").?.string }));
        }
        try self.react(self, label, parsed.value);
    }

    fn watch(ctx: *anyopaque, s: ?*Session) void {
        const self: *Script = @ptrCast(@alignCast(ctx));
        self.session = s;
    }

    fn nowNs(ctx: *anyopaque) u64 {
        const self: *Script = @ptrCast(@alignCast(ctx));
        self.clock += 1;
        return self.clock;
    }

    fn readFile(ctx: *anyopaque, gpa: Allocator, path: []const u8) ?[:0]u8 {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, path, program_path)) return null;
        return gpa.dupeSentinel(u8, self.source, 0) catch null;
    }

    fn configure(_: *anyopaque, _: *Vm, _: adapter_mod.LaunchConfig) ?[]const u8 {
        return null;
    }

    /// The most recent message named `label`, parsed.
    fn last(self: *Script, label: []const u8) !std.json.Parsed(Json) {
        var i = self.names.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.names.items[i], label)) return std.json.parseFromSlice(Json, self.gpa, self.log.items[i], .{});
        }
        return error.NotSent;
    }

    /// The `n`th (from 0) message named `label`, parsed.
    fn nth(self: *Script, label: []const u8, n: usize) !std.json.Parsed(Json) {
        var seen: usize = 0;
        for (self.names.items, self.log.items) |name, body| {
            if (!std.mem.eql(u8, name, label)) continue;
            if (seen == n) return std.json.parseFromSlice(Json, self.gpa, body, .{});
            seen += 1;
        }
        return error.NotSent;
    }

    fn count(self: *const Script, label: []const u8) usize {
        var n: usize = 0;
        for (self.names.items) |x| {
            if (std.mem.eql(u8, x, label)) n += 1;
        }
        return n;
    }

    /// All names joined with spaces, for one comparison.
    fn trace(self: *const Script, a: Allocator) ![]u8 {
        return std.mem.join(a, " ", self.names.items);
    }
};

fn field(v: Json, comptime path: []const []const u8) Json {
    var cur = v;
    inline for (path) |p| cur = cur.object.get(p).?;
    return cur;
}

/// Run `source` under an adapter whose client is `react`, queueing
/// `opening` first. The caller inspects the script afterwards.
fn drive(script: *Script, opening: []const [2][]const u8) !u8 {
    for (opening) |o| try script.push(o[0], o[1]);
    var vm = try Vm.init(testing.allocator);
    defer vm.deinit();
    var a: Adapter = undefined;
    a.init(testing.allocator, &vm, script.host());
    a.flush_interval_ns = null;
    defer a.deinit();
    return a.serve();
}

fn nobody(_: *Script, _: []const u8, _: Json) anyerror!void {}

const lifecycle_source =
    \\local a = 10
    \\local b = a + 5
    \\print("hi")
    \\a = a + b
    \\print(a)
;

/// The `stopped` event is the end of the program (history is on).
fn atEnd(msg: Json) bool {
    const d = field(msg, &.{"body"}).object.get("description") orelse return false;
    return std.mem.eql(u8, d.string, "The program has ended");
}

fn lifecycleClient(s: *Script, label: []const u8, msg: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped") and atEnd(msg)) {
        try s.push("continue", "{}");
    } else if (std.mem.eql(u8, label, "evt:stopped")) {
        try s.push("threads", "{}");
        try s.push("stackTrace", "{\"threadId\":1}");
    } else if (std.mem.eql(u8, label, "res:stackTrace")) {
        const id = field(msg, &.{ "body", "stackFrames" }).array.items[0].object.get("id").?.integer;
        const args = try std.fmt.allocPrint(s.gpa, "{{\"frameId\":{d}}}", .{id});
        defer s.gpa.free(args);
        try s.push("scopes", args);
        const ev = try std.fmt.allocPrint(s.gpa, "{{\"frameId\":{d},\"expression\":\"a + b\"}}", .{id});
        defer s.gpa.free(ev);
        try s.push("evaluate", ev);
    } else if (std.mem.eql(u8, label, "res:scopes")) {
        const ref = field(msg, &.{ "body", "scopes" }).array.items[0].object.get("variablesReference").?.integer;
        const args = try std.fmt.allocPrint(s.gpa, "{{\"variablesReference\":{d}}}", .{ref});
        defer s.gpa.free(args);
        try s.push("variables", args);
    } else if (std.mem.eql(u8, label, "res:variables")) {
        try s.push("continue", "{\"threadId\":1}");
    }
}

test "doc 86 P3: initialize, breakpoint, inspect, continue, exit" {
    var script: Script = .{ .gpa = testing.allocator, .react = lifecycleClient, .source = lifecycle_source };
    defer script.deinit();
    const code = try drive(&script, &.{
        .{ "initialize", "{\"adapterID\":\"mahina\"}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\"}" },
        .{ "setBreakpoints", "{\"source\":{\"path\":\"" ++ program_path ++ "\"},\"breakpoints\":[{\"line\":4}]}" },
        .{ "setExceptionBreakpoints", "{\"filters\":[\"uncaught\"]}" },
        .{ "configurationDone", "{}" },
    });
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);

    const t = try script.trace(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings(
        "res:initialize evt:initialized res:launch res:setBreakpoints res:setExceptionBreakpoints res:configurationDone " ++
            "evt:output evt:stopped res:threads res:stackTrace res:scopes res:evaluate res:variables res:continue " ++
            "evt:output evt:stopped res:continue evt:exited evt:terminated",
        t,
    );

    var caps = try script.last("res:initialize");
    defer caps.deinit();
    try testing.expect(field(caps.value, &.{ "body", "supportsConfigurationDoneRequest" }).bool);

    // The breakpoint was verified at launch, on the line asked for.
    var bps = try script.last("res:setBreakpoints");
    defer bps.deinit();
    const bp = field(bps.value, &.{ "body", "breakpoints" }).array.items[0].object;
    try testing.expect(bp.get("verified").?.bool);
    try testing.expectEqual(@as(i64, 4), bp.get("line").?.integer);

    var stopped = try script.nth("evt:stopped", 0);
    defer stopped.deinit();
    try testing.expectEqualStrings("breakpoint", field(stopped.value, &.{ "body", "reason" }).string);
    try testing.expectEqual(@as(i64, 1), field(stopped.value, &.{ "body", "threadId" }).integer);
    try testing.expectEqual(@as(i64, bp.get("id").?.integer), field(stopped.value, &.{ "body", "hitBreakpointIds" }).array.items[0].integer);

    var stack = try script.last("res:stackTrace");
    defer stack.deinit();
    const top = field(stack.value, &.{ "body", "stackFrames" }).array.items[0].object;
    try testing.expectEqual(@as(i64, 4), top.get("line").?.integer);
    try testing.expectEqualStrings(program_path, top.get("source").?.object.get("path").?.string);

    var vars = try script.last("res:variables");
    defer vars.deinit();
    const list = field(vars.value, &.{ "body", "variables" }).array.items;
    try testing.expectEqualStrings("a", list[0].object.get("name").?.string);
    try testing.expectEqualStrings("10", list[0].object.get("value").?.string);
    try testing.expectEqualStrings("b", list[1].object.get("name").?.string);
    try testing.expectEqualStrings("15", list[1].object.get("value").?.string);

    var ev = try script.last("res:evaluate");
    defer ev.deinit();
    try testing.expectEqualStrings("25", field(ev.value, &.{ "body", "result" }).string);

    // The program's output reached the client, in order, the first before
    // the stop and the second at the end.
    var out_text: std.ArrayList(u8) = .empty;
    defer out_text.deinit(testing.allocator);
    for (script.names.items, script.log.items) |n, body| {
        if (!std.mem.eql(u8, n, "evt:output")) continue;
        var o = try std.json.parseFromSlice(Json, testing.allocator, body, .{});
        defer o.deinit();
        try testing.expectEqualStrings("stdout", field(o.value, &.{ "body", "category" }).string);
        try out_text.appendSlice(testing.allocator, field(o.value, &.{ "body", "output" }).string);
    }
    try testing.expectEqualStrings("hi\n25\n", out_text.items);
}

const open_run = [_][2][]const u8{
    .{ "initialize", "{}" },
    .{ "launch", "{\"program\":\"" ++ program_path ++ "\"}" },
    .{ "configurationDone", "{}" },
};

fn setBreakpointsArgs(comptime line: u32) []const u8 {
    return "{\"source\":{\"path\":\"" ++ program_path ++ "\"},\"breakpoints\":[{\"line\":" ++ std.fmt.comptimePrint("{d}", .{line}) ++ "}]}";
}

test "doc 86 P3: bad requests fail with a reason and leave the session alive" {
    var script: Script = .{ .gpa = testing.allocator, .react = nobody, .source = "" };
    defer script.deinit();
    const code = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "bogus", "{}" },
        .{ "launch", "{\"program\":\"/nope.lua\"}" },
        .{ "launch", "{}" },
        .{ "stackTrace", "{\"threadId\":1}" },
        .{ "setBreakpoints", "{\"breakpoints\":[]}" },
        .{ "disconnect", "{}" },
    });
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqual(@as(usize, 5), script.failures.items.len);
    try testing.expectEqualStrings("bogus: unsupported request 'bogus'", script.failures.items[0]);
    try testing.expectEqualStrings("launch: cannot read /nope.lua", script.failures.items[1]);
    try testing.expectEqualStrings("launch: launch needs a `program`", script.failures.items[2]);
    try testing.expectEqualStrings("stackTrace: the program is not running", script.failures.items[3]);
    try testing.expectEqualStrings("setBreakpoints: setBreakpoints needs a source", script.failures.items[4]);
    // Nothing ran, so nothing ended.
    try testing.expectEqual(@as(usize, 0), script.count("evt:exited"));
    try testing.expectEqual(@as(usize, 1), script.count("res:disconnect"));
}

test "doc 86 P3: a program that does not compile is reported on stderr" {
    var script: Script = .{ .gpa = testing.allocator, .react = nobody, .source = "local = 1\n" };
    defer script.deinit();
    _ = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\"}" },
        .{ "disconnect", "{}" },
    });
    try testing.expectEqual(@as(usize, 1), script.failures.items.len);
    try testing.expectEqualStrings("launch: the program does not compile; see the output", script.failures.items[0]);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = try script.output(arena.allocator(), "stderr");
    try testing.expect(std.mem.startsWith(u8, text, program_path ++ ":1:"));
}

fn pendingClient(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped")) try s.push("continue", "{}");
}

test "doc 86 P3: a breakpoint set before launch binds when the program loads" {
    var script: Script = .{ .gpa = testing.allocator, .react = pendingClient, .source = lifecycle_source };
    defer script.deinit();
    _ = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "setBreakpoints", setBreakpointsArgs(4) },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\"}" },
        .{ "configurationDone", "{}" },
    });
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);
    var first = try std.json.parseFromSlice(Json, testing.allocator, script.log.items[2], .{});
    defer first.deinit();
    // The response to setBreakpoints: pending, on the line asked for.
    try testing.expectEqualStrings("setBreakpoints", field(first.value, &.{"command"}).string);
    const bp = field(first.value, &.{ "body", "breakpoints" }).array.items[0].object;
    try testing.expect(!bp.get("verified").?.bool);
    try testing.expectEqual(@as(i64, 4), bp.get("line").?.integer);
    // Loading the program verifies it, with a `breakpoint` event.
    var changed = try script.last("evt:breakpoint");
    defer changed.deinit();
    try testing.expectEqualStrings("changed", field(changed.value, &.{ "body", "reason" }).string);
    try testing.expect(field(changed.value, &.{ "body", "breakpoint", "verified" }).bool);
    try testing.expectEqual(bp.get("id").?.integer, field(changed.value, &.{ "body", "breakpoint", "id" }).integer);
    // The breakpoint's stop, then the end of the program (P4).
    try testing.expectEqual(@as(usize, 2), script.count("evt:stopped"));
}

const step_source =
    \\local function f(x)
    \\  local y = x + 1
    \\  return y * 2
    \\end
    \\local a = f(1)
    \\local b = f(a)
    \\print(a + b)
;

/// Steps through `step_source` by the plan in `state`'s order, noting the line
/// of each stop.
fn stepClient(s: *Script, label: []const u8, msg: Json) anyerror!void {
    const plan = [_][]const u8{ "next", "stepIn", "next", "stepOut", "next" };
    if (std.mem.eql(u8, label, "evt:stopped") and atEnd(msg)) {
        try s.push("continue", "{}");
    } else if (std.mem.eql(u8, label, "evt:stopped")) {
        if (s.lines.items.len == 2) {
            // A frame id from an earlier stop names nothing now.
            const stale = try std.fmt.allocPrint(s.gpa, "{{\"frameId\":{d}}}", .{s.first_frame});
            defer s.gpa.free(stale);
            try s.push("scopes", stale);
        }
        try s.push("stackTrace", "{\"threadId\":1,\"levels\":1}");
    } else if (std.mem.eql(u8, label, "res:stackTrace")) {
        const top = field(msg, &.{ "body", "stackFrames" }).array.items[0].object;
        if (s.lines.items.len == 0) s.first_frame = top.get("id").?.integer;
        try s.lines.append(s.gpa, top.get("line").?.integer);
        if (s.state < plan.len) {
            try s.push(plan[s.state], "{\"threadId\":1}");
            s.state += 1;
        } else try s.push("continue", "{}");
    }
}

test "doc 86 P3: stop on entry, then each step kind, and stale references are refused" {
    var script: Script = .{ .gpa = testing.allocator, .react = stepClient, .source = step_source };
    defer script.deinit();
    _ = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\",\"stopOnEntry\":true}" },
        .{ "configurationDone", "{}" },
    });
    try testing.expectEqualSlices(i64, &.{ 1, 5, 2, 3, 6, 7 }, script.lines.items);
    try testing.expectEqual(@as(usize, 1), script.failures.items.len);
    try testing.expect(script.failed("scopes: the reference is stale"));
    var entry = try script.nth("evt:stopped", 5);
    defer entry.deinit();
    try testing.expectEqualStrings("step", field(entry.value, &.{ "body", "reason" }).string);
    // The six, and the end of the program.
    try testing.expectEqual(@as(usize, 7), script.count("evt:stopped"));
}

const error_source =
    \\local function boom() error("kaboom") end
    \\local ok = pcall(boom)
    \\print(ok)
    \\boom()
;

fn errorClient(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped")) {
        try s.push("exceptionInfo", "{\"threadId\":1}");
        try s.push("continue", "{}");
    }
}

test "doc 86 P3: error stops, exceptionInfo, the uncaught fault and the exit code" {
    var script: Script = .{ .gpa = testing.allocator, .react = errorClient, .source = error_source };
    defer script.deinit();
    _ = try drive(&script, &.{
        .{ "initialize", "{}" },
        // Without history the end is not a stop (the error text and the
        // exit code are what the run reports).
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\",\"history\":false}" },
        .{ "setExceptionBreakpoints", "{\"filters\":[\"uncaught\",\"caught\"]}" },
        .{ "configurationDone", "{}" },
    });
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);
    try testing.expectEqual(@as(usize, 2), script.count("evt:stopped"));
    try testing.expectEqual(@as(usize, 2), script.count("res:exceptionInfo"));
    var info = try script.last("res:exceptionInfo");
    defer info.deinit();
    try testing.expectEqualStrings("uncaught", field(info.value, &.{ "body", "exceptionId" }).string);
    try testing.expect(std.mem.indexOf(u8, field(info.value, &.{ "body", "description" }).string, "kaboom") != null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("false\n", try script.output(arena.allocator(), "stdout"));
    try testing.expect(std.mem.startsWith(u8, try script.output(arena.allocator(), "stderr"), "mahina: runtime error: "));
    var exited = try script.last("evt:exited");
    defer exited.deinit();
    try testing.expectEqual(@as(i64, 1), field(exited.value, &.{ "body", "exitCode" }).integer);
}

const loop_source =
    \\local n = 0
    \\while true do
    \\  n = n + 1
    \\end
;

/// A program that never ends, stopped from outside: pause while it runs,
/// then a breakpoint set at the stop, which the next pass hits, then
/// terminate.
fn loopClient(s: *Script, label: []const u8, msg: Json) anyerror!void {
    if (std.mem.eql(u8, label, "res:configurationDone")) {
        try s.push("pause", "{}");
        s.wake();
    } else if (std.mem.eql(u8, label, "evt:stopped")) {
        const reason = field(msg, &.{ "body", "reason" }).string;
        if (std.mem.eql(u8, reason, "pause")) {
            try s.push("setBreakpoints", setBreakpointsArgs(3));
            try s.push("continue", "{}");
        } else try s.push("terminate", "{}");
    }
}

test "doc 86 P3: pause a running program, set a breakpoint, terminate" {
    var script: Script = .{ .gpa = testing.allocator, .react = loopClient, .source = loop_source };
    defer script.deinit();
    _ = try drive(&script, &open_run);
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);
    const t = try script.trace(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings(
        "res:initialize evt:initialized res:launch res:configurationDone res:pause evt:stopped " ++
            "res:setBreakpoints res:continue evt:stopped res:terminate evt:exited evt:terminated",
        t,
    );
}

fn runningTerminateClient(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "res:configurationDone")) {
        try s.push("terminate", "{}");
        s.wake();
    }
}

test "doc 86 P3: terminate reaches a program that is running" {
    var script: Script = .{ .gpa = testing.allocator, .react = runningTerminateClient, .source = loop_source };
    defer script.deinit();
    _ = try drive(&script, &open_run);
    const t = try script.trace(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings(
        "res:initialize evt:initialized res:launch res:configurationDone res:terminate evt:exited evt:terminated",
        t,
    );
}

fn runningRefuseClient(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "res:configurationDone")) {
        try s.push("stackTrace", "{\"threadId\":1}");
        try s.push("threads", "{}");
        try s.push("terminate", "{}");
        s.wake();
    }
}

test "doc 86 P3: a running program serves threads but not the stack" {
    var script: Script = .{ .gpa = testing.allocator, .react = runningRefuseClient, .source = loop_source };
    defer script.deinit();
    _ = try drive(&script, &open_run);
    try testing.expectEqual(@as(usize, 1), script.failures.items.len);
    try testing.expectEqualStrings("stackTrace: the program is running", script.failures.items[0]);
    var th = try script.last("res:threads");
    defer th.deinit();
    try testing.expectEqualStrings("main", field(th.value, &.{ "body", "threads" }).array.items[0].object.get("name").?.string);
}

const output_source =
    \\print("a")
    \\io.stderr:write("e1\n")
    \\print("b")
    \\io.write("c\n")
;

test "doc 86 P3: invalid UTF-8 is replaced, byte by byte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("héllo", try adapter_mod.lossy(a, "héllo"));
    try testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}", try adapter_mod.lossy(a, "a\xffb\xc3"));
    // A sequence cut short, then valid text.
    try testing.expectEqualStrings("\u{FFFD}\u{FFFD}x", try adapter_mod.lossy(a, "\xe2\x82x"));
}

test "doc 86 P3: output keeps its order across streams" {
    var script: Script = .{ .gpa = testing.allocator, .react = nobody, .source = output_source };
    defer script.deinit();
    _ = try drive(&script, &open_run);
    // a (stdout), e1 (stderr), b + c (stdout): three events.
    var cats: std.ArrayList(u8) = .empty;
    defer cats.deinit(testing.allocator);
    for (script.names.items, script.log.items) |n, body| {
        if (!std.mem.eql(u8, n, "evt:output")) continue;
        var o = try std.json.parseFromSlice(Json, testing.allocator, body, .{});
        defer o.deinit();
        // The fourth letter tells `stdout` from `stderr`.
        try cats.append(testing.allocator, field(o.value, &.{ "body", "category" }).string[3]);
    }
    try testing.expectEqualStrings("oeo", cats.items);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("a\nb\nc\n", try script.output(arena.allocator(), "stdout"));
    try testing.expectEqualStrings("e1\n", try script.output(arena.allocator(), "stderr"));
}

// ---- P4: history over the protocol ----------------------------------------

/// Walks `lifecycle_source` forward, back and reverse by `reverse_plan`,
/// noting the line of each stop.
const reverse_plan = [_][]const u8{ "next", "next", "next", "stepBack", "stepBack", "reverseContinue" };

fn reverseClient(s: *Script, label: []const u8, msg: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped") and atEnd(msg)) {
        try s.push("continue", "{}");
    } else if (std.mem.eql(u8, label, "evt:stopped")) {
        try s.push("stackTrace", "{\"threadId\":1,\"levels\":1}");
    } else if (std.mem.eql(u8, label, "res:stackTrace")) {
        const top = field(msg, &.{ "body", "stackFrames" }).array.items[0].object;
        try s.lines.append(s.gpa, top.get("line").?.integer);
        if (s.state < reverse_plan.len) {
            try s.push(reverse_plan[s.state], "{\"threadId\":1}");
            s.state += 1;
        } else try s.push("continue", "{}");
    }
}

test "doc 86 P4: stepBack and reverseContinue over the protocol" {
    var script: Script = .{ .gpa = testing.allocator, .react = reverseClient, .source = lifecycle_source };
    defer script.deinit();
    const code = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\",\"stopOnEntry\":true}" },
        .{ "configurationDone", "{}" },
    });
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);
    // Forward to line 4, back twice, then to the start; then on, to the end.
    try testing.expectEqualSlices(i64, &.{ 1, 2, 3, 4, 3, 2, 1 }, script.lines.items);
    var back = try script.nth("evt:stopped", 4);
    defer back.deinit();
    try testing.expectEqualStrings("step", field(back.value, &.{ "body", "reason" }).string);
    var start = try script.nth("evt:stopped", 6);
    defer start.deinit();
    try testing.expectEqualStrings("entry", field(start.value, &.{ "body", "reason" }).string);
    // The program's output appears once, though the past was replayed.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const console = try script.output(arena.allocator(), "console");
    try testing.expect(std.mem.indexOf(u8, console, "history: the program is at an earlier point") != null);
    try testing.expect(std.mem.indexOf(u8, console, "history: back at the present") != null);
    try testing.expectEqualStrings("hi\n25\n", try script.output(arena.allocator(), "stdout"));
    try testing.expect(script.count("evt:exited") == 1);
}

fn endBackClient(s: *Script, label: []const u8, msg: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped") and atEnd(msg)) {
        // From the end: back to the last line, then on to the end again.
        if (s.state == 0) {
            s.state = 1;
            try s.push("stepBack", "{\"threadId\":1}");
        } else try s.push("continue", "{}");
    } else if (std.mem.eql(u8, label, "evt:stopped")) {
        try s.push("stackTrace", "{\"threadId\":1,\"levels\":1}");
    } else if (std.mem.eql(u8, label, "res:stackTrace")) {
        const top = field(msg, &.{ "body", "stackFrames" }).array.items[0].object;
        try s.lines.append(s.gpa, top.get("line").?.integer);
        try s.push("continue", "{}");
    }
}

test "doc 86 P4: the end of the program is a stop the client can step back from" {
    var script: Script = .{ .gpa = testing.allocator, .react = endBackClient, .source = lifecycle_source };
    defer script.deinit();
    _ = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\"}" },
        .{ "configurationDone", "{}" },
    });
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);
    // End, back to line 5, a continue returns to the end, a continue exits.
    try testing.expectEqualSlices(i64, &.{5}, script.lines.items);
    try testing.expectEqual(@as(usize, 3), script.count("evt:stopped"));
    try testing.expectEqual(@as(usize, 1), script.count("evt:exited"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("hi\n25\n", try script.output(arena.allocator(), "stdout"));
}

fn noHistoryClient(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped")) {
        try s.push("stepBack", "{\"threadId\":1}");
        try s.push("reverseContinue", "{\"threadId\":1}");
        try s.push("continue", "{}");
    }
}

test "doc 86 P4: without history the reverse requests are refused" {
    var script: Script = .{ .gpa = testing.allocator, .react = noHistoryClient, .source = lifecycle_source };
    defer script.deinit();
    _ = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\",\"stopOnEntry\":true,\"history\":false}" },
        .{ "configurationDone", "{}" },
    });
    try testing.expectEqual(@as(usize, 2), script.failures.items.len);
    try testing.expect(script.failed("stepBack: the program was launched without history"));
    try testing.expect(script.failed("reverseContinue: the program was launched without history"));
    // And the end is not a stop.
    try testing.expectEqual(@as(usize, 1), script.count("evt:stopped"));
}

test "doc 86 P4: historyBudget is a size" {
    try testing.expectEqual(@as(?usize, 1 << 30), adapter_mod.parseBytes("1GB"));
    try testing.expectEqual(@as(?usize, 512 << 20), adapter_mod.parseBytes("512 mb"));
    try testing.expectEqual(@as(?usize, 64 << 10), adapter_mod.parseBytes("64K"));
    try testing.expectEqual(@as(?usize, 100), adapter_mod.parseBytes("100"));
    try testing.expectEqual(@as(?usize, null), adapter_mod.parseBytes("lots"));
    try testing.expectEqual(@as(?usize, null), adapter_mod.parseBytes("1TB"));
    try testing.expectEqual(@as(?usize, null), adapter_mod.parseBytes(""));
    try testing.expectEqual(@as(?usize, null), adapter_mod.parseBytes("99999999999999999999GB"));
}

test "doc 86 P4: a malformed historyBudget fails the launch; loadedSources names the program" {
    var script: Script = .{ .gpa = testing.allocator, .react = nobody, .source = lifecycle_source };
    defer script.deinit();
    _ = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\",\"historyBudget\":\"lots\"}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\",\"historyBudget\":\"64MB\"}" },
        .{ "loadedSources", "{}" },
    });
    try testing.expectEqual(@as(usize, 1), script.failures.items.len);
    try testing.expect(script.failed("`historyBudget`"));
    var ls = try script.last("res:loadedSources");
    defer ls.deinit();
    try testing.expectEqualStrings(program_path, field(ls.value, &.{ "body", "sources" }).array.items[0].object.get("path").?.string);
}

const load_source =
    \\local f = load("local a = 1\nreturn a + 1\n", "=gen")
    \\local r = f()
    \\print(r)
;

fn sourceClient(s: *Script, label: []const u8, msg: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped") and atEnd(msg)) {
        try s.push("continue", "{}");
    } else if (std.mem.eql(u8, label, "evt:stopped")) {
        try s.push("stackTrace", "{\"threadId\":1,\"levels\":1}");
    } else if (std.mem.eql(u8, label, "res:stackTrace")) {
        const top = field(msg, &.{ "body", "stackFrames" }).array.items[0].object;
        try s.lines.append(s.gpa, top.get("line").?.integer);
        switch (s.state) {
            0, 1 => try s.push(if (s.state == 0) "next" else "stepIn", "{\"threadId\":1}"),
            else => {
                // In the loaded chunk: it has no file, so it comes by reference.
                const src = top.get("source").?.object;
                try testing.expect(src.get("path") == null);
                const ref = src.get("sourceReference").?.integer;
                const args = try std.fmt.allocPrint(s.gpa, "{{\"sourceReference\":{d}}}", .{ref});
                defer s.gpa.free(args);
                try s.push("source", args);
                const nested = try std.fmt.allocPrint(s.gpa, "{{\"source\":{{\"sourceReference\":{d}}},\"sourceReference\":7}}", .{ref});
                defer s.gpa.free(nested);
                try s.push("source", nested);
                try s.push("source", "{\"sourceReference\":0}");
                try s.push("source", "{\"sourceReference\":9999}");
                try s.push("loadedSources", "{}");
                try s.push("continue", "{}");
            },
        }
        s.state += 1;
    }
}

test "doc 86 P4: a loaded chunk is served by reference; loadedSources lists it" {
    var script: Script = .{ .gpa = testing.allocator, .react = sourceClient, .source = load_source };
    defer script.deinit();
    _ = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\",\"stopOnEntry\":true}" },
        .{ "configurationDone", "{}" },
    });
    try testing.expectEqualSlices(i64, &.{ 1, 2, 1 }, script.lines.items);
    try testing.expectEqual(@as(usize, 2), script.failures.items.len);
    try testing.expect(script.failed("source: only a source with a sourceReference is served"));
    try testing.expect(script.failed("source: no such source"));
    inline for (.{ 0, 1 }) |n| {
        var res = try script.nth("res:source", n);
        defer res.deinit();
        try testing.expectEqualStrings("local a = 1\nreturn a + 1\n", field(res.value, &.{ "body", "content" }).string);
    }
    var ls = try script.last("res:loadedSources");
    defer ls.deinit();
    const sources = field(ls.value, &.{ "body", "sources" }).array.items;
    try testing.expectEqual(@as(usize, 2), sources.len);
    try testing.expectEqualStrings(program_path, sources[0].object.get("path").?.string);
    try testing.expectEqualStrings("=gen", sources[1].object.get("name").?.string);
    try testing.expect(sources[1].object.get("sourceReference").?.integer > 0);
}

/// Stops at the breakpoint on line 4: the first time restart, the second
/// time look at the stack and go on.
fn restartStoppedClient(s: *Script, label: []const u8, msg: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped") and atEnd(msg)) {
        try s.push("continue", "{}");
    } else if (std.mem.eql(u8, label, "evt:stopped")) {
        try s.push("stackTrace", "{\"threadId\":1,\"levels\":1}");
    } else if (std.mem.eql(u8, label, "res:stackTrace")) {
        const top = field(msg, &.{ "body", "stackFrames" }).array.items[0].object;
        try s.lines.append(s.gpa, top.get("line").?.integer);
        if (s.state == 0) {
            s.state = 1;
            try s.push("restart", "{}");
        } else try s.push("continue", "{}");
    }
}

const restart_open = [_][2][]const u8{
    .{ "initialize", "{}" },
    .{ "launch", "{\"program\":\"" ++ program_path ++ "\"}" },
    .{ "setBreakpoints", setBreakpointsArgs(4) },
    .{ "configurationDone", "{}" },
};

test "doc 86 P4: restart at a stop runs the program again with the same breakpoints" {
    var script: Script = .{ .gpa = testing.allocator, .react = restartStoppedClient, .source = lifecycle_source };
    defer script.deinit();
    _ = try drive(&script, &restart_open);
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);
    try testing.expectEqual(@as(usize, 1), script.renews);
    var caps = try script.last("res:initialize");
    defer caps.deinit();
    try testing.expect(field(caps.value, &.{ "body", "supportsRestartRequest" }).bool);
    // The breakpoint binds where it did: no event about it.
    try testing.expectEqual(@as(usize, 0), script.count("evt:breakpoint"));
    try testing.expectEqualSlices(i64, &.{ 4, 4 }, script.lines.items);
    // One run ends: the restarted one, at its end stop and then for good.
    try testing.expectEqual(@as(usize, 1), script.count("evt:exited"));
    try testing.expectEqual(@as(usize, 1), script.count("evt:terminated"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Each run prints from its start; only the second reaches the end.
    try testing.expectEqualStrings("hi\nhi\n25\n", try script.output(arena.allocator(), "stdout"));
    const t = try script.trace(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expect(std.mem.indexOf(u8, t, "res:stackTrace res:restart evt:output evt:stopped") != null);
}

test "doc 86 P4: restart reads the program again; a breakpoint that moved is reported" {
    // Line 4 is now blank, so the breakpoint binds to line 5.
    var script: Script = .{
        .gpa = testing.allocator,
        .react = restartStoppedClient,
        .source = lifecycle_source,
        .next_source = "local a = 10\nlocal b = a + 5\nprint(\"hi\")\n\na = a + b\nprint(a)\n",
    };
    defer script.deinit();
    _ = try drive(&script, &restart_open);
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);
    try testing.expectEqualSlices(i64, &.{ 4, 5 }, script.lines.items);
    try testing.expectEqual(@as(usize, 1), script.count("evt:breakpoint"));
    var ev = try script.last("evt:breakpoint");
    defer ev.deinit();
    try testing.expectEqualStrings("changed", field(ev.value, &.{ "body", "reason" }).string);
    try testing.expectEqual(@as(i64, 5), field(ev.value, &.{ "body", "breakpoint", "line" }).integer);
    var bps = try script.last("res:setBreakpoints");
    defer bps.deinit();
    const id = field(bps.value, &.{ "body", "breakpoints" }).array.items[0].object.get("id").?.integer;
    try testing.expectEqual(id, field(ev.value, &.{ "body", "breakpoint", "id" }).integer);
}

/// The end stop (history is on): the first time restart.
fn restartEndClient(s: *Script, label: []const u8, msg: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped") and atEnd(msg)) {
        if (s.state == 0) {
            s.state = 1;
            try s.push("restart", "{}");
        } else try s.push("continue", "{}");
    }
}

test "doc 86 P4: restart from the end stop" {
    var script: Script = .{ .gpa = testing.allocator, .react = restartEndClient, .source = lifecycle_source };
    defer script.deinit();
    _ = try drive(&script, &open_run);
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);
    try testing.expectEqual(@as(usize, 2), script.count("evt:stopped"));
    try testing.expectEqual(@as(usize, 1), script.count("evt:exited"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("hi\n25\nhi\n25\n", try script.output(arena.allocator(), "stdout"));
}

/// Restart while the program runs, then end the second run the same way.
fn restartRunningClient(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "res:configurationDone")) {
        try s.push("restart", "{}");
        s.wake();
    } else if (std.mem.eql(u8, label, "res:restart")) {
        try s.push("terminate", "{}");
        s.wake();
    }
}

test "doc 86 P4: restart reaches a program that is running" {
    var script: Script = .{ .gpa = testing.allocator, .react = restartRunningClient, .source = loop_source };
    defer script.deinit();
    _ = try drive(&script, &open_run);
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);
    try testing.expectEqual(@as(usize, 1), script.renews);
    const t = try script.trace(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings(
        "res:initialize evt:initialized res:launch res:configurationDone res:restart res:terminate evt:exited evt:terminated",
        t,
    );
}

/// Stopped on entry: restart with arguments that do not stop on entry.
fn restartArgsClient(s: *Script, label: []const u8, msg: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped") and atEnd(msg)) {
        try s.push("continue", "{}");
    } else if (std.mem.eql(u8, label, "evt:stopped")) {
        try s.push("restart", "{\"arguments\":{\"program\":\"" ++ program_path ++ "\",\"history\":false}}");
    }
}

test "doc 86 P4: restart takes new launch arguments" {
    var script: Script = .{ .gpa = testing.allocator, .react = restartArgsClient, .source = lifecycle_source };
    defer script.deinit();
    _ = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\",\"stopOnEntry\":true}" },
        .{ "configurationDone", "{}" },
    });
    try testing.expectEqual(@as(usize, 0), script.failures.items.len);
    // The entry stop only: the second run neither stops on entry nor at
    // the end, since it has no history.
    try testing.expectEqual(@as(usize, 1), script.count("evt:stopped"));
    try testing.expectEqual(@as(usize, 1), script.count("evt:exited"));
}

/// Stopped on entry: restart, and continue if that is refused.
fn restartRefusedClient(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped")) {
        try s.push("restart", "{}");
        try s.push("continue", "{}");
    }
}

test "doc 86 P4: a host that cannot renew the VM does not offer restart" {
    var script: Script = .{ .gpa = testing.allocator, .react = restartRefusedClient, .source = lifecycle_source, .can_renew = false };
    defer script.deinit();
    _ = try drive(&script, &.{
        .{ "initialize", "{}" },
        .{ "restart", "{}" },
        .{ "launch", "{\"program\":\"" ++ program_path ++ "\",\"stopOnEntry\":true,\"history\":false}" },
        .{ "configurationDone", "{}" },
    });
    var caps = try script.last("res:initialize");
    defer caps.deinit();
    try testing.expect(!field(caps.value, &.{ "body", "supportsRestartRequest" }).bool);
    try testing.expectEqual(@as(usize, 2), script.failures.items.len);
    // The script prefixes each failure with its command.
    try testing.expectEqualStrings("restart: restart: this host cannot restart the program", script.failures.items[0]);
    try testing.expectEqualStrings("restart: restart: this host cannot restart the program", script.failures.items[1]);
    try testing.expectEqual(@as(usize, 1), script.count("evt:exited"));
}

/// Stopped on entry: restart once.
fn restartOnceClient(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped") and s.state == 0) {
        s.state = 1;
        try s.push("restart", "{}");
    }
}

test "doc 86 P4: a restart before the launch is refused; one that cannot start the program ends the session" {
    inline for (.{ false, true }) |vm_fails| {
        var script: Script = .{
            .gpa = testing.allocator,
            .react = restartOnceClient,
            .source = lifecycle_source,
            .renew_fails = vm_fails,
            .next_source = "local = 1\n",
        };
        defer script.deinit();
        _ = try drive(&script, &.{
            .{ "initialize", "{}" },
            .{ "restart", "{}" },
            .{ "launch", "{\"program\":\"" ++ program_path ++ "\",\"stopOnEntry\":true}" },
            .{ "configurationDone", "{}" },
        });
        try testing.expectEqual(@as(usize, 2), script.failures.items.len);
        try testing.expectEqualStrings("restart: restart: the program was not launched", script.failures.items[0]);
        try testing.expect(script.failed(if (vm_fails) "restart: no VM for you" else "restart: the program does not compile"));
        // The session ends without a second run.
        try testing.expectEqual(@as(usize, 0), script.count("evt:exited"));
        try testing.expectEqual(@as(usize, 1), script.count("evt:terminated"));
        try testing.expectEqual(@as(usize, 1), script.count("evt:stopped"));
    }
}

/// Restart and then terminate, both while the program runs.
fn restartThenTerminateClient(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "res:configurationDone")) {
        try s.push("restart", "{}");
        try s.push("terminate", "{}");
        s.wake();
    }
}

test "doc 86 P4: a terminate after a pending restart wins, and the restart is answered" {
    var script: Script = .{ .gpa = testing.allocator, .react = restartThenTerminateClient, .source = loop_source };
    defer script.deinit();
    _ = try drive(&script, &open_run);
    try testing.expectEqual(@as(usize, 0), script.renews);
    try testing.expectEqual(@as(usize, 1), script.failures.items.len);
    try testing.expectEqualStrings("restart: restart: the session ended before the restart", script.failures.items[0]);
    const t = try script.trace(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings(
        "res:initialize evt:initialized res:launch res:configurationDone res:restart res:terminate evt:exited evt:terminated",
        t,
    );
}

// ---- attach mode (doc 86 §9.4) --------------------------------------------

const parser = @import("../parser.zig");
const compiler = @import("../compiler.zig");
const Diagnostics = @import("../diag.zig").Diagnostics;
const Value = @import("../value.zig").Value;

/// An embedding host: its VM, its own output capture, and an attach-mode
/// adapter. It compiles chunks as `mh_compile` does (VM-owned, in
/// `loaded_chunks`) and calls them itself, as `mh_call` does.
const AttachHost = struct {
    vm: Vm,
    adapter: Adapter,
    captured: std.Io.Writer.Allocating,
    detached: bool = false,

    fn init(self: *AttachHost, script: *Script) !void {
        self.* = .{ .vm = try Vm.init(testing.allocator), .adapter = undefined, .captured = .init(testing.allocator) };
        self.vm.out = &self.captured.writer;
        try self.adapter.initAttach(testing.allocator, &self.vm, script.host(), "/t");
        self.adapter.flush_interval_ns = null;
    }

    fn detach(self: *AttachHost) void {
        if (self.detached) return;
        self.detached = true;
        self.adapter.deinit();
    }

    fn deinit(self: *AttachHost) void {
        self.detach();
        self.captured.deinit();
        self.vm.deinit();
    }

    /// Compile `src` as chunk `name` and call it, as the host's entry; on
    /// an error the boundary is restored, as capi's `guestFault` does.
    fn call(self: *AttachHost, src: []const u8, name: []const u8) !Value {
        const vm = &self.vm;
        const owned = try vm.gpa.allocSentinel(u8, src.len, 0);
        @memcpy(owned, src);
        var diags = Diagnostics.init(vm.gpa);
        defer diags.deinit();
        var tree = parser.parse(vm.gpa, owned, &diags) catch |e| {
            vm.gpa.free(owned);
            return e;
        };
        defer tree.deinit();
        var chunk = compiler.compileWithOptions(vm.gpa, vm.heap, owned, tree.root, &diags, .{
            .known_globals = &interp.builtin_global_names,
            .id_base = vm.next_proto_id,
            .vararg_root = true,
            .chunk_name = name,
        }) catch |e| {
            vm.gpa.free(owned);
            return e;
        };
        try testing.expect(!diags.hasErrors());
        vm.appendLoadedChunk(.{ .chunk = chunk, .source = owned }) catch |e| {
            chunk.deinit();
            vm.gpa.free(owned);
            return e;
        };
        vm.next_proto_id += chunk.proto_count;
        const cl = try vm.heap.newClosure(chunk.proto, 0);
        var out: [1]Value = undefined;
        const depth = vm.depth;
        const top = vm.stack_top;
        const n = vm.callValue(Value.heap(&cl.header), &.{}, &out) catch |e| {
            vm.pending_error = null;
            vm.unwindTo(depth, top);
            return e;
        };
        return if (n == 0) Value.nil() else out[0];
    }
};

fn attachClient(s: *Script, label: []const u8, msg: Json) anyerror!void {
    _ = msg;
    if (std.mem.eql(u8, label, "evt:stopped")) {
        try s.push("stackTrace", "{\"threadId\":1}");
    } else if (std.mem.eql(u8, label, "res:stackTrace")) {
        try s.push("stepBack", "{\"threadId\":1}");
        try s.push("continue", "{}");
    }
}

/// The line of the top frame of the last stack trace.
fn topLine(script: *Script) !i64 {
    var st = try script.last("res:stackTrace");
    defer st.deinit();
    return field(st.value, &.{ "body", "stackFrames" }).array.items[0].object.get("line").?.integer;
}

const host_src = "local a = 1\nlocal b = a + 1\nreturn b";

test "doc 86 P6a: attach mode: initialize at a poll, attach and configurationDone while the host runs, stop on entry" {
    var script: Script = .{ .gpa = testing.allocator, .react = attachClient, .source = "" };
    defer script.deinit();
    var h: AttachHost = undefined;
    try h.init(&script);
    defer h.deinit();

    try script.push("initialize", "{}");
    try script.push("launch", "{\"program\":\"/t/a.lua\"}");
    try script.push("restart", "{}");
    h.adapter.pollOnce();
    var caps = try script.last("res:initialize");
    defer caps.deinit();
    try testing.expect(!field(caps.value, &.{ "body", "supportsStepBack" }).bool);
    try testing.expect(!field(caps.value, &.{ "body", "supportsRestartRequest" }).bool);
    try testing.expect(script.failed("launch: this session is attached"));
    try testing.expect(script.failed("restart: this session is attached"));

    // Sent while the host's code runs: taken at its first prologue, which
    // then stops.
    try script.push("attach", "{\"stopOnEntry\":true}");
    try script.push("configurationDone", "{}");
    script.wake();
    const v = try h.call(host_src, "/t/h.mah");
    try testing.expectEqual(@as(i64, 2), v.asInt());

    var stopped = try script.last("evt:stopped");
    defer stopped.deinit();
    try testing.expectEqualStrings("entry", field(stopped.value, &.{ "body", "reason" }).string);
    try testing.expectEqual(@as(i64, 1), try topLine(&script));
    try testing.expect(script.failed("stepBack: this host cannot record, so the session keeps no history"));
    const t = try script.trace(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings(
        "res:initialize evt:initialized res:launch res:restart res:attach res:configurationDone " ++
            "evt:stopped res:stackTrace res:stepBack res:continue",
        t,
    );
    try testing.expect(!h.adapter.inert());
    // The host detaches a session its client still holds: the client hears.
    h.detach();
    try testing.expectEqualStrings("evt:terminated", script.names.items[script.names.items.len - 1]);
}

fn disconnectAtStop(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped")) try s.push("disconnect", "{\"terminateDebuggee\":true}");
}

test "doc 86 P6a: attach mode: a disconnect at a stop, or the client going away, lets the host go on" {
    for ([_]bool{ true, false }) |disconnect| {
        var script: Script = .{ .gpa = testing.allocator, .react = if (disconnect) disconnectAtStop else nobody, .source = "" };
        defer script.deinit();
        var h: AttachHost = undefined;
        try h.init(&script);
        defer h.deinit();
        try script.push("initialize", "{}");
        try script.push("attach", "{}");
        try script.push("setBreakpoints", "{\"source\":{\"path\":\"/t/h.mah\"},\"breakpoints\":[{\"line\":2}]}");
        try script.push("configurationDone", "{}");
        h.adapter.pollOnce();
        // The breakpoint binds when the host compiles the chunk; the stop
        // ends without ending the host's call.
        const v = try h.call(host_src, "/t/h.mah");
        try testing.expectEqual(@as(i64, 2), v.asInt());
        try testing.expectEqual(@as(usize, 1), script.count("evt:stopped"));
        try testing.expect(h.adapter.inert());
        try testing.expectEqual(@as(usize, 0), script.count("evt:terminated"));
        // Inert: the next call runs through the breakpoint.
        _ = try h.call(host_src, "/t/h.mah");
        try testing.expectEqual(@as(usize, 1), script.count("evt:stopped"));
        h.detach();
        try testing.expectEqual(@as(usize, 0), script.count("evt:terminated"));
    }
}

fn terminateAtStop(s: *Script, label: []const u8, _: Json) anyerror!void {
    if (std.mem.eql(u8, label, "evt:stopped")) try s.push("terminate", "{}");
}

test "doc 86 P6a: attach mode: a terminate at a stop ends the host's call and the session" {
    var script: Script = .{ .gpa = testing.allocator, .react = terminateAtStop, .source = "" };
    defer script.deinit();
    var h: AttachHost = undefined;
    try h.init(&script);
    defer h.deinit();
    try script.push("initialize", "{}");
    try script.push("attach", "{}");
    try script.push("configurationDone", "{}");
    // A pause at a poll: the host's next call stops at its first prologue.
    try script.push("pause", "{\"threadId\":1}");
    h.adapter.pollOnce();
    try testing.expectError(error.DebugTerminated, h.call(host_src, "/t/h.mah"));
    var stopped = try script.last("evt:stopped");
    defer stopped.deinit();
    try testing.expectEqualStrings("pause", field(stopped.value, &.{ "body", "reason" }).string);
    try testing.expect(h.adapter.inert());
    try testing.expectEqual(@as(usize, 1), script.count("evt:terminated"));
    try testing.expectEqual(@as(u32, 0), h.vm.depth);
}

test "doc 86 P6a: attach mode: output goes to the host's writer and to the client, and the writer is put back" {
    var script: Script = .{ .gpa = testing.allocator, .react = nobody, .source = "" };
    defer script.deinit();
    var h: AttachHost = undefined;
    try h.init(&script);
    defer h.deinit();
    try script.push("initialize", "{}");
    try script.push("attach", "{}");
    try script.push("configurationDone", "{}");
    h.adapter.pollOnce();
    _ = try h.call("print(\"hi\")\nio.write(\"there\")", "/t/o.mah");
    // The host sees it at once; the client when the host's call returns.
    try testing.expectEqualStrings("hi\nthere", h.captured.writer.buffered());
    try testing.expectEqual(@as(usize, 0), script.count("evt:output"));
    h.adapter.atIdle();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("hi\nthere", try script.output(arena.allocator(), "stdout"));
    h.detach();
    try testing.expect(h.vm.out == &h.captured.writer);
}
