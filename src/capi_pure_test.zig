//! Doc 86 §9.6: an `MH_FN_PURE` host function is held to its contract
//! whether or not a debugger records. While it runs, the entries that run
//! guest code or change box-level state are refused with `MH_ERR_API`, a
//! table get or set that reaches a metamethod is refused, the output and
//! warnings read as empty, and `mh_last_error` shows only the call's own
//! failures. Reading values, allocating, setting fields and refs, and
//! collecting are allowed.

const std = @import("std");
const testing = std.testing;
const capi = @import("capi.zig");

const mh_value = capi.mh_value;
const mh_str = capi.mh_str;
const Status = capi.mh_status;

fn s(bytes: []const u8) mh_str {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

fn str(m: mh_str) []const u8 {
    return if (m.ptr) |p| p[0..m.len] else "";
}

fn newVm() !*capi.VmBox {
    return capi.createVm(testing.allocator, .{});
}

fn freeVm(box: *capi.VmBox) void {
    testing.expectEqual(Status.ok, capi.mh_vm_free(box)) catch unreachable;
}

fn eval(box: *capi.VmBox, src: []const u8, out: []mh_value) !usize {
    var n: usize = 0;
    const st = capi.mh_eval(box, s(src), s("test"), out.ptr, out.len, &n);
    if (st != .ok) {
        std.debug.print("eval failed: {s}\n", .{str(capi.mh_last_error(box))});
        return error.EvalFailed;
    }
    return n;
}

/// A host function whose body is a Zig function, run with the call's
/// arguments; an error from the body fails the test once the call returns.
const Probe = struct {
    body: *const fn (box: *capi.VmBox, args: []const mh_value) anyerror!void,
    calls: usize = 0,
    failure: ?anyerror = null,

    fn call(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
        _ = results;
        _ = max_results;
        const self: *Probe = @ptrCast(@alignCast(userdata.?));
        self.calls += 1;
        nresults.* = 0;
        const a: []const mh_value = if (args) |p| p[0..nargs] else &.{};
        self.body(vm.?, a) catch |e| {
            if (self.failure == null) self.failure = e;
        };
        return .ok;
    }

    fn register(self: *Probe, box: *capi.VmBox, name: []const u8, flags: u32) !void {
        try testing.expectEqual(Status.ok, capi.mh_register_fn(box, s(name), flags, &call, self, null));
    }

    fn check(self: *const Probe) !void {
        if (self.failure) |e| return e;
        try testing.expect(self.calls > 0);
    }
};

/// `st` is a pure-mode refusal, which `mh_last_error` names.
fn expectRefused(box: *capi.VmBox, st: Status) !void {
    try testing.expectEqual(Status.err_api, st);
    try testing.expectEqualStrings("not allowed inside an MH_FN_PURE host function", str(capi.mh_last_error(box)));
}

fn noopHost(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    _ = .{ vm, userdata, args, nargs, results, max_results };
    nresults.* = 0;
    return .ok;
}

fn noopWait(vm: ?*capi.VmBox, userdata: ?*anyopaque) callconv(.c) Status {
    _ = .{ vm, userdata };
    return .ok;
}

fn refusals(box: *capi.VmBox, args: []const mh_value) !void {
    var out: [1]mh_value = undefined;
    var n: usize = 0;
    try expectRefused(box, capi.mh_eval(box, s("return 1"), s("t"), &out, 1, &n));
    try expectRefused(box, capi.mh_call(box, args[0], null, 0, &out, 1, &n));
    var script: *capi.ScriptBox = undefined;
    try expectRefused(box, capi.mh_compile(box, s("return 1"), s("t"), &script));
    try expectRefused(box, capi.mh_register_fn(box, s("other"), 0, &noopHost, null, null));
    try expectRefused(box, capi.mh_set_wait_fn(box, &noopWait, null));
    try expectRefused(box, capi.mh_pending_new(box, &out[0]));
    try expectRefused(box, capi.mh_tasks_run(box));
    var stats: capi.mh_mem_stats = undefined;
    try expectRefused(box, capi.mh_mem_stats_get(box, &stats));
    var handle: ?*capi.DebugHandle = null;
    try expectRefused(box, capi.mh_debug_attach(box, null, &handle));
}

test "doc 86 §9.6: entries that run guest code or change the box are refused inside a pure function" {
    const box = try newVm();
    defer freeVm(box);
    var probe: Probe = .{ .body = &refusals };
    try probe.register(box, "probe", capi.MH_FN_PURE);
    var out: [1]mh_value = undefined;
    _ = try eval(box, "probe(function() end)", &out);
    try probe.check();
    // Out of the call, the box is itself again.
    try testing.expectEqual(@as(usize, 1), try eval(box, "return 7", &out));
}

fn allowed(box: *capi.VmBox, args: []const mh_value) !void {
    const t = args[0];
    var v: mh_value = undefined;
    // Plain gets and sets, a table `__index` chain (no call), allocation,
    // globals, refs, length, iteration and collection.
    var k: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_string_new(box, s("x"), &k));
    try testing.expectEqual(Status.ok, capi.mh_table_set(box, t, k, capi.mh_int(5)));
    try testing.expectEqual(Status.ok, capi.mh_table_get(box, t, k, &v));
    try testing.expectEqual(@as(i64, 5), @as(i64, @bitCast(v.payload)));
    var inherited: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_string_new(box, s("inherited"), &inherited));
    try testing.expectEqual(Status.ok, capi.mh_table_get(box, t, inherited, &v));
    try testing.expectEqual(@as(i64, 9), @as(i64, @bitCast(v.payload)));
    var fresh: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_table_new(box, &fresh));
    try testing.expectEqual(Status.ok, capi.mh_global_set(box, s("made_in_pure"), fresh));
    try testing.expectEqual(Status.ok, capi.mh_global_get(box, s("made_in_pure"), &v));
    var ref: u64 = 0;
    try testing.expectEqual(Status.ok, capi.mh_ref_create(box, fresh, &ref));
    try testing.expectEqual(Status.ok, capi.mh_ref_get(box, ref, &v));
    try testing.expectEqual(Status.ok, capi.mh_ref_free(box, ref));
    var len: i64 = 0;
    try testing.expectEqual(Status.ok, capi.mh_table_len(box, t, &len));
    var it: *capi.IterBox = undefined;
    try testing.expectEqual(Status.ok, capi.mh_table_iter_new(box, t, &it));
    try testing.expectEqual(Status.ok, capi.mh_table_iter_free(box, it));
    try testing.expectEqual(Status.ok, capi.mh_collect(box));
    try testing.expectEqual(@as(c_int, 0), capi.mh_exit_status(box));
}

test "doc 86 §9.6: a pure function may read, allocate, set fields and refs, and collect" {
    const box = try newVm();
    defer freeVm(box);
    var probe: Probe = .{ .body = &allowed };
    try probe.register(box, "probe", capi.MH_FN_PURE);
    var out: [1]mh_value = undefined;
    _ = try eval(box, "probe(setmetatable({}, {__index = {inherited = 9}}))", &out);
    try probe.check();
    try testing.expectEqual(@as(usize, 1), try eval(box, "return made_in_pure ~= nil", &out));
}

fn metamethods(box: *capi.VmBox, args: []const mh_value) !void {
    const t = args[0];
    var k: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_string_new(box, s("missing"), &k));
    var v: mh_value = undefined;
    try testing.expectEqual(Status.err_api, capi.mh_table_get(box, t, k, &v));
    try testing.expect(std.mem.indexOf(u8, str(capi.mh_last_error(box)), "MH_FN_PURE") != null);
    try testing.expectEqual(Status.err_api, capi.mh_table_set(box, t, k, capi.mh_int(1)));
    // A key the table holds meets no metamethod.
    var here: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_string_new(box, s("here"), &here));
    try testing.expectEqual(Status.ok, capi.mh_table_get(box, t, here, &v));
    try testing.expectEqual(Status.ok, capi.mh_table_set(box, t, here, capi.mh_int(2)));
}

test "doc 86 §9.6: a table get or set that reaches a metamethod is refused inside a pure function" {
    const box = try newVm();
    defer freeVm(box);
    var probe: Probe = .{ .body = &metamethods };
    try probe.register(box, "probe", capi.MH_FN_PURE);
    var out: [1]mh_value = undefined;
    _ = try eval(box,
        \\called = 0
        \\local mt = {__index = function() called = called + 1 end,
        \\            __newindex = function() called = called + 1 end}
        \\probe(setmetatable({here = 1}, mt))
    , &out);
    try probe.check();
    try testing.expectEqual(@as(usize, 1), try eval(box, "return called", &out));
    try testing.expectEqual(@as(i64, 0), @as(i64, @bitCast(out[0].payload)));
    // Outside the call the same get runs the metamethod.
    try testing.expectEqual(@as(usize, 1), try eval(box, "local t = setmetatable({}, {__index = function() return 3 end}) return t.x", &out));
    try testing.expectEqual(@as(i64, 3), @as(i64, @bitCast(out[0].payload)));
}

fn boxState(box: *capi.VmBox, _: []const mh_value) !void {
    // The box's own message is not visible, nor its output and warnings.
    try testing.expectEqualStrings("", str(capi.mh_last_error(box)));
    try testing.expectEqualStrings("", str(capi.mh_output(box)));
    try testing.expectEqualStrings("", str(capi.mh_warnings(box)));
    // Clears do nothing; a failure inside the call is visible inside it.
    capi.mh_output_clear(box);
    capi.mh_warnings_clear(box);
    var v: mh_value = undefined;
    try testing.expectEqual(Status.err_api, capi.mh_global_get(box, .{ .ptr = null, .len = 3 }, &v));
    try testing.expect(str(capi.mh_last_error(box)).len > 0);
}

test "doc 86 §9.6: inside a pure function the box's output, warnings and last error read as empty" {
    const box = try newVm();
    defer freeVm(box);
    var probe: Probe = .{ .body = &boxState };
    try probe.register(box, "probe", capi.MH_FN_PURE);
    var out: [1]mh_value = undefined;
    var n: usize = 0;
    _ = try eval(box, "print('hi') warn('careful')", &out);
    try testing.expectEqual(Status.err_runtime, capi.mh_eval(box, s("error('outer')"), s("t"), &out, 1, &n));
    const outer = try testing.allocator.dupe(u8, str(capi.mh_last_error(box)));
    defer testing.allocator.free(outer);
    try testing.expect(outer.len > 0);
    // `probe` runs through `mh_call`, so the eval of the setup leaves the
    // message alone.
    var probe_fn: mh_value = undefined;
    try testing.expectEqual(Status.ok, capi.mh_global_get(box, s("probe"), &probe_fn));
    try testing.expectEqual(Status.ok, capi.mh_call(box, probe_fn, null, 0, &out, 1, &n));
    try probe.check();
    try testing.expectEqualStrings(outer, str(capi.mh_last_error(box)));
    try testing.expectEqualStrings("hi\n", str(capi.mh_output(box)));
    try testing.expect(str(capi.mh_warnings(box)).len > 0);
}

fn evalsBack(box: *capi.VmBox, _: []const mh_value) !void {
    var out: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(Status.ok, capi.mh_eval(box, s("return 1"), s("t"), &out, 1, &n));
}

test "doc 86 §9.6: the refusals are a pure function's alone" {
    const box = try newVm();
    defer freeVm(box);
    var plain: Probe = .{ .body = &evalsBack };
    var effect: Probe = .{ .body = &evalsBack };
    try plain.register(box, "plain", 0);
    try effect.register(box, "effect", capi.MH_FN_EFFECT);
    var out: [1]mh_value = undefined;
    _ = try eval(box, "plain() effect()", &out);
    try plain.check();
    try effect.check();
}
