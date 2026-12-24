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
