//! Doc 76 §6.2 at the host's boundary (doc 59 §3.6): an error that leaves an
//! entry of the C API runs the `__close` handlers of the frames it discards,
//! as `pcall`'s would, and the host sees the error they end with. Every way
//! into the guest, unrecorded and recorded (doc 86 §9.6), on each JIT
//! setting. The replays of such entries are in `capi_hostreplay_test.zig`
//! and `capi_history_test.zig`.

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

fn ok(st: Status) !void {
    try testing.expectEqual(Status.ok, st);
}

/// `fail` raises at line 12 past three handlers; the second raises too, at
/// line 5. Each logs its name and the error it was passed.
const lib =
    \\log = {}
    \\function closer(name, raise)
    \\  return setmetatable({}, { __close = function(_, e)
    \\    log[#log + 1] = name .. "=" .. tostring(e)
    \\    if raise then error(raise) end
    \\  end })
    \\end
    \\function fail()
    \\  local a <close> = closer("a")
    \\  local b <close> = closer("b", "from b")
    \\  local c <close> = closer("c")
    \\  error("first")
    \\end
    \\function take() local t = table.concat(log, "|") log = {} return t end
;
const fail_log = "c=lib:12: first|b=lib:12: first|a=lib:5: from b";
const fail_message = "lib:5: from b";

const Env = struct {
    box: *capi.VmBox,

    fn init(jit: c_int, record: bool) !Env {
        const groups: c_uint = @as(u8, @bitCast(mahina.system.Groups{ .env = true }));
        const box = try capi.createVm(testing.allocator, .{ .jit = jit, .system = groups });
        const self: Env = .{ .box = box };
        errdefer self.deinit();
        if (record) {
            box.vm.effect_mode = .record;
            capi.setRecording(box, true);
        }
        try ok(self.evalNamed(lib, "lib"));
        return self;
    }

    fn deinit(self: Env) void {
        testing.expectEqual(Status.ok, capi.mh_vm_free(self.box)) catch unreachable;
    }

    fn evalNamed(self: Env, src: []const u8, name: []const u8) Status {
        var n: usize = 0;
        return capi.mh_eval(self.box, s(src), s(name), null, 0, &n);
    }

    fn eval(self: Env, src: []const u8) Status {
        return self.evalNamed(src, "main");
    }

    fn global(self: Env, name: []const u8) !mh_value {
        var v: mh_value = undefined;
        try ok(capi.mh_global_get(self.box, s(name), &v));
        return v;
    }

    fn call(self: Env, f: mh_value, args: []const mh_value) Status {
        var r: [2]mh_value = undefined;
        var n: usize = 0;
        return capi.mh_call(self.box, f, if (args.len == 0) null else args.ptr, args.len, &r, r.len, &n);
    }

    fn lastError(self: Env) []const u8 {
        const e = capi.mh_last_error(self.box);
        return if (e.ptr) |p| p[0..e.len] else "";
    }

    /// The entry just made failed with `message`, its handlers left `want`
    /// in the log, and the VM is as before it: idle, and running guest code
    /// again (`take` is a guest call).
    fn expectFailed(self: Env, st: Status, message: []const u8, want: []const u8) !void {
        errdefer std.debug.print("status {s}: {s}\n", .{ @tagName(st), self.lastError() });
        try testing.expectEqual(Status.err_runtime, st);
        try testing.expectEqualStrings(message, self.lastError());
        try self.expectIdle();
        try self.expectLog(want);
    }

    fn expectIdle(self: Env) !void {
        const vm = &self.box.vm;
        try testing.expectEqual(@as(u32, 0), vm.depth);
        try testing.expectEqual(@as(usize, 0), vm.stack_top);
        try testing.expectEqual(@as(u32, 0), vm.native_reentry_depth);
        try testing.expect(vm.pending_error == null and !vm.reg_top_pending);
        try testing.expectEqual(mahina.interp.max_call_depth, vm.depth_limit);
        try testing.expectEqual(mahina.interp.stack_slots, vm.reg_limit);
        try testing.expect(!self.box.block.fatal);
    }

    fn expectLog(self: Env, want: []const u8) !void {
        var r: [1]mh_value = undefined;
        var n: usize = 0;
        try ok(capi.mh_call(self.box, try self.global("take"), null, 0, &r, 1, &n));
        try testing.expectEqual(@as(usize, 1), n);
        var got: mh_str = undefined;
        try ok(capi.mh_value_str(self.box, r[0], &got));
        try testing.expectEqualStrings(want, if (got.ptr) |p| p[0..got.len] else "");
    }
};

/// Run `body` on every JIT setting, and with a collection at every
/// safepoint, unrecorded and recorded.
fn onEach(comptime body: fn (Env) anyerror!void) !void {
    for ([_]struct { c_int, bool }{ .{ 0, false }, .{ 1, false }, .{ 2, false }, .{ 0, true } }) |leg| for ([_]bool{ false, true }) |record| {
        const jit, const stress = leg;
        errdefer std.debug.print("(jit {d}, gc stress {}, recorded {})\n", .{ jit, stress, record });
        const e = try Env.init(jit, record);
        defer e.deinit();
        e.box.vm.heap.setGcStress(stress);
        try body(e);
    };
}

test "doc 76 §6.2: an error out of any host entry runs the pending __close handlers" {
    try onEach(struct {
        fn run(e: Env) !void {
            const box = e.box;
            const fail = try e.global("fail");
            // A closure, more than once: the first calls may take another path.
            for (0..4) |_| try e.expectFailed(e.call(fail, &.{}), fail_message, fail_log);
            // The path every other callee takes.
            var n: usize = 0;
            try e.expectFailed(capi.hostcallReference(box, try e.global("fail"), null, 0, null, 0, &n), fail_message, fail_log);
            // A native that calls it, and a callable table.
            try ok(e.eval("each = string.gsub callable = setmetatable({}, { __call = fail })"));
            const each = try e.global("each");
            var x: mh_value = undefined;
            var dot: mh_value = undefined;
            try ok(capi.mh_string_new(box, s("x"), &x));
            try ok(capi.mh_global_set(box, s("x"), x));
            try ok(capi.mh_string_new(box, s("."), &dot));
            try e.expectFailed(e.call(each, &.{ try e.global("x"), dot, try e.global("fail") }), fail_message, fail_log);
            try e.expectFailed(e.call(try e.global("callable"), &.{}), fail_message, fail_log);
            // A chunk, evaluated and compiled once, with a variable of its own.
            const chunk = "local m <close> = closer('m')\nfail()";
            try e.expectFailed(e.eval(chunk), fail_message, fail_log ++ "|m=" ++ fail_message);
            var script: *capi.ScriptBox = undefined;
            try ok(capi.mh_compile(box, s(chunk), s("main"), &script));
            defer capi.mh_script_free(script);
            for (0..2) |_|
                try e.expectFailed(capi.mh_run(box, script, null, 0, &n), fail_message, fail_log ++ "|m=" ++ fail_message);
            // The metamethods of the host's table reads and writes.
            try ok(e.eval("meta = setmetatable({}, { __index = fail, __newindex = fail })"));
            var got: mh_value = undefined;
            try e.expectFailed(capi.mh_table_get(box, try e.global("meta"), capi.mh_int(1), &got), fail_message, fail_log);
            try e.expectFailed(capi.mh_table_set(box, try e.global("meta"), capi.mh_int(1), capi.mh_int(2)), fail_message, fail_log);
        }
    }.run);
}

/// `start_op()`: a new pending operation, also the global `op`.
fn startOp(vm: ?*capi.VmBox, _: ?*anyopaque, _: ?[*]const mh_value, _: usize, results: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    var op: mh_value = undefined;
    if (capi.mh_pending_new(vm, &op) != .ok) return .err_api;
    if (capi.mh_global_set(vm, s("op"), op) != .ok) return .err_api;
    results.?[0] = op;
    nresults.* = 1;
    return .ok;
}

test "doc 76 §6.2: a task that fails after the host's operation settles runs its __close handlers" {
    try onEach(struct {
        fn run(e: Env) !void {
            const box = e.box;
            try ok(capi.mh_register_fn(box, s("start_op"), capi.MH_FN_EFFECT, &startOp, null, null));
            var r: [1]mh_value = undefined;
            var n: usize = 0;
            try testing.expectEqual(Status.waiting, capi.mh_eval(box, s("await start_op() fail()"), s("main"), &r, 1, &n));
            var task: u64 = 0;
            try ok(capi.mh_ref_create(box, r[0], &task));
            try ok(capi.mh_pending_settle(box, try e.global("op"), 1, null, 0));
            try ok(capi.mh_tasks_run(box));
            var t: mh_value = undefined;
            try ok(capi.mh_ref_get(box, task, &t));
            try e.expectFailed(capi.mh_task_result(box, t, &r, 1, &n), fail_message, fail_log);
            try ok(capi.mh_ref_free(box, task));
        }
    }.run);
}

test "doc 76 §6.2: a fault's message is of the fault, not of what a __close left" {
    try onEach(struct {
        fn run(e: Env) !void {
            const message = "main:3: attempt to perform arithmetic on a nil value";
            try e.expectFailed(e.eval(
                \\local x
                \\local c <close> = setmetatable({}, { __close = function(_, err) x = 5 log[1] = err end })
                \\return x + 1
            ), message, message);
            // No room is left for a handler's frame, as under `pcall`: each
            // one fails with a stack overflow of its own, and the rest go on.
            // Thousands of frames, so not with a collection for each.
            e.box.vm.heap.setGcStress(false);
            try ok(e.eval("function deep() local c <close> = closer('d') return 1 + deep() end"));
            const st = e.call(try e.global("deep"), &.{});
            try testing.expectEqual(Status.err_runtime, st);
            try testing.expect(std.mem.endsWith(u8, e.lastError(), "stack overflow"));
            try e.expectIdle();
            try ok(e.eval("log = {}"));
        }
    }.run);
}

test "doc 76 §6.2: a __close with no room for its frame fails alone, out of a host entry and in one" {
    try onEach(struct {
        fn run(e: Env) !void {
            // Every frame, so not with a collection for each.
            e.box.vm.heap.setGcStress(false);
            try ok(e.eval(
                \\function push(k, f) if k > 0 then return 1 + push(k - 1, f) end return f() end
                \\b_closer = closer("b")
                \\function overflow()
                \\  -- A native `__close` needs no frame.
                \\  local a <close> = setmetatable(log, { __close = table.insert })
                \\  local b <close> = b_closer
                \\  return 0
                \\end
                \\function at(k) return push(k, overflow) end
            ));
            const message = "main:7: stack overflow";
            // The deepest call that still runs `overflow`: `b`'s handler has
            // no frame left, and `a` gets its error, the entry's.
            var args = [1]mh_value{capi.mh_int(197)};
            try e.expectFailed(e.call(try e.global("at"), &args), message, message);
            args[0] = capi.mh_int(196);
            try ok(e.call(try e.global("at"), &args));
            try ok(e.eval("log = {}"));
            try ok(e.eval("local r, m = pcall(at, 196) assert(not r) assert(log[1] == m) log = {}"));
        }
    }.run);
}

test "doc 76 §6.2: the handlers get an error object itself, and the host the text of its __tostring" {
    try onEach(struct {
        fn run(e: Env) !void {
            try ok(e.eval(
                \\function object(text)
                \\  return setmetatable({ n = 7 }, { __tostring = text })
                \\end
                \\function raise(o)
                \\  local c <close> = setmetatable({}, { __close = function(_, err) log[#log + 1] = tostring(rawequal(err, o)) .. err.n end })
                \\  error(o)
                \\end
            ));
            try e.expectFailed(e.eval("raise(object(function(o) return 'object ' .. o.n end))"), "object 7", "true7");
            // A `__tostring` that fails gives the plain rendering, once its
            // own variables are closed, and is not run again.
            try e.expectFailed(
                e.eval("raise(object(function(o) local t <close> = closer('t') log[#log + 1] = 'ran' error('no text', 0) end))"),
                "(error object is a table value)",
                "true7|ran|t=no text",
            );
            try e.expectFailed(e.eval("raise({ n = 8 })"), "(error object is a table value)", "true8");
            // Raised with no frame of the program's on the stack.
            try ok(e.eval("raw = error obj = object(function(o) return 'bare ' .. o.n end)"));
            try e.expectFailed(e.call(try e.global("raw"), &.{try e.global("obj")}), "bare 7", "");
        }
    }.run);
}

test "doc 76 §6.2: os.exit runs no __close handlers, and one that exits ends the rest" {
    try onEach(struct {
        fn run(e: Env) !void {
            const expectExit = struct {
                fn f(env: Env, st: Status, code: c_int, want: []const u8) !void {
                    try testing.expectEqual(Status.exit, st);
                    try testing.expectEqual(code, capi.mh_exit_status(env.box));
                    try env.expectIdle();
                    try env.expectLog(want);
                }
            }.f;
            try expectExit(e, e.eval("local a <close> = closer('a') os.exit(3)"), 3, "");
            try ok(e.eval("quit = setmetatable({}, { __close = function() log[#log + 1] = 'quit' os.exit(4) end })"));
            const quits = "local a <close> = closer('a') local q <close> = quit local b <close> = closer('b') error('x', 0)";
            try expectExit(e, e.eval(quits), 4, "b=x|quit");
            // `pcall` lets the same exit through.
            try expectExit(e, e.eval("pcall(function() " ++ quits ++ " end) log[#log + 1] = 'on'"), 4, "b=x|quit");
            // From the error object's `__tostring`, which the entry runs too.
            try expectExit(e, e.eval("error(setmetatable({}, { __tostring = function() os.exit(5) end }))"), 5, "");
        }
    }.run);
}

/// `poison()`: ask for the VM to be interrupted, which nothing may catch.
fn poison(vm: ?*capi.VmBox, _: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    vm.?.vm.heap.requestInterrupt();
    nresults.* = 0;
    return .ok;
}

const Relay = struct {
    /// Report the inner call's failure as the function's own.
    pass_on: bool = true,
    inner: Status = .ok,
    message: [64]u8 = undefined,
    len: usize = 0,
};

/// `relay(f)`: the host calls the guest's `f`, and keeps what it saw of it.
fn relayFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    const r: *Relay = @ptrCast(@alignCast(userdata.?));
    nresults.* = 0;
    var n: usize = 0;
    r.inner = capi.mh_call(vm, args.?[0], null, 0, null, 0, &n);
    const e = capi.mh_last_error(vm);
    r.len = @min(e.len, r.message.len);
    if (e.ptr) |p| @memcpy(r.message[0..r.len], p[0..r.len]);
    if (r.inner == .ok or !r.pass_on) return .ok;
    capi.mh_error_set(vm, s(r.message[0..r.len]));
    return .err_runtime;
}

test "doc 76 §6.2: nested entries each close their own frames" {
    try onEach(struct {
        fn run(e: Env) !void {
            var relay: Relay = .{};
            try ok(capi.mh_register_fn(e.box, s("relay"), capi.MH_FN_EFFECT, &relayFn, &relay, null));
            // The inner entry's handlers run before the host sees its error,
            // the outer's when the host's own error passes them.
            const outer = "local o <close> = closer('o')\nrelay(fail)\nlog[#log + 1] = 'on'";
            const passed = "main:2: " ++ fail_message;
            try e.expectFailed(e.eval(outer), passed, fail_log ++ "|o=" ++ passed);
            try testing.expectEqual(Status.err_runtime, relay.inner);
            try testing.expectEqualStrings(fail_message, relay.message[0..relay.len]);
            // The host keeps the inner error: the outer variable is still
            // open, and closes at the end of its scope.
            relay.pass_on = false;
            try ok(e.eval(outer));
            try testing.expectEqual(Status.err_runtime, relay.inner);
            try e.expectLog(fail_log ++ "|on|o=nil");
            // The inner entry made from a handler, itself run by the outer
            // entry's error.
            relay.pass_on = true;
            const h = "local a <close> = closer('a')\nlocal h <close> = setmetatable({}, { __close = function() relay(fail) end })\nerror('x', 0)";
            try e.expectFailed(e.eval(h), passed, fail_log ++ "|a=" ++ passed);
            // From a coroutine.
            relay.pass_on = false;
            try ok(e.eval("coroutine.wrap(function()\n" ++ outer ++ "\nend)()"));
            try e.expectLog(fail_log ++ "|on|o=nil");
        }
    }.run);
}

/// A native `__close` counts here: unlike a guest one, it has no prologue
/// for the interrupt still pending to stop it at.
var closes_run: usize = 0;

fn countClose(_: ?*capi.VmBox, _: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    closes_run += 1;
    nresults.* = 0;
    return .ok;
}

test "doc 76 §6.2: a fatal error runs no __close handlers, and one raised in a handler ends the rest" {
    const spin = "local function spin() poison() while true do end end\n";
    const cases = [_]struct { src: []const u8, closes: usize }{
        .{ .src = spin ++ "local a <close> = counted spin()", .closes = 0 },
        .{
            .src = spin ++
                \\local a <close> = counted
                \\local p <close> = setmetatable({}, { __close = spin })
                \\local b <close> = counted
                \\error('x', 0)
            ,
            .closes = 1,
        },
        // From the error object's `__tostring`, after the closes.
        .{ .src = spin ++ "local a <close> = counted error(setmetatable({}, { __tostring = spin }))", .closes = 1 },
        // In a nested entry: it ends the callback's caller too, whether the
        // host passes the failure on or not, and no `pcall` catches it.
        .{ .src = spin ++ "local a <close> = counted relay(function() local i <close> = counted spin() end)", .closes = 0 },
        .{ .src = spin ++ "local a <close> = counted pcall(relay, function() local i <close> = counted spin() end) print('on')", .closes = 0 },
    };
    for (cases) |c| for ([_]bool{ false, true }) |record| for ([_]bool{ false, true }) |pass_on| {
        errdefer std.debug.print("(recorded {}, passed on {}) in: {s}\n", .{ record, pass_on, c.src });
        const e = try Env.init(0, record);
        defer e.deinit();
        var relay: Relay = .{ .pass_on = pass_on };
        try ok(capi.mh_register_fn(e.box, s("relay"), capi.MH_FN_EFFECT, &relayFn, &relay, null));
        try ok(capi.mh_register_fn(e.box, s("poison"), capi.MH_FN_EFFECT, &poison, null, null));
        try ok(capi.mh_register_fn(e.box, s("count_close"), capi.MH_FN_EFFECT, &countClose, null, null));
        try ok(e.eval("counted = setmetatable({}, { __close = count_close })"));
        closes_run = 0;
        try testing.expectEqual(Status.err_runtime, e.eval(c.src));
        try testing.expectEqualStrings("interrupted", e.lastError());
        try testing.expectEqual(c.closes, closes_run);
        try testing.expectEqualStrings("", e.box.out_sink.written());
        // The VM is unusable, as after any fatal error (mahina.h, ERRORS).
        try testing.expectEqual(mahina.interp.max_call_depth, e.box.vm.depth_limit);
        try testing.expectEqual(mahina.interp.stack_slots, e.box.vm.reg_limit);
        try testing.expect(e.box.block.fatal);
        try testing.expectEqual(Status.err_api, e.eval("return 1"));
    };
}

/// `collect()`: a full collection.
fn collectFn(vm: ?*capi.VmBox, _: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    nresults.* = 0;
    return capi.mh_collect(vm);
}

test "doc 76 §6.2: an error only the unwind holds survives a handler's collection" {
    try onEach(struct {
        fn run(e: Env) !void {
            try ok(capi.mh_register_fn(e.box, s("collect"), capi.MH_FN_EFFECT, &collectFn, null, null));
            try e.expectFailed(e.eval(
                \\local a <close> = setmetatable({}, { __close = function(_, err) collect() log[#log + 1] = err.text end })
                \\local b <close> = setmetatable({}, { __close = function()
                \\  error(setmetatable({ text = 'fre' .. #log }, { __tostring = function(o) collect() return o.text .. '!' end }))
                \\end })
                \\error("first")
            ), "fre0!", "fre0");
        }
    }.run);
}

test "doc 76 §6.2: an error out of a coroutine closes its variables once, then the entry's" {
    try onEach(struct {
        fn run(e: Env) !void {
            // The coroutine's own `b` closes as it dies; `wrap` then raises
            // in the caller, located at its call.
            const message = "main:2: boom";
            try e.expectFailed(e.eval(
                \\local a <close> = closer("outer")
                \\coroutine.wrap(function()
                \\  local b <close> = closer("inner")
                \\  error("boom", 0)
                \\end)()
            ), message, "inner=boom|outer=" ++ message);
        }
    }.run);
}

test "doc 76 D9/D10: os.exit, refused yield, and fatal errors inside slack restore limits directly" {
    try onEach(struct {
        fn run(e: Env) !void {
            // `push(k, f)` builds k+1 frames below f. At k = 197 under xpcall
            // (`main` + `xpcall` + 198 `push` frames + `fail`), `fail` faults at
            // depth 200 and `xpcall`'s handler runs inside depth slack (200..219).
            try ok(e.eval(
                \\function push(k, f) if k > 0 then return 1 + push(k - 1, f) end return f() end
                \\function fail() error("boom", 0) end
                \\function deep_quit(n) if n > 0 then return deep_quit(n - 1) end os.exit(7) end
                \\yield_reached = false
                \\function deep_yield(n) if n > 0 then return deep_yield(n - 1) end yield_reached = true coroutine.yield() end
            ));
            // Refused yield inside xpcall slack + inside an error __close's slack.
            // Both reach `coroutine.yield()` past depth 200 rather than overflowing at 200.
            try ok(e.eval(
                \\local ok, e = xpcall(push, function() yield_reached = false return deep_yield(5) end, 196, fail)
                \\assert(not ok and e == "error in error handling" and yield_reached)
                \\yield_reached = false
                \\local function run_deep()
                \\  local c <close> = setmetatable({}, { __close = function() return deep_yield(5) end })
                \\  error("inner", 0)
                \\end
                \\local co = coroutine.create(function() return push(196, run_deep) end)
                \\local cok, cerr = coroutine.resume(co)
                \\assert(not cok and tostring(cerr):find("attempt to yield") and yield_reached)
            ));
            try e.expectIdle();

            // os.exit inside xpcall slack.
            try testing.expectEqual(Status.exit, e.eval("xpcall(push, function() return deep_quit(5) end, 196, fail)"));
            try testing.expectEqual(@as(c_int, 7), capi.mh_exit_status(e.box));
            try e.expectIdle();
        }
    }.run);

    // Fatal interrupt inside xpcall slack restores limits before turning fatal.
    const e = try Env.init(0, false);
    defer e.deinit();
    try ok(capi.mh_register_fn(e.box, s("poison"), capi.MH_FN_EFFECT, &poison, null, null));
    try testing.expectEqual(Status.err_runtime, e.eval(
        \\local function push(k, f) if k > 0 then return 1 + push(k - 1, f) end return f() end
        \\local function spin(n) if n > 0 then return spin(n - 1) end poison() while true do end end
        \\xpcall(push, function() return spin(5) end, 196, function() error("x", 0) end)
    ));
    try testing.expectEqualStrings("interrupted", e.lastError());
    try testing.expectEqual(mahina.interp.max_call_depth, e.box.vm.depth_limit);
    try testing.expectEqual(mahina.interp.stack_slots, e.box.vm.reg_limit);
    try testing.expect(e.box.block.fatal);
}

test "doc 76 D11 / uncaught_fault: host entry clears uncaught_fault across __close, __tostring, nested and swallowed relay" {
    try onEach(struct {
        fn run(e: Env) !void {
            var relay: Relay = .{};
            try ok(capi.mh_register_fn(e.box, s("relay"), capi.MH_FN_EFFECT, &relayFn, &relay, null));
            try ok(e.eval(
                \\function boom_arith() local x = nil return x + 1 end
                \\function inner_ok()
                \\  local c <close> = closer('ok')
                \\  boom_arith()
                \\end
                \\function inner_repl()
                \\  local c <close> = setmetatable({}, { __close = function() error('repl', 0) end })
                \\  boom_arith()
                \\end
                \\function outer_no_close()
                \\  error('outer_plain')
                \\end
            ));
            const arith_msg = "main:1: attempt to perform arithmetic on a nil value";
            try e.expectFailed(e.eval("inner_ok()"), arith_msg, "ok=" ++ arith_msg);
            try testing.expect(e.box.vm.uncaught_fault == null);

            try e.expectFailed(e.eval("inner_repl()"), "repl", "");
            try testing.expect(e.box.vm.uncaught_fault == null);

            // Error object whose `__tostring` opens `<close>` and raises inside escapeHostEntry.
            try e.expectFailed(
                e.eval(
                    \\local obj = setmetatable({}, {
                    \\  __tostring = function()
                    \\    local tc <close> = closer('t')
                    \\    error('tostr_fail', 0)
                    \\  end
                    \\})
                    \\error(obj)
                ),
                "(error object is a table value)",
                "t=tostr_fail",
            );
            try testing.expect(e.box.vm.uncaught_fault == null);

            // Swallowed nested relay with `<close>` followed by outer uncaught without `<close>`.
            relay.pass_on = false;
            try e.expectFailed(
                e.eval("relay(inner_ok)\nouter_no_close()"),
                "main:11: outer_plain",
                "ok=" ++ arith_msg,
            );
            try testing.expect(e.box.vm.uncaught_fault == null);

            // Nested failing host entry inside an outer `<close>`.
            relay.pass_on = true;
            try e.expectFailed(
                e.eval("local a <close> = closer('a')\nlocal h <close> = setmetatable({}, { __close = function() relay(inner_ok) end })\nerror('top_err', 0)"),
                "main:2: " ++ arith_msg,
                "ok=" ++ arith_msg ++ "|a=main:2: " ++ arith_msg,
            );
            try testing.expect(e.box.vm.uncaught_fault == null);
        }
    }.run);
}

test "doc 76 D9/D10: post-overflow __close runs at its frame depth inside host entry" {
    try onEach(struct {
        fn run(e: Env) !void {
            try ok(e.eval(
                \\function deep() return 1 + deep() end
                \\function mid(k, f) if k <= 0 then return f() end return mid(k - 1, f) end
                \\function run_host_close()
                \\  local up = "up_ok"
                \\  local a <close> = setmetatable({}, { __close = function() log[#log + 1] = "a:" .. up end })
                \\  local function inner()
                \\    local b <close> = setmetatable({}, { __close = function()
                \\      up = up .. "_b"
                \\      log[#log + 1] = "b"
                \\    end })
                \\    return mid(190, deep)
                \\  end
                \\  return mid(2, inner)
                \\end
            ));
            try e.expectFailed(
                e.call(try e.global("run_host_close"), &.{}),
                "main:1: stack overflow",
                "b|a:up_ok_b",
            );
            try e.expectIdle();
        }
    }.run);
}

test "doc 76 D10 / mh_call: returning >= 65536 values inside error slack preserves full count through .S and Zig entries" {
    const bridge = struct {
        fn probe(_: ?*capi.VmBox, box_ptr: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, out: ?[*]mh_value, max_out: usize, nout: *usize) callconv(.c) Status {
            const box: *capi.VmBox = @ptrCast(@alignCast(box_ptr.?));
            if (nargs != 1) return .err_api;
            const buf = testing.allocator.alloc(mh_value, 65545) catch return .err_oom;
            defer testing.allocator.free(buf);
            var n: usize = 0;
            const st = capi.mh_call(box, args.?[0], null, 0, buf.ptr, buf.len, &n);
            if (st != .ok) return st;
            if (n != 65540) return .err_api;
            var first: i64 = 0;
            var last: i64 = 0;
            if (capi.mh_value_int(buf[0], &first) != .ok or capi.mh_value_int(buf[n - 1], &last) != .ok) return .err_api;
            if (max_out >= 1 and out != null) {
                out.?[0] = capi.mh_int(if (first == 1 and last == 65540) @intCast(n) else -1);
                nout.* = 1;
            }
            return .ok;
        }
    };

    try onEach(struct {
        fn run(e: Env) !void {
            try ok(capi.mh_register_fn(e.box, s("probe_66k"), capi.MH_FN_EFFECT, &bridge.probe, e.box, null));
            try ok(e.eval(
                \\local big = {}
                \\for i = 1, 66048 do big[i] = i end
                \\local function fail() error("boom", 0) end
                \\local function ret66k() return table.unpack(big, 1, 65540) end
                \\local function rc66k()
                \\  local c <close> = setmetatable({}, { __close = function() end })
                \\  return table.unpack(big, 1, 65540)
                \\end
                \\local ok1, n1 = xpcall(fail, function() return probe_66k(ret66k) end)
                \\local ok2, n2 = xpcall(fail, function() return probe_66k(rc66k) end)
                \\assert(not ok1 and n1 == 65540)
                \\assert(not ok2 and n2 == 65540)
            ));
            try e.expectIdle();
        }
    }.run);

    // Also pin H1 fallback (`mhCallViaH1`) directly so unrecorded H1 + `.S` stay locked.
    const e = try Env.init(0, false);
    defer e.deinit();
    try ok(capi.mh_register_fn(e.box, s("probe_h1"), capi.MH_FN_EFFECT, &struct {
        fn call(_: ?*capi.VmBox, box_ptr: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, out: ?[*]mh_value, max_out: usize, nout: *usize) callconv(.c) Status {
            const box: *capi.VmBox = @ptrCast(@alignCast(box_ptr.?));
            if (nargs != 1) return .err_api;
            const buf = testing.allocator.alloc(mh_value, 65545) catch return .err_oom;
            defer testing.allocator.free(buf);
            var n: usize = 0;
            const st = capi.mhCallViaH1(box, args.?[0], null, 0, buf.ptr, buf.len, &n);
            if (st != .ok) return st;
            if (max_out >= 1 and out != null) {
                var last: i64 = 0;
                if (capi.mh_value_int(buf[n - 1], &last) != .ok) return .err_api;
                out.?[0] = capi.mh_int(if (n == 65540 and last == 65540) 65540 else -1);
                nout.* = 1;
            }
            return .ok;
        }
    }.call, e.box, null));
    try ok(e.eval(
        \\local big = {}
        \\for i = 1, 66048 do big[i] = i end
        \\local ok, n = xpcall(function() error("x", 0) end, function()
        \\  return probe_h1(function() return table.unpack(big, 1, 65540) end)
        \\end)
        \\assert(not ok and n == 65540)
    ));
}
