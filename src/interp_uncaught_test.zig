//! An error nothing catches reports the value `pcall` would have caught,
//! message and line, however it left the code that raised it: through a
//! `coroutine.wrap` call, a native's callback, a metamethod, or past
//! `__close` handlers. On every GC × trace-mode leg.

const std = @import("std");
const testing = std.testing;
const util = @import("interp_testutil.zig");
const interp = @import("interp.zig");
const hostops = @import("hostops.zig");
const value = @import("value.zig");
const parser = @import("parser.zig");
const compiler = @import("compiler.zig");
const diag = @import("diag.zig");
const expectProgram = util.expectProgram;

/// Run `body` as a function's, once uncaught and once under `pcall`: both
/// give `message`. The body's first line is line 2.
fn expectReport(comptime body: []const u8, comptime message: []const u8) !void {
    const f = "local function f()\n" ++ body ++ "\nend\n";
    errdefer std.debug.print("in: {s}\n", .{body});
    try expectProgram(f ++ "print(pcall(f))\n", "false\t" ++ message ++ "\n");
    try util.expectProgramFault(f ++ "f()\n", "", message, .{ .fault_located = true });
}

test "uncaught: a wrap function's call reports the error that killed its coroutine" {
    try expectReport(
        \\local w = coroutine.wrap(function() local x = 1 + {} end)
        \\w()
    , "main:3: main:2: attempt to perform arithmetic on a table value");
    try expectReport(
        \\local w = coroutine.wrap(function() local t; return t.x end)
        \\return (w())
    , "main:3: main:2: attempt to index a nil value (local 't')");
    try expectReport(
        \\local w = coroutine.wrap(function() return 1 // 0 end)
        \\w()
    , "main:3: main:2: attempt to perform integer division or modulo by zero");
    try expectReport(
        \\local function r() return 1 + r() end
        \\local w = coroutine.wrap(r)
        \\w()
    , "main:4: main:2: stack overflow");
    // One raised as a value was never lost.
    try expectReport(
        \\local w = coroutine.wrap(function() error("boom") end)
        \\w()
    , "main:3: main:2: boom");
}

test "uncaught: a wrap function called by a wrap function, a loop, a native or a metamethod" {
    try expectReport(
        \\local w = coroutine.wrap(function()
        \\  local v = coroutine.wrap(function() return #nil end)
        \\  v()
        \\end)
        \\w()
    , "main:6: main:4: main:3: attempt to get length of a nil value");
    try expectReport(
        \\for v in coroutine.wrap(function() coroutine.yield(1) return {} < {} end) do
        \\  local z = v
        \\end
    , "main:2: main:2: attempt to compare two table values");
    try expectReport(
        \\local w = coroutine.wrap(function() return 1 + {} end)
        \\table.sort({ 3, 2, 1 }, w)
    , "main:2: attempt to perform arithmetic on a table value");
    try expectReport(
        \\local w = coroutine.wrap(function() return 1 + {} end)
        \\return (string.gsub("abc", ".", w))
    , "main:2: attempt to perform arithmetic on a table value");
    try expectReport(
        \\local o = setmetatable({}, { __index = coroutine.wrap(function() return 1 + {} end) })
        \\return o.x
    , "main:2: attempt to perform arithmetic on a table value");
    // The coroutine's body is a native, whose callback faults.
    try expectReport(
        \\local w = coroutine.wrap(table.sort)
        \\w({ 3, 2, 1 }, function(a) return a + {} end)
    , "main:3: main:3: attempt to perform arithmetic on a table value");
}

test "uncaught: a coroutine that dies in hot code" {
    // The fault is in the body's hot loop, after hundreds of resumes.
    try expectReport(
        \\local vals = {}
        \\for i = 1, 400 do vals[i] = i end
        \\vals[350] = {}
        \\local w = coroutine.wrap(function()
        \\  local s = 0
        \\  for i = 1, 400 do
        \\    s = s + vals[i]
        \\    coroutine.yield(s)
        \\  end
        \\end)
        \\local n = 0
        \\for i = 1, 400 do n = n + w() end
    , "main:13: main:8: attempt to perform arithmetic on a table value");
    // The loop never leaves the coroutine.
    try expectReport(
        \\local vals = {}
        \\for i = 1, 400 do vals[i] = i end
        \\vals[350] = {}
        \\local w = coroutine.wrap(function()
        \\  local s = 0
        \\  for i = 1, 400 do s = s + vals[i] end
        \\  return s
        \\end)
        \\w()
    , "main:10: main:7: attempt to perform arithmetic on a table value");
}

test "uncaught: a native's callback and coroutine.close" {
    try expectReport(
        \\table.sort({ 3, 2, 1 }, function(a, b) return a + {} end)
    , "main:2: attempt to perform arithmetic on a table value");
    try expectReport(
        \\return (string.gsub("abc", ".", function(c) return c.x.y end))
    , "main:2: attempt to index a nil value (field 'x')");
    try expectReport(
        \\return tostring(setmetatable({}, { __tostring = function() return 1 + {} end }))
    , "main:2: attempt to perform arithmetic on a table value");
    // `close` returns the error rather than raising it.
    try expectReport(
        \\local c = coroutine.create(function()
        \\  local q <close> = setmetatable({}, { __close = function() return 1 + {} end })
        \\  coroutine.yield()
        \\end)
        \\coroutine.resume(c)
        \\local ok, e = coroutine.close(c)
        \\error(e, 0)
    , "main:3: attempt to perform arithmetic on a table value");
}

test "uncaught: a __close that faults replaces the error it was passed" {
    try expectReport(
        \\local c <close> = setmetatable({}, { __close = function() return 1 + {} end })
        \\error("first")
    , "main:2: attempt to perform arithmetic on a table value");
    try expectReport(
        \\local w = coroutine.wrap(function()
        \\  local c <close> = setmetatable({}, { __close = function() return {} .. "x" end })
        \\  return 1 + {}
        \\end)
        \\w()
    , "main:6: main:3: attempt to concatenate a table value");
}

test "uncaught: the report is of the fault, not of what a __close left" {
    try expectReport(
        \\local x
        \\local c <close> = setmetatable({}, { __close = function() x = 5 end })
        \\return x + 1
    , "main:4: attempt to perform arithmetic on a nil value");
    try expectReport(
        \\local t = setmetatable({}, { __index = setmetatable({}, { __index = 5 }) })
        \\local c <close> = setmetatable({}, { __close = function() setmetatable(t, nil) end })
        \\return t.x
    , "main:4: attempt to index a number value");
}

test "uncaught: a __close and a __tostring may catch errors of their own" {
    try util.expectProgramFault(
        \\local c <close> = setmetatable({}, { __close = function(_, e)
        \\  print(e)
        \\  print(pcall(string.rep, "x", 3))
        \\  print(pcall(function() return nil + 1 end))
        \\  print(pcall(coroutine.wrap(function() return #nil end)))
        \\end })
        \\error("first")
    ,
        "main:7: first\ntrue\txxx\n" ++
            "false\tmain:4: attempt to perform arithmetic on a nil value\n" ++
            "false\tmain:5: attempt to get length of a nil value\n",
        "main:7: first",
        .{},
    );
    // The report runs the handler; the collections it causes don't take the
    // error object from under it.
    try util.expectProgramFault(
        \\error(setmetatable({ n = 3 }, { __tostring = function(e)
        \\  local ok, x = pcall(string.rep, "x", e.n)
        \\  local bad, why = pcall(function() return nil + 1 end)
        \\  for i = 1, 200 do local junk = { i } end
        \\  return x .. " " .. why .. " " .. e.n
        \\end }))
    , "", "xxx main:3: attempt to perform arithmetic on a nil value 3", .{});
}

/// `push(k, f)` calls `f` with `k` frames of its own below it. A `lua`
/// variable's `__close` needs a frame; a `keep()` one's is a native, which
/// puts the error it gets in the variable.
const close_lib =
    \\local function push(k, f) if k > 0 then return 1 + push(k - 1, f) end return f() end
    \\local lua = setmetatable({}, { __close = function() end })
    \\local function keep() return setmetatable({}, { __close = table.insert }) end
    \\local n
    \\
;

test "a __close whose frame does not fit fails with a stack overflow, and the scope's others get it" {
    const shapes = [_][]const u8{
        "local a <close> = n local b <close> = lua return 0",
        "local a <close> = n local b <close> = lua return table.unpack({ 0, 1 })",
        "do local a <close> = n local b <close> = lua end n.after = true return 0",
        "local a <close> = n local b <close> = lua local c <close> = lua return 0",
    };
    // At 196 the last frame there is room for is `lua`'s; at 197 there is
    // none for it; at 198 `f` itself does not fit, so nothing was opened.
    // The block's `after` runs only when its closes did not fail.
    inline for (shapes, .{ "nil", "nil", "true", "nil" }) |shape, after| {
        errdefer std.debug.print("in: {s}\n", .{shape});
        try expectProgram(close_lib ++ "local function f() " ++ shape ++ " end\n" ++
            \\for k = 196, 198 do
            \\  n = keep()
            \\  local ok, e = pcall(push, k, f)
            \\  print(k, ok, ok or e, n[1], n.after)
            \\end
            \\
        , "196\ttrue\ttrue\tnil\t" ++ after ++ "\n" ++
            "197\tfalse\tmain:5: stack overflow\tmain:5: stack overflow\tnil\n" ++
            "198\tfalse\tmain:1: stack overflow\tnil\tnil\n");
    }
}

test "a __close in a hot loop that overflows at a greater depth than it was traced at closes the rest" {
    // The first runs record the loop with `lua`'s handler inlined; at 197
    // the same trace is entered and the handler, first due at lap 151, has
    // no room.
    try expectProgram(close_lib ++
        \\local function loop()
        \\  local laps = 0
        \\  for i = 1, 300 do
        \\    local a <close> = i > 150 and n or nil
        \\    local b <close> = i > 150 and lua or nil
        \\    n.laps = i
        \\  end
        \\  return 0
        \\end
        \\for _, k in ipairs({ 5, 5, 196, 197 }) do
        \\  n = keep()
        \\  local ok, e = pcall(push, k, loop)
        \\  print(k, ok, ok or e, n.laps, n[1])
        \\end
        \\
    , "5\ttrue\ttrue\t300\tnil\n5\ttrue\ttrue\t300\tnil\n196\ttrue\ttrue\t300\tnil\n" ++
        "197\tfalse\tmain:10: stack overflow\t151\tmain:10: stack overflow\n");
}

test "a __close that does not fit in the registers leaves room for a smaller one, which gets its error" {
    // `n` values below `f`'s window: from some count on `wide`'s window runs
    // past the end where `narrow`'s, a Lua function too, still fits.
    try expectProgram(
        \\local s
        \\local narrow = setmetatable({}, { __close = function(_, e) s = e or "none" end })
        \\local wide = setmetatable({}, { __close = function()
        \\  local a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p = 1
        \\  return a
        \\end })
        \\local function f(...) local a <close> = narrow local b <close> = wide return 0 end
        \\local t = {}
        \\for i = 1, 65536 do t[i] = i end
        \\for n = 65502, 65508, 6 do
        \\  s = nil
        \\  local ok, e = pcall(f, table.unpack(t, 1, n))
        \\  print(ok, e, s)
        \\end
        \\
    , "true\t0\tnone\nfalse\tmain:7: stack overflow\tmain:7: stack overflow\n");
}

test "a __close's stack overflow closes the rest uncaught and in a coroutine too" {
    // A string's `__close`, so that `print` needs no frame to show it.
    try util.expectProgramFault(close_lib ++
        \\getmetatable("").__close = print
        \\push(197, function() local a <close> = "closed" local b <close> = lua return 0 end)
        \\
    , "closed\tmain:6: stack overflow\n", "main:6: stack overflow", .{ .fault_located = true });
    try expectProgram(close_lib ++
        \\n = keep()
        \\local function f() local a <close> = n local b <close> = lua return 0 end
        \\print(coroutine.resume(coroutine.create(function() return push(197, f) end)))
        \\print(n[1])
        \\n = keep()
        \\print(pcall(coroutine.wrap(function() return push(197, f) end)))
        \\print(n[1])
        \\
    , "false\tmain:6: stack overflow\nmain:6: stack overflow\n" ++
        "false\tmain:6: stack overflow\nmain:6: stack overflow\n");
}

test "doc 76 D9/D10: xpcall handler runs up to depth 219 and overflows at 220" {
    // `main` (0) -> `push(197)` (1..198) -> `fail` (199): depth = 200 (`xpcall` is native).
    // Both bytecode `catchProtected` and Zig `protectedCallSync` (`call(xpcall, ...)`
    // inside `string.gsub`) run up to `g(18)` (frames[219], depth 220) and overflow at `g(19)` (221).
    try expectProgram(close_lib ++
        \\local function g(m) if m > 0 then local r = g(m - 1) return r end return "ok" end
        \\local function fail() error("boom", 0) end
        \\print(xpcall(push, function() return g(18) end, 197, fail))
        \\print(xpcall(push, function() return g(19) end, 197, fail))
        \\print(string.gsub("x", "x", function()
        \\  local a, b = xpcall(push, function() return g(18) end, 196, fail)
        \\  local c, d = xpcall(push, function() return g(19) end, 196, fail)
        \\  return tostring(a) .. "," .. b .. "|" .. tostring(c) .. "," .. d
        \\end))
        \\
    , "false\tok\n" ++
        "false\terror in error handling\n" ++
        "false,ok|false,error in error handling\t1\n");
}

test "doc 76 D9/D10: coroutine keeps normal 200 and 65536 limits inside error slack" {
    try expectProgram(close_lib ++
        \\local function g(m) if m > 0 then local r = g(m - 1) return r end return "ok" end
        \\local function co_work()
        \\  local co = coroutine.create(function() return push(198, function() return 1 end) end)
        \\  local ok, e = coroutine.resume(co)
        \\  local co2 = coroutine.create(function() return push(197, function() return 1 end) end)
        \\  local ok2, v2 = coroutine.resume(co2)
        \\  -- Handler itself still runs in slack after the coroutines switch back.
        \\  return tostring(ok) .. ":" .. tostring(e:find("stack overflow") ~= nil) .. ":" .. tostring(ok2) .. ":" .. tostring(v2) .. ":" .. g(5)
        \\end
        \\print(xpcall(push, co_work, 196, function() error("boom", 0) end))
        \\-- `writeAcross`: both resume and return/yield refuse writes past 65,536 into a normal stack.
        \\local t = {}
        \\for i = 1, 65536 do t[i] = i end
        \\-- Yield inside a vararg-elevated frame puts `yield_lo` near 65,536.
        \\local co_hi = coroutine.create(function()
        \\  local function park(...) return select("#", coroutine.yield("ready")) end
        \\  return park(table.unpack(t, 1, 65500))
        \\end)
        \\assert(coroutine.resume(co_hi))
        \\local pok, re = pcall(coroutine.resume, co_hi, table.unpack(t, 1, 100))
        \\print(pok, tostring(re):find("stack overflow") ~= nil, coroutine.status(co_hi))
        \\-- Return from a wrap function into an all_results slot near 65,536 also stops at 65,536.
        \\local w_ret = coroutine.wrap(function() return table.unpack(t, 1, 100) end)
        \\local function recv(...) return select("#", w_ret()) end
        \\local w_ok, w_err = pcall(recv, table.unpack(t, 1, 65500))
        \\print(w_ok, tostring(w_err):find("stack overflow") ~= nil)
        \\
    , "false\tfalse:true:true:198:ok\nfalse\ttrue\tsuspended\nfalse\ttrue\n");
}

test "doc 76 D9/D10: loop trace exits guard_room inside error slack without looping" {
    try expectProgram(close_lib ++
        \\local function hot_sum(n)
        \\  local s = 0
        \\  for i = 1, n do s = s + i end
        \\  return s
        \\end
        \\local function work(k)
        \\  return hot_sum(k)
        \\end
        \\-- Warm `work` + `hot_sum` at shallow depth so both compile with guard_room.
        \\local w = 0
        \\for r = 1, 12 do w = w + work(40) end
        \\local function fail() error("boom", 0) end
        \\local ok, res = xpcall(push, function() return w + work(40) end, 196, fail)
        \\print(ok, res)
        \\
    , "false\t10660\n");
}

fn compileChunk(vm: *interp.Vm, source: [:0]const u8) !compiler.Chunk {
    const gpa = testing.allocator;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    try testing.expect(!diags.hasErrors());
    return compiler.compile(gpa, vm.heap, source, tree.root, &diags);
}

test "doc 76 D11 / uncaught_fault: pre-unwind traceback survives __close completion, __close replacement, and caller-freed frames" {
    const gpa = testing.allocator;
    const cases = [_]struct {
        src: [:0]const u8,
        want_msg: []const u8,
    }{
        .{
            .src =
                \\local function helper() local x = 1 + 2 return x end
                \\local function boom() error("boom_msg", 0) end
                \\local function inner()
                \\  local c <close> = setmetatable({}, { __close = function() helper() end })
                \\  boom()
                \\end
                \\local function outer() inner() end
                \\outer()
            ,
            .want_msg = "boom_msg",
        },
        .{
            .src =
                \\local function helper() error("close_err", 0) end
                \\local function boom() error("boom_msg", 0) end
                \\local function inner()
                \\  local c <close> = setmetatable({}, { __close = function() helper() end })
                \\  boom()
                \\end
                \\local function outer() inner() end
                \\outer()
            ,
            .want_msg = "close_err",
        },
    };
    for (cases) |c| {
        var vm = try interp.Vm.init(gpa);
        defer vm.deinit();
        var chunk = try compileChunk(&vm, c.src);
        defer chunk.deinit();
        const err: interp.Error = if (vm.run(chunk.proto)) |_| return error.TestUnexpectedResult else |e| e;
        try testing.expectEqual(interp.Error.LuaError, err);
        try testing.expect(vm.uncaught_fault != null);

        // Caller-allocated arena / gpa (as in wasm_entry.zig): `frames` must be
        // duplicated so freeing it with `gpa` does not alias `vm.uncaught_fault`.
        const fault = try vm.describeFault(err, gpa);
        defer {
            gpa.free(fault.frames);
            gpa.free(fault.message);
        }
        try testing.expectEqualStrings(c.want_msg, fault.message);
        try testing.expectEqual(@as(usize, 4), fault.frames.len);
        try testing.expectEqualStrings("boom", fault.frames[0].name);
        try testing.expectEqualStrings("inner", fault.frames[1].name);
        try testing.expectEqualStrings("outer", fault.frames[2].name);
        try testing.expect(fault.frames[3].main_chunk);
        try testing.expectEqual(@as(u32, 2), fault.line);
    }
}

test "doc 76 D11 / uncaught_fault: error object __tostring opens <close> and raises without leaving uncaught_fault" {
    const gpa = testing.allocator;
    var vm = try interp.Vm.init(gpa);
    defer vm.deinit();
    var chunk = try compileChunk(&vm,
        \\local function inner()
        \\  local obj = setmetatable({}, {
        \\    __tostring = function()
        \\      local t <close> = setmetatable({}, { __close = function() end })
        \\      error("tostr_boom", 0)
        \\    end,
        \\  })
        \\  error(obj)
        \\end
        \\local function outer() inner() end
        \\outer()
    );
    defer chunk.deinit();
    const err: interp.Error = if (vm.run(chunk.proto)) |_| return error.TestUnexpectedResult else |e| e;
    try testing.expectEqual(interp.Error.LuaError, err);
    try testing.expect(vm.uncaught_fault == null);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fault = try vm.describeFault(err, arena.allocator());
    try testing.expect(vm.uncaught_fault == null);
    try testing.expectEqualStrings("(error object is a table value)", fault.message);
    try testing.expectEqual(@as(usize, 3), fault.frames.len);
    try testing.expectEqualStrings("inner", fault.frames[0].name);
    try testing.expectEqualStrings("outer", fault.frames[1].name);
    try testing.expect(fault.frames[2].main_chunk);
}

test "doc 76 D11 / uncaught_fault: swallowed hostops.call with sink == null does not leak uncaught_fault" {
    const gpa = testing.allocator;
    var vm = try interp.Vm.init(gpa);
    defer vm.deinit();

    const Sink = struct {
        msg: []const u8 = "",
        top: []const u8 = "",
        len: usize = 0,
        arena: std.heap.ArenaAllocator,
        fn onFault(ctx: *anyopaque, v: *interp.Vm, err: interp.Error) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const f = v.describeFault(err, self.arena.allocator()) catch @panic("oom");
            self.msg = f.message;
            self.top = if (f.frames.len > 0) f.frames[0].name else "";
            self.len = f.frames.len;
        }
    };
    var sink: Sink = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    defer sink.arena.deinit();

    const H = struct {
        fn swallow(ctx: *anyopaque, args: []const value.Value) anyerror!value.Value {
            const v: *interp.Vm = @ptrCast(@alignCast(ctx));
            var out: [1]value.Value = undefined;
            const res = try hostops.call(v, .plain, .{ .value = args[0] }, &.{}, &out, null);
            try testing.expectEqual(hostops.Status.raised, res.outcome.status);
            // Must not leave the swallowed inner `uncaught_fault` behind once `settle` returns.
            try testing.expect(v.uncaught_fault == null);
            return value.Value.nil();
        }
    };
    const native = try vm.heap.newNative(&H.swallow, "swallow");
    try vm.globals.set(vm.heap.gpa, try vm.heap.internValue("swallow"), value.Value.heap(&native.header));

    var setup = try compileChunk(&vm,
        \\local function failing_with_close()
        \\  local c <close> = setmetatable({}, { __close = function() end })
        \\  error("inner_boom", 0)
        \\end
        \\local function outer_plain()
        \\  error("outer_boom", 0)
        \\end
        \\function run_outer()
        \\  swallow(failing_with_close)
        \\  outer_plain()
        \\end
    );
    defer setup.deinit();
    _ = try vm.run(setup.proto);

    const run_fn = vm.globals.get(try vm.heap.internValue("run_outer"));
    var out: [1]value.Value = undefined;
    const res = try hostops.call(&vm, .plain, .{ .value = run_fn }, &.{}, &out, .{ .ctx = &sink, .fault = &Sink.onFault });
    try testing.expectEqual(hostops.Status.raised, res.outcome.status);
    try testing.expect(vm.uncaught_fault == null);
    try testing.expectEqualStrings("outer_boom", sink.msg);
    try testing.expectEqualStrings("outer_plain", sink.top);
    try testing.expectEqual(@as(usize, 2), sink.len);
}

test "doc 76 D11 / uncaught_fault: nested hostops.call inside outer __close keeps inner and outer tracebacks distinct" {
    const gpa = testing.allocator;
    var vm = try interp.Vm.init(gpa);
    defer vm.deinit();

    const Capture = struct {
        inner_msg: []const u8 = "",
        inner_top: []const u8 = "",
        outer_msg: []const u8 = "",
        outer_top: []const u8 = "",
        outer_len: usize = 0,
        arena: std.heap.ArenaAllocator,

        fn onInner(ctx: *anyopaque, v: *interp.Vm, err: interp.Error) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const f = v.describeFault(err, self.arena.allocator()) catch @panic("oom");
            self.inner_msg = f.message;
            self.inner_top = if (f.frames.len > 0) f.frames[0].name else "";
        }
        fn onOuter(ctx: *anyopaque, v: *interp.Vm, err: interp.Error) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const f = v.describeFault(err, self.arena.allocator()) catch @panic("oom");
            self.outer_msg = f.message;
            self.outer_top = if (f.frames.len > 0) f.frames[0].name else "";
            self.outer_len = f.frames.len;
        }
    };
    var cap: Capture = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    defer cap.arena.deinit();

    const H = struct {
        fn relay(ctx: *anyopaque, args: []const value.Value) anyerror!value.Value {
            const v: *interp.Vm = @ptrCast(@alignCast(ctx));
            var out: [1]value.Value = undefined;
            const c = v.globals.get(v.heap.internValue("__cap_ptr") catch unreachable);
            const ptr: *Capture = @ptrFromInt(@as(usize, @intCast(c.asInt())));
            const res = try hostops.call(v, .plain, .{ .value = args[0] }, &.{}, &out, .{ .ctx = ptr, .fault = &Capture.onInner });
            try testing.expectEqual(hostops.Status.raised, res.outcome.status);
            return value.Value.nil();
        }
    };
    try vm.globals.set(vm.heap.gpa, try vm.heap.internValue("__cap_ptr"), value.Value.int(@intCast(@intFromPtr(&cap))));
    const native = try vm.heap.newNative(&H.relay, "relay");
    try vm.globals.set(vm.heap.gpa, try vm.heap.internValue("relay"), value.Value.heap(&native.header));

    var setup = try compileChunk(&vm,
        \\local function inner_leaf()
        \\  local ic <close> = setmetatable({}, { __close = function() end })
        \\  error("inner_err", 0)
        \\end
        \\local function outer_leaf()
        \\  local oc <close> = setmetatable({}, { __close = function() relay(inner_leaf) end })
        \\  error("outer_err", 0)
        \\end
        \\function entry() outer_leaf() end
    );
    defer setup.deinit();
    _ = try vm.run(setup.proto);

    const entry_fn = vm.globals.get(try vm.heap.internValue("entry"));
    var out: [1]value.Value = undefined;
    const res = try hostops.call(&vm, .plain, .{ .value = entry_fn }, &.{}, &out, .{ .ctx = &cap, .fault = &Capture.onOuter });
    try testing.expectEqual(hostops.Status.raised, res.outcome.status);
    try testing.expect(vm.uncaught_fault == null);
    try testing.expectEqualStrings("inner_err", cap.inner_msg);
    try testing.expectEqualStrings("inner_leaf", cap.inner_top);
    try testing.expectEqualStrings("outer_err", cap.outer_msg);
    try testing.expectEqualStrings("outer_leaf", cap.outer_top);
    try testing.expectEqual(@as(usize, 2), cap.outer_len);
}

test "doc 76 D11 / startTaskDrain: uncaught error in task drain clears uncaught_fault cleanly" {
    const gpa = testing.allocator;
    var vm = try interp.Vm.init(gpa);
    defer vm.deinit();

    const host = struct {
        fn libCall(ctx: *anyopaque, index: i64, args: []const value.Value) anyerror!value.Value {
            const v: *interp.Vm = @ptrCast(@alignCast(ctx));
            const lib = try v.taskLib();
            var out: [1]value.Value = undefined;
            const n = try v.callValue(lib.get(value.Value.int(index)), args, &out);
            return if (n >= 1) out[0] else value.Value.nil();
        }
        fn pending(ctx: *anyopaque, args: []const value.Value) anyerror!value.Value {
            return libCall(ctx, 4, args);
        }
        fn settle(ctx: *anyopaque, args: []const value.Value) anyerror!value.Value {
            return libCall(ctx, 5, args);
        }
    };
    inline for (.{ .{ "pending", &host.pending }, .{ "settle", &host.settle } }) |nf| {
        const native = try vm.heap.newNative(nf[1], nf[0]);
        try vm.globals.set(vm.heap.gpa, try vm.heap.internValue(nf[0]), value.Value.heap(&native.header));
    }

    var chunk = try compileChunk(&vm,
        \\local p = pending()
        \\local async function f()
        \\  await p
        \\  error("drain_lost", 0)
        \\end
        \\f()
        \\settle(p, true)
    );
    defer chunk.deinit();
    const err: interp.Error = if (vm.run(chunk.proto)) |_| return error.TestUnexpectedResult else |e| e;
    try testing.expectEqual(interp.Error.LuaError, err);
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const fault = try vm.describeFault(err, arena.allocator());
        try testing.expect(std.mem.indexOf(u8, fault.message, "drain_lost") != null);
    }
    vm.abandonRun();

    // Subsequent top-level run works cleanly after uncaught task drain failure.
    var ok_chunk = try compileChunk(&vm, "return 42");
    defer ok_chunk.deinit();
    try testing.expectEqual(@as(i64, 42), (try vm.run(ok_chunk.proto)).asInt());
    try testing.expect(vm.uncaught_fault == null);
}

test "doc 76 D9/D10: post-overflow __close runs at frame depth across pcall, xpcall, uncaught, coroutine, coroutine.close, and task" {
    // 1. pcall, xpcall, coroutine.resume, coroutine.wrap, coroutine.close, and hot native deep()
    try expectProgram(
        \\local function depth_lines()
        \\  local tb = debug.traceback("", 1)
        \\  local n = 0
        \\  for _ in string.gmatch(tb, "\n") do n = n + 1 end
        \\  return n
        \\end
        \\local function mid_plain(k, f)
        \\  if k <= 0 then return f() end
        \\  return mid_plain(k - 1, f)
        \\end
        \\local function deep()
        \\  return 1 + deep()
        \\end
        \\local function run_chain(tag, use_xpcall)
        \\  local log = {}
        \\  local function inner()
        \\    local c <close> = setmetatable({}, {
        \\      __close = function(_, err)
        \\        log[#log + 1] = "in:" .. depth_lines()
        \\      end
        \\    })
        \\    return mid_plain(185, deep)
        \\  end
        \\  local function outer()
        \\    local c <close> = setmetatable({}, {
        \\      __close = function(_, err)
        \\        log[#log + 1] = "out:" .. depth_lines()
        \\      end
        \\    })
        \\    return mid_plain(3, inner)
        \\  end
        \\  local ok, res
        \\  if use_xpcall then
        \\    ok, res = xpcall(outer, function(e)
        \\      local xdepth = depth_lines()
        \\      log[#log + 1] = "xh:" .. (xdepth > 180 and "deep" or "shallow")
        \\      return e
        \\    end)
        \\  else
        \\    ok, res = pcall(outer)
        \\  end
        \\  print(tag, ok, tostring(res):find("stack overflow") ~= nil, table.concat(log, ","))
        \\end
        \\run_chain("pcall", false)
        \\run_chain("xpcall", true)
        \\
        \\-- Native-warmed `deep()` overflowing repeatedly inside nested closes.
        \\for r = 1, 14 do
        \\  local ran = 0
        \\  local function outer_traced()
        \\    local c <close> = setmetatable({}, { __close = function() ran = ran + 1 end })
        \\    return deep()
        \\  end
        \\  local ok = pcall(outer_traced)
        \\  assert(not ok and ran == 1)
        \\end
        \\print("traced_ok")
        \\
        \\-- Coroutine resume + wrap.
        \\local function run_co()
        \\  local closed = 0
        \\  local function body()
        \\    local c <close> = setmetatable({}, { __close = function() closed = closed + 1 end })
        \\    return mid_plain(190, deep)
        \\  end
        \\  local co = coroutine.create(body)
        \\  local ok, err = coroutine.resume(co)
        \\  print("coresume", ok, tostring(err):find("stack overflow") ~= nil, closed, coroutine.status(co))
        \\  closed = 0
        \\  local w = coroutine.wrap(body)
        \\  local wok, werr = pcall(w)
        \\  print("cowrap", wok, tostring(werr):find("stack overflow") ~= nil, closed)
        \\end
        \\run_co()
        \\
        \\-- coroutine.close at deep yield depth.
        \\local c_log = {}
        \\local function ydeep(n)
        \\  if n <= 0 then return coroutine.yield("paused") end
        \\  if n == 50 or n == 1 then
        \\    local c <close> = setmetatable({}, { __close = function() c_log[#c_log + 1] = n .. ":" .. depth_lines() end })
        \\    return ydeep(n - 1)
        \\  end
        \\  return ydeep(n - 1)
        \\end
        \\local co2 = coroutine.create(function() return ydeep(180) end)
        \\local r2, v2 = coroutine.resume(co2)
        \\assert(r2 and v2 == "paused")
        \\local cok, cerr = coroutine.close(co2)
        \\print("coclose", cok, cerr, table.concat(c_log, ","))
    ,
        "pcall\tfalse\ttrue\tin:11,out:6\n" ++
        "xpcall\tfalse\ttrue\txh:deep,in:11,out:6\n" ++
        "traced_ok\n" ++
        "coresume\tfalse\ttrue\t1\tdead\n" ++
        "cowrap\tfalse\ttrue\t1\n" ++
        "coclose\ttrue\tnil\t1:184,50:135\n",
    );

    // Uncaught overflow with Lua `<close>` handlers across nested frames.
    try util.expectProgramFault(
        \\local function deep() return 1 + deep() end
        \\local function mid(k, f) if k <= 0 then return f() end return mid(k - 1, f) end
        \\local a <close> = setmetatable({}, { __close = function() print("outer") end })
        \\local function middle()
        \\  local b <close> = setmetatable({}, { __close = function() print("middle") end })
        \\  return mid(190, deep)
        \\end
        \\middle()
    , "middle\nouter\n", "main:1: stack overflow", .{ .fault_located = true });

    // Async task overflow with Lua `<close>`.
    const task_setup = struct {
        fn install(vm: *interp.Vm) !void {
            const host = struct {
                fn libCall(ctx: *anyopaque, index: i64, args: []const value.Value) anyerror!value.Value {
                    const v: *interp.Vm = @ptrCast(@alignCast(ctx));
                    const lib = try v.taskLib();
                    var out: [1]value.Value = undefined;
                    const n = try v.callValue(lib.get(value.Value.int(index)), args, &out);
                    return if (n >= 1) out[0] else value.Value.nil();
                }
                fn pending(ctx: *anyopaque, args: []const value.Value) anyerror!value.Value {
                    return libCall(ctx, 4, args);
                }
                fn settle(ctx: *anyopaque, args: []const value.Value) anyerror!value.Value {
                    return libCall(ctx, 5, args);
                }
            };
            inline for (.{ .{ "pending", &host.pending }, .{ "settle", &host.settle } }) |nf| {
                const native = try vm.heap.newNative(nf[1], nf[0]);
                try vm.globals.set(vm.heap.gpa, try vm.heap.internValue(nf[0]), value.Value.heap(&native.header));
            }
        }
    };
    try util.expectProgramTuned(
        \\local p = pending()
        \\local function deep() return 1 + deep() end
        \\local closed = false
        \\local async function tfn()
        \\  await p
        \\  local c <close> = setmetatable({}, { __close = function() closed = true end })
        \\  return deep()
        \\end
        \\local t = tfn()
        \\settle(p, true)
        \\local ok, err = pcall(function() return await t end)
        \\print(ok, tostring(err):find("stack overflow") ~= nil, closed)
    , "false\ttrue\ttrue\n", .{ .setup = &task_setup.install });
}

test "doc 76 D9/D10: closeUnwound detaches upvalues, clears JIT activations, and handles register-heavy and 65k vararg frames" {
    const setup = struct {
        fn install(vm: *interp.Vm) !void {
            try util.installCollect(vm);
            const H = struct {
                fn single(_: *anyopaque, _: []const value.Value) anyerror!value.Value {
                    return value.Value.int(0);
                }
                fn multi(_: *anyopaque, _: []const value.Value, out: []value.Value) anyerror!usize {
                    const count = @min(@as(usize, 600), out.len);
                    for (out[0..count], 0..) |*dst, k| dst.* = value.Value.int(@intCast(k + 1));
                    return count;
                }
            };
            const nat = try vm.heap.newNative(&H.single, "big_native_ret");
            nat.multi = &H.multi;
            try vm.globals.set(vm.gpa, try vm.heap.internValue("big_native_ret"), value.Value.heap(&nat.header));
        }
    };
    try util.expectProgramTuned(
        \\-- Upvalues in dropped frames are closed BEFORE cur_err/keep reuse slots,
        \\-- and JIT loops inside dropped frames leave no stale region activations.
        \\local getters = {}
        \\local function deep() return 1 + deep() end
        \\local function with_upval(k, f)
        \\  local s = 0
        \\  for j = 1, 20 do s = s + j end
        \\  local captured = "v:" .. k .. ":" .. s
        \\  getters[#getters + 1] = function() return captured end
        \\  if k <= 0 then
        \\    local c <close> = setmetatable({}, { __close = function()
        \\      collect()
        \\      captured = captured .. ":closed"
        \\    end })
        \\    return f()
        \\  end
        \\  local inner_val = "i:" .. k
        \\  getters[#getters + 1] = function() return inner_val end
        \\  if k == 2 then
        \\    local c2 <close> = setmetatable({}, { __close = function(_, err)
        \\      inner_val = inner_val .. ":c2"
        \\    end })
        \\    return with_upval(k - 1, f)
        \\  end
        \\  return with_upval(k - 1, f)
        \\end
        \\local ok, res = xpcall(function() return with_upval(4, deep) end, function(e) return "kept1", "kept2" end)
        \\collect()
        \\assert(not ok)
        \\local vals = {}
        \\for i = 1, #getters do vals[i] = getters[i]() end
        \\print(table.concat(vals, "|"))
        \\
        \\-- Register-heavy callee overflowing 65,536 slots still runs outer Lua __close.
        \\local args = {}
        \\for i = 1, 200 do args[i] = "r" .. i end
        \\local heavy_src = "return function(f, k) "
        \\for i = 1, 200 do heavy_src = heavy_src .. "local v" .. i .. " = " .. i .. " " end
        \\heavy_src = heavy_src .. "if k > 0 then return f(f, k - 1) end return v1 + v200 end"
        \\local heavy = load(heavy_src)()
        \\local h_closed = false
        \\local hok, herr = pcall(function()
        \\  local hc <close> = setmetatable({}, { __close = function()
        \\    local function sub() return 42 end
        \\    h_closed = (sub() == 42)
        \\  end })
        \\  return heavy(heavy, 400)
        \\end)
        \\print("heavy", hok, tostring(herr):find("stack overflow") ~= nil, h_closed)
        \\
        \\-- 65k-vararg frame with Lua `<close>` uses the 512-slot error register reserve.
        \\local function mkargs(n)
        \\  local t = {}
        \\  for i = 1, n do t[i] = i end
        \\  return t
        \\end
        \\local va_n = 65450
        \\local va = mkargs(va_n)
        \\local va_closed = false
        \\local function fi(...)
        \\  local first = ...
        \\  local fc <close> = setmetatable({}, { __close = function(_, err)
        \\    assert(first == 1)
        \\    va_closed = true
        \\  end })
        \\  return deep()
        \\end
        \\local vok, verr = xpcall(function() return fi(table.unpack(va, 1, va_n)) end, function(e) return "xp_ok" end)
        \\print("va65k", vok, verr, va_closed)
        \\
        \\-- Lua handler returning >512 values above 65,536 overflows inside the handler slack.
        \\local big = mkargs(600)
        \\local lok, lres, lerr = pcall(function()
        \\  return xpcall(function() return fi(table.unpack(va, 1, va_n)) end, function() return table.unpack(big, 1, 600) end)
        \\end)
        \\print("lua_oversize", lok, lres, lerr)
        \\
        \\-- Native xpcall handler returning 600 values drops `keep`, turns overflow
        \\-- into the error value, and runs BOTH `fi`'s and `outer`'s `<close>`.
        \\local outer_err = "none"
        \\local function outer_with_close()
        \\  local oc <close> = setmetatable({}, { __close = function(_, e)
        \\    outer_err = tostring(e):find("stack overflow") ~= nil and "so" or tostring(e)
        \\  end })
        \\  return fi(table.unpack(va, 1, va_n))
        \\end
        \\va_closed = false
        \\local xok, xerr = xpcall(outer_with_close, big_native_ret)
        \\print("oversize", xok, tostring(xerr):find("stack overflow") ~= nil, va_closed, outer_err)
    ,
        "v:4:210|i:4|v:3:210|i:3|v:2:210|i:2:c2|v:1:210|i:1|v:0:210:closed\n" ++
        "heavy\tfalse\ttrue\ttrue\n" ++
        "va65k\tfalse\txp_ok\ttrue\n" ++
        "lua_oversize\ttrue\tfalse\terror in error handling\n" ++
        "oversize\tfalse\ttrue\ttrue\tso\n",
        .{ .setup = &setup.install },
    );
}

test "doc 76 D9 / F5: handler overflow in slack, mid-close/ret_close single-fire count, and collect() at multret call site" {
    try util.expectProgramTuned(
        \\local function deep() return 1 + deep() end
        \\
        \\-- 1. Handler overflow inside the 220 slack replaces `err` for outer handlers.
        \\local seen = {}
        \\local function push_handler(n)
        \\  if n <= 0 then return 1 end
        \\  return 1 + push_handler(n - 1)
        \\end
        \\local ok1, err1 = pcall(function()
        \\  local outer <close> = setmetatable({}, { __close = function(_, e)
        \\    seen[#seen + 1] = "outer:" .. (tostring(e):find("stack overflow") ~= nil and "so" or tostring(e))
        \\  end })
        \\  local mid <close> = setmetatable({}, { __close = function()
        \\    seen[#seen + 1] = "mid"
        \\    return push_handler(225)
        \\  end })
        \\  error("boom", 0)
        \\end)
        \\print("hslack", ok1, tostring(err1):find("stack overflow") ~= nil, table.concat(seen, ","))
        \\
        \\-- 2. Mid-`close` and mid-`ret_close` overflow: every handler fires ONCE (never twice).
        \\local counts = { a = 0, b = 0, ra = 0, rb = 0 }
        \\local function mid_close()
        \\  do
        \\    local a <close> = setmetatable({}, { __close = function() counts.a = counts.a + 1 end })
        \\    local b <close> = setmetatable({}, { __close = function()
        \\      counts.b = counts.b + 1
        \\      return deep()
        \\    end })
        \\  end
        \\end
        \\local function pair() return 10, 20 end
        \\local function mid_ret_close()
        \\  local ra <close> = setmetatable({}, { __close = function() counts.ra = counts.ra + 1 end })
        \\  local rb <close> = setmetatable({}, { __close = function()
        \\    counts.rb = counts.rb + 1
        \\    return deep()
        \\  end })
        \\  return pair()
        \\end
        \\local ok_c = pcall(mid_close)
        \\local ok_rc = pcall(mid_ret_close)
        \\print("counts", ok_c, ok_rc, counts.a, counts.b, counts.ra, counts.rb)
        \\
        \\-- 3. `collect()` inside post-overflow __close at a `foo(1, deep())` multret call site:
        \\-- `a` is an uncaptured local `<close>` before `c`; if `f.pc` wasn't rewound from `foo(...)`
        \\-- (`call_pc + 1` with `multret_top == 0`), `collect()` inside `c`'s `__close` scrubs `a`.
        \\local function foo(x, ...) return x, ... end
        \\local function multret_site()
        \\  local cap = { tag = "alive" }
        \\  local a <close> = setmetatable({ name = "kept_a" }, {
        \\    __close = function(self) print("a_local", self.name) end
        \\  })
        \\  local c_obj = setmetatable({ cap = cap }, {
        \\    __close = function(self)
        \\      collect()
        \\      print("upval", self.cap.tag, cap.tag)
        \\    end
        \\  })
        \\  local c <close> = c_obj
        \\  return foo(1, deep())
        \\end
        \\local ok_m, err_m = pcall(multret_site)
        \\print("msite", ok_m, tostring(err_m):find("stack overflow") ~= nil)
    ,
        "hslack\tfalse\ttrue\tmid,outer:so\n" ++
        "counts\tfalse\tfalse\t1\t1\t1\t1\n" ++
        "upval\talive\talive\n" ++
        "a_local\tkept_a\n" ++
        "msite\tfalse\ttrue\n",
        .{ .setup = &util.installCollect },
    );
}

test "doc 76 D9/D10: non-catchable error out of closeUnwound keeps __close frames live for describeFault" {
    const gpa = testing.allocator;
    const poison = struct {
        fn call(ctx: *anyopaque, _: []const value.Value) anyerror!value.Value {
            const v: *interp.Vm = @ptrCast(@alignCast(ctx));
            v.heap.requestInterrupt();
            return value.Value.nil();
        }
    }.call;

    const cases = [_]struct { label: []const u8, src: [:0]const u8 }{
        .{
            .label = "pcall",
            .src =
            \\local function spin_handler() poison() while true do end end
            \\local function inner()
            \\  local c <close> = setmetatable({}, { __close = spin_handler })
            \\  error("boom", 0)
            \\end
            \\pcall(inner)
            ,
        },
        .{
            .label = "xpcall",
            .src =
            \\local function spin_handler() poison() while true do end end
            \\local function inner()
            \\  local c <close> = setmetatable({}, { __close = spin_handler })
            \\  error("boom", 0)
            \\end
            \\xpcall(inner, function(e) return e end)
            ,
        },
        .{
            .label = "protectedCallSync_callable",
            .src =
            \\local function spin_handler() poison() while true do end end
            \\local function inner()
            \\  local c <close> = setmetatable({}, { __close = spin_handler })
            \\  error("boom", 0)
            \\end
            \\local callable = setmetatable({}, { __call = function() return inner() end })
            \\pcall(callable)
            ,
        },
    };
    for (cases) |c| {
        errdefer std.debug.print("case={s}\n", .{c.label});
        var vm = try interp.Vm.init(gpa);
        defer vm.deinit();
        const native = try vm.heap.newNative(&poison, "poison");
        try vm.globals.set(vm.heap.gpa, try vm.heap.internValue("poison"), value.Value.heap(&native.header));
        var chunk = try compileChunk(&vm, c.src);
        defer chunk.deinit();

        const err: interp.Error = if (vm.run(chunk.proto)) |_| return error.TestUnexpectedResult else |e| e;
        try testing.expectEqual(interp.Error.Interrupted, err);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const fault = try vm.describeFault(err, arena.allocator());
        try testing.expect(fault.frames.len >= 3);
        try testing.expectEqualStrings("spin_handler", fault.frames[0].name);
        var saw_inner = false;
        for (fault.frames) |fr| {
            if (std.mem.eql(u8, fr.name, "inner")) saw_inner = true;
        }
        try testing.expect(saw_inner);
    }

    // Coroutine path (`catchInCoroutine`): an interrupt inside `__close` under
    // `pcall` inside a coroutine cannot be caught inside the coroutine or by
    // an outer `pcall(coroutine.resume, ...)`, and leaves the resumer's stack
    // live for `describeFault`.
    {
        var vm = try interp.Vm.init(gpa);
        defer vm.deinit();
        const native = try vm.heap.newNative(&poison, "poison");
        try vm.globals.set(vm.heap.gpa, try vm.heap.internValue("poison"), value.Value.heap(&native.header));
        var chunk = try compileChunk(&vm,
            \\local function spin_handler() poison() while true do end end
            \\local function inner()
            \\  local c <close> = setmetatable({}, { __close = spin_handler })
            \\  error("boom", 0)
            \\end
            \\local function run_co()
            \\  pcall(function() pcall(inner) end)
            \\end
            \\local co = coroutine.create(run_co)
            \\pcall(coroutine.resume, co)
        );
        defer chunk.deinit();

        const err: interp.Error = if (vm.run(chunk.proto)) |_| return error.TestUnexpectedResult else |e| e;
        try testing.expectEqual(interp.Error.Interrupted, err);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const fault = try vm.describeFault(err, arena.allocator());
        try testing.expect(fault.frames.len >= 1);
        try testing.expect(fault.frames[fault.frames.len - 1].main_chunk);
    }

    // OOM inside `__close` under `pcall` and `protectedCallSync`: `faultSummary`
    // must locate the OOM at `eat_handler` (line 1), NOT at the `pcall` caller.
    const oom_cases = [_]struct { label: []const u8, src: [:0]const u8 }{
        .{
            .label = "oom_pcall",
            .src =
            \\local function eat_handler() starve() local t = {} while true do t = { t } end end
            \\local function inner()
            \\  local c <close> = setmetatable({}, { __close = eat_handler })
            \\  error("boom", 0)
            \\end
            \\pcall(inner)
            ,
        },
        .{
            .label = "oom_protectedCallSync",
            .src =
            \\local function eat_handler() starve() local t = {} while true do t = { t } end end
            \\local function inner()
            \\  local c <close> = setmetatable({}, { __close = eat_handler })
            \\  error("boom", 0)
            \\end
            \\local callable = setmetatable({}, { __call = function() return inner() end })
            \\pcall(callable)
            ,
        },
    };
    for (oom_cases) |c| {
        errdefer std.debug.print("oom case={s}\n", .{c.label});
        var fa = std.testing.FailingAllocator.init(gpa, .{});
        const starve = struct {
            fn call(ctx: *anyopaque, _: []const value.Value) anyerror!value.Value {
                const v: *interp.Vm = @ptrCast(@alignCast(ctx));
                const ptr = v.globals.get(v.heap.internValue("__fa_ptr") catch unreachable);
                const f: *std.testing.FailingAllocator = @ptrFromInt(@as(usize, @intCast(ptr.asInt())));
                f.fail_index = f.alloc_index;
                return value.Value.nil();
            }
        }.call;
        var vm = try interp.Vm.init(fa.allocator());
        defer vm.deinit();
        try vm.globals.set(vm.heap.gpa, try vm.heap.internValue("__fa_ptr"), value.Value.int(@intCast(@intFromPtr(&fa))));
        const native = try vm.heap.newNative(&starve, "starve");
        try vm.globals.set(vm.heap.gpa, try vm.heap.internValue("starve"), value.Value.heap(&native.header));
        var chunk = try compileChunk(&vm, c.src);
        defer chunk.deinit();

        const err: interp.Error = if (vm.run(chunk.proto)) |_| return error.TestUnexpectedResult else |e| e;
        try testing.expectEqual(interp.Error.OutOfMemory, err);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const fault = try vm.describeFault(err, arena.allocator());
        try testing.expect(fault.frames.len >= 3);
        try testing.expectEqualStrings("eat_handler", fault.frames[0].name);
        try testing.expectEqual(@as(u32, 1), fault.line);
    }

    // Inside a coroutine, a native xpcall handler returning > 512 values above a
    // 65k frame drops `keep`, turns overflow into the error value, and runs both
    // inner and outer `<close>` handlers without escaping `xpcall`.
    {
        const setup = struct {
            fn install(v: *interp.Vm) !void {
                const H = struct {
                    fn single(_: *anyopaque, _: []const value.Value) anyerror!value.Value {
                        return value.Value.int(0);
                    }
                    fn multi(_: *anyopaque, _: []const value.Value, out: []value.Value) anyerror!usize {
                        const count = @min(@as(usize, 600), out.len);
                        for (out[0..count], 0..) |*dst, k| dst.* = value.Value.int(@intCast(k + 1));
                        return count;
                    }
                };
                const nat = try v.heap.newNative(&H.single, "big_native_ret");
                nat.multi = &H.multi;
                try v.globals.set(v.gpa, try v.heap.internValue("big_native_ret"), value.Value.heap(&nat.header));
            }
        };
        try util.expectProgramTuned(
            \\local function deep() return 1 + deep() end
            \\local function mkargs(n)
            \\  local t = {}
            \\  for i = 1, n do t[i] = i end
            \\  return t
            \\end
            \\local va_n = 65450
            \\local va = mkargs(va_n)
            \\local co = coroutine.create(function()
            \\  local log = {}
            \\  local function fi(...)
            \\    local fc <close> = setmetatable({}, { __close = function(_, e)
            \\      log[#log + 1] = "fi:" .. (tostring(e):find("stack overflow") ~= nil and "so" or tostring(e))
            \\    end })
            \\    return deep()
            \\  end
            \\  local function outer()
            \\    local oc <close> = setmetatable({}, { __close = function(_, e)
            \\      log[#log + 1] = "oc:" .. (tostring(e):find("stack overflow") ~= nil and "so" or tostring(e))
            \\    end })
            \\    return fi(table.unpack(va, 1, va_n))
            \\  end
            \\  local xok, xerr = xpcall(outer, big_native_ret)
            \\  return xok, tostring(xerr):find("stack overflow") ~= nil, table.concat(log, ",")
            \\end)
            \\local cok, xok, is_so, log_s = coroutine.resume(co)
            \\print("co_oversize", cok, xok, is_so, log_s)
        ,
            "co_oversize\ttrue\tfalse\ttrue\tfi:so,oc:so\n",
            .{ .setup = &setup.install },
        );
    }
}

test "doc 76 §6.5 findings 1-4: 66k returns, catchProtected cap, inner slack close edge (ip=529..533), and closeEscaped bare-fault site" {
    // Findings 1 & 2: normal caller caps xpcall handler results via regCapacity();
    // inside error slack, opRet and opRetCloseSlow return >= 65536 values cleanly.
    try expectProgram(
        \\local t = {}
        \\for i = 1, 66048 do t[i] = i end
        \\local function fail() error("boom", 0) end
        \\local function h500() return table.unpack(t, 1, 500) end
        \\local function bc(...) return select("#", xpcall(fail, h500)) end
        \\local function sync(...) return select("#", pcall(xpcall, fail, h500)) - 1 end
        \\print("diff", bc(table.unpack(t, 1, 65490)), sync(table.unpack(t, 1, 65490)))
        \\local function h_ret() return table.unpack(t, 1, 65540) end
        \\local function h_rc()
        \\  local c <close> = setmetatable({}, { __close = function() end })
        \\  return table.unpack(t, 1, 65540)
        \\end
        \\local out = {}
        \\local ok, err = xpcall(fail, function()
        \\  local r1 = { h_ret() }
        \\  local r2 = { h_rc() }
        \\  local r3 = { xpcall(fail, h_rc) }
        \\  out = { #r1, r1[#r1], #r2, r2[#r2], #r3, r3[1], r3[#r3] }
        \\  return "done"
        \\end)
        \\print("66k", ok, err, table.unpack(out))
    ,
        "diff\t36\t33\n" ++
        "66k\tfalse\tdone\t65540\t65540\t65540\t65540\t65541\tfalse\t65540\n",
    );

    // Finding 3: inner_bare_verify2 edge ip = 529..533 inside error slack.
    // Every `ip` must complete `pcall(outer)` cleanly and run both `o2` and `o1` in order.
    try expectProgram(
        \\local t = {}
        \\for i = 1, 66048 do t[i] = i end
        \\local obj = setmetatable({}, { __close = function() end })
        \\local function run_ip(outer_pad, inner_pad)
        \\  local log = {}
        \\  local function inner(...)
        \\    local c <close> = obj
        \\    return nil + 1
        \\  end
        \\  local function outer(...)
        \\    local o1 <close> = setmetatable({}, { __close = function() log[#log + 1] = "o1" end })
        \\    local o2 <close> = setmetatable({}, { __close = function()
        \\      log[#log + 1] = "o2"
        \\      inner(table.unpack(t, 1, inner_pad))
        \\    end })
        \\    error("outer_err", 0)
        \\  end
        \\  local ok, err = pcall(outer, table.unpack(t, 1, outer_pad))
        \\  return ok, tostring(err), table.concat(log, ",")
        \\end
        \\for ip = 529, 533 do
        \\  local ok_in, err_in, log_s = run_ip(65483, ip)
        \\  local kind = err_in:find("stack overflow") ~= nil and "so" or "arith"
        \\  print(ip, ok_in, kind, log_s)
        \\end
    ,
        "529\tfalse\tarith\to2,o1\n" ++
        "530\tfalse\tso\to2,o1\n" ++
        "531\tfalse\tso\to2,o1\n" ++
        "532\tfalse\tso\to2,o1\n" ++
        "533\tfalse\tso\to2,o1\n",
    );

    // Finding 4: bare runtime fault escaping past `<close>` records the faulting instruction site,
    // not the caller site (`callSiteAt(1)`).
    {
        const src =
            \\local function f()
            \\  local c <close> = setmetatable({}, { __close = function() end })
            \\  return nil + 1
            \\end
            \\f()
        ;
        var vm = try interp.Vm.init(testing.allocator);
        defer vm.deinit();
        var chunk = try compileChunk(&vm, src);
        defer chunk.deinit();
        const err: interp.Error = if (vm.run(chunk.proto)) |_| return error.TestUnexpectedResult else |e| e;
        try testing.expectEqual(interp.Error.LuaError, err);
        try testing.expect(vm.uncaught_fault != null);
        try testing.expectEqual(@as(u32, 3), vm.uncaught_fault.?.line);
        try testing.expect(vm.uncaught_fault.?.start > 0 and vm.uncaught_fault.?.end > vm.uncaught_fault.?.start);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const fault = try vm.describeFault(err, arena.allocator());
        try testing.expectEqual(@as(u32, 3), fault.line);
        try testing.expectEqual(@as(u32, 3), fault.frames[0].line);
    }
}
