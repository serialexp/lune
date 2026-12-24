//! Doc 59 §3.6: a VM that an error nothing may catch ended (out of memory,
//! an interrupt) runs nothing more, and `mh_vm_free` frees it: all of it,
//! whatever was alive, without running guest code. A free from inside a
//! callback stays refused, also once the VM is fatal. `testing.allocator`
//! fails a test that leaves an allocation behind.

const std = @import("std");
const testing = std.testing;
const capi = @import("capi.zig");
const mahina = @import("mahina");

const FailingAllocator = std.testing.FailingAllocator;
const mh_value = capi.mh_value;
const mh_str = capi.mh_str;
const Status = capi.mh_status;

fn s(bytes: []const u8) mh_str {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

fn ok(st: Status) !void {
    try testing.expectEqual(Status.ok, st);
}

/// Every allocation and growth from the `n`th on fails.
fn failFrom(fa: *FailingAllocator, n: usize) void {
    fa.fail_index = fa.alloc_index + n;
    fa.resize_fail_index = fa.resize_index + n;
}

fn failNever(fa: *FailingAllocator) void {
    fa.fail_index = std.math.maxInt(usize);
    fa.resize_fail_index = std.math.maxInt(usize);
}

/// What the host functions below reach through their userdata.
const Host = struct {
    fa: FailingAllocator,
    /// Native `__close` handlers run: unlike a guest one, a native has no
    /// prologue for an interrupt still pending to stop it at.
    closes: usize = 0,
    /// Registrations the VM released.
    released: usize = 0,
    /// What `mh_vm_free` answered inside a callback.
    refused: [2]Status = .{ .ok, .ok },
    inner: Status = .ok,

    fn of(p: ?*anyopaque) *Host {
        return @ptrCast(@alignCast(p.?));
    }

    fn release(p: ?*anyopaque) callconv(.c) void {
        of(p).released += 1;
    }

    fn countClose(_: ?*capi.VmBox, p: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
        of(p).closes += 1;
        nresults.* = 0;
        return .ok;
    }

    fn poison(vm: ?*capi.VmBox, _: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
        vm.?.vm.heap.requestInterrupt();
        nresults.* = 0;
        return .ok;
    }

    fn starve(_: ?*capi.VmBox, p: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
        failFrom(&of(p).fa, 0);
        nresults.* = 0;
        return .ok;
    }

    fn startOp(vm: ?*capi.VmBox, _: ?*anyopaque, _: ?[*]const mh_value, _: usize, results: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
        nresults.* = 1;
        return capi.mh_pending_new(vm, &results.?[0]);
    }

    /// `relay(f)`: frees the VM (refused), calls `f`, and frees it again.
    fn relay(vm: ?*capi.VmBox, p: ?*anyopaque, args: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
        const h = of(p);
        nresults.* = 0;
        h.refused[0] = capi.mh_vm_free(vm);
        var n: usize = 0;
        h.inner = capi.mh_call(vm, args.?[0], null, 0, null, 0, &n);
        h.refused[1] = capi.mh_vm_free(vm);
        return .ok;
    }

    fn wait(vm: ?*capi.VmBox, p: ?*anyopaque) callconv(.c) Status {
        const h = of(p);
        h.refused[0] = capi.mh_vm_free(vm);
        var f: mh_value = undefined;
        var n: usize = 0;
        if (capi.mh_global_get(vm, s("spin"), &f) != .ok) return .err_api;
        h.inner = capi.mh_call(vm, f, null, 0, null, 0, &n);
        h.refused[1] = capi.mh_vm_free(vm);
        return .ok;
    }

    const functions = .{
        .{ "count_close", &countClose },
        .{ "poison", &poison },
        .{ "starve", &starve },
        .{ "start_op", &startOp },
        .{ "relay", &relay },
    };

    fn newVm(self: *Host, jit: c_int, record: bool) !*capi.VmBox {
        self.* = .{ .fa = .init(testing.allocator, .{}) };
        const box = try capi.createVm(self.fa.allocator(), .{ .jit = jit });
        errdefer capi.destroyVm(box);
        if (record) {
            box.vm.effect_mode = .record;
            capi.setRecording(box, true);
        }
        inline for (functions) |f| try ok(capi.mh_register_fn(box, s(f[0]), capi.MH_FN_EFFECT, f[1], self, &release));
        return box;
    }
};

fn eval(box: *capi.VmBox, src: []const u8) Status {
    var n: usize = 0;
    var r: [2]mh_value = undefined;
    return capi.mh_eval(box, s(src), s("main"), &r, r.len, &n);
}

/// `spin` ends the VM with an interrupt, `eat` with an allocation that
/// fails.
const lib =
    \\counted = setmetatable({}, { __close = count_close })
    \\function spin() poison() while true do end end
    \\function eat() starve() local t = {} while true do t = { t, tostring(t) } end end
;

/// Things alive when the VM ends: a coroutine suspended with a variable to
/// close, a loop hot enough to have traces, a host reference, a table
/// iterator halfway, a compiled script.
const Alive = struct {
    ref: u64 = 0,
    iter: *capi.IterBox = undefined,
    script: *capi.ScriptBox = undefined,

    fn make(box: *capi.VmBox) !Alive {
        var a: Alive = .{};
        try ok(eval(box,
            \\co = coroutine.create(function() local c <close> = counted coroutine.yield({}) end)
            \\coroutine.resume(co)
            \\local t = 0
            \\for i = 1, 500 do t = t + i % 7 end
            \\items = { 1, 2, 3, x = "y" }
        ));
        var v: mh_value = undefined;
        try ok(capi.mh_global_get(box, s("items"), &v));
        try ok(capi.mh_ref_create(box, v, &a.ref));
        try ok(capi.mh_table_iter_new(box, v, &a.iter));
        var key: mh_value = undefined;
        var val: mh_value = undefined;
        var done: c_int = 0;
        try ok(capi.mh_table_iter_next(box, a.iter, &key, &val, &done));
        try ok(capi.mh_compile(box, s("return 'compiled'"), s("later"), &a.script));
        // Tasks waiting on the host: their operations and their stacks.
        for (0..3) |_| try testing.expectEqual(Status.waiting, eval(box, "local c <close> = counted await start_op()"));
        return a;
    }

    /// The host gives back what it holds. The VM's own half stays with it.
    fn drop(self: *Alive, box: *capi.VmBox) !void {
        capi.mh_script_free(self.script);
        try ok(capi.mh_table_iter_free(box, self.iter));
        try ok(capi.mh_ref_free(box, self.ref));
    }
};

test "a VM that ran out of memory or was interrupted is freed with everything alive in it" {
    const ends = [_]struct { call: []const u8, want: Status, message: []const u8 }{
        .{ .call = "spin()", .want = .err_runtime, .message = "interrupted" },
        .{ .call = "eat()", .want = .err_oom, .message = "out of memory" },
    };
    const wraps = [_][2][]const u8{
        .{ "local c <close> = counted ", "" },
        // From a coroutine, one of them in another.
        .{ "local c <close> = counted coroutine.wrap(function() local d <close> = counted coroutine.wrap(function() ", " end)() end)()" },
        // From a task the chunk awaits.
        .{ "local c <close> = counted await (async function() local d <close> = counted ", " end)()" },
    };
    for (ends) |end| for (wraps) |w| for ([_]c_int{ 0, 1, 2 }) |jit| for ([_]bool{ false, true }) |record| for ([_]bool{ false, true }) |alive| {
        errdefer std.debug.print("{s} in: {s} (jit {d}, recorded {}, alive {})\n", .{ end.call, w[0], jit, record, alive });
        var h: Host = undefined;
        const box = try h.newVm(jit, record);
        var freed = false;
        errdefer if (!freed) capi.destroyVm(box);
        try ok(eval(box, lib));
        var a: ?Alive = if (alive) try .make(box) else null;
        errdefer if (!freed) if (a) |*x| x.drop(box) catch {};
        var src: [256]u8 = undefined;
        try testing.expectEqual(end.want, eval(box, try std.fmt.bufPrint(&src, "{s}{s}{s}", .{ w[0], end.call, w[1] })));
        const e = capi.mh_last_error(box);
        // With no memory left there may be none for the message either.
        if (e.len != 0) try testing.expectEqualStrings(end.message, e.ptr.?[0..e.len]);
        // Unusable.
        try testing.expectEqual(Status.err_api, eval(box, "return 1"));
        if (a) |*x| try x.drop(box);
        a = null;
        // The allocator still fails if it did: a free needs no memory.
        const allocated = h.fa.alloc_index;
        freed = true;
        try ok(capi.mh_vm_free(box));
        try testing.expectEqual(allocated, h.fa.alloc_index);
        try testing.expectEqual(@as(usize, 0), h.closes);
        try testing.expectEqual(Host.functions.len, h.released);
        try testing.expectEqual(h.fa.allocated_bytes, h.fa.freed_bytes);
    };
}

test "mh_vm_free from inside a callback is refused, before and after the VM ends" {
    for ([_][]const u8{ "spin", "eat" }) |f| for ([_]bool{ false, true }) |record| {
        for ([_]enum { chunk, direct, wait }{ .chunk, .direct, .wait }) |from| {
            errdefer std.debug.print("{s} from {s} (recorded {})\n", .{ f, @tagName(from), record });
            var h: Host = undefined;
            const box = try h.newVm(0, record);
            var freed = false;
            errdefer if (!freed) capi.destroyVm(box);
            try ok(eval(box, lib));
            const want: Status = if (f[0] == 's' or from == .wait) .err_runtime else .err_oom;
            const st = switch (from) {
                .chunk => eval(box, if (f[0] == 's') "relay(spin)" else "relay(eat)"),
                // The callback is the call's own callee: no guest frame is
                // below it.
                .direct => blk: {
                    var fns: [2]mh_value = undefined;
                    try ok(capi.mh_global_get(box, s("relay"), &fns[0]));
                    try ok(capi.mh_global_get(box, s(f), &fns[1]));
                    var n: usize = 0;
                    break :blk capi.mh_call(box, fns[0], fns[1..].ptr, 1, null, 0, &n);
                },
                .wait => blk: {
                    try ok(capi.mh_set_wait_fn(box, &Host.wait, &h));
                    break :blk eval(box, "await start_op()");
                },
            };
            try testing.expectEqual(want, h.inner);
            try testing.expectEqual(want, st);
            try testing.expectEqualSlices(Status, &.{ .err_api, .err_api }, &h.refused);
            // The outermost entry returned: now it can go.
            freed = true;
            try ok(capi.mh_vm_free(box));
        }
    };
}

/// Entries of several kinds, whatever each returns.
fn exercise(box: *capi.VmBox) void {
    _ = eval(box,
        \\local out = {}
        \\for i = 1, 40 do out[#out + 1] = tostring(i) .. "k" end
        \\joined = table.concat(out, ",")
        \\co = coroutine.wrap(function() local c <close> = counted coroutine.yield(1) end)
        \\co()
        \\pcall(function() local c <close> = counted error({ joined }) end)
    );
    _ = eval(box, "local c <close> = counted await start_op()");
    _ = eval(box, "local c <close> = counted relay(function() error('inner') end)");
    _ = eval(box, "error(setmetatable({}, { __tostring = function() return 'made' .. 'up' end }))");
    var t: mh_value = undefined;
    var ref: u64 = 0;
    if (capi.mh_table_new(box, &t) == .ok and capi.mh_ref_create(box, t, &ref) == .ok) {
        _ = capi.mh_table_set(box, t, capi.mh_int(1), capi.mh_int(2));
        var iter: *capi.IterBox = undefined;
        if (capi.mh_table_iter_new(box, t, &iter) == .ok) _ = capi.mh_table_iter_free(box, iter);
    }
    _ = capi.mh_tasks_run(box);
    _ = capi.mh_collect(box);
}

test "whichever allocation is the first to fail, the VM is freed whole" {
    for ([_]c_int{ 0, 2 }) |jit| for ([_]bool{ false, true }) |record| {
        var fatal: usize = 0;
        var at: usize = 0;
        while (true) : (at += 1) {
            errdefer std.debug.print("(jit {d}, recorded {}) allocation {d}\n", .{ jit, record, at });
            var h: Host = undefined;
            const box = try h.newVm(jit, record);
            try ok(eval(box, lib));
            failFrom(&h.fa, at);
            exercise(box);
            // The memory is back: a VM that is not fatal goes on.
            const failed = h.fa.has_induced_failure;
            failNever(&h.fa);
            if (failed) exercise(box);
            fatal += @intFromBool(box.block.fatal);
            try ok(capi.mh_vm_free(box));
            try testing.expectEqual(h.fa.allocated_bytes, h.fa.freed_bytes);
            if (!failed) break;
        }
        // The sweep met errors of both kinds.
        try testing.expect(fatal > 0 and fatal < at);
    };
}
