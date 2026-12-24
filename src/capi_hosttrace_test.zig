//! Doc 63 Phase 2c: host calls recorded in precise loop roots, run by tier-1a.
//!
//! Every test counts the host invocations through the function's userdata:
//! exactly once per guest `.call`, in whichever tier ran it (H1). Each pairs
//! the traced run with a `trace_host_calls = false` control that gets the
//! same answer and the same call count, so a passing test cannot be a trace
//! that never formed: the traced run also asserts a precise trace with a
//! host site exists.

const std = @import("std");
const testing = std.testing;
const capi = @import("capi.zig");
const mahina = @import("mahina");

const mh_value = capi.mh_value;
const mh_str = capi.mh_str;
const Status = capi.mh_status;

fn s(bytes: []const u8) mh_str {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

const Counter = struct { calls: u64 = 0, fail_at: i64 = -1 };

/// `hid(x)`: returns `x`. Pure: reads and allocates nothing.
fn hostId(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    _ = .{ vm, max_results };
    const c: *Counter = @ptrCast(@alignCast(userdata.?));
    c.calls += 1;
    if (nargs != 1) return .err_api;
    results.?[0] = args.?[0];
    nresults.* = 1;
    return .ok;
}

/// `hfail(x)`: returns `x`, but raises when `x` is the counter's `fail_at`.
fn hostFail(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    _ = max_results;
    const c: *Counter = @ptrCast(@alignCast(userdata.?));
    c.calls += 1;
    if (nargs != 1) return .err_api;
    var x: i64 = 0;
    if (capi.mh_value_int(args.?[0], &x) == .ok and x == c.fail_at) {
        capi.mh_error_set(vm, s("host failed"));
        return .err_runtime;
    }
    results.?[0] = args.?[0];
    nresults.* = 1;
    return .ok;
}

/// `hcb(x)`: calls the global `cbf(x)` back through `mh_call`, which moves the
/// epoch (guest execution), and returns its result. A disturbing host.
fn hostCb(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    _ = max_results;
    const c: *Counter = @ptrCast(@alignCast(userdata.?));
    c.calls += 1;
    if (nargs != 1) return .err_api;
    const box = vm.?;
    var f: mh_value = .{};
    if (capi.mh_global_get(box, s("cbf"), &f) != .ok) return .err_api;
    var r: [1]mh_value = undefined;
    var n: usize = 0;
    const st = capi.mh_call(box, f, args.?, 1, &r, 1, &n);
    if (st != .ok) return st;
    results.?[0] = if (n == 0) capi.mh_nil() else r[0];
    nresults.* = 1;
    return .ok;
}

/// `hpick(x, keep)`: returns `x` when `keep` is truthy, else `-x`. Pure.
fn hostPick(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    _ = .{ vm, max_results };
    const c: *Counter = @ptrCast(@alignCast(userdata.?));
    c.calls += 1;
    if (nargs != 2) return .err_api;
    var x: i64 = 0;
    if (capi.mh_value_int(args.?[0], &x) != .ok) return .err_api;
    results.?[0] = capi.mh_int(if (capi.mh_value_truthy(args.?[1]) != 0) x else -x);
    nresults.* = 1;
    return .ok;
}

const program =
    \\function cbf(x) return x + 1000 end
    \\function loop_id(n) local s = 0 for i = 1, n do s = s + hid(i) end return s end
    \\function loop_fail(n) local s = 0 for i = 1, n do s = s + hfail(i) end return s end
    \\function loop_cb(n) local s = 0 for i = 1, n do s = s + hcb(i) end return s end
    \\function loop_wide(n)
    \\  local a, b, c, s = 3, 4, 5, 0
    \\  for i = 1, n do local r = hid(i) s = s + r + a * b - c a = a + 1 end
    \\  return s, a
    \\end
    \\function loop_flag(n) local s, on = 0, n > 0 for i = 1, n do s = s + hpick(i, on) end return s end
    \\function loop_last(n)
    \\  local s, b = 0, nil
    \\  for i = 1, n do b = i % 3 == 0 s = s + hid(i) end
    \\  if b then return s end return -s
    \\end
;

const Fixture = struct {
    box: *capi.VmBox,
    id: Counter = .{},
    fail: Counter = .{},
    cb: Counter = .{},
    pick: Counter = .{},

    fn init(self: *Fixture, trace_host_calls: bool) !void {
        self.* = .{ .box = try capi.createVm(testing.allocator, .{}) };
        errdefer _ = capi.mh_vm_free(self.box);
        self.box.vm.trace.config.trace_host_calls = trace_host_calls;
        try testing.expectEqual(Status.ok, capi.mh_register_fn(self.box, s("hid"), 0, &hostId, &self.id, null));
        try testing.expectEqual(Status.ok, capi.mh_register_fn(self.box, s("hfail"), 0, &hostFail, &self.fail, null));
        try testing.expectEqual(Status.ok, capi.mh_register_fn(self.box, s("hcb"), 0, &hostCb, &self.cb, null));
        try testing.expectEqual(Status.ok, capi.mh_register_fn(self.box, s("hpick"), 0, &hostPick, &self.pick, null));
        var n: usize = 0;
        try testing.expectEqual(Status.ok, capi.mh_eval(self.box, s(program), s("prog"), null, 0, &n));
    }

    fn deinit(self: *Fixture) void {
        testing.expectEqual(Status.ok, capi.mh_vm_free(self.box)) catch unreachable;
    }

    fn evalInt(self: *Fixture, src: []const u8) !i64 {
        var out: [1]mh_value = undefined;
        var n: usize = 0;
        const st = capi.mh_eval(self.box, s(src), s("t"), &out, 1, &n);
        if (st != .ok) return error.EvalFailed;
        var x: i64 = 0;
        try testing.expectEqual(Status.ok, capi.mh_value_int(out[0], &x));
        return x;
    }

    /// Whether the trace cache holds a precise trace with `sites` host sites.
    fn hasHostTrace(self: *Fixture, sites: usize) bool {
        for (self.box.vm.trace.registry.cache.items) |t| {
            if (t.code.inline_effects and t.code.host_sites.len == sites) return true;
        }
        return false;
    }

    /// Whether some precise trace with a host site compiled to native code.
    fn hasNativeHostTrace(self: *Fixture) bool {
        for (self.box.vm.trace.registry.cache.items) |t| {
            if (t.code.inline_effects and t.code.host_sites.len > 0 and t.native == .compiled) return true;
        }
        return false;
    }
};

test "doc 63 2c: a pure host call in a loop is traced and called exactly once per iteration" {
    var traced: Fixture = undefined;
    try traced.init(true);
    defer traced.deinit();
    var control: Fixture = undefined;
    try control.init(false);
    defer control.deinit();
    const n: i64 = 5000;
    const want = @divExact(n * (n + 1), 2);
    try testing.expectEqual(want, try traced.evalInt("return loop_id(5000)"));
    try testing.expectEqual(want, try control.evalInt("return loop_id(5000)"));
    try testing.expectEqual(@as(u64, n), traced.id.calls);
    try testing.expectEqual(control.id.calls, traced.id.calls);
    try testing.expect(traced.hasHostTrace(1));
    try testing.expect(!control.hasHostTrace(1));
}

test "doc 63 2c: a wide window flushes every slot and keeps the results" {
    var traced: Fixture = undefined;
    try traced.init(true);
    defer traced.deinit();
    var control: Fixture = undefined;
    try control.init(false);
    defer control.deinit();
    try testing.expectEqual(try control.evalInt("return (loop_wide(3000))"), try traced.evalInt("return (loop_wide(3000))"));
    try testing.expectEqual(try control.evalInt("local _, a = loop_wide(3000) return a"), try traced.evalInt("local _, a = loop_wide(3000) return a"));
    try testing.expectEqual(control.id.calls, traced.id.calls);
    try testing.expect(traced.hasHostTrace(1));
}

test "doc 63 2c: a host that raises mid-loop is called once, and the catcher sees the loop's state" {
    var traced: Fixture = undefined;
    try traced.init(true);
    defer traced.deinit();
    var control: Fixture = undefined;
    try control.init(false);
    defer control.deinit();
    // Warm the trace on a loop that does not fail, then fail on iteration 3000.
    try testing.expectEqual(try control.evalInt("return loop_fail(2000)"), try traced.evalInt("return loop_fail(2000)"));
    try testing.expect(traced.hasHostTrace(1));
    traced.fail.fail_at = 3000;
    control.fail.fail_at = 3000;
    const src = "local ok, e = pcall(loop_fail, 5000) if ok then return -1 end return #e";
    try testing.expectEqual(try control.evalInt(src), try traced.evalInt(src));
    try testing.expectEqual(control.fail.calls, traced.fail.calls);
}

test "doc 63 2c: a host that calls back disturbs once, then the loop runs without the trace's call" {
    var traced: Fixture = undefined;
    try traced.init(true);
    defer traced.deinit();
    var control: Fixture = undefined;
    try control.init(false);
    defer control.deinit();
    try testing.expectEqual(try control.evalInt("return loop_cb(4000)"), try traced.evalInt("return loop_cb(4000)"));
    try testing.expectEqual(@as(u64, 4000), traced.cb.calls);
    try testing.expectEqual(control.cb.calls, traced.cb.calls);
    // The first disturbing call ended the native's tracing (Q4, threshold 1).
    try testing.expect(!traced.hasHostTrace(1));
}

test "doc 63: a bool written into a slot before any read compiles natively and flushes" {
    // A precise recording loads the whole window, so a slot the body only
    // writes gets a snapshot-only load: `hpick`'s argument slot, written with
    // `on` before every call, and `b`, written before anything reads it. Both
    // carry bools, which native used to refuse, leaving the trace on tier-1a.
    var traced: Fixture = undefined;
    try traced.init(true);
    defer traced.deinit();
    var control: Fixture = undefined;
    try control.init(false);
    defer control.deinit();
    try testing.expectEqual(try control.evalInt("return loop_flag(3000)"), try traced.evalInt("return loop_flag(3000)"));
    try testing.expect(traced.hasNativeHostTrace());
    try testing.expectEqual(@as(u64, 3000), traced.pick.calls);
    try testing.expectEqual(control.pick.calls, traced.pick.calls);

    // `b`'s last value leaves through the loop's exit flush: true after
    // 3000 iterations, false after 3001.
    var last: Fixture = undefined;
    try last.init(true);
    defer last.deinit();
    try testing.expectEqual(@as(i64, 4501500), try last.evalInt("return loop_last(3000)"));
    try testing.expect(last.hasNativeHostTrace());
    try testing.expectEqual(@as(i64, -4504501), try last.evalInt("return loop_last(3001)"));
    try testing.expectEqual(@as(i64, -4504501), try control.evalInt("return loop_last(3001)"));
    try testing.expectEqual(control.id.calls + 3000, last.id.calls);
}

/// `hstop(x)`: returns `x`, and on its 3000th call first calls the guest's
/// `stop`, whose error nothing may catch.
fn hostStop(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, _: usize, results: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    const c: *Counter = @ptrCast(@alignCast(userdata.?));
    c.calls += 1;
    if (c.calls == 3000) {
        var f: mh_value = .{};
        if (capi.mh_global_get(vm, s("stop"), &f) != .ok) return .err_api;
        var n: usize = 0;
        _ = capi.mh_call(vm, f, null, 0, null, 0, &n);
    }
    results.?[0] = args.?[0];
    nresults.* = 1;
    return .ok;
}

/// `interrupt()`: ask for the VM to be interrupted.
fn hostInterrupt(vm: ?*capi.VmBox, _: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    vm.?.vm.heap.requestInterrupt();
    nresults.* = 0;
    return .ok;
}

test "doc 63: an error nothing may catch, from an entry nested in a traced call, ends the caller" {
    const cases = [_]struct { stop: []const u8, want: Status, message: []const u8 }{
        .{ .stop = "function stop() os.exit(6) end", .want = .exit, .message = "the program called os.exit(6)" },
        .{ .stop = "function stop() interrupt() while true do end end", .want = .err_runtime, .message = "interrupted" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |traced| {
        errdefer std.debug.print("(traced {}) {s}\n", .{ traced, case.stop });
        const groups: c_uint = @as(u8, @bitCast(@import("mahina").system.Groups{ .env = true }));
        const box = try capi.createVm(testing.allocator, .{ .system = groups });
        // `mh_vm_free` refuses a VM whose faulting frames are still live.
        defer capi.destroyVm(box);
        box.vm.trace.config.trace_host_calls = traced;
        var stop: Counter = .{};
        try testing.expectEqual(Status.ok, capi.mh_register_fn(box, s("hstop"), 0, &hostStop, &stop, null));
        try testing.expectEqual(Status.ok, capi.mh_register_fn(box, s("interrupt"), 0, &hostInterrupt, null, null));
        var n: usize = 0;
        try testing.expectEqual(Status.ok, capi.mh_eval(box, s(case.stop), s("stop"), null, 0, &n));
        const before = box.vm.trace.precise_errors;
        const src = "local function loop() local t = 0 for i = 1, 5000 do t = t + hstop(i) end return t end\n" ++
            "local c <close> = setmetatable({}, { __close = function() print('closed') end })\npcall(loop) print('on')";
        try testing.expectEqual(case.want, capi.mh_eval(box, s(src), s("t"), null, 0, &n));
        const e = capi.mh_last_error(box);
        try testing.expectEqualStrings(case.message, e.ptr.?[0..e.len]);
        try testing.expectEqual(@as(u64, 3000), stop.calls);
        try testing.expectEqualStrings("", box.out_sink.written());
        // The traced leg raised it from inside the trace.
        try testing.expectEqual(@intFromBool(traced), box.vm.trace.precise_errors - before);
    };
}
