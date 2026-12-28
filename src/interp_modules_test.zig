//! Tests for `interp.zig` — modules.
//!
//! Extracted verbatim from `interp.zig`; bodies are unchanged.
//! Shared harness lives in `interp_testutil.zig`.

const interp = @import("interp.zig");
const std = @import("std");
const bytecode = @import("bytecode.zig");
const arith = @import("arith.zig");
const value = @import("value.zig");
const regwindow = @import("regwindow.zig");
const gc = @import("gc.zig");
const object = @import("object.zig");
const string = @import("string.zig");
const table = @import("table.zig");
const array = @import("array.zig");
const function = @import("function.zig");
const trace = @import("trace.zig");
const irinterp = @import("irinterp.zig");
const execlog = @import("execlog.zig");
const compiler = @import("compiler.zig");
const io = @import("io.zig");
const stdmath = @import("stdlib/math.zig");
const stdtable = @import("stdlib/table.zig");
const stdbase = @import("stdlib/base.zig");
const stdbasic = @import("stdlib/basic.zig");
const stdstring = @import("stdlib/string.zig");
const stderrors = @import("stdlib/errors.zig");
const stddebug = @import("stdlib/debug.zig");
const stdload = @import("stdlib/load.zig");
const stdpackage = @import("stdlib/package.zig");
const unicode_case = @import("gen/unicode_case.zig");
const Value = value.Value;
const Proto = bytecode.Proto;
const Instr = bytecode.Instr;
const Closure = function.Closure;
const RegWindow = regwindow.RegWindow;
const testing = std.testing;

const EffectKind = interp.EffectKind;
const Vm = interp.Vm;

const util = @import("interp_testutil.zig");
const FakeFs = util.FakeFs;
const compileRun = util.compileRun;

// ---------------------------------------------------------------------------
// P3 — `require` / `package`. The module system is built on the existing
// host system's `readFile` + `file_read` effect (no new seam, no new effect kind): module
// content is the only nondeterministic input, so `require` programs record/replay
// byte-identically and snapshot like any other heap state. These tests inject an
// in-memory `FakeFs` (the default `package.path` resolves to `./?.mah`, `./?.lua`
// etc.) and prove: load+cache (read once), preload beats path, dotted-name→path
// mapping, both source extensions resolving with `.mah` taking precedence, the
// not-found message, an empty module defaulting to `true`, transitive require,
// record→replay parity, and a user-replaced searcher closure.
// ---------------------------------------------------------------------------

/// Build a VM wired with `out`, `.record` mode, and an injected `FakeFs`, then run
/// `source`. Shared scaffolding for the require tests. `sink` must outlive the call.
fn requireRun(gpa: std.mem.Allocator, vm: *Vm, ffs: *FakeFs, sink: *io.Writer, source: [:0]const u8) !void {
    vm.out = sink;
    vm.effect_mode = .record;
    vm.system = ffs.system();
    try compileRun(gpa, vm, source);
}

test "P3: require loads, caches, and reads the file exactly once" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./m.lua", .content = "return {v = 99}" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [128]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\local a = require("m")
        \\local b = require("m")
        \\print(a.v, a == b)
    );
    try testing.expectEqualStrings("99\ttrue\n", sink.buffered());
    // The preload searcher returns a string (no read). The path searcher walks
    // EVERY `package.path` template (doc 92 §5.2): two misses (`./m.mah`,
    // `./m/init.mah`) and the hit on `./m.lua` (`file_read`), then an existence
    // check on `./m/init.lua` (`file_exists`) to rule out ambiguity — four total.
    //
    // Four, not eight, is the actual assertion here: the second `require` is served
    // from `package.loaded` and re-searches nothing.
    try testing.expectEqual(@as(usize, 4), vm.effect_log.entries.items.len);
    try testing.expectEqual(EffectKind.file_read, vm.effect_log.entries.items[0].kind);
    try testing.expectEqual(EffectKind.file_read, vm.effect_log.entries.items[1].kind);
    try testing.expectEqual(EffectKind.file_read, vm.effect_log.entries.items[2].kind);
    try testing.expectEqual(EffectKind.file_exists, vm.effect_log.entries.items[3].kind);
}

test "P3: package.preload beats the path searcher and seeds package.loaded" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./m.lua", .content = "return 'from-file'" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [128]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\package.preload["m"] = function(name) return "preload:" .. name end
        \\print(require("m"))
        \\print(package.loaded.m)
    );
    try testing.expectEqualStrings("preload:m\t:preload:\npreload:m\n", sink.buffered());
    // Preload won before the path searcher ran → no file was ever read.
    try testing.expectEqual(@as(usize, 0), vm.effect_log.entries.items.len);
}

test "P3: a dotted module name maps dots to the path separator" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./a/b.lua", .content = "return 'nested'" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\print(require("a.b"))
    );
    try testing.expectEqualStrings("nested\t./a/b.lua\n", sink.buffered());
}

test "P3: require resolves a `.mah` module" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./m.mah", .content = "return 'from-mah'" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\print(require("m"))
    );
    try testing.expectEqualStrings("from-mah\t./m.mah\n", sink.buffered());
}

test "P3: `.mah` beside `.lua` raises an ambiguity error (doc 92 §5.2)" {
    const gpa = testing.allocator;
    // Bart's 2026-12-28 decision (doc 92 §5.2): when multiple distinct files
    // match a bare module name, `require` fails listing them all and tells the
    // caller how to be explicit via Rule 1 (`require("m.mah")` or `require("m.lua")`).
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./m.mah", .content = "return 'from-mah'" },
        .{ .path = "./m.lua", .content = "return 'from-lua'" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [512]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\local ok, err = pcall(require, "m")
        \\print(ok)
        \\print(string.find(err, "ambiguous module 'm'", 1, true) ~= nil)
        \\print(string.find(err, "./m.mah", 1, true) ~= nil)
        \\print(string.find(err, "./m.lua", 1, true) ~= nil)
        \\print(string.find(err, 'require("m.mah")', 1, true) ~= nil)
        \\print(string.find(err, 'require("m.lua")', 1, true) ~= nil)
    );
    try testing.expectEqualStrings("false\ntrue\ntrue\ntrue\ntrue\ntrue\n", sink.buffered());
    // Only the first matching file is read; the remaining three templates use
    // existence checks without reading contents.
    try testing.expectEqual(@as(usize, 1), ffs.read_calls);
    try testing.expectEqual(@as(usize, 3), ffs.exists_calls);
    try testing.expectEqual(@as(usize, 4), vm.effect_log.entries.items.len);
    try testing.expectEqual(EffectKind.file_read, vm.effect_log.entries.items[0].kind);
    try testing.expectEqual(EffectKind.file_exists, vm.effect_log.entries.items[1].kind);
    try testing.expectEqual(EffectKind.file_exists, vm.effect_log.entries.items[2].kind);
    try testing.expectEqual(EffectKind.file_exists, vm.effect_log.entries.items[3].kind);
}

test "P3: a `.lua` module still resolves when no `.mah` shadows it" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./m.lua", .content = "return 'from-lua'" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\print(require("m"))
    );
    try testing.expectEqualStrings("from-lua\t./m.lua\n", sink.buffered());
}

test "P3: `.mah` and `.lua` init forms both resolve for a dotted name" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./pkg/init.mah", .content = "return 'mah-init'" },
        .{ .path = "./other/init.lua", .content = "return 'lua-init'" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\print(require("pkg"))
        \\print(require("other"))
    );
    try testing.expectEqualStrings("mah-init\t./pkg/init.mah\nlua-init\t./other/init.lua\n", sink.buffered());
}

test "P3: require of a missing module raises the accumulated not-found message" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{} }; // empty FS
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\local ok, e = pcall(require, "ghost")
        \\print(ok)
        \\print(e)
    );
    // Every searcher contributes a line: preload's "no field", then the four path
    // candidates from the default `package.path` — both `.mah` forms before both
    // `.lua` forms, which is the search order itself, asserted end-to-end.
    try testing.expectEqualStrings(
        "false\n" ++
            "module 'ghost' not found:\n" ++
            "\tno field package.preload['ghost']\n" ++
            "\tno file './ghost.mah'\n" ++
            "\tno file './ghost/init.mah'\n" ++
            "\tno file './ghost.lua'\n" ++
            "\tno file './ghost/init.lua'\n",
        sink.buffered(),
    );
}

test "P3: a module that returns nothing caches as true" {
    const gpa = testing.allocator;
    var ffs = FakeFs{
        .entries = &.{
            .{ .path = "./m.lua", .content = "local x = 1" }, // returns no value
        },
    };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\print(require("m"))
        \\print(package.loaded.m)
    );
    try testing.expectEqualStrings("true\t./m.lua\ntrue\n", sink.buffered());
}

test "P3: transitive require (a loader requires another module)" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./top.lua", .content = "local s = require('sub')\nreturn s + 1" },
        .{ .path = "./sub.lua", .content = "return 41" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\print(require("top"))
    );
    try testing.expectEqualStrings("42\t./top.lua\n", sink.buffered());
}

test "P3: record→serialize→replay reproduces a require program with the FS detached" {
    const gpa = testing.allocator;
    const effectser = @import("effectser.zig");
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./greeter.lua", .content = "local m = {}\nfunction m.hi(w) return 'hi ' .. w end\nreturn m" },
    } };
    const driver: [:0]const u8 =
        \\local g = require("greeter")
        \\print(g.hi("mahina"))
    ;

    var rec_out_buf: [64]u8 = undefined;
    var log_bytes: []u8 = undefined;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var sink = io.Writer.fixed(&rec_out_buf);
        try requireRun(gpa, &vm, &ffs, &sink, driver);
        try testing.expectEqualStrings("hi mahina\n", sink.buffered());
        // Four effects: two `file_read` misses (`./greeter.mah`, `./greeter/init.mah`),
        // one `file_read` hit (`./greeter.lua`), and one `file_exists` check
        // (`./greeter/init.lua`) to rule out ambiguity (doc 92 §5.2). All four
        // replay identically with the FS detached.
        try testing.expectEqual(@as(usize, 4), vm.effect_log.entries.items.len);
        log_bytes = try effectser.encodeFile(gpa, vm.effect_log);
    }
    defer gpa.free(log_bytes);

    var rep_out_buf: [64]u8 = undefined;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var sink = io.Writer.fixed(&rep_out_buf);
        vm.out = &sink;
        try effectser.decodeInto(vm.effect_log, gpa, log_bytes);
        vm.effect_mode = .replay; // NO host system — content must come from the log
        try compileRun(gpa, &vm, driver);
        try testing.expectEqualStrings("hi mahina\n", sink.buffered());
    }
    try testing.expectEqualStrings(rec_out_buf[0.."hi mahina\n".len], rep_out_buf[0.."hi mahina\n".len]);
}

test "P3: a user-replaced searcher (a Lua closure) is honoured" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{} };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    // Replace the preload searcher (index 1) with a closure returning a loader.
    try requireRun(gpa, &vm, &ffs, &sink,
        \\package.searchers[1] = function(name)
        \\  return function() return "custom:" .. name end
        \\end
        \\print(require("anything"))
    );
    try testing.expectEqualStrings("custom:anything\tnil\n", sink.buffered());
}

test "P3: module returning false is stored as false and reloads on next require" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./f.mah", .content = "calls = (calls or 0) + 1; return false" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [128]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\local v1, p1 = require("f")
        \\local stored = package.loaded.f
        \\local v2, p2 = require("f")
        \\print(v1, p1, stored, v2, p2, calls)
    );
    try testing.expectEqualStrings("false\t./f.mah\tfalse\tfalse\t./f.mah\t2\n", sink.buffered());
}

test "P3: circular require bottoms out in stack overflow" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./a.mah", .content = "return require('b')" },
        .{ .path = "./b.mah", .content = "return require('a')" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\local ok, err = pcall(require, "a")
        \\print(ok, string.find(err, "stack overflow", 1, true) ~= nil)
    );
    try testing.expectEqualStrings("false\ttrue\n", sink.buffered());
}

test "P3: two coroutines loading one module both run the loader and last finisher wins" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./co.mah", .content = "runs = (runs or 0) + 1; local id = runs; local v = coroutine.yield('load:' .. id); return v" },
    } };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [128]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    try requireRun(gpa, &vm, &ffs, &sink,
        \\local c1 = coroutine.create(function() return require("co") end)
        \\local c2 = coroutine.create(function() return require("co") end)
        \\local ok1, y1 = coroutine.resume(c1)
        \\local ok2, y2 = coroutine.resume(c2)
        \\local ok2b, r2 = coroutine.resume(c2, "from-c2")
        \\local mid = package.loaded.co
        \\local ok1b, r1 = coroutine.resume(c1, "from-c1")
        \\local fin = package.loaded.co
        \\print(ok1, y1, ok2, y2, ok2b, r2, mid, ok1b, r1, fin, runs)
    );
    try testing.expectEqualStrings("true\tload:1\ttrue\tload:2\ttrue\tfrom-c2\tfrom-c2\ttrue\tfrom-c1\tfrom-c1\t2\n", sink.buffered());
}
