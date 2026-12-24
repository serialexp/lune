//! An error nothing catches reports the value `pcall` would have caught,
//! message and line, however it left the code that raised it: through a
//! `coroutine.wrap` call, a native's callback, a metamethod, or past
//! `__close` handlers. On every GC × trace-mode leg.

const std = @import("std");
const util = @import("interp_testutil.zig");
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

test "doc 76 D10 / findings 1-2: 66k returns inside slack and catchProtected cap" {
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
}