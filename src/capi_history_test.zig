//! Doc 86 §9.6 (P6c): stepping back through an embedded VM's history. A
//! session records a box its host drives through the C API, entry by
//! entry; a replay restores a keyframe (idle between entries, or inside
//! one) into a scratch box and performs the host's records from there
//! (`hostreplay.zig`, `debug/travel.zig`). These tests attach the session
//! directly, with a scripted driver, as `capi_debug_test.zig` does; the
//! adapter's attach does the same over the pump.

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

/// The driver: each stop is logged (its line, and whether it was in
/// history), and answered from `plan` (then `continue`). The console is
/// kept.
const Script = struct {
    plan: []const Resume = &.{},
    n: usize = 0,
    lines: [32]u32 = undefined,
    in_history: [32]bool = undefined,
    /// An error stop's last character of text (its message's tag in the
    /// tests below), else 0.
    raised: [32]u8 = undefined,
    stops: usize = 0,
    console: std.ArrayList(u8) = .empty,
    /// At the first stop, corrupt the newest host record of this
    /// operation, so a replay that reads it diverges.
    tamper: ?mahina.hostrec.Op = null,

    fn driver(self: *Script) session_mod.Driver {
        return .{ .ctx = self, .stopped = &stopped, .console = &consoleLine };
    }

    fn stopped(ctx: *anyopaque, sess: *Session, stop: Stop) Resume {
        const self: *Script = @ptrCast(@alignCast(ctx));
        if (self.stops < self.lines.len) {
            self.lines[self.stops] = if (sess.stopped_at) |at| at.line() else 0;
            self.in_history[self.stops] = stop.in_history;
            self.raised[self.stops] = if (stop.exception) |ex| if (ex.text.len > 0) ex.text[ex.text.len - 1] else 0 else 0;
        }
        self.stops += 1;
        if (self.tamper) |op| {
            self.tamper = null;
            corrupt(&sess.hist.?.log, op);
        }
        if (self.n >= self.plan.len) return .@"continue";
        defer self.n += 1;
        return self.plan[self.n];
    }

    fn consoleLine(ctx: *anyopaque, _: *Session, text: []const u8) void {
        const self: *Script = @ptrCast(@alignCast(ctx));
        self.console.appendSlice(testing.allocator, text) catch @panic("OOM in a test driver");
        self.console.append(testing.allocator, '\n') catch @panic("OOM in a test driver");
    }

    fn has(self: *const Script, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.console.items, needle) != null;
    }

    /// No replay differed from the live run (`verify_frontier`), diverged
    /// from the log, or failed otherwise.
    fn expectNoFailure(self: *const Script) !void {
        errdefer std.debug.print("console: {s}\n", .{self.console.items});
        try testing.expect(!self.has("differs"));
        try testing.expect(!self.has("diverged"));
        try testing.expect(!self.has("failed"));
        try testing.expect(!self.has("cannot"));
    }

    fn expectStops(self: *const Script, lines: []const u32, history: []const bool) !void {
        errdefer std.debug.print("stops: {any}\nconsole: {s}\n", .{ self.lines[0..@min(self.stops, self.lines.len)], self.console.items });
        try testing.expectEqual(lines.len, self.stops);
        try testing.expectEqualSlices(u32, lines, self.lines[0..lines.len]);
        try testing.expectEqualSlices(bool, history, self.in_history[0..history.len]);
    }
};

/// Give the newest host record of `op` an operation byte no record has.
fn corrupt(log: *mahina.effectlog.EffectLog, op: mahina.hostrec.Op) void {
    var i = log.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = log.entries.items[i];
        if (e.kind != .host) continue;
        const span = e.result.bytes;
        const first = &log.bytes.items[span.start - log.byte_base];
        if (first.* != @intFromEnum(op)) continue;
        first.* = 0xff;
        return;
    }
    @panic("no host record of that operation to corrupt");
}

/// How many of the session's keyframes were taken inside a host entry,
/// not idle: an idle keyframe's cursor is at the `park_clear` record of
/// the entry it was taken before.
fn entryKeyframes(sess: *Session) usize {
    const h = &sess.hist.?;
    var n: usize = 0;
    for (h.keyframes.items) |k| {
        if (k.cursor < h.log.len()) {
            const e = h.log.at(k.cursor);
            if (e.kind == .host and h.log.bytesOf(e.result.bytes)[0] == @intFromEnum(mahina.hostrec.Op.park_clear)) continue;
        }
        n += 1;
    }
    return n;
}

/// A box whose host operations a recording session logs, from an idle
/// keyframe at attach on.
const Fixture = struct {
    box: *capi.VmBox,
    session: Session = undefined,
    script: Script = .{},

    fn init(self: *Fixture, min_steps: u64) !void {
        return self.initBudget(min_steps, 64 << 20);
    }

    fn initBudget(self: *Fixture, min_steps: u64, budget: usize) !void {
        self.* = .{ .box = try capi.createVm(testing.allocator, .{}) };
        self.session.attach(testing.allocator, &self.box.vm, self.script.driver(), .{ .history = .{
            .program = .none,
            .min_steps = min_steps,
            .ratio = 0,
            .zoom_steps = 1 << 20,
            .budget = budget,
            .verify_frontier = true,
            .scratch = capi.scratchFor(self.box),
        } });
        capi.setRecording(self.box, true);
        try self.session.idleKeyframe();
    }

    fn deinit(self: *Fixture) void {
        capi.setRecording(self.box, false);
        self.session.detach();
        std.debug.assert(capi.mh_vm_free(self.box) == .ok);
        self.script.console.deinit(testing.allocator);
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

    fn call(self: *Fixture, f: mh_value, args: []const mh_value) !mh_value {
        var r: [1]mh_value = undefined;
        var n: usize = 0;
        const st = capi.mh_call(self.box, f, if (args.len == 0) null else args.ptr, args.len, &r, 1, &n);
        if (st != .ok) std.debug.print("call: {s} ({s})\n", .{ @tagName(st), lastError(self.box) });
        try testing.expectEqual(Status.ok, st);
        return if (n == 0) capi.mh_nil() else r[0];
    }

    fn breakAt(self: *Fixture, source: []const u8, line: u32) !void {
        var out: [1]session_mod.Breakpoint = undefined;
        try self.session.setBreakpoints(source, &.{.{ .line = line }}, &out);
    }
};

const work_src =
    \\function work(k)
    \\    runs = runs + k
    \\    local a = runs * 2
    \\    return a + 1
    \\end
    \\runs = 0
;

test "doc 86 §9.6: stepping back from a host call goes back across its boundary into the call before" {
    var f: Fixture = undefined;
    try f.init(4);
    defer f.deinit();
    _ = try f.eval(work_src, "w");
    try f.breakAt("w", 3);
    const work = try f.global("work");
    f.script.plan = &.{ .@"continue", .{ .back = .{} }, .{ .back = .{} }, .@"continue" };
    try expectInt(try f.call(work, &.{capi.mh_int(1)}), 3);
    try expectInt(try f.call(work, &.{capi.mh_int(10)}), 23);
    // Live at 3, live at 3 again; back to 2 in the same call; back to 4 of
    // the call before; forward again to the live stop at 3.
    try f.script.expectStops(&.{ 3, 3, 2, 4, 3 }, &.{ false, false, true, true, false });
    try f.script.expectNoFailure();
    try testing.expect(entryKeyframes(&f.session) > 0);
    try testing.expect(entryKeyframes(&f.session) < f.session.hist.?.keyframes.items.len);
    try expectInt(try f.eval("return runs", "q"), 11);
}

test "doc 86 §9.6: with only the keyframe taken at attach, a replay performs every host operation since, and the start of history is the first prologue after it" {
    var f: Fixture = undefined;
    // No keyframe falls due after the one taken at attach.
    try f.init(1 << 40);
    defer f.deinit();
    _ = try f.eval(work_src, "w");
    try f.breakAt("w", 3);
    const work = try f.global("work");
    f.script.plan = &.{ .@"continue", .reverse_continue, .reverse_continue };
    try expectInt(try f.call(work, &.{capi.mh_int(1)}), 3);
    try expectInt(try f.call(work, &.{capi.mh_int(10)}), 23);
    // Live at 3 twice; back to the first call's 3; back to the start, the
    // chunk's first line; forward through the first call's 3 to the live
    // stop.
    try f.script.expectStops(&.{ 3, 3, 3, 1, 3, 3 }, &.{ false, false, true, true, true, false });
    try f.script.expectNoFailure();
    try testing.expectEqual(@as(usize, 1), f.session.hist.?.keyframes.items.len);
    try testing.expectEqual(@as(usize, 0), entryKeyframes(&f.session));
}

/// Counts a host function's calls by the box they were made with.
const Calls = struct {
    live: *capi.VmBox,
    in_live: usize = 0,
    elsewhere: usize = 0,

    fn count(self: *Calls, box: *capi.VmBox) void {
        if (box == self.live) self.in_live += 1 else self.elsewhere += 1;
    }

    fn destroy(_: ?*anyopaque) callconv(.c) void {}
};

/// `relay(x)`: the host calls the guest's `inner(x)` and returns what it
/// returned (an effect function with a nested entry).
fn relayFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    const c: *Calls = @ptrCast(@alignCast(userdata.?));
    c.count(vm.?);
    if (nargs < 1 or max_results < 1) return .err_runtime;
    var inner: mh_value = undefined;
    if (capi.mh_global_get(vm, s("inner"), &inner) != .ok) return .err_runtime;
    var n: usize = 0;
    const st = capi.mh_call(vm, inner, args.?, 1, results.?, 1, &n);
    if (st != .ok) return st;
    nresults.* = n;
    return .ok;
}

const relay_src =
    \\function inner(x)
    \\    local y = x * 3
    \\    return y + 1
    \\end
    \\function outer(x)
    \\    local r = relay(x)
    \\    return r * 2
    \\end
;

test "doc 86 §9.6: stepping back from inside a host's nested call replays the effect function around it without calling it" {
    var f: Fixture = undefined;
    try f.init(3);
    defer f.deinit();
    var relay: Calls = .{ .live = f.box };
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("relay"), capi.MH_FN_EFFECT, &relayFn, &relay, &Calls.destroy));
    _ = try f.eval(relay_src, "r");
    try f.breakAt("r", 3);
    const outer = try f.global("outer");
    f.script.plan = &.{ .{ .back = .{} }, .{ .back = .{} }, .{ .back = .{} } };
    try expectInt(try f.call(outer, &.{capi.mh_int(5)}), 32);
    // Live in the nested call at 3; back to 2 there; back out to the
    // effect function's caller at 6; back to the chunk that defined it;
    // forward to the live stop.
    try f.script.expectStops(&.{ 3, 2, 6, 5, 3 }, &.{ false, true, true, true, false });
    try f.script.expectNoFailure();
    try testing.expect(entryKeyframes(&f.session) > 0);
    try testing.expectEqual(@as(usize, 1), relay.in_live);
    try testing.expectEqual(@as(usize, 0), relay.elsewhere);
}

/// The host side of an awaited operation: `start_op()` makes one, and the
/// wait settles the oldest open one with 20 + its index.
const Ops = struct {
    live: *capi.VmBox,
    refs: [4]u64 = undefined,
    n: usize = 0,
    next_open: usize = 0,
    waits: usize = 0,
    elsewhere: usize = 0,

    fn destroy(_: ?*anyopaque) callconv(.c) void {}
};

fn startOpFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, _: ?[*]const mh_value, _: usize, results: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    const o: *Ops = @ptrCast(@alignCast(userdata.?));
    if (vm.? != o.live) {
        o.elsewhere += 1;
        return .err_runtime;
    }
    var op: mh_value = undefined;
    if (capi.mh_pending_new(vm, &op) != .ok) return .err_api;
    if (capi.mh_ref_create(vm, op, &o.refs[o.n]) != .ok) return .err_api;
    o.n += 1;
    results.?[0] = op;
    nresults.* = 1;
    return .ok;
}

fn waitFn(vm: ?*capi.VmBox, userdata: ?*anyopaque) callconv(.c) Status {
    const o: *Ops = @ptrCast(@alignCast(userdata.?));
    if (vm.? != o.live) {
        o.elsewhere += 1;
        return .err_runtime;
    }
    o.waits += 1;
    var op: mh_value = undefined;
    if (capi.mh_ref_get(vm, o.refs[o.next_open], &op) != .ok) return .err_api;
    const v = capi.mh_int(@intCast(20 + o.next_open));
    o.next_open += 1;
    return capi.mh_pending_settle(vm, op, 1, &[_]mh_value{v}, 1);
}

test "doc 86 §9.6: stepping back across the host's wait replays what it settled, without calling it" {
    var f: Fixture = undefined;
    try f.init(3);
    defer f.deinit();
    var ops: Ops = .{ .live = f.box };
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("start_op"), capi.MH_FN_EFFECT, &startOpFn, &ops, &Ops.destroy));
    try testing.expectEqual(Status.ok, capi.mh_set_wait_fn(f.box, &waitFn, &ops));
    try f.breakAt("a", 3);
    f.script.plan = &.{ .{ .back = .{} }, .{ .back = .{} } };
    try expectInt(try f.eval(
        \\local a = await start_op()
        \\local b = await start_op()
        \\local c = a + b
        \\return c
    , "a"), 41);
    try f.script.expectStops(&.{ 3, 2, 1, 3 }, &.{ false, true, true, false });
    try f.script.expectNoFailure();
    try testing.expectEqual(@as(usize, 2), ops.waits);
    try testing.expectEqual(@as(usize, 2), ops.n);
    try testing.expectEqual(@as(usize, 0), ops.elsewhere);
    for (ops.refs[0..ops.n]) |r| try testing.expectEqual(Status.ok, capi.mh_ref_free(f.box, r));
}

test "doc 86 §9.6: a host record the replay cannot follow ends the step back with a divergence, and the live stop is shown again" {
    var f: Fixture = undefined;
    try f.init(1 << 40);
    defer f.deinit();
    _ = try f.eval(work_src, "w");
    try f.breakAt("w", 3);
    const work = try f.global("work");
    f.script.tamper = .global_get;
    f.script.plan = &.{.{ .back = .{} }};
    try expectInt(try f.call(work, &.{capi.mh_int(2)}), 5);
    try f.script.expectStops(&.{ 3, 3 }, &.{ false, false });
    errdefer std.debug.print("console: {s}\n", .{f.script.console.items});
    try testing.expect(f.script.has("history: the replay diverged from the recording at step"));
    try testing.expect(f.script.has("a host record is corrupted"));
}

test "doc 86 §9.6: stepping back from inside a metamethod the host's table read ran" {
    var f: Fixture = undefined;
    try f.init(3);
    defer f.deinit();
    _ = try f.eval(
        \\probe = setmetatable({}, { __index = function(t, k)
        \\    local v = #k
        \\    return v * 2
        \\end })
    , "m");
    try f.breakAt("m", 3);
    const probe = try f.global("probe");
    var k: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_string_new(f.box, s("abc"), &k));
    f.script.plan = &.{ .{ .back = .{} }, .{ .back = .{} } };
    var got: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_table_get(f.box, probe, k, &got));
    try expectInt(got, 6);
    // Live in `__index` at 3; back to 2 there; back to the chunk that set
    // it; forward to the live stop.
    try f.script.expectStops(&.{ 3, 2, 1, 3 }, &.{ false, true, true, false });
    try f.script.expectNoFailure();
}

test "doc 86 §9.6: a host's loop of calls with no guest code takes idle keyframes as its log grows, and history reaches back after the cut" {
    const budget: usize = 1 << 20;
    var f: Fixture = undefined;
    try f.initBudget(1 << 40, budget);
    defer f.deinit();
    const h = &f.session.hist.?;
    for (0..40_000) |_| {
        var v: mh_value = undefined;
        try testing.expectEqual(Status.ok, capi.mh_string_new(f.box, s("a host string"), &v));
        var r: u64 = 0;
        try testing.expectEqual(Status.ok, capi.mh_ref_create(f.box, v, &r));
        try testing.expectEqual(Status.ok, capi.mh_ref_free(f.box, r));
        // The log's memory past the newest keyframe stays within its
        // share of the budget: the keyframe falls due at the next entry
        // that clears the park, so the share is passed by at most one
        // iteration's records (three, of a few bytes each).
        try testing.expect(h.log.held() < h.log_mark + 3 * (@sizeOf(mahina.effectlog.Effect) + 64));
    }
    // No step moved: every keyframe after the first was taken idle, when
    // the log had grown its share of the budget, and the log before the
    // oldest was cut.
    try testing.expectEqual(@as(u64, 0), f.box.vm.safepoint_seq);
    try testing.expect(h.taken > 2);
    try testing.expect(h.log.base > 0);
    // Not yet checked: the peak against the budget itself. The log lists'
    // own growth (a 1.5x realloc between two keyframes) can overshoot it,
    // and how the budget should hold against that is Bart's open decision
    // (CURRENT_TASK, doc 86 §6.3).

    // History still reaches back from a later stop, from an idle keyframe
    // after the cut.
    _ = try f.eval(work_src, "w");
    try f.breakAt("w", 3);
    const work = try f.global("work");
    f.script.plan = &.{ .@"continue", .{ .back = .{} }, .{ .back = .{} } };
    try expectInt(try f.call(work, &.{capi.mh_int(1)}), 3);
    try expectInt(try f.call(work, &.{capi.mh_int(10)}), 23);
    try f.script.expectStops(&.{ 3, 3, 2, 4, 3 }, &.{ false, false, true, true, false });
    try f.script.expectNoFailure();
}
/// A host table `{ k = k }`, held by a new ref.
fn heldTable(f: *Fixture, k: i64, ref: *u64) !mh_value {
    var t: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_table_new(f.box, &t));
    var key: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_string_new(f.box, s("k"), &key));
    try testing.expectEqual(Status.ok, capi.mh_table_set(f.box, t, key, capi.mh_int(k)));
    try testing.expectEqual(Status.ok, capi.mh_ref_create(f.box, t, ref));
    return t;
}

test "doc 86 §9.6: stepping back across a ref the host freed and made again, whose slot holds another table now" {
    var f: Fixture = undefined;
    try f.init(4);
    defer f.deinit();
    _ = try f.eval(
        \\function work(t)
        \\    runs = runs + t.k
        \\    local a = runs * 2
        \\    return a + 1
        \\end
        \\runs = 0
    , "w");
    try f.breakAt("w", 3);
    const work = try f.global("work");
    f.script.plan = &.{ .@"continue", .{ .back = .{} }, .{ .back = .{} }, .@"continue" };
    var r1: u64 = 0;
    const t1 = try heldTable(&f, 1, &r1);
    try expectInt(try f.call(work, &.{t1}), 3);
    // The ref goes, its table is collected, and the next ref takes the
    // slot at its next generation, for another table.
    try testing.expectEqual(Status.ok, capi.mh_ref_free(f.box, r1));
    try testing.expectEqual(Status.ok, capi.mh_collect(f.box));
    var r2: u64 = 0;
    _ = try heldTable(&f, 10, &r2);
    try testing.expect(r2 != r1);
    try testing.expectEqual(@as(usize, 0), f.box.vm.host_ref_free_list.items.len);
    var stale: mh_value = undefined;
    try testing.expectEqual(Status.err_api, capi.mh_ref_get(f.box, r1, &stale));
    var t2: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_ref_get(f.box, r2, &t2));
    try expectInt(try f.call(work, &.{t2}), 23);
    // Live at 3 twice; back to 2 in the second call; back to 4 of the
    // first, across the ref's free and remake; forward to the live stop,
    // where the replay's ref table is checked against the live one.
    try f.script.expectStops(&.{ 3, 3, 2, 4, 3 }, &.{ false, false, true, true, false });
    try f.script.expectNoFailure();
    try testing.expectEqual(Status.ok, capi.mh_ref_free(f.box, r2));
}

/// `tick(x)`: returns `x`; registered with neither flag, so every call is
/// a history barrier.
fn tickFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    const c: *Calls = @ptrCast(@alignCast(userdata.?));
    c.count(vm.?);
    if (nargs < 1) return .err_runtime;
    results.?[0] = args.?[0];
    nresults.* = 1;
    return .ok;
}

test "doc 86 §9.6: a host function with neither flag is a barrier, coalesced, and stepping back stops at the start of history after the last one" {
    const min_steps = 64;
    var f: Fixture = undefined;
    try f.init(min_steps);
    defer f.deinit();
    var tick: Calls = .{ .live = f.box };
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("tick"), 0, &tickFn, &tick, &Calls.destroy));
    _ = try f.eval(
        \\function work(k)
        \\    local t = tick(k)
        \\    runs = runs + t
        \\    return runs
        \\end
        \\function after(n)
        \\    local acc = 0
        \\    for i = 1, n do acc = acc + i end
        \\    return acc + runs
        \\end
        \\runs = 0
    , "b");
    const work = try f.global("work");
    const calls = 40;
    for (0..calls) |_| _ = try f.call(work, &.{capi.mh_int(1)});
    try testing.expectEqual(@as(usize, calls), tick.in_live);
    const h = &f.session.hist.?;
    try testing.expect(h.barrier);
    // Each call is a barrier; coalesced, the keyframes stay at the
    // periodic rate rather than one a call.
    const steps = f.box.vm.safepoint_seq;
    try testing.expect(h.taken <= steps / min_steps + 2);
    try testing.expect(h.taken < calls);

    // A run long enough that the pending barrier's keyframe is taken, then
    // a stop in it, and back as far as history goes.
    try f.breakAt("b", 9);
    f.script.plan = &.{ .{ .back = .{} }, .reverse_continue, .@"continue" };
    try expectInt(try f.call(try f.global("after"), &.{capi.mh_int(100)}), 5050 + calls);
    errdefer std.debug.print("console: {s}\n", .{f.script.console.items});
    try testing.expect(!h.barrier_pending);
    try testing.expect(f.script.has("host function 'tick' is neither MH_FN_PURE nor MH_FN_EFFECT"));
    try testing.expect(f.script.has("history now starts at step"));
    try testing.expect(!f.script.has("differs"));
    try testing.expect(!f.script.has("diverged"));
    try testing.expect(!f.script.has("failed"));
    // Live at 9; back to 8; back to the start of history, the keyframe
    // the last barrier fell due at, `min_steps` after the cut before it,
    // which is inside the loop at 8 (line 7 ran before it); forward to the
    // live stop.
    try f.script.expectStops(&.{ 9, 8, 8, 9 }, &.{ false, true, true, false });
    try testing.expectEqual(@as(usize, 0), tick.elsewhere);
}

/// `twice()`: the host calls the guest's `error` builtin twice, each a
/// nested entry that raises from the native with no step between, and
/// returns how many failed (an effect function).
fn twiceFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, _: ?[*]const mh_value, _: usize, results: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    const c: *Calls = @ptrCast(@alignCast(userdata.?));
    c.count(vm.?);
    var err_fn: mh_value = undefined;
    if (capi.mh_global_get(vm, s("error"), &err_fn) != .ok) return .err_runtime;
    var failed: i64 = 0;
    for ([_][]const u8{ "first a", "second b" }) |text| {
        var msg: mh_value = undefined;
        if (capi.mh_string_new(vm, s(text), &msg) != .ok) return .err_runtime;
        var n: usize = 0;
        var out: [1]mh_value = undefined;
        if (capi.mh_call(vm, err_fn, &[_]mh_value{ msg, capi.mh_int(0) }, 2, &out, 1, &n) == .err_runtime) failed += 1;
    }
    results.?[0] = capi.mh_int(failed);
    nresults.* = 1;
    return .ok;
}

test "doc 86 §9.6: two nested entries that raise from a native at the same step are two places in history, and stepping back goes from the second to the first" {
    var f: Fixture = undefined;
    try f.init(4);
    defer f.deinit();
    var twice: Calls = .{ .live = f.box };
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("twice"), capi.MH_FN_EFFECT, &twiceFn, &twice, &Calls.destroy));
    _ = try f.eval(
        \\function outer()
        \\    local n = twice()
        \\    return n * 10
        \\end
    , "t");
    f.session.setExceptionFilters(.{ .uncaught = true, .caught = true });
    // Live at the first raise, then the second, both in `outer` at the
    // call (the nested entries have no frame of their own); back from the
    // second to the first; forward again to the live stop at the second.
    f.script.plan = &.{ .@"continue", .reverse_continue, .@"continue" };
    try expectInt(try f.call(try f.global("outer"), &.{}), 20);
    try f.script.expectStops(&.{ 2, 2, 2, 2 }, &.{ false, false, true, false });
    try testing.expectEqualSlices(u8, "abab", f.script.raised[0..4]);
    try f.script.expectNoFailure();
    try testing.expectEqual(@as(usize, 1), twice.in_live);
    try testing.expectEqual(@as(usize, 0), twice.elsewhere);
}

test "doc 86 §9.6: stepping back from inside a __close handler an entry's error ran" {
    var f: Fixture = undefined;
    try f.init(3);
    defer f.deinit();
    var relay: Calls = .{ .live = f.box };
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("relay"), capi.MH_FN_EFFECT, &relayFn, &relay, &Calls.destroy));
    _ = try f.eval(
        \\function inner(x) return x * 3 end
        \\closer = setmetatable({}, { __close = function(_, e)
        \\    n = relay(n)
        \\    last = e
        \\end })
        \\function work()
        \\    local c <close> = closer
        \\    error("boom")
        \\end
        \\n = 1
    , "c");
    try f.breakAt("c", 4);
    const work = try f.global("work");
    f.script.plan = &.{ .@"continue", .@"continue", .@"continue", .{ .back = .{} }, .{ .back = .{} }, .{ .back = .{} } };
    var n: usize = 0;
    for (0..2) |_| {
        try testing.expectEqual(Status.err_runtime, capi.mh_call(f.box, work, null, 0, null, 0, &n));
        try testing.expectEqualStrings("c:8: boom", lastError(f.box));
    }
    // Live at the uncaught raise at 8, then in the handler at 4, for each
    // call; from there back to 3, out to 8, and to 7; forward past the raise
    // to the live stop.
    try f.script.expectStops(&.{ 8, 4, 8, 4, 3, 8, 7, 8, 4 }, &.{ false, false, false, false, true, true, true, true, false });
    try f.script.expectNoFailure();
    try testing.expectEqual(@as(usize, 2), relay.in_live);
    try testing.expectEqual(@as(usize, 0), relay.elsewhere);
    // Back across the end of a failed entry, through its handler.
    f.script.stops = 0;
    f.script.n = 0;
    f.script.plan = &.{.reverse_continue};
    try f.breakAt("q", 1);
    try f.breakAt("c", 4);
    try expectInt(try f.eval("return n", "q"), 9);
    try f.script.expectStops(&.{ 1, 4, 1 }, &.{ false, true, false });
    try f.script.expectNoFailure();
}

test "doc 86 §9.6: stepping back from inside the __tostring of an entry's error object" {
    var f: Fixture = undefined;
    try f.init(3);
    defer f.deinit();
    var relay: Calls = .{ .live = f.box };
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("relay"), capi.MH_FN_EFFECT, &relayFn, &relay, &Calls.destroy));
    _ = try f.eval(
        \\function inner(x) return x * 3 end
        \\object = setmetatable({}, { __tostring = function()
        \\    n = relay(n)
        \\    return "n" .. n
        \\end })
        \\function work()
        \\    error(object)
        \\end
        \\n = 1
    , "o");
    try f.breakAt("o", 4);
    f.script.plan = &.{ .@"continue", .{ .back = .{} }, .{ .back = .{} } };
    var n: usize = 0;
    try testing.expectEqual(Status.err_runtime, capi.mh_call(f.box, try f.global("work"), null, 0, null, 0, &n));
    try testing.expectEqualStrings("n3", lastError(f.box));
    // Live at the raise at 7, then at 4; back to 3 and out to 7, before the
    // raise; forward past it to the live stop.
    try f.script.expectStops(&.{ 7, 4, 3, 7, 7, 4 }, &.{ false, false, true, true, true, false });
    try f.script.expectNoFailure();
    try testing.expectEqual(@as(usize, 1), relay.in_live);
    try testing.expectEqual(@as(usize, 0), relay.elsewhere);
}

/// `poison()`: ask for the VM to be interrupted, which nothing may catch.
fn poison(vm: ?*capi.VmBox, _: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    vm.?.vm.heap.requestInterrupt();
    nresults.* = 0;
    return .ok;
}

test "doc 59 §3.6: a VM a fatal error ended is freed with its session's keyframes and host records" {
    var f: Fixture = undefined;
    try f.init(4);
    // Asserts that the free is accepted.
    defer f.deinit();
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("poison"), capi.MH_FN_EFFECT, &poison, null, null));
    _ = try f.eval(work_src, "w");
    try f.breakAt("w", 3);
    f.script.plan = &.{ .@"continue", .{ .back = .{} } };
    const work = try f.global("work");
    // Steps back once, so a scratch box was made and used.
    for (0..4) |_| _ = try f.call(work, &.{capi.mh_int(1)});
    var n: usize = 0;
    try testing.expectEqual(Status.err_runtime, capi.mh_eval(f.box, s("work(1) poison() while true do end"), s("x"), null, 0, &n));
    try testing.expectEqualStrings("interrupted", lastError(f.box));
    try testing.expect(f.box.block.fatal);
    try testing.expect(f.session.hist.?.keyframes.items.len > 1 and f.session.hist.?.log.len() > 0);
}

test "doc 86 §9.6 / doc 76 D9: stepping back from inside a post-overflow __close handler" {
    var f: Fixture = undefined;
    try f.init(3);
    defer f.deinit();
    var relay: Calls = .{ .live = f.box };
    try testing.expectEqual(Status.ok, capi.mh_register_fn(f.box, s("relay"), capi.MH_FN_EFFECT, &relayFn, &relay, &Calls.destroy));
    _ = try f.eval(
        \\function inner(x) return x * 3 end
        \\function deep(n) if n > 0 then return 1 + deep(n - 1) end return 1 + deep(0) end
        \\closer = setmetatable({}, { __close = function(_, e)
        \\    n = relay(n)
        \\    last = e
        \\end })
        \\function work()
        \\    local c <close> = closer
        \\    return deep(195)
        \\end
        \\n = 1
    , "c");
    try f.breakAt("c", 5);
    const work = try f.global("work");
    f.script.plan = &.{ .@"continue", .{ .back = .{} }, .{ .back = .{} } };
    var n: usize = 0;
    try testing.expectEqual(Status.err_runtime, capi.mh_call(f.box, work, null, 0, null, 0, &n));
    try testing.expect(std.mem.endsWith(u8, lastError(f.box), "stack overflow"));
    try f.script.expectStops(&.{ 2, 5, 4, 2, 2, 5 }, &.{ false, false, true, true, true, false });
    try f.script.expectNoFailure();
    try testing.expectEqual(@as(usize, 1), relay.in_live);
    try testing.expectEqual(@as(usize, 0), relay.elsewhere);
}
